import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/jellyfin/api_exception.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/jellyfin/playback_models.dart';
import 'package:wonderflix/core/video/video_engine.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/library/library_providers.dart';
import 'package:wonderflix/features/library/user_data.dart';
import 'package:wonderflix/features/offline/offline_playback.dart';
import 'package:wonderflix/features/offline/offline_progress_queue.dart';
import 'package:wonderflix/features/player/playback_service.dart';
import 'package:wonderflix/features/player/player_controller.dart';
import 'package:wonderflix/features/player/player_providers.dart';
import 'package:wonderflix/features/player/player_settings.dart';
import 'package:wonderflix/features/player/player_volume.dart';

import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_library_fake.dart';
import '../../support/playback_fakes.dart';
import '../../support/test_data.dart';

const _video = 'file:///offline/u1/m1/video.mkv';
const _stream =
    'https://media.example.com/Videos/m1/stream?static=true&mediaSourceId=ms1&playSessionId=ps1';
const _intro = {'Type': 'Intro', 'StartTicks': 0, 'EndTicks': 600000000};

/// Server che non risponde mai (rete che scarta i pacchetti).
class _SilentPlaybackApi extends FakePlaybackApi {
  @override
  Future<void> reportStart(PlaybackReport report) => Completer<void>().future;

  @override
  Future<void> reportStopped(PlaybackReport report) =>
      Completer<void>().future;

  @override
  Future<UserItemData> userData(String userId, String itemId) =>
      Completer<UserItemData>().future;
}

class _SilentLibraryApi extends FakeLibraryApi {
  @override
  Future<UserItemData> setPlayed(String userId, String itemId,
          {required bool played}) =>
      Completer<UserItemData>().future;
}

/// Coda dei progressi che registra le chiamate del player.
class _RecordingQueue extends OfflineProgressQueue {
  final records = <({String itemId, Duration position, bool watched})>[];
  int syncs = 0;

  @override
  void build() {}

  @override
  Future<void> record(String userId, JellyfinItem item, Duration position,
          {bool watched = false}) async =>
      records.add((itemId: item.id, position: position, watched: watched));

  @override
  Future<void> sync() async => syncs++;
}

