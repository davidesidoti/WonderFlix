import 'package:dio/dio.dart';
import 'package:logging/logging.dart';

import '../../core/jellyfin/api_exception.dart';
import '../../core/jellyfin/device_profile.dart';
import '../../core/jellyfin/image_urls.dart';
import '../../core/jellyfin/item_models.dart';
import '../../core/jellyfin/jellyfin_http.dart';
import '../../core/jellyfin/library_api.dart';
import '../../core/jellyfin/playback_api.dart';
import '../../core/jellyfin/playback_models.dart';
import '../../core/offline/offline_models.dart';
import '../player/trickplay.dart';

final _log = Logger('offline');

/// Il titolo non si può scaricare.
class OfflinePreparationException implements Exception {
  const OfflinePreparationException(this.failure);

  final OfflineFailure failure;

  @override
  String toString() => 'OfflinePreparationException(${failure.name})';
}

/// Un file da salvare accanto al video.
class OfflineAsset {
  const OfflineAsset({required this.name, required this.url, this.key});

  final String name;

  /// Può contenere il token: non si salva e non va nei log.
  final String url;

  /// Indirizzo con cui l'app chiede l'immagine, senza token; `null` per i
  /// sottotitoli, che si trovano dal `DeliveryUrl` della traccia.
  final String? key;
}

/// Tutto quello che si sa di un titolo prima di scaricarne il video.
class OfflinePreparation {
  const OfflinePreparation({
    required this.itemJson,
    required this.seriesJson,
    required this.sourceJson,
    required this.segments,
    required this.assets,
    required this.videoFile,
    required this.totalBytes,
  });

  final Map<String, dynamic> itemJson;
  final Map<String, dynamic>? seriesJson;
  final Map<String, dynamic> sourceJson;
  final List<MediaSegment> segments;
  final List<OfflineAsset> assets;
  final String videoFile;
  final int totalBytes;
}

/// Chiede al server quello che serve per guardare un titolo senza rete (spec
/// offline §5, §6). Non tocca il disco.
class OfflinePreparer {
  OfflinePreparer({
    required LibraryApi library,
    required PlaybackApi playback,
    required JellyfinHttp http,
    required ImageUrls images,
  })  : _library = library,
        _playback = playback,
        _http = http,
        _images = images;

  final LibraryApi _library;
  final PlaybackApi _playback;
  final JellyfinHttp _http;
  final ImageUrls _images;

