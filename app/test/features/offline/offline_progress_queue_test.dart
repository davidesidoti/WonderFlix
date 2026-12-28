import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/jellyfin/api_exception.dart';
import 'package:wonderflix/core/jellyfin/auth_models.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_progress.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/library/library_providers.dart';
import 'package:wonderflix/features/library/user_data.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';
import 'package:wonderflix/features/offline/offline_progress_queue.dart';
import 'package:wonderflix/features/player/player_providers.dart';

import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_fakes.dart';
import '../../support/playback_fakes.dart';
import '../../support/profile_fakes.dart';
import '../../support/test_data.dart';

final _noon = DateTime.utc(2026, 12, 28, 12);
final _film = JellyfinItem(
    id: 'm1',
    name: 'Film',
    kind: ItemKind.movie,
    runTimeTicks: durationToTicks(const Duration(minutes: 100)));

void main() {
  group('regole di Jellyfin', () {
    OfflineProgress at(int minutes, {bool watched = false, Duration? runtime}) =>
        OfflineProgress.of('m1',
            position: Duration(minutes: minutes),
            runtime: runtime ?? const Duration(minutes: 100),
            at: _noon,
            watched: watched);
    test('5% e 90%', () {
      expect(at(4).positionTicks, 0);
      expect(at(4).played, isFalse);
      expect(ticksToDuration(at(5).positionTicks), const Duration(minutes: 5));
      expect(at(90).played, isFalse);
      expect(at(91).played, isTrue);
      expect(at(91).positionTicks, 0);
      expect(at(50, watched: true).played, isTrue);
    });
    test('senza durata resta il punto di ripresa', () {
      expect(at(3, runtime: Duration.zero).positionTicks, greaterThan(0));
    });
    test('un titolo già visto lo resta', () {
      expect(at(50).applyTo(const UserItemData(played: true)).played, isTrue);
    });
  });

  late FakeOfflineStore store;
  late FakeLibraryApi library;
  late FakePlaybackApi playback;
  late FakeSessionController session;
  late ProviderContainer container;

  setUp(() {
    store = FakeOfflineStore();
    library = FakeLibraryApi();
    playback = FakePlaybackApi();
  });

  Future<OfflineProgressQueue> start(
      {SessionState initial = const SessionSignedIn(testUser)}) async {
    session = FakeSessionController(initial);
    container = ProviderContainer(overrides: [
      sessionControllerProvider.overrideWith(() => session),
      libraryApiProvider.overrideWithValue(library),
      playbackApiProvider.overrideWithValue(playback),
      offlineServicesProvider.overrideWith((ref) async =>
          OfflineServices(store: store, transfer: FakeOfflineTransfer())),
    ]);
    addTearDown(container.dispose);
    container
      ..listen(offlineProgressQueueProvider, (_, _) {})
      ..listen(userDataOverridesProvider, (_, _) {});
    await pumpEventQueue();
    return container.read(offlineProgressQueueProvider.notifier);
  }

  OfflineProgress saved({DateTime? at}) => OfflineProgress.of('m1',
      position: const Duration(minutes: 40),
      runtime: const Duration(minutes: 100),
      at: at ?? _noon);

  test('senza rete resta sul disco, poi si manda con la sua data', () async {
    playback.error = const ServerUnreachableException();
    final queue = await start();
    await withClock(Clock.fixed(_noon),
        () => queue.record('u1', _film, const Duration(minutes: 40)));
    await queue.sync();
    expect(store.progress['u1'], hasLength(1));
    expect(library.savedProgress, isEmpty);

    playback.error = null;
    await queue.sync();
    expect(library.savedProgress.single.at, _noon);
    expect(ticksToDuration(library.savedProgress.single.ticks),
        const Duration(minutes: 40));
    expect(store.progress['u1'], isEmpty);
    await queue.sync();
    expect(library.savedProgress, hasLength(1));
  });

  test('una visione più recente sul server vince', () async {
    store.progress['u1'] = [saved()];
    playback.userDataResult = UserItemData(
        playbackPositionTicks: 7,
        lastPlayedDate: _noon.add(const Duration(minutes: 1)));
    await start();
    expect(library.savedProgress, isEmpty);
    expect(store.progress['u1'], isEmpty);
    expect(container.read(userDataOverridesProvider)['m1']!
        .playbackPositionTicks, 7);
  });

  test('una più vecchia no', () async {
    store.progress['u1'] = [saved()];
    playback.userDataResult = UserItemData(
        lastPlayedDate: _noon.subtract(const Duration(minutes: 1)));
    await start();
    expect(library.savedProgress, hasLength(1));
  });

  test('all\'avvio "Riprendi" parte da qui anche se il server non risponde',
      () async {
    store.progress['u1'] = [saved()];
    playback.error = const ServerUnreachableException();
    await start();
    expect(
        container.read(userDataOverridesProvider)['m1']!.playbackPosition,
        const Duration(minutes: 40));
    expect(store.progress['u1'], hasLength(1));
  });

  test('registrato di nuovo mentre si manda: resta il nuovo', () async {
    final queue = await start();
    await queue.record('u1', _film, const Duration(minutes: 40));
    playback.delay = const Duration(milliseconds: 20);
    final syncing = queue.sync();
    await queue.record('u1', _film, const Duration(minutes: 50));
    await syncing;
    expect(ticksToDuration(store.progress['u1']!.single.positionTicks),
        const Duration(minutes: 50));
  });

  test('un titolo tolto dal server non blocca gli altri', () async {
    store.progress['u1'] = [saved()];
    playback.error = const NotFoundException();
    await start();
    expect(store.progress['u1'], isEmpty);
  });

  test('senza server valgono subito; al ritorno della rete partono e il '
      'titolo li ricorda', () async {
    store
      ..progress['u1'] = [saved()]
      ..entries['u1/m1'] =
          testOfflineEntry(status: OfflineStatus.ready, itemId: 'm1')
      ..intact.add('u1/m1');
    await start(initial: SessionOffline(testProfile()));
    expect(
        container.read(userDataOverridesProvider)['m1']!.playbackPosition,
        const Duration(minutes: 40));
    expect(library.savedProgress, isEmpty);

    session.set(const SessionSignedIn(testUser));
    await pumpEventQueue(times: 100);
    expect(library.savedProgress, hasLength(1));
    expect(store.progress['u1'], isEmpty);
    expect(store.entries['u1/m1']!.item.userData.playbackPosition,
        const Duration(minutes: 40));
  });

  test('un profilo tolto non lascia progressi in memoria', () async {
    playback.error = const ServerUnreachableException();
    final queue = await start();
    await queue.record('u1', _film, const Duration(minutes: 40));
    await queue.forget('u1');
    store.progress.clear();
    playback.error = null;
    await queue.sync();
    expect(library.savedProgress, isEmpty);
  });

  test('i progressi di un profilo non vanno a un altro', () async {
    store.progress['u2'] = [saved()];
    await start();
    expect(library.savedProgress, isEmpty);
    session.set(const SessionSignedIn(JellyfinUser(id: 'u2', name: 'B')));
    await pumpEventQueue();
    expect(library.savedProgress, hasLength(1));
  });
}
