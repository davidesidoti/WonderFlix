import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wonderflix/app/providers.dart';
import 'package:wonderflix/core/jellyfin/api_exception.dart';
import 'package:wonderflix/core/jellyfin/auth_models.dart';
import 'package:wonderflix/core/jellyfin/image_urls.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/jellyfin/jellyfin_http.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_progress.dart';
import 'package:wonderflix/core/offline/offline_transfer.dart';
import 'package:wonderflix/core/platform/host_platform.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/library/library_providers.dart';
import 'package:wonderflix/features/library/user_data.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';
import 'package:wonderflix/features/offline/offline_preparation.dart';
import 'package:wonderflix/features/offline/offline_progress_queue.dart';
import 'package:wonderflix/features/player/player_providers.dart';

import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_fakes.dart';
import '../../support/playback_fakes.dart';
import '../../support/profile_fakes.dart';
import '../../support/test_data.dart';

/// Come quello di Android: `pause` torna subito, l'evento arriva dopo.
class _LateTransfer extends FakeOfflineTransfer {
  Completer<void>? cancelGate;
  Completer<void>? enqueueGate;
  @override
  Future<void> pause(String id) async {
    paused.add(id);
    unawaited(Future<void>.delayed(const Duration(milliseconds: 30))
        .then((_) => controller.add(OfflineTransferPaused(id, 700))));
  }

  @override
  Future<void> cancel(String id, {required String? targetPath}) async {
    cancelled.add(id);
    await cancelGate?.future;
  }

  @override
  Future<void> enqueue(OfflineTransferRequest request) async {
    enqueued.add(request);
    await enqueueGate?.future;
    controller.add(OfflineTransferQueued(request.id));
  }
}

class _GateStore extends FakeOfflineStore {
  Completer<void>? saveGate;
  @override
  Future<void> save(OfflineEntry entry) async {
    await saveGate?.future;
    await super.save(entry);
  }
}

const _userB = JellyfinUser(id: 'u2', name: 'Luigi');
const _wait = Duration(milliseconds: 80);

