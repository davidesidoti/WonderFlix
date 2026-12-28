/// Titoli scaricati per la visione senza rete (spec offline §5). Puro Dart:
/// vale anche nel browser.
library;

import '../jellyfin/item_models.dart';
import '../jellyfin/json_fields.dart';
import '../jellyfin/playback_models.dart';

enum OfflineStatus {
  /// In attesa: del suo turno, o della preparazione ([OfflineEntry.prepared]).
  queued,
  running,
  paused,
  failed,

  /// Completo: si può guardare.
  ready;

  static OfflineStatus parse(Object? value) => values.firstWhere(
      (status) => status.name == value,
      orElse: () => OfflineStatus.paused);
}

/// Perché un download si è fermato.
enum OfflineFailure {
  /// Server non raggiungibile o risposta interrotta, dopo i tentativi.
  network,

  /// Token scaduto: si riprende dopo il nuovo accesso.
  unauthorized,

  /// L'utente non può scaricare (`EnableContentDownloading`).
  forbidden,

  /// Il titolo non è più sul server.
  notFound,
  noSpace,

  /// Il file scaricato non ha la dimensione attesa.
  changed,

  /// Il dispositivo non sa riprodurre l'originale.
  unplayable,
  unknown;

  static OfflineFailure? parse(Object? value) {
    if (value == null) return null;
    return values.firstWhere((failure) => failure.name == value,
        orElse: () => OfflineFailure.unknown);
  }
}

/// Un titolo scaricato, o che si sta scaricando, da un utente. È tutto quello
/// che serve per mostrarlo e riprodurlo senza server; si salva in un solo
/// file (`entry.json`), così stato e dati non sono mai di due momenti diversi.
class OfflineEntry {
  const OfflineEntry({
    required this.userId,
    required this.itemId,
    required this.itemJson,
    required this.addedAt,
    this.seriesJson,
    this.sourceJson,
    this.segments = const [],
    this.assets = const {},
    this.status = OfflineStatus.queued,
    this.failure,
    this.totalBytes = 0,
    this.receivedBytes = 0,
    this.videoFile,
    this.completedAt,
  });

  static const version = 1;

  /// Lancia se manca un campo obbligatorio o la versione è più nuova: chi
  /// legge scarta la voce senza toccare i file.
  factory OfflineEntry.fromJson(Map<String, dynamic> json) {
    if ((json['version'] as int) > version) {
      throw const FormatException('versione più nuova');
    }
    return OfflineEntry(
      userId: json['userId'] as String,
      itemId: json['itemId'] as String,
      itemJson: json['item'] as Map<String, dynamic>,
      seriesJson: json['series'] as Map<String, dynamic>?,
      sourceJson: json['source'] as Map<String, dynamic>?,
      segments: (json['segments'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MediaSegment.fromJson)
          .toList(),
      assets: (json['assets'] as Map<String, dynamic>? ?? const {})
          .map((url, name) => MapEntry(url, name as String)),
      status: OfflineStatus.parse(json['status']),
      failure: OfflineFailure.parse(json['failure']),
      totalBytes: json['totalBytes'] as int? ?? 0,
      receivedBytes: json['receivedBytes'] as int? ?? 0,
      videoFile: json['videoFile'] as String?,
      addedAt: DateTime.parse(json['addedAt'] as String),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
    );
  }

  final String userId;
  final String itemId;

  /// Risposta grezza di `GET /Items/{id}` (per un episodio anche quella della
  /// serie): i campi che oggi l'app non legge restano per le versioni dopo.
  final Map<String, dynamic> itemJson;
  final Map<String, dynamic>? seriesJson;

  /// La `MediaSource` di `PlaybackInfo`, senza indirizzi del server (possono
  /// contenere il token). Il `DeliveryUrl` di un sottotitolo esterno è il
  /// nome del suo file nella cartella. `null` finché non è preparato.
  final Map<String, dynamic>? sourceJson;
  final List<MediaSegment> segments;

  /// Immagini e anteprime salvate: indirizzo sul server (senza token) → nome
  /// del file nella cartella.
  final Map<String, String> assets;
  final OfflineStatus status;
  final OfflineFailure? failure;

  /// Dimensione del video dichiarata dal server; 0 se non ancora nota.
  final int totalBytes;

  /// Byte del video all'ultimo cambio di stato; l'avanzamento dal vivo arriva
  /// dagli eventi del download.
  final int receivedBytes;

  /// Nome del file del video nella cartella (`video.mkv`).
  final String? videoFile;
  final DateTime addedAt;
  final DateTime? completedAt;

  /// Identifica il download presso `OfflineTransfer`.
  String get id => offlineId(userId, itemId);

  bool get prepared => sourceJson != null && videoFile != null;

  bool get ready => status == OfflineStatus.ready && prepared;

  JellyfinItem get item => JellyfinItem.fromJson(itemJson);

  JellyfinItem? get series {
    final json = seriesJson;
    return json == null ? null : JellyfinItem.fromJson(json);
  }

  MediaSourceInfo? get source {
    final json = sourceJson;
    return json == null ? null : MediaSourceInfo.fromJson(json);
  }

  static const _keep = Object();

  OfflineEntry copyWith({
    Map<String, dynamic>? itemJson,
    Map<String, dynamic>? seriesJson,
    Map<String, dynamic>? sourceJson,
    List<MediaSegment>? segments,
    Map<String, String>? assets,
    OfflineStatus? status,
    Object? failure = _keep,
    int? totalBytes,
    int? receivedBytes,
    String? videoFile,
    DateTime? completedAt,
  }) =>
      OfflineEntry(
        userId: userId,
        itemId: itemId,
        addedAt: addedAt,
        itemJson: itemJson ?? this.itemJson,
        seriesJson: seriesJson ?? this.seriesJson,
        sourceJson: sourceJson ?? this.sourceJson,
        segments: segments ?? this.segments,
        assets: assets ?? this.assets,
        status: status ?? this.status,
        failure: identical(failure, _keep)
            ? this.failure
            : failure as OfflineFailure?,
        totalBytes: totalBytes ?? this.totalBytes,
        receivedBytes: receivedBytes ?? this.receivedBytes,
        videoFile: videoFile ?? this.videoFile,
        completedAt: completedAt ?? this.completedAt,
      );

  /// Da preparare di nuovo: il file sul server non è più quello di prima.
  OfflineEntry unprepared() => OfflineEntry(
        userId: userId,
        itemId: itemId,
        itemJson: itemJson,
        seriesJson: seriesJson,
        addedAt: addedAt,
      );

  Map<String, dynamic> toJson() => {
        'version': version,
        'userId': userId,
        'itemId': itemId,
        'status': status.name,
        'failure': ?failure?.name,
        'totalBytes': totalBytes,
        'receivedBytes': receivedBytes,
        'videoFile': ?videoFile,
        'addedAt': addedAt.toUtc().toIso8601String(),
        'completedAt': ?completedAt?.toUtc().toIso8601String(),
        'assets': assets,
        'segments': [
          for (final segment in segments)
            {
              'Type': segment.type.apiName,
              'StartTicks': durationToTicks(segment.start),
              'EndTicks': durationToTicks(segment.end),
            },
        ],
        'source': ?sourceJson,
        'item': itemJson,
        'series': ?seriesJson,
      };
}

/// Id di un download: gli id di Jellyfin arrivano con e senza trattini.
String offlineId(String userId, String itemId) =>
    '${jellyfinIdKey(userId)}/${jellyfinIdKey(itemId)}';
