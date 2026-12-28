import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show Media;
import 'package:wonderflix/core/jellyfin/playback_models.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/offline/offline_playback.dart';

import '../../support/offline_fakes.dart';
import '../../support/offline_library_fake.dart';
import '../../support/playback_fakes.dart';

void main() {
  test('senza titoli scaricati la libreria è vuota', () {
    final container = ProviderContainer.test();
    final library = container.read(offlineLibraryProvider);
    expect(library.readyEntry('m1'), isNull);
    expect(library.assetPath('https://media.example.com/x.jpg'), isNull);
    expect(library.nextEpisode(testOfflineEntry()), isNull);
    expect(library.previousEpisode(testOfflineEntry()), isNull);
  });

  group('localFileUrl', () {
    test('Linux e Android: caratteri speciali codificati', () {
      expect(localFileUrl('/home/a b/#1 100%?/è.mkv', windows: false),
          'file:///home/a%20b/%231%20100%25%3F/%C3%A8.mkv');
    });

    test('Windows', () {
      expect(
          localFileUrl(r'C:\Users\Zoë #1\100%\video.mkv', windows: true),
          'file:///C:/Users/Zo%C3%AB%20%231/100%25/video.mkv');
    });

    test('media_kit ne ricava il percorso di partenza', () {
      final path = Platform.isWindows
          ? r'C:\Users\Zoë #1\100%25\video.mkv'
          : '/home/Zoë #1/100%25/video.mkv';
      expect(Media.normalizeURI(localFileUrl(path)),
          path.replaceAll(r'\', '/'));
    });
  });

  group('offlinePlaybackPlan', () {
    final library = FakeOfflineLibrary();

    test('direct play dal file, senza header né sessione', () {
      final plan = offlinePlaybackPlan(library, readyOfflineEntry(),
          start: const Duration(minutes: 3));
      expect(plan.itemId, 'm1');
      expect(plan.method, PlayMethod.directPlay);
      expect(plan.isLocal, isTrue);
      expect(plan.playSessionId, isNull);
      expect(plan.mediaSource.id, 'ms1');
      expect(plan.source.url, 'file:///offline/u1/m1/video.mkv');
      expect(plan.source.headers, isEmpty);
      expect(plan.source.start, const Duration(minutes: 3));
      expect(plan.audioIndex, 1);
      expect(plan.subtitleIndex, 3);
    });

    test('tracce chieste; -1 = nessuna', () {
      final plan = offlinePlaybackPlan(library, readyOfflineEntry(),
          audioIndex: 2, subtitleIndex: -1);
      expect(plan.audioIndex, 2);
      expect(plan.subtitleIndex, isNull);
      expect(
          offlinePlaybackPlan(library, readyOfflineEntry(defaultSubtitle: null))
              .subtitleIndex,
          isNull);
    });

    test('sottotitolo esterno: il suo file', () {
      final plan = offlinePlaybackPlan(library, readyOfflineEntry(),
          subtitleIndex: 5);
      expect(plan.subtitleIndex, 5);
      final stream = plan.mediaSource.stream(5)!;
      expect(stream.deliveredExternally, isTrue);
      expect(stream.deliveryUrl, 'file:///offline/u1/m1/sub-5.srt');
      expect(stream.displayTitle, 'Italiano - SRT - Esterno');
      expect(playsLocally(plan, 5), isTrue);
    });

    test('un indirizzo del server al posto del file non si usa', () {
      // Le tracce di `testStreams` hanno ancora l'indirizzo del server.
      final plan = offlinePlaybackPlan(
          library, readyOfflineEntry(streams: testStreams()),
          subtitleIndex: 5);
      expect(plan.mediaSource.stream(5)!.deliveryUrl, isNull);
      expect(plan.subtitleIndex, isNull);
      expect(playsLocally(plan, 5), isFalse);
    });

    test('un sottotitolo che il server può solo bruciare non si sceglie', () {
      final plan = offlinePlaybackPlan(
          library, readyOfflineEntry(defaultSubtitle: 6));
      expect(plan.subtitleIndex, isNull);
      expect(playsLocally(plan, 6), isFalse);
      expect(playsLocally(plan, 3), isTrue);
      expect(playsLocally(plan, null), isTrue);
    });
  });

  group('offlineNeighbors', () {
    var count = 0;
    OfflineEntry episode(int? season, int? number,
            {String seriesId = 's1',
            String userId = 'u1',
            String? premiereDate,
            String? id,
            bool ready = true}) =>
        readyOfflineEntry(
          userId: userId,
          itemId: id ?? 'e${count++}',
          seriesId: seriesId,
          season: season,
          episode: number,
          premiereDate: premiereDate,
          status: ready ? OfflineStatus.ready : OfflineStatus.running,
        );

    void expectOrder(List<OfflineEntry> ordered) {
      final entries = ordered.reversed.toList();
      for (var i = 0; i < ordered.length; i++) {
        final found = offlineNeighbors(entries, ordered[i]);
        expect(found.previous?.itemId, i == 0 ? null : ordered[i - 1].itemId,
            reason: 'prima di $i');
        expect(found.next?.itemId,
            i == ordered.length - 1 ? null : ordered[i + 1].itemId,
            reason: 'dopo $i');
      }
    }

    test('per stagione e poi per numero, saltando i buchi', () {
      expectOrder([
        episode(1, 2),
        episode(1, 10),
        episode(2, 1),
        episode(4, 3),
      ]);
    });

    test('gli speciali stanno per conto loro', () {
      final special1 = episode(0, 1);
      final special2 = episode(0, 2);
      final first = episode(1, 1);
      final second = episode(1, 2);
      final all = [special2, second, special1, first];
      expect(offlineNeighbors(all, first).previous, isNull);
      expect(offlineNeighbors(all, first).next, second);
      expect(offlineNeighbors(all, special1).next, special2);
      expect(offlineNeighbors(all, special2).next, isNull);
    });

    test('senza numero: in fondo alla stagione, per data', () {
      expectOrder([
        episode(1, 1),
        episode(1, null, premiereDate: '2020-01-01T00:00:00Z'),
        episode(1, null, premiereDate: '2021-01-01T00:00:00Z'),
        episode(1, null),
        episode(2, 1),
      ]);
    });

    test('senza stagione: solo fra loro', () {
      expectOrder([episode(null, 1), episode(null, 2)]);
      final lost = episode(null, 2);
      expect(offlineNeighbors([episode(1, 1), lost, episode(1, 3)], lost),
          (previous: null, next: null));
    });

    test('solo pronti, della stessa serie e dello stesso utente', () {
      final current = episode(1, 1);
      final entries = [
        current,
        episode(1, 2, ready: false),
        episode(1, 3, seriesId: 's2'),
        episode(1, 4, userId: 'u2'),
      ];
      expect(offlineNeighbors(entries, current),
          (previous: null, next: null));
    });

    test('un\'altra copia dello stesso episodio non è un vicino', () {
      final current = episode(1, 1, id: 'a');
      final third = episode(1, 3);
      expect(
          offlineNeighbors([episode(1, 1, id: 'b'), third, current], current),
          (previous: null, next: third));
    });

    test('un film non ha vicini', () {
      expect(offlineNeighbors([episode(1, 1)], readyOfflineEntry()),
          (previous: null, next: null));
    });
  });
}