void main() {
  late _GateStore store;
  late _LateTransfer transfer;
  late FakeLibraryApi library;
  late FakePlaybackApi playback;
  late FakeSessionController session;
  late ProviderContainer container;
  late JellyfinHttp http;

  setUp(() {
    store = _GateStore()..free = 1 << 40;
    transfer = _LateTransfer();
    library = FakeLibraryApi();
    playback = FakePlaybackApi();
  });

  Future<OfflineController> start(
      {SessionState initial = const SessionSignedIn(testUser),
      HostPlatform platform = HostPlatform.android}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    session = FakeSessionController(initial);
    http = JellyfinHttp(baseUrl: testServerUrl, clientInfo: testClientInfo)
      ..setCredentials(token: 'tok-A', deviceId: 'd');
    container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      hostPlatformProvider.overrideWithValue(platform),
      sessionControllerProvider.overrideWith(() => session),
      offlineServicesProvider.overrideWith(
          (ref) async => OfflineServices(store: store, transfer: transfer)),
      libraryApiProvider.overrideWithValue(library),
      playbackApiProvider.overrideWithValue(playback),
      offlinePreparerProvider.overrideWithValue(OfflinePreparer(
          library: library,
          playback: playback,
          http: http,
          images: ImageUrls(testServerUrl))),
    ]);
    addTearDown(container.dispose);
    container
      ..listen(offlineControllerProvider, (_, _) {})
      ..listen(offlineProgressQueueProvider, (_, _) {})
      ..listen(userDataOverridesProvider, (_, _) {});
    await pumpEventQueue(times: 200);
    return container.read(offlineControllerProvider.notifier);
  }

  void ready(String user, String item) {
    store.entries['$user/$item'] = testOfflineEntry(
        userId: user, itemId: item, status: OfflineStatus.ready);
    store.intact.add('$user/$item');
  }

  test('cancellando più titoli, un cambio di profilo non tocca quelli dell\'altro', () async {
    for (final i in ['a', 'b', 'c']) {
      ready('u1', i);
      ready('u2', i);
    }
    final controller = await start();
    final gate = transfer.cancelGate = Completer<void>();
    final deleting = controller.delete(['a', 'b', 'c']);
    await pumpEventQueue();
    session.set(const SessionChoosingProfile());
    session.set(const SessionSignedIn(_userB));
    await pumpEventQueue();
    gate.complete();
    await deleting;
    expect(store.entries.keys.where((k) => k.startsWith('u2')), hasLength(3));
  });

  JellyfinItem film(Duration position) => JellyfinItem(
      id: 'm1',
      name: 'Film',
      kind: ItemKind.movie,
      userData:
          UserItemData(playbackPositionTicks: durationToTicks(position)));

  test('prima si manda la posizione fatta senza rete, poi si rilegge',
      () async {
    ready('u1', 'm1');
    store.progress['u1'] = [
      OfflineProgress.of('m1',
          position: const Duration(minutes: 40),
          runtime: const Duration(minutes: 100),
          at: DateTime.utc(2026, 12, 28))
    ];
    var sentBefore = -1;
    library.onItemsByIds = () => sentBefore = library.savedProgress.length;
    library.itemsById['m1'] = film(const Duration(minutes: 40));
    await start();
    expect(sentBefore, 1);
    expect(store.entries['u1/m1']!.item.userData.playbackPosition,
        const Duration(minutes: 40));
  });

  test('una risposta partita prima non copre una posizione più nuova',
      () async {
    ready('u1', 'm1');
    library.itemsById['m1'] = film(const Duration(minutes: 5));
    final gate = library.itemsByIdsGate = Completer<void>();
    await start();
    container
        .read(userDataOverridesProvider.notifier)
        .apply('m1', film(const Duration(minutes: 40)).userData);
    await pumpEventQueue();
    gate.complete();
    await pumpEventQueue(times: 200);
    expect(store.entries['u1/m1']!.item.userData.playbackPosition,
        const Duration(minutes: 40));
  });

  test('"solo Wi-Fi" cambiato senza server: il download non resta in pausa', () async {
    store.entries['u1/m1'] = testOfflineEntry();
    transfer.active = {'u1/m1'};
    final profile = testProfile();
    await start(initial: SessionOffline(profile));
    OfflineEntry e() => container.read(offlineControllerProvider).entry('m1')!;
    expect(e().status, OfflineStatus.queued);
    await container.read(offlineWifiOnlyProvider.notifier).set(false);
    await Future<void>.delayed(_wait);
    session.set(const SessionSignedIn(testUser));
    await Future<void>.delayed(_wait);
    expect(e().status, OfflineStatus.queued);
  });

  test('"solo Wi-Fi" e poi un altro profilo: nessuno resta in pausa',
      () async {
    for (final i in ['a', 'b', 'c']) {
      store.entries['u1/$i'] = testOfflineEntry(itemId: i);
    }
    transfer.active = {'u1/a', 'u1/b', 'u1/c'};
    await start();
    final gate = transfer.enqueueGate = Completer<void>();
    final set = container.read(offlineWifiOnlyProvider.notifier).set(false);
    await Future<void>.delayed(_wait);
    session.set(const SessionSignedIn(_userB));
    gate.complete();
    await set;
    await Future<void>.delayed(_wait);
    session.set(const SessionSignedIn(testUser));
    await Future<void>.delayed(_wait);
    final s = {
      for (final e in container.read(offlineControllerProvider).entries)
        e.itemId: e.status.name
    };
    expect(s.values.toSet(), {'queued'});
  });

  test('guardato in streaming mentre si scarica: la copia lo sa',
      () async {
    store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.running);
    transfer.active = {'u1/m1'};
    await start();
    // 40 minuti in streaming: quello che fanno il player e gli eventi.
    container.read(userDataOverridesProvider.notifier).apply(
        'm1',
        UserItemData(
            playbackPositionTicks: durationToTicks(const Duration(minutes: 40)),
            lastPlayedDate: DateTime.utc(2026, 12, 28)));
    library.itemsById['m1'] = JellyfinItem(
        id: 'm1', name: 'Film', kind: ItemKind.movie,
        userData: UserItemData(
            playbackPositionTicks:
                durationToTicks(const Duration(minutes: 40))));
    store.intact.add('u1/m1');
    transfer.controller.add(const OfflineTransferCompleted('u1/m1'));
    await pumpEventQueue(times: 200);
    final e = store.entries['u1/m1']!;
    expect(e.item.userData.playbackPosition, const Duration(minutes: 40));
  });

  test('una ripresa non parte con il token di un altro profilo', () async {
    store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.paused);
    final controller = await start();
    final gate = store.saveGate = Completer<void>();
    final resuming = controller.resume('m1');
    await pumpEventQueue();
    http.setCredentials(token: 'tok-B', deviceId: 'd2');
    session.set(const SessionSignedIn(_userB));
    gate.complete();
    await resuming;
    await pumpEventQueue();
    expect(transfer.enqueued, isEmpty);
  });

  test('i progressi di un profilo partono anche se l\'altro stava mandando', () async {
    OfflineProgress p(String id) => OfflineProgress.of(id,
        position: const Duration(minutes: 40),
        runtime: const Duration(minutes: 100),
        at: DateTime.utc(2026, 12, 28));
    store.progress['u1'] = [p('a')];
    store.progress['u2'] = [p('b')];
    playback.delay = const Duration(milliseconds: 60);
    await start();
    session.set(const SessionSignedIn(_userB));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(library.savedProgress.map((s) => s.itemId), contains('b'));
  });

  test('gli eventi del server si salvano con il titolo, anche nella libreria '
      'del player', () async {
    ready('u1', 'm1');
    await start();
    final library = container.read(offlineControllerProvider).library;
    container
        .read(userDataOverridesProvider.notifier)
        .apply('m1', const UserItemData(played: true));
    await pumpEventQueue();
    expect(store.entries['u1/m1']!.item.userData.played, isTrue);
    expect(container.read(offlineControllerProvider).library, same(library),
        reason: 'le immagini non si ridisegnano');
    expect(library.readyEntry('m1')!.item.userData.played, isTrue);
  });

  test('dopo un\'interruzione degli eventi si rileggono tutti', () async {
    ready('u1', 'm1');
    await start();
    library.itemsById['m1'] = const JellyfinItem(
        id: 'm1',
        name: 'Film',
        kind: ItemKind.movie,
        userData: UserItemData(playbackPositionTicks: 90));
    await container.read(offlineProgressQueueProvider.notifier).catchUp();
    expect(store.entries['u1/m1']!.item.userData.playbackPositionTicks, 90);
  });

  test('un titolo già visto e riguardato senza rete resta visto', () async {
    store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.ready)
        .copyWith(itemJson: {
      'Id': 'm1',
      'Name': 'Film',
      'Type': 'Movie',
      'UserData': {'Played': true, 'IsFavorite': true},
    });
    store.intact.add('u1/m1');
    store.progress['u1'] = [
      OfflineProgress.of('m1',
          position: const Duration(minutes: 40),
          runtime: const Duration(minutes: 100),
          at: DateTime.utc(2026, 12, 28))
    ];
    await start(initial: SessionOffline(testProfile()));
    final data = container.read(userDataOverridesProvider)['m1']!;
    expect(data.played, isTrue);
    expect(data.isFavorite, isTrue);
    expect(data.playbackPosition, const Duration(minutes: 40));
  });

  test('lo spazio conta anche i titoli appena aggiunti', () async {
    final controller = await start();
    expect(controller.spaceNeeded(5), 5 + OfflineController.spareBytes);
    library.itemJsonById['m7'] = {'Id': 'm7', 'Name': 'Film', 'Type': 'Movie'};
    playback.error = const ServerUnreachableException();
    unawaited(controller.download(const [
      JellyfinItem(id: 'm7', name: 'Film', kind: ItemKind.movie),
    ], sizes: const {'m7': 1000}));
    await pumpEventQueue();
    expect(controller.spaceNeeded(5), 1005 + OfflineController.spareBytes);
  });
}
