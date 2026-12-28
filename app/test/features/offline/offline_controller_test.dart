import 'dart:convert';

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
import 'package:wonderflix/core/offline/offline_transfer.dart';
import 'package:wonderflix/core/platform/host_platform.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';
import 'package:wonderflix/features/offline/offline_preparation.dart';

import '../../support/fake_adapter.dart';
import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_fakes.dart';
import '../../support/playback_fakes.dart';
import '../../support/test_data.dart';

const gb = 1000 * 1000 * 1000;

Map<String, dynamic> movieJson(String id) => {
      'Id': id,
      'Name': 'Film $id',
      'Type': 'Movie',
      'ImageTags': {'Primary': 'p-$id'},
      'Trickplay': {
        'ms1': {
          '320': {
            'Width': 320,
            'Height': 180,
            'TileWidth': 10,
            'TileHeight': 10,
            'ThumbnailCount': 101,
            'Interval': 10000,
          },
        },
      },
    };

Map<String, dynamic> playbackJson({
  bool directPlay = true,
  int size = 2 * gb,
  bool externalSubtitle = false,
}) =>
    {
      'PlaySessionId': 'ps1',
      'MediaSources': [
        {
          'Id': 'ms1',
          'Path': '/home/server/Film.MKV',
          'Container': 'mkv',
          'Size': size,
          'SupportsDirectPlay': directPlay,
          'TranscodingUrl': '/videos/m1/master.m3u8?ApiKey=tok-secret',
          'DefaultAudioStreamIndex': 1,
          'MediaStreams': [
            {'Index': 0, 'Type': 'Video', 'Codec': 'hevc'},
            {'Index': 1, 'Type': 'Audio', 'Codec': 'eac3'},
            if (externalSubtitle)
              {
                'Index': 2,
                'Type': 'Subtitle',
                'Codec': 'subrip',
                'IsExternal': true,
                'Path': '/home/server/Film.it.srt',
                'DeliveryMethod': 'External',
                'DeliveryUrl':
                    '/Videos/m1/ms1/Subtitles/2/0/Stream.srt?ApiKey=tok-secret',
              },
          ],
        },
      ],
    };

JellyfinItem movie(String id) => JellyfinItem.fromJson(movieJson(id));

/// Aspetta anche i file accanto al video, che sono parecchie richieste.
Future<void> settle() => pumpEventQueue(times: 400);

