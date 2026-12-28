import 'package:wonderflix/core/jellyfin/json_fields.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/offline/offline_playback.dart';

import 'playback_fakes.dart';

/// `OfflineLibrary` in memoria, dell'utente `u1`. Cartelle:
/// `/offline/<id della voce>/`.
class FakeOfflineLibrary implements OfflineLibrary {
  FakeOfflineLibrary([Iterable<OfflineEntry> entries = const []]) {
    this.entries.addAll(entries);
  }

  final entries = <OfflineEntry>[];

  /// Indirizzo sul server → percorso del file.
  final assets = <String, String>{};

  @override
  OfflineEntry? readyEntry(String itemId) => entries
      .where((entry) =>
          entry.ready && jellyfinIdKey(entry.itemId) == jellyfinIdKey(itemId))
      .firstOrNull;

  @override
  String filePath(OfflineEntry entry, String name) {
    if (name.contains('/')) throw ArgumentError.value(name, 'name');
    return '/offline/${entry.id}/$name';
  }

  @override
  OfflineEntry? nextEpisode(OfflineEntry entry) =>
      offlineNeighbors(entries, entry).next;

  @override
  OfflineEntry? previousEpisode(OfflineEntry entry) =>
      offlineNeighbors(entries, entry).previous;

  @override
  String? assetPath(String url) => assets[url];
}

/// Le tracce di `testStreams` come si salvano con un titolo scaricato: il
/// sottotitolo esterno 5 è nel file `sub-5.srt`.
List<Map<String, dynamic>> savedStreams() => [
      for (final stream in testStreams())
        if (stream['Index'] == 5)
          {...stream, 'DeliveryUrl': 'sub-5.srt'}
        else
          stream,
    ];

/// Un titolo pronto con le tracce del file di prova (sorgente `ms1`). Con
/// [seriesId] è un episodio.
OfflineEntry readyOfflineEntry({
  String userId = 'u1',
  String itemId = 'm1',
  String name = 'Dal disco',
  String? seriesId,
  int? season,
  int? episode,
  String? premiereDate,
  int? defaultSubtitle = 3,
  List<Map<String, dynamic>>? streams,
  List<Map<String, dynamic>> segments = const [],
  OfflineStatus status = OfflineStatus.ready,
}) =>
    OfflineEntry.fromJson({
      'version': 1,
      'userId': userId,
      'itemId': itemId,
      'status': status.name,
      'totalBytes': 1000,
      'videoFile': 'video.mkv',
      'addedAt': '2026-12-28T00:00:00.000Z',
      'segments': segments,
      'item': {
        'Id': itemId,
        'Name': name,
        'Type': seriesId == null ? 'Movie' : 'Episode',
        'RunTimeTicks': 72000000000,
        'SeriesId': ?seriesId,
        'ParentIndexNumber': ?season,
        'IndexNumber': ?episode,
        'PremiereDate': ?premiereDate,
      },
      'source': {
        'Id': 'ms1',
        'SupportsDirectPlay': true,
        'DefaultAudioStreamIndex': 1,
        'DefaultSubtitleStreamIndex': defaultSubtitle ?? -1,
        'MediaStreams': streams ?? savedStreams(),
      },
    });
