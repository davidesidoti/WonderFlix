import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wonderflix/app/app_shell.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/app/page_transitions.dart';
import 'package:wonderflix/app/providers.dart';
import 'package:wonderflix/app/router.dart';
import 'package:wonderflix/core/platform/host_platform.dart';
import 'package:wonderflix/features/auth/auth_service.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/offline/ui/downloaded_screen.dart';
import 'package:wonderflix/features/offline/ui/offline_shell.dart';
import 'package:wonderflix/features/player/player_active.dart';
import 'package:wonderflix/features/watch_party/watch_party_directory.dart';
import 'package:wonderflix/features/watch_party/watch_party_providers.dart';

import '../../support/fake_session_controller.dart';
import '../../support/home_fakes.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_controller_fake.dart';
import '../../support/offline_pages_fakes.dart';
import '../../support/profile_fakes.dart';
import '../../support/pump_app.dart';
import '../../support/test_data.dart';
import '../../support/watch_party_fakes.dart';

const _phone = Size(360, 760);

/// Conta i tentativi; [answer] è lo stato che danno (`null`: niente server).
class _Session extends FakeSessionController {
  _Session([UnreachableReason reason = UnreachableReason.offline])
      : super(SessionOffline(testProfile(), reason: reason));

  int retries = 0;
  SessionState? answer;
  Completer<void>? gate;

  @override
  Future<void> retryOnline() async {
    retries++;
    await gate?.future;
    final next = answer;
    if (next != null) state = next;
  }
}

/// Il player finto: dice solo di essere aperto, come quello vero.
class _Player extends ConsumerStatefulWidget {
  const _Player();

  @override
  ConsumerState<_Player> createState() => _PlayerState();
}

class _PlayerState extends ConsumerState<_Player> {
  late final _active = ref.read(playerActiveProvider.notifier);

  @override
  void initState() {
    super.initState();
    _active.enter();
  }

