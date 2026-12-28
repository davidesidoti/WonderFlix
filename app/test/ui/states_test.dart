import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/core/jellyfin/api_exception.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/ui/states.dart';

import '../support/offline_controller_fake.dart';
import '../support/offline_pages_fakes.dart';
import '../support/pump_app.dart';

void main() {
  testWidgets('ErrorView mostra il messaggio e riprova', (tester) async {
    var retries = 0;
    await pumpApp(
      tester,
      ErrorView(
          error: const ServerUnreachableException(), onRetry: () => retries++),
    );
    expect(find.textContaining('non è raggiungibile'), findsOneWidget);
    expect(find.text('Vai agli scaricati'), findsNothing);
    await tester.tap(find.text('Riprova'));
    expect(retries, 1);
  });

  group('"Vai agli scaricati"', () {
    Future<void> pump(WidgetTester tester, Object error,
        List<OfflineEntry> entries) async {
      await pumpAppRouter(
        tester,
        GoRouter(routes: [
          GoRoute(
              path: '/',
              builder: (context, state) =>
                  ErrorView(error: error, onRetry: () {})),
          GoRoute(
              path: downloadedRoute,
              builder: (context, state) => const Text('scaricati')),
        ]),
        overrides: offlineTestOverrides(FakeOfflineController(entries)),
      );
      await tester.pumpAndSettle();
    }

    final button = find.text('Vai agli scaricati');

    testWidgets('senza server e con un titolo pronto', (tester) async {
      await pump(
          tester, const ServerUnreachableException(), [pageEntry('m1')]);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('scaricati'), findsOneWidget);
    });

    testWidgets('non con altri errori', (tester) async {
      await pump(tester, const NotFoundException(), [pageEntry('m1')]);
      expect(button, findsNothing);
    });

    testWidgets('non senza titoli pronti', (tester) async {
      await pump(tester, const ServerUnreachableException(),
          [pageEntry('m1', status: OfflineStatus.running)]);
      expect(button, findsNothing);
    });
  });
}
