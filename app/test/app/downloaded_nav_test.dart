import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/app/app_shell.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/app/theme.dart';
import 'package:wonderflix/core/jellyfin/auth_models.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/social/social_providers.dart';
import 'package:wonderflix/features/watch_party/watch_party_directory.dart';
import 'package:wonderflix/features/watch_party/watch_party_providers.dart';

import '../support/fake_session_controller.dart';
import '../support/offline_controller_fake.dart';
import '../support/offline_pages_fakes.dart';
import '../support/pump_app.dart';
import '../support/social_fakes.dart';
import '../support/watch_party_fakes.dart';

const _item = Key('nav-$downloadedRoute');

void main() {
  setUpAll(loadAppFonts);

  /// La barra con tutte le voci e tutti i pulsanti.
  Future<void> pump(
    WidgetTester tester, {
    required double width,
    Locale locale = const Locale('it'),
    bool available = true,
    String location = '/home',
    String name = 'Alessandro',
  }) async {
    await pumpApp(
      tester,
      AppShell(location: location, child: const SizedBox()),
      surfaceSize: Size(width, 800),
      locale: locale,
      overrides: [
        ...socialTestOverrides(FakeSocialApi(),
            features: const SocialFeatures(
                friends: true, requests: true, calendar: true, inbox: true),
            session: false),
        sessionControllerProvider.overrideWith(() => FakeSessionController(
            SessionSignedIn(JellyfinUser(id: 'u1', name: name)))),
        watchPartyDirectoryProvider.overrideWith(FakeWatchPartyDirectory.new),
        syncPlayApiProvider.overrideWithValue(FakeSyncPlayApi()),
        if (available) ...offlineTestOverrides(FakeOfflineController()),
      ],
    );
    // Il logo occupa posto solo quando è caricato.
    await tester.runAsync(() => precacheImage(
        const AssetImage('assets/brand/logo.png'),
        tester.element(find.byType(AppShell))));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(Image).first).width, greaterThan(20));
  }

  /// Quanto resta tra le voci e i pulsanti a destra.
  double gap(WidgetTester tester) {
    final last = tester.getRect(find.byKey(const Key('nav-/search'))).right;
    final first = tester.getRect(find.byType(IconButton).first).left;
    return first - last;
  }

  for (final locale in [const Locale('it'), const Locale('en')]) {
    testWidgets('con tutte le voci la barra ci sta: ${locale.languageCode}',
        (tester) async {
      double? narrowest;
      for (final width in [1024.0, 1199.0, 1200.0, 1280.0]) {
        await pump(tester, width: width, locale: locale);
        expect(tester.takeException(), isNull, reason: '$width');
        // Resta posto per il titolo della pagina, almeno quanto a 1024.
        final space = gap(tester);
        narrowest ??= space;
        expect(space, greaterThan(50), reason: '$width');
        expect(space, greaterThanOrEqualTo(narrowest), reason: '$width');
        expect(find.byKey(_item),
            width >= 1200 ? findsOneWidget : findsNothing,
            reason: '$width');
      }
    });
  }

  testWidgets('sotto quella larghezza sta nel menu del profilo',
      (tester) async {
    await pump(tester, width: 1024);
    await tester.tap(find.byKey(const Key('user-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Scaricati'), findsOneWidget);
  });

  testWidgets('nella barra dopo "La mia lista", e non nel menu',
      (tester) async {
    await pump(tester, width: 1440);
    double left(String route) =>
        tester.getTopLeft(find.byKey(Key('nav-$route'))).dx;
    expect(left(downloadedRoute),
        inExclusiveRange(left('/mylist'), left('/requests')));
    await tester.tap(find.byKey(const Key('user-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Scaricati'), findsOneWidget);
  });

  testWidgets('dove non si scarica la voce non c\'è', (tester) async {
    await pump(tester, width: 1440, available: false);
    expect(find.text('Scaricati'), findsNothing);
    await tester.tap(find.byKey(const Key('user-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Scaricati'), findsNothing);
  });

  testWidgets('telefono: la voce in Altro, che resta accesa',
      (tester) async {
    await pump(tester, width: 390, location: downloadedRoute);
    final more = find.byKey(const Key('bottom-nav-/more'));
    expect(
        tester
            .widget<Text>(
                find.descendant(of: more, matching: find.byType(Text)))
            .style
            ?.color,
        WfColors.gold);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('more-$downloadedRoute')), findsOneWidget);
  });

  testWidgets('telefono senza scaricati: niente voce', (tester) async {
    await pump(tester, width: 390, available: false);
    await tester.tap(find.byKey(const Key('bottom-nav-/more')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('more-/history')), findsOneWidget);
    expect(find.byKey(const Key('more-$downloadedRoute')), findsNothing);
  });
}
