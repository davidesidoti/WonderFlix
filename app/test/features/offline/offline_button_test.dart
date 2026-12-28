import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/core/jellyfin/auth_models.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/jellyfin/media_info_models.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/social/social_models.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/detail/detail_header.dart';
import 'package:wonderflix/features/detail/item_detail_screen.dart';
import 'package:wonderflix/features/library/library_providers.dart';
import 'package:wonderflix/features/offline/ui/offline_button.dart';
import 'package:wonderflix/features/offline/ui/offline_status_icon.dart';
import 'package:wonderflix/features/social/social_providers.dart';

import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_controller_fake.dart';
import '../../support/offline_fakes.dart';
import '../../support/pump_app.dart';
import '../../support/social_fakes.dart';
import '../../support/test_data.dart';

const _gb = 1000 * 1000 * 1000;
const _phone = Size(360, 780);

void main() {
  late FakeLibraryApi api;
  late FakeOfflineController offline;

  setUp(() {
    api = FakeLibraryApi()
      ..itemsById['m1'] = testItem(id: 'm1', name: 'The Wrestler')
      ..mediaInfoById['m1'] = const ItemMediaInfo(
          versions: [MediaVersion(id: 'ms1', size: 3200000000)]);
    offline = FakeOfflineController();
  });

  OfflineEntry entry(OfflineStatus status,
          {OfflineFailure? failure, int received = 0}) =>
      testOfflineEntry(status: status, totalBytes: 2 * _gb)
          .copyWith(receivedBytes: received, failure: failure);

  /// La scheda di `m1`; il percorso degli scaricati è un segnaposto.
  Future<void> pumpDetail(
    WidgetTester tester, {
    Size size = _phone,
    JellyfinUser user = testUser,
    int? free = 100 * _gb,
    bool tv = false,
    SocialFeatures features = const SocialFeatures(),
  }) async {
    final social = FakeSocialApi()..install(features: const {});
    social.snapshot = FriendsSnapshot(friends: [testFriend('u2', 'Luigi')]);
    final overrides = <Override>[
      libraryApiProvider.overrideWithValue(api),
      sessionControllerProvider
          .overrideWith(() => FakeSessionController(SessionSignedIn(user))),
      ...socialTestOverrides(social, features: features, session: false),
      ...offlineTestOverrides(offline, free: free),
    ];
    await pumpAppRouter(
      tester,
      GoRouter(routes: [
        GoRoute(
            path: '/',
            builder: (_, _) =>
                const Scaffold(body: ItemDetailScreen(itemId: 'm1'))),
        GoRoute(
            path: downloadedRoute,
            builder: (_, _) => const Scaffold(body: Text('pagina scaricati'))),
      ]),
      overrides: overrides,
      surfaceSize: size,
      tv: tv,
    );
    await tester.pumpAndSettle();
  }

  final button = find.byType(OfflineButton);

  Finder inButton(Finder matching) =>
      find.descendant(of: button, matching: matching);

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(inButton(find.byType(IconButton)));
    await tester.pumpAndSettle();
  }

  group('quando c\'è', () {
    testWidgets('telefono: nome e dimensione sotto', (tester) async {
      await pumpDetail(tester);
      expect(inButton(find.text('Scarica')), findsOneWidget);
      expect(inButton(find.text('3,2 GB')), findsOneWidget);
      expect(find.byTooltip('Scarica · 3,2 GB'), findsOneWidget);
    });

    testWidgets('PC: solo l\'icona, la dimensione nel tooltip',
        (tester) async {
      await pumpDetail(tester, size: const Size(1440, 900));
      expect(find.byTooltip('Scarica · 3,2 GB'), findsOneWidget);
      expect(find.text('Scarica'), findsNothing);
    });

    testWidgets('senza il permesso no', (tester) async {
      await pumpDetail(tester,
          user: const JellyfinUser(
              id: 'u1', name: 'Mario', enableContentDownloading: false));
      expect(button, findsNothing);
      expect(api.mediaInfoCalls, isEmpty);
    });

    testWidgets('senza il permesso ma già scaricato sì', (tester) async {
      offline = FakeOfflineController([entry(OfflineStatus.ready)]);
      await pumpDetail(tester,
          user: const JellyfinUser(
              id: 'u1', name: 'Mario', enableContentDownloading: false));
      expect(inButton(find.text('Scaricato')), findsOneWidget);
    });

    testWidgets('sulla TV mai', (tester) async {
      offline = FakeOfflineController([entry(OfflineStatus.ready)]);
      await pumpDetail(tester, size: const Size(960, 540), tv: true);
      expect(button, findsNothing);
      expect(find.text('Scarica'), findsNothing);
    });

    testWidgets('la dimensione non arriva: resta il nome', (tester) async {
      api.mediaInfoById.clear();
      await pumpDetail(tester);
      expect(inButton(find.byType(Text)), findsOneWidget);
      expect(find.byTooltip('Scarica'), findsOneWidget);
    });
  });

  group('stati', () {
    for (final (name, status, label, tooltip) in [
      ('in coda', OfflineStatus.queued, 'In coda', 'In coda · 0,8 di 2,0 GB'),
      ('in corso', OfflineStatus.running, '42%', '42% · 0,8 di 2,0 GB'),
      ('in pausa', OfflineStatus.paused, 'In pausa', 'In pausa · 0,8 di 2,0 GB'),
      ('pronto', OfflineStatus.ready, 'Scaricato', 'Scaricato · 2,0 GB'),
    ]) {
      testWidgets(name, (tester) async {
        offline = FakeOfflineController([entry(status, received: 850000000)]);
        await pumpDetail(tester);
        expect(inButton(find.text(label)), findsOneWidget);
        expect(inButton(find.text('2,0 GB')), findsOneWidget);
        final shown = tester
            .widget<IconButton>(inButton(find.byType(IconButton)))
            .tooltip!;
        // "850 MB di 2,0 GB": sotto il GB l'unità cambia.
        expect(shown.replaceAll('850 MB', '0,8'), tooltip);
      });
    }

    testWidgets('errore: Riprova', (tester) async {
      offline = FakeOfflineController(
          [entry(OfflineStatus.failed, failure: OfflineFailure.noSpace)]);
      await pumpDetail(tester);
      expect(inButton(find.text('Riprova')), findsOneWidget);
      expect(find.byTooltip('Spazio insufficiente: servono 2,0 GB'),
          findsOneWidget);
    });

    testWidgets('l\'avanzamento ridisegna solo il pulsante', (tester) async {
      offline = FakeOfflineController([entry(OfflineStatus.running)]);
      await pumpDetail(tester);
      final rebuilt = <Type>{};
      debugOnRebuildDirtyWidget =
          (element, _) => rebuilt.add(element.widget.runtimeType);
      offline.put(entry(OfflineStatus.running, received: _gb));
      await tester.pump();
      debugOnRebuildDirtyWidget = null;
      expect(inButton(find.text('50%')), findsOneWidget);
      expect(rebuilt, contains(OfflineButton));
      expect(rebuilt, isNot(contains(DetailHeader)));
      expect(rebuilt, isNot(contains(ItemDetailScreen)));
    });
  });

  group('tocco', () {
    testWidgets('scarica, senza finestre: lo dice il pulsante',
        (tester) async {
      await pumpDetail(tester);
      await openMenu(tester);
      expect(offline.downloads, [
        ['m1']
      ]);
      expect(inButton(find.text('In coda')), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(api.mediaInfoCalls, hasLength(1), reason: 'dimensione già nota');
    });

    testWidgets('spazio insufficiente: lo dice e non scarica',
        (tester) async {
      await pumpDetail(tester, free: 4 * _gb);
      await openMenu(tester);
      expect(offline.downloads, isEmpty);
      expect(find.text('Spazio insufficiente'), findsOneWidget);
      // 3,2 GB e 1 di margine.
      expect(
          find.text('Servono 4,2 GB liberi, ne hai 4,0 GB. '
              'Cancella qualcosa e riprova.'),
          findsOneWidget);
      await tester.tap(find.text('Vai agli scaricati'));
      await tester.pumpAndSettle();
      expect(find.text('pagina scaricati'), findsOneWidget);
    });

    testWidgets('dimensione e spazio ignoti: si mette in coda',
        (tester) async {
      api.mediaInfoById.clear();
      await pumpDetail(tester, free: null);
      await openMenu(tester);
      expect(offline.downloads, hasLength(1));
    });

    testWidgets('in corso: pausa e annulla, senza conferma', (tester) async {
      offline = FakeOfflineController([entry(OfflineStatus.running)]);
      await pumpDetail(tester);
      await openMenu(tester);
      expect(find.text('Riprendi'), findsNothing);
      await tester.tap(find.text('Metti in pausa'));
      await tester.pumpAndSettle();
      expect(offline.paused, ['m1']);

      await openMenu(tester);
      expect(find.text('Metti in pausa'), findsNothing);
      await tester.tap(find.text('Riprendi'));
      await tester.pumpAndSettle();
      expect(offline.resumed, ['m1']);

      await openMenu(tester);
      await tester.tap(find.text('Annulla il download'));
      await tester.pumpAndSettle();
      expect(offline.deleted, ['m1']);
      expect(inButton(find.text('Scarica')), findsOneWidget);
    });

    testWidgets('pronto: Cancella chiede conferma', (tester) async {
      offline = FakeOfflineController(
          [entry(OfflineStatus.ready, received: 2 * _gb)]);
      await pumpDetail(tester);
      await openMenu(tester);
      await tester.tap(find.text('Cancella'));
      await tester.pumpAndSettle();
      expect(offline.deleted, isEmpty);
      expect(find.text('Cancellare The Wrestler?'), findsOneWidget);
      await tester.tap(find.text('Cancella'));
      await tester.pumpAndSettle();
      expect(offline.deleted, ['m1']);
    });

    testWidgets('pronto con il menu aperto: Annulla chiede conferma',
        (tester) async {
      offline = FakeOfflineController([entry(OfflineStatus.running)]);
      await pumpDetail(tester);
      await openMenu(tester);
      offline.put(entry(OfflineStatus.ready));
      await tester.pump();
      await tester.tap(find.text('Annulla il download'));
      await tester.pumpAndSettle();
      expect(offline.deleted, isEmpty);
      expect(find.text('Cancellare The Wrestler?'), findsOneWidget);
    });

    testWidgets('errore: la causa in cima al menu, e Riprova', (tester) async {
      offline = FakeOfflineController(
          [entry(OfflineStatus.failed, failure: OfflineFailure.notFound)]);
      await pumpDetail(tester);
      await openMenu(tester);
      expect(find.text('Non è più sul server'), findsOneWidget);
      // La prima è l'etichetta del pulsante, sotto il menu.
      await tester.tap(find.text('Riprova').last);
      await tester.pumpAndSettle();
      expect(offline.resumed, ['m1']);
    });

    testWidgets('file che il dispositivo non legge: niente Riprova',
        (tester) async {
      offline = FakeOfflineController(
          [entry(OfflineStatus.failed, failure: OfflineFailure.unplayable)]);
      await pumpDetail(tester);
      expect(inButton(find.text('Errore')), findsOneWidget);
      await openMenu(tester);
      expect(find.text('Questo dispositivo non può riprodurre questo file'),
          findsOneWidget);
      expect(find.text('Riprova'), findsNothing);
      await tester.tap(find.text('Vai agli scaricati'));
      await tester.pumpAndSettle();
      expect(find.text('pagina scaricati'), findsOneWidget);
    });
  });

  group('Consiglia', () {
    const features = SocialFeatures(friends: true, recommendations: true);

    testWidgets('telefono con Scarica: nel ⋯', (tester) async {
      await pumpDetail(tester, features: features);
      expect(find.text('Consiglia'), findsNothing);
      await tester.tap(find.byTooltip('Altre azioni').first);
      await tester.pumpAndSettle();
      expect(find.text('Consiglia a…'), findsOneWidget);
    });

    testWidgets('telefono senza Scarica: resta tra le azioni',
        (tester) async {
      await pumpDetail(tester,
          features: features,
          user: const JellyfinUser(
              id: 'u1', name: 'Mario', enableContentDownloading: false));
      expect(find.text('Consiglia'), findsOneWidget);
    });

    testWidgets('PC: resta tra le azioni', (tester) async {
      await pumpDetail(tester,
          features: features, size: const Size(1440, 900));
      expect(find.byTooltip('Consiglia a…'), findsOneWidget);
      expect(button, findsOneWidget);
    });
  });

  testWidgets('360 px con i testi al 130%: niente overflow, 44 da toccare',
      (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    offline = FakeOfflineController(
        [entry(OfflineStatus.failed, failure: OfflineFailure.unplayable)]);
    await pumpDetail(tester,
        features: const SocialFeatures(friends: true, recommendations: true));
    expect(tester.takeException(), isNull);
    final size = tester.getSize(inButton(find.byType(IconButton)));
    expect(size.width, greaterThanOrEqualTo(44));
    expect(size.height, greaterThanOrEqualTo(44));
    await openMenu(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('episodio aperto da solo: anche lui nella testata',
      (tester) async {
    api.itemsById['m1'] = testItem(
        id: 'm1', kind: ItemKind.episode, seriesId: 's1', seriesName: 'Serie');
    offline = FakeOfflineController([entry(OfflineStatus.running)]);
    await pumpDetail(tester);
    expect(inButton(find.byType(OfflineRing)), findsOneWidget);
  });
}