  @override
  void dispose() {
    _active.leave();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const Text('player');
}

void main() {
  late _Session session;
  late GoRouter router;

  setUpAll(loadAppFonts);
  setUp(() => session = _Session());

  final entries = [
    pageEntry('m1', name: 'The Wrestler', position: 30),
    for (var i = 1; i < 12; i++) pageEntry('e$i', seriesId: 's$i', episode: i),
  ];

  /// Una shell come in `router.dart`, con il player finto.
  Future<void> pump(
    WidgetTester tester, {
    Size size = _phone,
    HostPlatform platform = HostPlatform.linux,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    router = GoRouter(initialLocation: downloadedRoute, routes: [
      ShellRoute(
        builder: (context, state, child) =>
            OfflineShell(location: state.uri.path, child: child),
        routes: [
          GoRoute(
            path: downloadedRoute,
            pageBuilder: (context, state) => shellPage(
                context, state, const DownloadedScreen(),
                underBar: true),
            routes: [
              GoRoute(
                path: 'settings',
                pageBuilder: (context, state) => shellPage(
                    context, state, const Text('pagina impostazioni'),
                    underBar: true),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: '/play/:id',
        pageBuilder: (context, state) =>
            playerPage(context, state, const _Player()),
      ),
    ]);
    await pumpAppRouter(tester, router, surfaceSize: size, overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      hostPlatformProvider.overrideWithValue(platform),
      sessionControllerProvider.overrideWith(() => session),
      ...offlineTestOverrides(PagesOfflineController(entries)),
    ]);
    await tester.pumpAndSettle();
  }

  for (final (reason, text) in [
    (UnreachableReason.offline, 'Sei offline'),
    (UnreachableReason.starting, 'Il server si sta avviando'),
    (UnreachableReason.notResponding, 'Il server non risponde'),
  ]) {
    testWidgets('la riga in cima dice il motivo: ${reason.name}',
        (tester) async {
      session = _Session(reason);
      textScale(tester, 1.3);
      await pump(tester);
      expect(find.text(text), findsOneWidget);
      expect(find.text('SCARICATI'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('riprova ogni 15 secondi dalla fine del tentativo',
      (tester) async {
    await pump(tester);
    await tester.pump(const Duration(seconds: 14));
    expect(session.retries, 0);
    session.gate = Completer();
    await tester.pump(const Duration(seconds: 1));
    expect(session.retries, 1);
    // Un tentativo lento: non se ne sovrappongono altri, e da solo non si
    // vede.
    await tester.pump(const Duration(seconds: 40));
    expect(session.retries, 1);
    expect(find.text('Riprova'), findsOneWidget);
    session.gate!.complete();
    session.gate = null;
    await tester.pump();
    await tester.pump(const Duration(seconds: 14));
    expect(session.retries, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(session.retries, 2);
  });

  testWidgets('"Riprova" prova subito e lo dice', (tester) async {
    await pump(tester);
    session.gate = Completer();
    await tester.tap(find.text('Riprova'));
    await tester.pump();
    expect(session.retries, 1);
    expect(find.text('Riprovo…'), findsOneWidget);
    session.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Riprova'), findsOneWidget);
  });

  testWidgets('con il player aperto non riprova; chiuso, riprova subito',
      (tester) async {
    await pump(tester);
    unawaited(router.push('/play/m1'));
    await tester.pumpAndSettle();
    expect(find.text('player'), findsOneWidget);
    await tester.pump(const Duration(seconds: 60));
    expect(session.retries, 0);
    router.pop();
    await tester.pumpAndSettle();
    expect(session.retries, 1);
    await tester.pump(const Duration(seconds: 15));
    expect(session.retries, 2);
  });

  testWidgets('la pagina sta tra la barra e il fondo, aree sicure comprese',
      (tester) async {
    final dpr = tester.view.devicePixelRatio;
    tester.view.padding = FakeViewPadding(top: 40 * dpr, bottom: 24 * dpr);
    addTearDown(tester.view.resetPadding);
    await pump(tester);
    expect(tester.getTopLeft(find.text('Sei offline')).dy, greaterThan(40));
    final page = tester.getRect(find.byType(DownloadedScreen));
    expect(page.top, 40 + shellCompactBarHeight);
    // Niente posto vuoto per la barra in basso, che qui non c'è.
    expect(page.bottom, _phone.height - 24);
    for (final target in [
      find.text('Riprova'),
      find.byKey(const Key('offline-menu')),
    ]) {
      final size = tester.getSize(target.evaluate().single.widget is Text
          ? find.ancestor(of: target, matching: find.byType(TextButton))
          : target);
      expect(size.shortestSide, greaterThanOrEqualTo(44));
    }
  });

  testWidgets('telefono: impostazioni e cambio profilo dal menu',
      (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('offline-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Impostazioni'));
    await tester.pumpAndSettle();
    expect(router.state.uri.path, offlineSettingsRoute);
    await tester.tap(find.byTooltip('Indietro'));
    await tester.pumpAndSettle();
    expect(router.state.uri.path, downloadedRoute);
    await tester.tap(find.byKey(const Key('offline-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cambia profilo'));
    await tester.pumpAndSettle();
    expect(session.switchCalls, 1);
  });

  testWidgets('largo: le voci stanno nella barra', (tester) async {
    textScale(tester, 1.3);
    session = _Session(UnreachableReason.starting);
    await pump(tester, size: const Size(1024, 700));
    expect(tester.takeException(), isNull);
    expect(find.text('Impostazioni'), findsOneWidget);
    expect(find.text('Cambia profilo'), findsOneWidget);
    expect(tester.getRect(find.byType(DownloadedScreen)).top, shellBarHeight);
  });

  testWidgets('Indietro su Android: agli scaricati, poi due volte per uscire',
      (tester) async {
    final pops = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') pops.add(call.method);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await pump(tester, platform: HostPlatform.android);
    router.go(offlineSettingsRoute);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(router.state.uri.path, downloadedRoute);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Premi di nuovo Indietro per uscire'), findsOneWidget);
    expect(pops, isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(pops, hasLength(1));
    await tester.pump(const Duration(seconds: 3));
  });

  group('con il router vero', () {
    Future<void> pumpReal(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await pumpAppRouterOf(tester, (ref) => router = ref.watch(routerProvider),
          surfaceSize: _phone,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            ...homeOverrides(library: FakeLibraryApi(), session: session),
            watchPartyDirectoryProvider
                .overrideWith(FakeWatchPartyDirectory.new),
            syncPlayApiProvider.overrideWithValue(FakeSyncPlayApi()),
            watchPartyEventsProvider.overrideWithValue(const Stream.empty()),
            ...offlineTestOverrides(PagesOfflineController(entries)),
          ]);
      await tester.pumpAndSettle();
    }

    testWidgets('torna la rete: si resta lì, con "Vai alla Home"',
        (tester) async {
      await pumpReal(tester);
      expect(router.state.uri.path, downloadedRoute);
      expect(find.byType(OfflineShell), findsOneWidget);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
      await tester.pumpAndSettle();
      final page = tester.state(find.byType(DownloadedScreen));

      session.answer = const SessionSignedIn(testUser);
      await tester.tap(find.text('Riprova'));
      await tester.pumpAndSettle();
      expect(find.byType(OfflineShell), findsNothing);
      expect(find.byType(AppShell), findsOneWidget);
      expect(router.state.uri.path, downloadedRoute);
      // La stessa pagina, non una nuova.
      expect(tester.state(find.byType(DownloadedScreen)), same(page));
      expect(find.text('Di nuovo online'), findsOneWidget);
      // La barra nuova sa che la pagina è scorsa.
      expect(
          tester
              .widget<AnimatedOpacity>(
                  find.byKey(const Key('shell-bar-backdrop')))
              .opacity,
          1);

      await tester.tap(find.text('Vai alla Home'));
      await tester.pumpAndSettle();
      expect(router.state.uri.path, '/home');
      router.go(downloadedRoute);
      await tester.pumpAndSettle();
      expect(find.text('SCARICATI'), findsOneWidget);
      expect(find.text('Di nuovo online'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('la riga sparisce anche aprendo una pagina sopra',
        (tester) async {
      await pumpReal(tester);
      session.set(const SessionSignedIn(testUser));
      await tester.pumpAndSettle();
      expect(find.text('Di nuovo online'), findsOneWidget);
      unawaited(router.push('/search'));
      await tester.pumpAndSettle();
      router.pop();
      await tester.pumpAndSettle();
      expect(find.text('SCARICATI'), findsOneWidget);
      expect(find.text('Di nuovo online'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('la stessa riga sulle impostazioni senza server',
        (tester) async {
      await pumpReal(tester);
      router.go(offlineSettingsRoute);
      await tester.pumpAndSettle();
      expect(find.text('IMPOSTAZIONI'), findsOneWidget);
      session.set(const SessionSignedIn(testUser));
      await tester.pumpAndSettle();
      expect(find.text('Di nuovo online'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('chi apre l\'app con la rete non vede la riga',
        (tester) async {
      await pumpReal(tester);
      session.set(const SessionChoosingProfile());
      await tester.pump();
      // Mentre sfuma via non lampeggia la barra dell'app.
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(AppShell), findsNothing);
      await tester.pumpAndSettle();
      session.set(const SessionSignedIn(testUser));
      await tester.pumpAndSettle();
      router.go(downloadedRoute);
      await tester.pumpAndSettle();
      expect(find.text('SCARICATI'), findsOneWidget);
      expect(find.text('Di nuovo online'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
