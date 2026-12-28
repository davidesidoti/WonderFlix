import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';

import 'offline_controller_fake.dart';

const mb = 1000 * 1000;
const gb = 1000 * mb;

/// Una voce come la salva una preparazione vera. Con [seriesId] è un episodio;
/// [position] (minuti) e [played] sono i dati utente; [ready] la data di fine.
OfflineEntry pageEntry(
  String id, {
  String? name,
  String? seriesId,
  String seriesName = 'Chernobyl',
  int? season = 1,
  int? episode,
  OfflineStatus status = OfflineStatus.ready,
  OfflineFailure? failure,
  int total = gb,
  int? received,
  int minutes = 100,
  int position = 0,
  bool played = false,
  DateTime? lastPlayed,
  DateTime? ready,
  Map<String, dynamic>? seriesUserData,
}) =>
    OfflineEntry(
      userId: 'u1',
      itemId: id,
      itemJson: {
        'Id': id,
        'Name': name ?? 'Titolo $id',
        'Type': seriesId == null ? 'Movie' : 'Episode',
        'ImageTags': {'Primary': 'tag-$id'},
        'RunTimeTicks': minutes * 600000000,
        if (seriesId == null)
          'ProductionYear': 2008
        else ...{
          'SeriesId': seriesId,
          'SeriesName': seriesName,
          'SeriesPrimaryImageTag': 'tag-$seriesId',
          'ParentIndexNumber': ?season,
          'IndexNumber': ?episode,
        },
        'UserData': {
          'Played': played,
          'PlaybackPositionTicks': position * 600000000,
          if (position > 0) 'PlayedPercentage': position / minutes * 100,
          'LastPlayedDate': ?lastPlayed?.toIso8601String(),
        },
      },
      seriesJson: seriesId == null
          ? null
          : {
              'Id': seriesId,
              'Name': seriesName,
              'Type': 'Series',
              'UserData': ?seriesUserData,
            },
      sourceJson: const {'Id': 'ms1', 'MediaStreams': <Object>[]},
      videoFile: 'video.mkv',
      status: status,
      failure: failure,
      totalBytes: total,
      receivedBytes:
          received ?? (status == OfflineStatus.ready ? total : 0),
      addedAt: DateTime.utc(2026, 12, 28),
      completedAt: ready,
    );

/// Un titolo pronto con dati che non si leggono.
OfflineEntry brokenEntry(String id, {String? name}) => OfflineEntry(
      userId: 'u1',
      itemId: id,
      itemJson: {'Id': 42, 'Name': ?name},
      sourceJson: const {},
      videoFile: 'video.mkv',
      status: OfflineStatus.ready,
      totalBytes: gb,
      receivedBytes: gb,
      addedAt: DateTime.utc(2026, 12, 20),
    );

/// Come [FakeOfflineController], ma una voce che cambia resta al suo posto.
class PagesOfflineController extends FakeOfflineController {
  PagesOfflineController([super.initial]);

  int pauseAllCalls = 0;

  @override
  void put(OfflineEntry entry) => show([
        for (final other in state.entries)
          other.id == entry.id ? entry : other,
      ]);

  void show(List<OfflineEntry> entries, {Duration? remaining}) => state =
      OfflineState(loaded: true, entries: entries, remaining: remaining);

  @override
  Future<void> pauseAll() async {
    pauseAllCalls++;
    for (final entry in state.entries) {
      if (entry.status == OfflineStatus.running ||
          entry.status == OfflineStatus.queued) {
        await pause(entry.itemId);
      }
    }
  }

  @override
  Future<({int bytes, int count})> summary(String userId) async => (
        count: state.entries.length,
        bytes: state.usedBytes,
      );
}

/// I caratteri veri: con quelli dei test ogni lettera è un quadrato e nessuna
/// prova di larghezza vale.
Future<void> loadAppFonts() async {
  Future<ByteData> read(String name) async =>
      ByteData.sublistView(await File('assets/fonts/$name').readAsBytes());
  final inter = FontLoader('Inter');
  for (final name in [
    'Inter-Regular.ttf',
    'Inter-SemiBold.ttf',
    'Inter-Bold.ttf',
  ]) {
    inter.addFont(read(name));
  }
  await inter.load();
  await (FontLoader('BebasNeue')..addFont(read('BebasNeue-Regular.ttf')))
      .load();
}

/// Il testo del sistema ingrandito di [scale] volte.
void textScale(WidgetTester tester, double scale) {
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}
