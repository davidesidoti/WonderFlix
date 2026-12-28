import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wonderflix/app/providers.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/platform/host_platform.dart';
import 'package:wonderflix/features/account/account_providers.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';
import 'package:wonderflix/features/offline/ui/offline_settings_screen.dart';
import 'package:wonderflix/features/settings/account_settings_section.dart';
import 'package:wonderflix/features/settings/language_preferences.dart';
import 'package:wonderflix/features/settings/settings_screen.dart';

import '../../support/fake_session_controller.dart';
import '../../support/home_fakes.dart';
import '../../support/offline_controller_fake.dart';
import '../../support/offline_pages_fakes.dart';
import '../../support/profile_fakes.dart';
import '../../support/pump_app.dart';
import '../../support/settings_fakes.dart';
import '../../support/test_data.dart';

void main() {
  late PagesOfflineController controller;
  late FakeSessionController session;
  late FakeUserConfigApi config;
  late SharedPreferences prefs;

  setUpAll(loadAppFonts);
  setUp(() {
    controller = PagesOfflineController([
      pageEntry('m1', total: 3 * gb),
      pageEntry('m2',
          status: OfflineStatus.paused, total: 2 * gb, received: gb),
    ]);
    session = FakeSessionController(const SessionSignedIn(testUser));
    config = FakeUserConfigApi();
  });

  Future<void> pump(
    WidgetTester tester,
    Widget page, {
    Size size = const Size(1440, 2400),
    HostPlatform platform = HostPlatform.linux,
    bool available = true,
    bool tv = false,
  }) async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await pumpApp(tester, Scaffold(body: page), surfaceSize: size, tv: tv,
        overrides: <Override>[
          sharedPreferencesProvider.overrideWithValue(prefs),
          accountAvailableProvider.overrideWithValue(false),
          clientInfoProvider.overrideWithValue(testClientInfo),
          hostPlatformProvider.overrideWithValue(platform),
          sessionControllerProvider.overrideWith(() => session),
          userConfigApiProvider.overrideWithValue(config),
          ...homeSettingsOverrides(),
          if (available) ...offlineTestOverrides(controller),
        ]);
    // Nell'app lo legge già chi fa partire i download.
    ProviderScope.containerOf(tester.element(find.byWidget(page)))
        .listen(offlineAvailableProvider, (_, _) {});
    await tester.pumpAndSettle();
  }

  Finder section(String id) => find.byKey(ValueKey('settings-section-$id'));
  final wifi = find.byKey(const Key('offline-wifi-only'));

  testWidgets('sezione Scaricati: spazio usato e cancella tutti, con conferma',
      (tester) async {
    await pump(tester, const SettingsScreen());
    expect(section('offline'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-nav-offline')), findsOneWidget);
    expect(
        tester.getTopLeft(section('offline')).dy,
        inExclusiveRange(tester.getTopLeft(section('subtitles')).dy,
            tester.getTopLeft(section('app')).dy));
    expect(find.text('4,0 GB'), findsOneWidget);
    // Il Wi-Fi conta solo sul telefono.
    expect(wifi, findsNothing);

    await tester.tap(find.text('Cancella tutti gli scaricati'));
    await tester.pumpAndSettle();
    expect(find.text('Cancellare 2 titoli?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Cancella'));
    await tester.pumpAndSettle();
    expect(controller.deleted, ['m1', 'm2']);
    expect(find.text('0 MB'), findsOneWidget);
    expect(find.text('Cancella tutti gli scaricati'), findsNothing);
  });

  testWidgets('sul telefono si spegne "solo con il Wi-Fi"', (tester) async {
    await pump(tester, const SettingsScreen(),
        platform: HostPlatform.android, size: const Size(360, 5000));
    expect(tester.widget<Switch>(wifi).value, isTrue);
    await tester.tap(wifi);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(wifi).value, isFalse);
    expect(prefs.getBool('offline.wifiOnly'), isFalse);
  });

  testWidgets('dove non si scarica la sezione non c\'è', (tester) async {
    await pump(tester, const SettingsScreen(), available: false);
    expect(section('offline'), findsNothing);
    expect(find.byKey(const ValueKey('settings-nav-offline')), findsNothing);
  });

  testWidgets('senza server: riproduzione, dimensione dei sottotitoli e '
      'scaricati, senza chiedere niente', (tester) async {
    session = FakeSessionController(SessionOffline(testProfile()));
    textScale(tester, 1.3);
    await pump(tester, const OfflineSettingsScreen(),
        platform: HostPlatform.android, size: const Size(360, 2400));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('player-quality')), findsOneWidget);
    expect(find.byKey(const Key('subtitle-size')), findsOneWidget);
    expect(find.byKey(const Key('audio-language')), findsNothing);
    expect(wifi, findsOneWidget);
    expect(find.text('Spazio usato'), findsOneWidget);
    expect(config.configurationCalls, 0);
  });

  group('Esci', () {
    final logout = find.byKey(const Key('settings-logout'));

    testWidgets('con degli scaricati dice quanti se ne cancellano',
        (tester) async {
      await pump(tester,
          const SingleChildScrollView(child: AccountSettingsSection()));
      await tester.tap(logout);
      await tester.pumpAndSettle();
      expect(find.text('Uscire dal profilo?'), findsOneWidget);
      expect(
          find.text(
              'Verranno cancellati anche 2 titoli scaricati (4,0 GB).'),
          findsOneWidget);
      await tester.tap(find.text('Annulla'));
      await tester.pumpAndSettle();
      expect(session.logoutCalls, 0);

      await tester.tap(logout);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Esci'));
      await tester.pumpAndSettle();
      expect(session.logoutCalls, 1);
    });

    testWidgets('senza scaricati esce subito', (tester) async {
      controller = PagesOfflineController();
      await pump(tester,
          const SingleChildScrollView(child: AccountSettingsSection()));
      await tester.tap(logout);
      await tester.pumpAndSettle();
      expect(session.logoutCalls, 1);
    });
  });
}