  /// Lancia [ApiException] o [OfflinePreparationException].
  Future<OfflinePreparation> prepare(String userId, String itemId) async {
    final itemJson = await _library.itemJson(userId, itemId);
    final item = parseJson(itemJson, JellyfinItem.fromJson);
    final info = await _playback.playbackInfoJson(
      itemId,
      userId: userId,
      start: Duration.zero,
      maxBitrate: originalQualityBitrate,
      allowDirect: true,
    );
    if (info['ErrorCode'] == 'NotAllowed') {
      throw const OfflinePreparationException(OfflineFailure.forbidden);
    }
    final raw = (info['MediaSources'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .firstOrNull;
    if (raw == null || raw['SupportsDirectPlay'] != true) {
      throw const OfflinePreparationException(OfflineFailure.unplayable);
    }
    final size = (raw['Size'] as num?)?.toInt() ?? 0;
    if (size <= 0) {
      throw const OfflinePreparationException(OfflineFailure.unknown);
    }
    final subtitles = <OfflineAsset>[];
    final sourceJson = _cleanSource(raw, subtitles);
    final source = parseJson(sourceJson, MediaSourceInfo.fromJson);

    final seriesId = item.seriesId;
    final seriesJson = item.kind == ItemKind.episode && seriesId != null
        ? await _optional(() => _library.itemJson(userId, seriesId))
        : null;
    final segments =
        await _optional(() => _playback.mediaSegments(itemId)) ?? const [];
    return OfflinePreparation(
      itemJson: itemJson,
      seriesJson: seriesJson,
      sourceJson: sourceJson,
      segments: segments,
      assets: [
        ...subtitles,
        ..._pictures(item, seriesJson, source.id),
      ],
      videoFile: 'video.${_extension(raw)}',
      totalBytes: size,
    );
  }

  /// Il file originale. L'id della sorgente è quello della versione scelta
  /// dal server, che può non essere la prima del titolo.
  Uri downloadUrl(OfflineEntry entry) =>
      Uri.parse('${_http.serverUrl}/Items/${entry.source!.id}/Download');

  Map<String, String> get downloadHeaders =>
      {'Authorization': _http.authorizationHeader};

  /// Lancia [ApiException].
  Future<List<int>> fetch(OfflineAsset asset) async {
    try {
      final response = await _http.dio.get<List<int>>(asset.url,
          options: Options(responseType: ResponseType.bytes));
      return response.data ?? const [];
    } on DioException catch (error) {
      throw mapDioException(error);
    }
  }

  /// Un dato di cui si può fare a meno. Un token scaduto o la rete assente
  /// fermano invece tutto: il resto fallirebbe uguale.
  Future<T?> _optional<T>(Future<T> Function() load) async {
    try {
      return await load();
    } on UnauthorizedException {
      rethrow;
    } on ServerUnreachableException {
      rethrow;
    } on ApiException catch (error) {
      _log.info('dato facoltativo non disponibile: ${error.runtimeType}');
      return null;
    }
  }

  /// La sorgente senza indirizzi del server: `TranscodingUrl` e `DeliveryUrl`
  /// possono contenere il token. I sottotitoli esterni finiscono in
  /// [subtitles] e il loro `DeliveryUrl` diventa il nome del file.
  Map<String, dynamic> _cleanSource(
      Map<String, dynamic> raw, List<OfflineAsset> subtitles) {
    final streams = <Map<String, dynamic>>[];
    for (final stream in (raw['MediaStreams'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()) {
      final info = MediaStreamInfo.fromJson(stream);
      final clean = {...stream}
        ..remove('DeliveryUrl')
        ..remove('Path');
      if (info.kind == StreamKind.subtitle && info.deliveredExternally) {
        final url = resolveServerUrl(_http.serverUrl, info.deliveryUrl!);
        final name = 'sub-${info.index}.${_subtitleExtension(url, info.codec)}';
        subtitles.add(OfflineAsset(name: name, url: url));
        clean['DeliveryUrl'] = name;
      }
      streams.add(clean);
    }
    return {
      for (final key in const [
        'Id',
        'Name',
        'Container',
        'Size',
        'RunTimeTicks',
        'Bitrate',
        'SupportsDirectPlay',
        'DefaultAudioStreamIndex',
        'DefaultSubtitleStreamIndex',
      ])
        if (raw[key] != null) key: raw[key],
      'MediaStreams': streams,
    };
  }

  static final _simpleExtension = RegExp(r'^[a-z0-9]{1,8}$');

  static String _subtitleExtension(String url, String? codec) {
    final path = Uri.tryParse(url)?.path ?? '';
    final extension = path.contains('.') ? path.split('.').last.toLowerCase() : '';
    if (_simpleExtension.hasMatch(extension)) return extension;
    return codec == 'subrip' ? 'srt' : codec ?? 'srt';
  }

  /// L'estensione del file sul server; altrimenti quella del contenitore, che
  /// può essere un elenco (`mov,mp4,m4a`).
  static String _extension(Map<String, dynamic> raw) {
    final path = raw['Path'];
    for (final value in [
      if (path is String && path.contains('.')) path.split('.').last,
      ...'${raw['Container'] ?? ''}'.split(','),
    ]) {
      final extension = value.toLowerCase();
      if (_simpleExtension.hasMatch(extension)) return extension;
    }
    return 'mkv';
  }

  /// Le immagini che l'app chiede per questo titolo, con gli stessi indirizzi
  /// (dimensioni comprese), e i mosaici delle anteprime.
  List<OfflineAsset> _pictures(
      JellyfinItem item, Map<String, dynamic>? seriesJson, String sourceId) {
    final urls = <String>{};
    void add(JellyfinItem of) {
      for (final image in [
        _images.poster(of),
        _images.landscape(of),
        _images.logo(of),
        _images.backdrop(of),
      ]) {
        if (image != null) urls.add(image.url);
      }
    }

    add(item);
    if (seriesJson != null) {
      try {
        add(JellyfinItem.fromJson(seriesJson));
      } on Object catch (error) {
        _log.info('serie non leggibile: ${error.runtimeType}');
      }
    }
    final assets = [
      for (final (index, url) in urls.indexed)
        OfflineAsset(name: 'img-$index.jpg', url: url, key: url),
    ];
    final trickplay = pickTrickplay(item, sourceId);
    if (trickplay != null) {
      final info = trickplay.info;
      final perSheet = info.tileWidth * info.tileHeight;
      final sheets =
          perSheet <= 0 ? 0 : (info.thumbnailCount / perSheet).ceil();
      for (var sheet = 0; sheet < sheets; sheet++) {
        final url = trickplaySheetUrl(_http.serverUrl,
            itemId: item.id,
            width: info.width,
            sheet: sheet,
            mediaSourceId: trickplay.mediaSourceId);
        assets.add(OfflineAsset(name: 'trick-$sheet.jpg', url: url, key: url));
      }
    }
    return assets;
  }
}