void main() {
  late FakeOfflineStore store;
  late FakeOfflineTransfer transfer;
  late FakeLibraryApi library;
  late FakePlaybackApi playback;
  late FakeAdapter adapter;
  late FakeSessionController session;
  late ProviderContainer container;

  setUp(() {
    store = FakeOfflineStore()..free = 100 * gb;
    transfer = FakeOfflineTransfer();
    library = FakeLibraryApi();
    for (final id in ['m1', 'm2', 'm3']) {
      library.itemJsonById[id] = movieJson(id);
    }
    playback = FakePlaybackApi()..playbackInfoRaw = playbackJson();
    adapter = FakeAdapter((_) => const FakeResponse(200, 'dati'));
  });

  Future<OfflineController> start({
    SessionState initial = const SessionSignedIn(testUser),
    HostPlatform platform = HostPlatform.linux,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    session = FakeSessionController(initial);
    final http = JellyfinHttp(
        baseUrl: testServerUrl, clientInfo: testClientInfo, adapter: adapter)
      ..setCredentials(token: 'tok-secret', deviceId: 'd');
    container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      hostPlatformProvider.overrideWithValue(platform),
      sessionControllerProvider.overrideWith(() => session),
      offlineControllerProvider.overrideWith(() => OfflineController(
          preparationDelays: const [Duration.zero, Duration.zero])),
      offlineServicesProvider.overrideWith(
          (ref) async => OfflineServices(store: store, transfer: transfer)),
      offlinePreparerProvider.overrideWithValue(OfflinePreparer(
          library: library,
          playback: playback,
          http: http,
          images: ImageUrls(testServerUrl))),
    ]);
    addTearDown(container.dispose);
    container.listen(offlineControllerProvider, (_, _) {});
    await settle();
    return container.read(offlineControllerProvider.notifier);
  }

  OfflineState state() => container.read(offlineControllerProvider);
  OfflineEntry entry([String id = 'm1']) => state().entry(id)!;

  Future<void> send(OfflineTransferEvent event) async {
    transfer.controller.add(event);
    await settle();
  }

  test('dalla richiesta a pronto', () async {
    playback.playbackInfoRaw = playbackJson(externalSubtitle: true);
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();

    final request = transfer.enqueued.single;
    expect(request.url.toString(),
        'https://media.example.com/Items/ms1/Download');
    expect(request.headers['Authorization'], contains('tok-secret'));
    expect(request.targetPath, '/offline/u1/m1/video.mkv');
    expect(request.totalBytes, 2 * gb);
    expect(request.wifiOnly, isFalse);

    await send(const OfflineTransferStarted('u1/m1'));
    expect(entry().status, OfflineStatus.running);
    await send(const OfflineTransferProgress('u1/m1', 500));
    expect(entry().receivedBytes, 500);
    expect(state().library.readyEntry('m1'), isNull);

    store.intact.add('u1/m1');
    await send(const OfflineTransferCompleted('u1/m1'));
    expect(entry().ready, isTrue);
    expect(entry().receivedBytes, 2 * gb);
    expect(state().library.readyEntry('M-1'), isNotNull);
    expect(store.entries['u1/m1']!.ready, isTrue);
    // Il sottotitolo esterno e le immagini con l'indirizzo che usa l'app.
    expect(store.files.keys, contains('u1/m1/sub-2.srt'));
    expect(entry().source!.stream(2)!.deliveryUrl, 'sub-2.srt');
    final poster = ImageUrls(testServerUrl).poster(entry().item)!.url;
    expect(state().library.assetPath(poster), '/offline/u1/m1/img-0.jpg');
    expect(entry().assets.keys.where((url) => url.contains('Trickplay')),
        hasLength(2));
  });

  test('il token e i percorsi del server non finiscono sul disco', () async {
    playback.playbackInfoRaw = playbackJson(externalSubtitle: true);
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    final saved = jsonEncode(store.entries['u1/m1']!.toJson());
    expect(entry().prepared, isTrue);
    expect(saved, isNot(contains('tok-secret')));
    expect(saved, isNot(contains('/home/server')));
    expect(saved, isNot(contains('master.m3u8')));
  });

  test('completato ma con un\'altra dimensione: non è pronto', () async {
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    await send(const OfflineTransferCompleted('u1/m1'));
    expect(entry().status, OfflineStatus.failed);
    expect(entry().failure, OfflineFailure.changed);
    expect(state().library.readyEntry('m1'), isNull);

    // Il file sul server è un altro: si prepara di nuovo.
    playback.playbackInfoRaw = playbackJson(size: 3 * gb);
    await controller.resume('m1');
    await settle();
    expect(transfer.enqueued.last.totalBytes, 3 * gb);
  });

  test('un file che il dispositivo non legge non si scarica', () async {
    playback.playbackInfoRaw = playbackJson(directPlay: false);
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    expect(entry().failure, OfflineFailure.unplayable);
    expect(transfer.enqueued, isEmpty);
  });

  test('lo spazio conta anche i titoli già in coda', () async {
    store.free = 4 * gb;
    final controller = await start();
    await controller.download([movie('m1'), movie('m2')]);
    await settle();
    // 2 + 1 di margine ci stanno; con altri 2 no.
    expect(transfer.enqueued.map((r) => r.id), ['u1/m1']);
    expect(entry('m2').failure, OfflineFailure.noSpace);
  });

  test('errori del server: 403 e 404 subito', () async {
    final controller = await start();
    library.itemJsonById.remove('m1');
    await controller.download([movie('m1')]);
    await settle();
    expect(entry().failure, OfflineFailure.notFound);
    adapter.handler = (_) => const FakeResponse(401);
    await controller.download([movie('m2')]);
    await settle();
    expect(entry('m2').failure, OfflineFailure.unauthorized);
  });

  test('senza un\'immagine si scarica lo stesso, senza un sottotitolo no',
      () async {
    playback.playbackInfoRaw = playbackJson(externalSubtitle: true);
    adapter.handler = (options) => options.uri.path.contains('Images')
        ? const FakeResponse(404)
        : const FakeResponse(200, 'dati');
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    expect(transfer.enqueued, hasLength(1));
    expect(entry().assets.keys.any((url) => url.contains('Images')), isFalse);

    adapter.handler = (options) => options.uri.path.contains('Subtitles')
        ? const FakeResponse(404)
        : const FakeResponse(200, 'dati');
    await controller.download([movie('m2')]);
    await settle();
    expect(entry('m2').status, OfflineStatus.failed);
  });

  test('senza rete la preparazione riprova, poi si ferma', () async {
    final controller = await start();
    library.error = const ServerUnreachableException();
    await controller.download([movie('m1')]);
    await settle();
    expect(entry().status, OfflineStatus.failed);
    expect(entry().failure, OfflineFailure.network);

    library.error = null;
    await controller.resume('m1');
    await settle();
    expect(transfer.enqueued, hasLength(1));
  });

  test('una rete che torna tra un tentativo e l\'altro non si nota', () async {
    final flaky = _FlakyLibraryApi(failures: 2)
      ..itemJsonById['m1'] = movieJson('m1');
    library = flaky;
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    expect(flaky.calls, 3);
    expect(transfer.enqueued, hasLength(1));
  });

  test('pausa e ripresa', () async {
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    await controller.pause('m1');
    expect(transfer.paused, ['u1/m1']);
    await send(const OfflineTransferPaused('u1/m1', 700));
    expect(entry().status, OfflineStatus.paused);
    expect(entry().receivedBytes, 700);
    await controller.resume('m1');
    expect(transfer.enqueued, hasLength(2));
    expect(entry().status, OfflineStatus.queued);
    // Scaricare di nuovo un titolo già in coda non ne aggiunge un altro.
    await controller.download([movie('m1')]);
    expect(transfer.enqueued, hasLength(2));
    expect(state().entries, hasLength(1));
  });

  test('cancellare durante la preparazione non lascia niente', () async {
    final controller = await start();
    adapter.handler = (_) => Future.delayed(
        const Duration(milliseconds: 20), () => const FakeResponse(200, 'x'));
    await controller.download([movie('m1')]);
    await settle();
    await controller.delete(['m1']);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(state().entries, isEmpty);
    expect(store.entries, isEmpty);
    expect(store.files, isEmpty);
    expect(transfer.enqueued, isEmpty);
  });

  test('cancellare un titolo pronto toglie i file e non torna', () async {
    store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.ready);
    final controller = await start();
    expect(state().library.readyEntry('m1'), isNotNull);
    await controller.delete(['m1']);
    expect(transfer.cancelled, ['u1/m1']);
    expect(store.entries, isEmpty);
    expect(state().library.readyEntry('m1'), isNull);
    await send(const OfflineTransferCompleted('u1/m1'));
    expect(store.entries, isEmpty);
  });

  group('all\'avvio', () {
    test('riparte chi era in corso, non chi era in pausa', () async {
      for (final (id, status) in [
        ('m1', OfflineStatus.running),
        ('m2', OfflineStatus.paused),
        ('m3', OfflineStatus.queued),
      ]) {
        final entry = testOfflineEntry(itemId: id, status: status);
        store.entries[entry.id] = entry;
      }
      transfer.active = {'u1/m3'};
      await start();
      expect(transfer.enqueued.map((r) => r.id), ['u1/m1']);
      expect(entry('m2').status, OfflineStatus.paused);
    });

    test('un video finito ad app chiusa diventa pronto', () async {
      store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.running);
      store.intact.add('u1/m1');
      await start();
      expect(entry().ready, isTrue);
      expect(transfer.enqueued, isEmpty);
    });

    test('una voce non preparata si prepara', () async {
      final stub = OfflineEntry(
          userId: 'u1',
          itemId: 'm1',
          itemJson: movieJson('m1'),
          addedAt: DateTime.utc(2026));
      store.entries[stub.id] = stub;
      await start();
      await settle();
      expect(transfer.enqueued, hasLength(1));
    });
  });

  group('profili', () {
    test('ognuno vede solo i suoi titoli', () async {
      store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.ready);
      store.entries['u2/m2'] = testOfflineEntry(
          userId: 'u2', itemId: 'm2', status: OfflineStatus.ready);
      await start();
      expect(state().entries.map((e) => e.itemId), ['m1']);
      session.set(const SessionSignedIn(JellyfinUser(id: 'u2', name: 'B')));
      await settle();
      expect(state().entries.map((e) => e.itemId), ['m2']);
      expect(state().library.readyEntry('m1'), isNull);
      session.set(const SessionChoosingProfile());
      await settle();
      expect(state().entries, isEmpty);
    });

    test('un download di un altro profilo aspetta il suo accesso', () async {
      store.entries['u2/m2'] = testOfflineEntry(
          userId: 'u2', itemId: 'm2', status: OfflineStatus.running);
      await start();
      expect(transfer.enqueued, isEmpty);
      session.set(const SessionSignedIn(JellyfinUser(id: 'u2', name: 'B')));
      await settle();
      expect(transfer.enqueued.single.id, 'u2/m2');
    });

    test('dopo un nuovo accesso riparte chi era fermo per il token', () async {
      final controller = await start();
      await controller.download([movie('m1')]);
      await settle();
      await send(const OfflineTransferFailed(
          'u1/m1', OfflineFailure.unauthorized));
      expect(entry().status, OfflineStatus.failed);
      session.set(const SessionSignedOut(expired: true));
      await settle();
      session.set(const SessionSignedIn(testUser));
      await settle();
      expect(transfer.enqueued, hasLength(2));
    });

    test('togliere un profilo toglie solo i suoi', () async {
      store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.ready);
      store.entries['u2/m2'] = testOfflineEntry(
          userId: 'u2', itemId: 'm2', status: OfflineStatus.ready);
      final controller = await start();
      await controller.deleteUser('u2');
      expect(store.entries.keys, ['u1/m1']);
    });
  });

  test('l\'avanzamento non cambia la libreria pronta', () async {
    store.entries['u1/m1'] = testOfflineEntry(status: OfflineStatus.ready);
    store.entries['u1/m2'] =
        testOfflineEntry(itemId: 'm2', status: OfflineStatus.paused);
    await start();
    final before = state().library;
    await send(const OfflineTransferStarted('u1/m2'));
    await send(const OfflineTransferProgress('u1/m2', 10));
    expect(state().library, same(before));
  });

  test('sul telefono solo Wi-Fi, di partenza', () async {
    final controller = await start(platform: HostPlatform.android);
    await controller.download([movie('m1')]);
    await settle();
    expect(transfer.enqueued.single.wifiOnly, isTrue);
  });

  test('un disco che non scrive non ferma il download', () async {
    final controller = await start();
    await controller.download([movie('m1')]);
    await settle();
    store.error = StateError('disco');
    await send(const OfflineTransferStarted('u1/m1'));
    expect(entry().status, OfflineStatus.running);
  });
}

/// Fallisce per la rete le prime [failures] volte.
class _FlakyLibraryApi extends FakeLibraryApi {
  _FlakyLibraryApi({required this.failures});

  final int failures;
  int calls = 0;

  @override
  Future<Map<String, dynamic>> itemJson(String userId, String itemId) async {
    if (++calls <= failures) throw const ServerUnreachableException();
    return super.itemJson(userId, itemId);
  }
}
