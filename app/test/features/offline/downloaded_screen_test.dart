import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/app/page_transitions.dart';
import 'package:wonderflix/app/providers.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/platform/host_platform.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/library/user_data.dart';
import 'package:wonderflix/features/offline/ui/downloaded_rows.dart';
import 'package:wonderflix/features/offline/ui/downloaded_screen.dart';
import 'package:wonderflix/features/offline/ui/downloaded_series_screen.dart';
import 'package:wonderflix/features/offline/ui/offline_space_bar.dart';
import 'package:wonderflix/ui/wf_dialog_parts.dart';

import '../../support/avatar_fakes.dart';
import '../../support/fake_session_controller.dart';
import '../../support/offline_controller_fake.dart';
import '../../support/offline_pages_fakes.dart';
import '../../support/profile_fakes.dart';
import '../../support/pump_app.dart';
import '../../support/test_data.dart';

const _phone = Size(360, 760);
const _desktop = Size(1440, 900);

void main() {
  late PagesOfflineController controller;
  late GoRouter router;
  final urls = <String>[];

  setUpAll(loadAppFonts);
  setUp(urls.clear);

  /// Le pagine vere con un player finto.
  Future<void> pump(
    WidgetTester tester,
    List<OfflineEntry> entries, {
    Size size = _desktop,
    bool offline = false,
    HostPlatform platform = HostPlatform.linux,
    String location = downloadedRoute,
    List<Override> overrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    controller = PagesOfflineController(entries);
    router = GoRouter(initialLocation: location, routes: [
      ShellRoute(
        builder: (context, state, child) => Scaffold(body: child),
        routes: [
          GoRoute(
            path: downloadedRoute,
            pageBuilder: (context, state) => shellPage(
                context, state, const DownloadedScreen(),
                underBar: true),
            routes: [
              GoRoute(
                path: 'series/:id',
                pageBuilder: (context, state) => shellPage(
                    context,
                    state,
                    DownloadedSeriesScreen(
                        seriesId: state.pathParameters['id']!),
                    underBar: true),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: '/play/:id',
        builder: (context, state) => Text('player ${state.uri}'),
      ),
    ]);
    await pumpAppRouter(
      tester,
      router,
      surfaceSize: size,
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        hostPlatformProvider.overrideWithValue(platform),
        sessionControllerProvider.overrideWith(() => FakeSessionController(
            offline
                ? SessionOffline(testProfile())
                : const SessionSignedIn(testUser))),
        captureImageUrls(urls),
        ...offlineTestOverrides(controller, free: 40 * gb),
        ...overrides,
      ],
    );
    await tester.pumpAndSettle();
  }

  double top(WidgetTester tester, String text) =>
      tester.getTopLeft(find.text(text)).dy;

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(FilledButton, 'Cancella'));
    await tester.pumpAndSettle();
  }

  final downloading = pageEntry('e5',
      name: 'Memoria perpetua',
      seriesId: 's1',
      episode: 5,
      status: OfflineStatus.running,
      total: 1200 * mb,
      received: 500 * mb);
  final movie = pageEntry('m1', name: 'The Wrestler', total: 3200 * mb);

  testWidgets('spazio, in corso e pronti; le serie raggruppate',
      (tester) async {
    await pump(tester, size: _phone, [
      downloading,
      movie,
      pageEntry('e1', seriesId: 's1', episode: 1),
      pageEntry('e2', seriesId: 's1', episode: 2),
    ]);
    controller.show(controller.state.entries,
        remaining: const Duration(minutes: 4));
    await tester.pump();

    expect(find.text('SCARICATI'), findsOneWidget);
    // 0,5 + 3,2 + 2 GB; 40 GB liberi.
    expect(find.text('5,7 GB scaricati', findRichText: true), findsOneWidget);
    expect(find.text('40,0 GB liberi', findRichText: true), findsOneWidget);
    expect(find.text('Chernobyl · 5. Memoria perpetua'), findsOneWidget);
    expect(find.text('500 MB di 1,2 GB · 4 min'), findsOneWidget);
    expect(find.text('2008 · 1h 40m · 3,2 GB'), findsOneWidget);
    expect(find.text('Chernobyl'), findsOneWidget);
    expect(find.text('2 episodi · 2,0 GB'), findsOneWidget);
    expect(top(tester, 'In corso'), lessThan(top(tester, 'Pronti')));
    // Gli stessi indirizzi che la preparazione salva.
    expect(
        urls.toSet(),
        {
          for (final id in ['s1', 'm1'])
            'https://media.example.com/Items/$id/Images/Primary'
                '?tag=tag-$id&maxWidth=400&quality=90',
        });
  });

  testWidgets('largo: due colonne, una sola senza niente in corso',
      (tester) async {
    await pump(tester, [downloading, movie]);
    expect(top(tester, 'In corso'), top(tester, 'Pronti'));
    final left = tester.getTopLeft(find.text('Pronti')).dx;
    expect(left, greaterThan(400));

    controller.show([movie]);
    await tester.pumpAndSettle();
    expect(find.text('In corso'), findsNothing);
    expect(tester.getTopLeft(find.text('Pronti')).dx, 32);
  });

  testWidgets('niente di scaricato: dice come si fa', (tester) async {
    await pump(tester, const []);
    expect(find.text('Niente di scaricato'), findsOneWidget);
    expect(find.byType(OfflineSpaceBar), findsNothing);
    expect(find.text('Modifica'), findsNothing);
  });

  testWidgets('l\'anello mette in pausa e riprende', (tester) async {
    await pump(tester, [downloading]);
    await tester.tap(find.byTooltip('Metti in pausa'));
    await tester.pump();
    expect(controller.paused, ['e5']);
    expect(find.text('In pausa · 500 MB di 1,2 GB'), findsOneWidget);
    await tester.tap(find.byTooltip('Riprendi'));
    await tester.pump();
    expect(controller.resumed, ['e5']);
  });

  testWidgets('pausa a tutti, poi riprendi tutti con i falliti riprovabili',
      (tester) async {
    await pump(tester, [
      downloading,
      pageEntry('a', status: OfflineStatus.queued),
      pageEntry('b',
          status: OfflineStatus.failed, failure: OfflineFailure.noSpace),
      pageEntry('c',
          status: OfflineStatus.failed, failure: OfflineFailure.unplayable),
    ]);
    expect(find.text('Riprendi tutti'), findsNothing);
    await tester.tap(find.text('Pausa a tutti'));
    await tester.pumpAndSettle();
    expect(controller.pauseAllCalls, 1);

    await tester.tap(find.text('Riprendi tutti'));
    await tester.pumpAndSettle();
    expect(controller.resumed, ['e5', 'a', 'b']);
    expect(find.text('Pausa a tutti'), findsOneWidget);
  });

  testWidgets('niente pulsante per tutti se non farebbe nulla',
      (tester) async {
    await pump(tester, [
      pageEntry('c',
          status: OfflineStatus.failed, failure: OfflineFailure.unplayable),
      pageEntry('d',
          status: OfflineStatus.failed, failure: OfflineFailure.forbidden),
    ]);
    expect(find.text('Pausa a tutti'), findsNothing);
    expect(find.text('Riprendi tutti'), findsNothing);
    expect(find.byTooltip('Riprova'), findsNothing);
    expect(find.byTooltip('Annulla il download'), findsNWidgets(2));
  });

  testWidgets('un errore: il motivo e Riprova', (tester) async {
    await pump(tester, [
      pageEntry('h',
          name: 'Hope',
          status: OfflineStatus.failed,
          failure: OfflineFailure.noSpace,
          total: 7400 * mb),
    ]);
    expect(find.text('Spazio insufficiente: servono 7,4 GB'), findsOneWidget);
    await tester.tap(find.byTooltip('Riprova'));
    expect(controller.resumed, ['h']);
  });

  testWidgets('annullare: conferma solo oltre i 100 MB', (tester) async {
    await pump(tester, [
      pageEntry('a', status: OfflineStatus.running, received: 100 * mb),
      pageEntry('b', status: OfflineStatus.paused, received: 101 * mb),
    ]);
    await tester.tap(find.byTooltip('Annulla il download').first);
    await tester.pumpAndSettle();
    expect(controller.deleted, ['a']);

    await tester.tap(find.byTooltip('Annulla il download'));
    await tester.pumpAndSettle();
    expect(find.text('Cancellare Titolo b?'), findsOneWidget);
    expect(controller.deleted, ['a']);
    await tester.tap(find.text('Annulla'));
    await tester.pumpAndSettle();
    expect(controller.deleted, ['a']);

    await tester.tap(find.byTooltip('Annulla il download'));
    await tester.pumpAndSettle();
    await confirm(tester);
    expect(controller.deleted, ['a', 'b']);
  });

  testWidgets('in attesa del Wi-Fi: solo sul telefono e se niente scarica',
      (tester) async {
    final queued =
        pageEntry('a', status: OfflineStatus.queued, total: 2 * gb);
    await pump(tester, [queued], platform: HostPlatform.android);
    expect(find.text('In attesa del Wi-Fi · 2,0 GB'), findsOneWidget);
    controller.show([downloading, queued]);
    await tester.pump();
    expect(find.text('In coda · 2,0 GB'), findsOneWidget);
  });

  testWidgets('sul PC in coda non aspetta il Wi-Fi', (tester) async {
    await pump(tester, [pageEntry('a', status: OfflineStatus.queued)]);
    expect(find.textContaining('In coda'), findsOneWidget);
  });

  testWidgets('un avanzamento ricostruisce solo la riga in corso',
      (tester) async {
    await pump(tester, [downloading, movie]);
    final screen = find.byType(DownloadedGroupRow);
    final before = tester.widget(screen);
    controller.show([downloading.copyWith(receivedBytes: 900 * mb), movie]);
    await tester.pump();
    expect(find.text('900 MB di 1,2 GB'), findsOneWidget);
    expect(find.text('4,1 GB scaricati', findRichText: true), findsOneWidget);
    // Il disco non si è riletto, ma il libero scende con il download.
    expect(find.text('39,6 GB liberi', findRichText: true), findsOneWidget);
    expect(tester.widget(screen), same(before));
  });

  testWidgets('duecento episodi: si costruiscono solo le righe visibili',
      (tester) async {
    await pump(tester, [
      for (var i = 0; i < 200; i++)
        pageEntry('q$i', status: OfflineStatus.queued),
      for (var i = 0; i < 200; i++) pageEntry('m$i'),
    ]);
    expect(tester.widgetList(find.byType(DownloadingRow)).length,
        inInclusiveRange(5, 30));
    expect(tester.widgetList(find.byType(DownloadedGroupRow)).length,
        inInclusiveRange(5, 30));
  });

  testWidgets('un film si guarda dalla riga e dal triangolo, da dove si era',
      (tester) async {
    await pump(tester, [
      pageEntry('m1', name: 'The Wrestler', minutes: 100, position: 40),
    ]);
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        closeTo(0.4, 0.001));
    await tester.tap(find.text('The Wrestler'));
    await tester.pumpAndSettle();
    expect(find.text('player /play/m1?start=2400000'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Riproduci'));
    await tester.pumpAndSettle();
    expect(find.text('player /play/m1?start=2400000'), findsOneWidget);
  });

  testWidgets('una voce illeggibile non rompe la pagina e si cancella',
      (tester) async {
    await pump(tester, [
      movie,
      brokenEntry('x', name: 'Rotto'),
      OfflineEntry(
        userId: 'u1',
        itemId: 'y',
        itemJson: const {},
        status: OfflineStatus.queued,
        addedAt: DateTime.utc(2026),
      ),
    ]);
    expect(find.text('The Wrestler'), findsOneWidget);
    expect(find.text('Rotto'), findsOneWidget);
    expect(find.text('y'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancella'));
    await tester.pumpAndSettle();
    await confirm(tester);
    expect(controller.deleted, ['x']);
  });

  group('Modifica', () {
    testWidgets('il cestino chiede conferma e cancella film e serie intere',
        (tester) async {
      await pump(tester, size: _phone, [
        pageEntry('m1', name: 'The Wrestler', ready: DateTime.utc(2027)),
        pageEntry('e1', seriesId: 's1', episode: 1),
        pageEntry('e2', seriesId: 's1', episode: 2),
      ]);
      expect(find.byTooltip('Cancella'), findsNothing);
      await tester.tap(find.text('Modifica'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Riproduci'), findsNothing);
      // In Modifica il film non parte.
      await tester.tap(find.text('The Wrestler'));
      await tester.pumpAndSettle();
      expect(find.textContaining('player'), findsNothing);

      await tester.tap(find.byTooltip('Cancella').last);
      await tester.pumpAndSettle();
      expect(find.text('Cancellare Chernobyl?'), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, ['e1', 'e2']);
      expect(find.text('Fine'), findsOneWidget);

      // Tolto l'ultimo, "Modifica" finisce da sola.
      await tester.tap(find.byTooltip('Cancella'));
      await tester.pumpAndSettle();
      await confirm(tester);
      expect(find.text('Niente di scaricato'), findsOneWidget);
      controller.show([movie]);
      await tester.pumpAndSettle();
      expect(find.text('Modifica'), findsOneWidget);
    });

    testWidgets('"Cancella i visti" solo se ce ne sono, e solo quelli',
        (tester) async {
      await pump(tester, [
        movie,
        pageEntry('m2', played: true),
        // Visto, ma lo si sta riguardando.
        pageEntry('m3', played: true, position: 10),
        pageEntry('e1', seriesId: 's1', episode: 1, played: true),
      ]);
      await tester.tap(find.text('Modifica'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancella i visti'));
      await tester.pumpAndSettle();
      expect(find.text('Cancellare 2 titoli?'), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, unorderedEquals(['m2', 'e1']));
      expect(find.text('Cancella i visti'), findsNothing);
    });

    testWidgets('"Cancella tutti gli scaricati" prende anche quelli in corso',
        (tester) async {
      await pump(tester, [downloading, movie]);
      await tester.tap(find.text('Modifica'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancella tutti gli scaricati'));
      await tester.pumpAndSettle();
      expect(find.text('Cancellare 2 titoli?'), findsOneWidget);
      expect(find.byType(WfDialogHeader), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, ['e5', 'm1']);
    });
  });

  group('pagina della serie', () {
    List<OfflineEntry> episodes() => [
          pageEntry('b1', name: 'Due uno', seriesId: 's1', season: 2, episode: 1),
          pageEntry('a2', name: 'Uno due', seriesId: 's1', episode: 2),
          pageEntry('a1',
              name: 'Uno uno', seriesId: 's1', episode: 1, played: true),
          pageEntry('a3',
              seriesId: 's1', episode: 3, status: OfflineStatus.queued),
        ];

    testWidgets('si apre dalla riga, con gli episodi pronti per stagione',
        (tester) async {
      await pump(tester, size: _phone, episodes());
      await tester.tap(find.text('Chernobyl'));
      await tester.pumpAndSettle();
      expect(find.text('CHERNOBYL'), findsOneWidget);
      final order = [
        'Stagione 1',
        '1. Uno uno',
        '2. Uno due',
        'Stagione 2',
        '1. Due uno',
      ].map((text) => top(tester, text)).toList();
      expect(order, [...order]..sort());
      expect(find.text('3. Titolo a3'), findsNothing);
      // Il fotogramma, come lo salva la preparazione.
      expect(
          urls,
          contains('https://media.example.com/Items/a1/Images/Primary'
              '?tag=tag-a1&maxWidth=640&quality=90'));
      await tester.tap(find.text('2. Uno due'));
      await tester.pumpAndSettle();
      expect(find.text('player /play/a2'), findsOneWidget);
    });

    testWidgets('cancella episodio, stagione e serie; vuota torna indietro',
        (tester) async {
      await pump(tester, episodes(),
          location: downloadedSeriesRoute('s1'));
      expect(find.text('Cancella la stagione'), findsNothing);
      await tester.tap(find.text('Modifica'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cancella').at(1));
      await tester.pumpAndSettle();
      expect(find.text('Cancellare Chernobyl · 2. Uno due?'), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, ['a2']);

      await tester.tap(find.text('Cancella la stagione').first);
      await tester.pumpAndSettle();
      expect(
          find.text('Cancellare Chernobyl · Stagione 1?'), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, ['a2', 'a1']);

      await tester.tap(find.text('Cancella la serie'));
      await tester.pumpAndSettle();
      expect(find.text('Cancellare Chernobyl?'), findsOneWidget);
      await confirm(tester);
      expect(controller.deleted, ['a2', 'a1', 'b1']);
      expect(router.state.uri.path, downloadedRoute);
      expect(find.text('SCARICATI'), findsOneWidget);
    });

    testWidgets('una serie che non c\'è riporta agli scaricati',
        (tester) async {
      await pump(tester, [movie], location: downloadedSeriesRoute('boh'));
      expect(router.state.uri.path, downloadedRoute);
    });
  });

  group('senza server', () {
    testWidgets('continua a guardare, poi tutti', (tester) async {
      await pump(tester, offline: true, size: _phone, [
        pageEntry('m1', name: 'The Wrestler', minutes: 109, position: 41),
        pageEntry('e1', seriesId: 's1', episode: 1, played: true),
        pageEntry('e2',
            name: 'Mantenete la calma',
            seriesId: 's1',
            episode: 2,
            minutes: 65),
      ]);
      expect(find.byType(OfflineSpaceBar), findsNothing);
      expect(find.text('Mancano 1h 8m'), findsOneWidget);
      expect(find.text('Chernobyl · 2. Mantenete la calma'), findsOneWidget);
      expect(find.text('Prossimo episodio · 1h 5m'), findsOneWidget);
      expect(top(tester, 'Continua a guardare'), lessThan(top(tester, 'Tutti')));
      expect(find.text('The Wrestler'), findsNWidgets(2));
      expect(find.text('Pronti'), findsNothing);
    });

    testWidgets('nessuna immagine si chiede al server', (tester) async {
      await pump(tester, offline: true, [
        movie,
        downloading,
        pageEntry('e1', seriesId: 's1', episode: 1, played: true),
        pageEntry('e2', seriesId: 's1', episode: 2),
      ]);
      await tester.tap(find.text('Chernobyl'));
      await tester.pumpAndSettle();
      expect(find.text('CHERNOBYL'), findsOneWidget);
      expect(urls, isEmpty);
    });

    testWidgets('valgono i progressi fatti adesso', (tester) async {
      await pump(tester, offline: true, [movie]);
      expect(find.text('Continua a guardare'), findsNothing);
      final container =
          ProviderScope.containerOf(tester.element(find.text('SCARICATI')));
      container.read(userDataOverridesProvider.notifier).apply(
          'm1',
          movie.item.userData.copyWith(
              playbackPositionTicks: 10 * 600000000, playedPercentage: 10));
      await tester.pumpAndSettle();
      expect(find.text('Continua a guardare'), findsOneWidget);
      expect(find.text('Mancano 1h 30m'), findsOneWidget);
    });
  });

  group('360 px con il testo a 1,3', () {
    final entries = [
      downloading,
      pageEntry('x',
          name: 'Un titolo piuttosto lungo che non ci sta',
          status: OfflineStatus.failed,
          failure: OfflineFailure.changed),
      pageEntry('w', status: OfflineStatus.queued),
      pageEntry('m1',
          name: 'Un altro titolo davvero molto lungo',
          position: 30,
          played: true),
      pageEntry('m2', played: true),
      pageEntry('e1',
          name: 'Un episodio dal nome lungo', seriesId: 's1', episode: 1),
    ];

    for (final offline in [false, true]) {
      testWidgets('Scaricati ${offline ? 'senza' : 'con'} server',
          (tester) async {
        textScale(tester, 1.3);
        await pump(tester, entries, size: _phone, offline: offline);
        expect(tester.takeException(), isNull);
        final edit = find.text('Modifica');
        await tester.scrollUntilVisible(edit, 100);
        await tester.tap(edit);
        await tester.pumpAndSettle();
        await tester.drag(
            find.byType(CustomScrollView), const Offset(0, -2000));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('pagina della serie', (tester) async {
      textScale(tester, 1.3);
      await pump(tester, entries,
          size: _phone, location: downloadedSeriesRoute('s1'));
      await tester.tap(find.text('Modifica'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('i pulsanti sono da dito', (tester) async {
      await pump(tester, entries, size: _phone);
      for (final button in find.byType(IconButton).evaluate()) {
        final size = button.size!;
        expect(size.shortestSide, greaterThanOrEqualTo(44));
      }
    });
  });
}