void main() {
  late _RecordingQueue progress;
  late FakeLibraryApi library;
  late FakePlaybackApi playback;
  late FakeVideoEngine engine;
  late FakeOfflineLibrary offline;
  const args = (itemId: 'm1', start: Duration(minutes: 3), party: null);
  const partyArgs = (itemId: 'm1', start: Duration(minutes: 3), party: 'p1');

  setUp(() {
    library = FakeLibraryApi()
      ..itemsById['m1'] = testItem(id: 'm1', name: 'Dal server');
    playback = FakePlaybackApi();
    engine = FakeVideoEngine()..engineTracks = testEngineTracks;
    offline = FakeOfflineLibrary([readyOfflineEntry()]);
    progress = _RecordingQueue();
  });

  void goOffline() {
    library.error = const ServerUnreachableException();
    playback.error = const ServerUnreachableException();
    playback.segmentsError = const ServerUnreachableException();
  }

  ProviderContainer mount([PlayerArgs of = args]) {
    final container = ProviderContainer.test(
      overrides: [
        libraryApiProvider.overrideWithValue(library),
        playbackApiProvider.overrideWithValue(playback),
        playbackServiceProvider.overrideWithValue(PlaybackService(
          api: playback,
          serverUrl: testServerUrl,
          authorization: () => 'MediaBrowser Token="t1"',
        )),
        offlineLibraryProvider.overrideWithValue(offline),
        offlineProgressQueueProvider.overrideWith(() => progress),
        videoEngineFactoryProvider.overrideWithValue(() => engine),
        playerSettingsProvider.overrideWith(FakePlayerSettings.new),
        playerVolumeProvider.overrideWith(FakePlayerVolume.new),
        sessionControllerProvider.overrideWith(
            () => FakeSessionController(const SessionSignedIn(testUser))),
      ],
      retry: (_, _) => null,
    );
    container.listen(playerControllerProvider(of), (_, _) {});
    return container;
  }

  Future<(PlayerController, PlayerViewState Function())> start(
      [PlayerArgs of = args]) async {
    final container = mount(of);
    await pumpEventQueue();
    final provider = playerControllerProvider(of);
    return (
      container.read(provider.notifier),
      () => container.read(provider),
    );
  }

  test('con la rete: il file, e i report a Jellyfin come sempre', () async {
    final (_, view) = await start();
    expect(view().status, PlayerStatus.ready);
    expect(view().item?.name, 'Dal disco');
    expect(playback.playbackInfoCalls, isEmpty);
    final source = engine.opened.single;
    expect(source.url, _video);
    expect(source.headers, isEmpty);
    expect(source.start, const Duration(minutes: 3));
    expect(engine.calls, ['open', 'audio 1', 'subtitle 1', 'play']);
    final report = playback.started.single;
    expect(report.playMethod, PlayMethod.directPlay);
    expect(report.mediaSourceId, 'ms1');
    expect(report.toJson().containsKey('PlaySessionId'), isFalse);
    expect(report.toStoppedJson().containsKey('PlaySessionId'), isFalse);
    expect(view().localFallback, isFalse);
  });

  test('senza rete: parte, con segmenti ed episodi vicini dal disco',
      () async {
    goOffline();
    offline.entries
      ..clear()
      ..addAll([
        readyOfflineEntry(itemId: 'm0', seriesId: 's1', season: 1, episode: 1),
        readyOfflineEntry(
            seriesId: 's1', season: 1, episode: 2, segments: [_intro]),
        readyOfflineEntry(itemId: 'm2', seriesId: 's1', season: 1, episode: 3),
      ]);
    final (_, view) = await start();
    expect(view().status, PlayerStatus.ready);
    expect(view().segments.single.type, MediaSegmentType.intro);
    expect(view().nextEpisode?.id, 'm2');
    expect(view().previousEpisode?.id, 'm0');
    expect(playback.segmentsCalls, isEmpty, reason: 'già sul disco');
  });

  test('episodi vicini: subito dal disco, poi quelli del server', () async {
    offline.entries
      ..clear()
      ..addAll([
        readyOfflineEntry(seriesId: 's1', season: 1, episode: 2),
        readyOfflineEntry(itemId: 'm9', seriesId: 's1', season: 1, episode: 9),
      ]);
    library.nextEpisodes['m1'] = testItem(id: 'm3', kind: ItemKind.episode);
    final gate = playback.segmentsGate = Completer<void>();
    final (_, view) = await start();
    expect(view().status, PlayerStatus.ready);
    expect(view().nextEpisode?.id, 'm9');
    gate.complete();
    await pumpEventQueue();
    expect(view().nextEpisode?.id, 'm3');
    expect(view().previousEpisode, isNull);
  });

  test('senza una copia pronta: le stesse richieste di prima', () async {
    offline.entries.clear();
    final (_, view) = await start();
    expect(view().item?.name, 'Dal server');
    expect(playback.playbackInfoCalls.single.mediaSourceId, isNull);
    expect(engine.opened.single.url, _stream);
    expect(playback.segmentsCalls, ['m1']);
  });

  test('nel watch party si usa sempre il server', () async {
    await start(partyArgs);
    expect(playback.playbackInfoCalls, hasLength(1));
    expect(engine.opened.single.url, _stream);
  });

  test('una voce che non si legge: lo streaming', () async {
    offline.entries
      ..clear()
      ..add(readyOfflineEntry(streams: [
        {'Index': 'x'}
      ]));
    final (_, view) = await start();
    expect(view().status, PlayerStatus.ready);
    expect(engine.opened.single.url, _stream);
  });

  test('sottotitolo esterno dal file salvato', () async {
    goOffline();
    final (controller, view) = await start();
    await controller.selectSubtitle(5);
    expect(engine.addedSubtitles, ['file:///offline/u1/m1/sub-5.srt']);
    expect(view().subtitleIndex, 5);
    await controller.selectAudio(2);
    expect(engine.selectedAudio.last, '2');
    expect(view().audioIndex, 2);
    expect(engine.opened, hasLength(1));
    expect(playback.playbackInfoCalls, isEmpty);
  });

  group('sottotitolo che solo il server sa bruciare', () {
    test('con la rete si passa alla conversione, dallo stesso punto',
        () async {
      final (controller, view) = await start();
      engine.emitPosition(const Duration(minutes: 7));
      await controller.selectSubtitle(6);
      final call = playback.playbackInfoCalls.single;
      expect(call.allowDirect, isFalse);
      expect(call.mediaSourceId, 'ms1');
      expect(call.subtitleStreamIndex, 6);
      expect(call.start, const Duration(minutes: 7));
      expect(engine.opened.last.start, const Duration(minutes: 7));
      expect(view().plan?.isTranscode, isTrue);
      expect(view().subtitleIndex, 6);
      expect(view().transcodingFallback, isFalse);
      expect(view().localFallback, isFalse);
    });

    test('senza rete il film va avanti com\'è', () async {
      goOffline();
      final (controller, view) = await start();
      await controller.selectSubtitle(6);
      expect(view().status, PlayerStatus.ready);
      expect(view().playing, isTrue);
      expect(view().subtitleIndex, 3);
      expect(engine.opened, hasLength(1));
    });
  });

  group('file che non si apre', () {
    test('con la rete: streaming dallo stesso punto', () async {
      engine.failOpens = 1;
      final (controller, view) = await start();
      expect(engine.opened.map((s) => s.url), [_video, _stream]);
      expect(engine.opened.last.start, const Duration(minutes: 3));
      expect(engine.opened.last.headers, isNotEmpty);
      expect(playback.playbackInfoCalls.single.mediaSourceId, 'ms1');
      expect(view().status, PlayerStatus.ready);
      expect(view().localFallback, isTrue);
      expect(view().transcodingFallback, isFalse);

      // Da qui si resta in streaming.
      await controller.retry();
      expect(engine.opened.last.url, _stream);
    });

    test('se serve, anche la conversione', () async {
      engine.failOpens = 2;
      final (_, view) = await start();
      expect(engine.opened, hasLength(3));
      expect(view().status, PlayerStatus.ready);
      expect(view().plan?.isTranscode, isTrue);
      expect(view().localFallback, isTrue);
      expect(view().transcodingFallback, isTrue);
    });

    test('senza rete: l\'errore del file; Riprova ricomincia dal file',
        () async {
      goOffline();
      engine.failOpens = 1;
      final (controller, view) = await start();
      expect(view().status, PlayerStatus.error);
      expect(view().error, isA<EngineOpenException>());
      expect(view().streamError, isA<ServerUnreachableException>());
      expect(view().localFallback, isFalse);

      await controller.retry();
      expect(engine.opened.last.url, _video);
      expect(view().status, PlayerStatus.ready);
      expect(view().error, isNull);
      expect(view().streamError, isNull);
      expect(view().localFallback, isFalse);
    });

    test('non parte niente: Riprova ricomincia dal file', () async {
      engine.failOpens = 3;
      final (controller, view) = await start();
      expect(engine.opened, hasLength(3));
      expect(view().status, PlayerStatus.error);
      expect(view().transcodingFallback, isFalse);
      await controller.retry();
      expect(engine.opened.last.url, _video);
      expect(view().status, PlayerStatus.ready);
    });
  });

  group('refreshSubtitleStreams', () {
    Map<String, dynamic> external(int index) => {
          'Index': index,
          'Type': 'Subtitle',
          'Codec': 'srt',
          'IsExternal': true,
          'DeliveryMethod': 'External',
          'DeliveryUrl': '/Videos/m1/ms1/Subtitles/$index/0/Stream.srt',
        };

    void answer(List<Map<String, dynamic>> streams) =>
        playback.onPlaybackInfo = (_) => PlaybackInfoResult.fromJson({
              'MediaSources': [
                {
                  'Id': 'ms1',
                  'SupportsDirectPlay': true,
                  'MediaStreams': streams,
                },
              ],
            });

    test('una traccia nuova si aggiunge e si legge dal server', () async {
      final (controller, view) = await start();
      answer([...testStreams(), external(7)]);
      expect(await controller.refreshSubtitleStreams(), SubtitleRefresh.added);
      expect(view().plan?.isLocal, isTrue);
      expect(engine.opened, hasLength(1));
      // Quelle di prima restano sul disco.
      expect(view().plan?.mediaSource.stream(5)?.deliveryUrl,
          'file:///offline/u1/m1/sub-5.srt');
      await controller.selectSubtitle(7);
      expect(engine.addedSubtitles, [
        'https://media.example.com/Videos/m1/ms1/Subtitles/7/0/Stream.srt'
      ]);
    });

    test('tracce spostate: nessuna promessa per la prossima volta', () async {
      final (controller, _) = await start();
      answer([external(0), external(7)]);
      expect(await controller.refreshSubtitleStreams(),
          SubtitleRefresh.unchanged);
    });

    test('senza rete: invariato, senza errori', () async {
      goOffline();
      final (controller, view) = await start();
      expect(await controller.refreshSubtitleStreams(),
          SubtitleRefresh.unchanged);
      expect(view().status, PlayerStatus.ready);
    });
  });

  test('chiusura con il server che non risponde: finisce, e la stima vale '
      'subito', () {
    fakeAsync((async) {
      playback = _SilentPlaybackApi();
      library = _SilentLibraryApi();
      final container = mount();
      async.flushMicrotasks();
      final controller =
          container.read(playerControllerProvider(args).notifier);
      expect(container.read(playerControllerProvider(args)).status,
          PlayerStatus.ready);
      engine.emitPosition(const Duration(minutes: 60));

      var closed = false;
      unawaited(controller.close(watched: true).then((_) => closed = true));
      // Il report di fine ha i suoi 2 secondi.
      async.elapse(const Duration(seconds: 2));
      expect(container.read(userDataOverridesProvider)['m1']?.played, isTrue);
      expect(closed, isFalse);
      async.elapse(PlayerController.localCloseTimeout * 2);
      expect(closed, isTrue);
      expect(container.read(userDataOverridesProvider)['m1']?.played, isTrue);
      expect(container.read(userDataRevisionProvider), 1);
    });
  });

  test('finito senza rete: visto subito, senza punto di ripresa', () async {
    goOffline();
    final container = mount(args);
    container.listen(userDataOverridesProvider, (_, _) {});
    await pumpEventQueue();
    final provider = playerControllerProvider(args);
    final item = container.read(provider).item!;
    engine.emitPosition(item.runtime! * 0.95);
    await container.read(provider.notifier).close();
    final data = container.read(userDataOverridesProvider)[item.id]!;
    expect(data.played, isTrue);
    expect(data.playbackPositionTicks, 0);
  });

  test('dal disco: la posizione si salva ogni 10 secondi e alla chiusura', () {
    fakeAsync((async) {
      goOffline();
      final container = mount();
      async.flushMicrotasks();
      engine.emitPosition(const Duration(minutes: 5));
      async.elapse(const Duration(seconds: 25));
      expect(progress.records, hasLength(2));
      expect(progress.records.last,
          (itemId: 'm1', position: const Duration(minutes: 5), watched: false));
      engine.emitPosition(const Duration(minutes: 6));
      unawaited(container
          .read(playerControllerProvider(args).notifier)
          .close(watched: true));
      async.elapse(const Duration(seconds: 30));
      // Una sola in più, e nessuna dopo la chiusura.
      expect(progress.records, hasLength(3));
      expect(progress.records.last,
          (itemId: 'm1', position: const Duration(minutes: 6), watched: true));
      expect(progress.syncs, 1);
    });
  });

  test('in streaming la coda dei progressi non si usa', () async {
    offline.entries.clear();
    final (controller, _) = await start();
    await controller.close();
    expect(progress.records, isEmpty);
    expect(progress.syncs, 0);
  });

  test('chiusura con la rete: "visto" e dati del server', () async {
    final container = mount();
    await pumpEventQueue();
    playback.userDataResult =
        const UserItemData(played: true, isFavorite: true);
    await container
        .read(playerControllerProvider(args).notifier)
        .close(watched: true);
    expect(playback.stopped, hasLength(1));
    expect(library.playedCalls, [('m1', true)]);
    expect(container.read(userDataOverridesProvider)['m1']?.isFavorite, isTrue);
  });
}
