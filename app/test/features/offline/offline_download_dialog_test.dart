import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:wonderflix/app/navigation.dart';
import 'package:wonderflix/core/jellyfin/api_exception.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/library/library_providers.dart';
import 'package:wonderflix/features/library/user_data.dart';
import 'package:wonderflix/features/offline/ui/offline_download_dialog.dart';
import 'package:wonderflix/ui/states.dart';
import 'package:wonderflix/ui/wf_buttons.dart';
import 'package:wonderflix/ui/wf_choice_tile.dart';

import '../../support/fake_session_controller.dart';
import '../../support/library_fakes.dart';
import '../../support/offline_controller_fake.dart';
import '../../support/offline_fakes.dart';
import '../../support/pump_app.dart';
import '../../support/test_data.dart';

const _gb = 1000 * 1000 * 1000;

/// Risposta che il test lascia in attesa.
class _GatedLibraryApi extends FakeLibraryApi {
  Completer<void>? gate;

  @override
  Future<List<({JellyfinItem item, int bytes})>> episodesWithSize(
      String userId, String seriesId) async {
    await gate?.future;
    return super.episodesWithSize(userId, seriesId);
  }
}

class _Overrides extends UserDataOverrides {
  _Overrides(this.initial);

  final Map<String, UserItemData> initial;

  @override
  Map<String, UserItemData> build() => initial;
}

void main() {
  late _GatedLibraryApi api;
  late FakeOfflineController offline;
  late Map<String, UserItemData> userData;

  final series = testItem(id: 's1', name: 'Chernobyl', kind: ItemKind.series);
  final season1 = testItem(
      id: 'se1', name: 'Stagione 1', kind: ItemKind.season, index: 1);
  final specials =
      testItem(id: 'se0', name: 'Speciali', kind: ItemKind.season, index: 0);

  JellyfinItem ep(int season, int index, {bool played = false}) => testItem(
        id: 'e$season$index',
        name: 'Episodio $index',
        kind: ItemKind.episode,
        seriesId: 's1',
        seasonId: 'se$season',
        seasonIndex: season,
        index: index,
        played: played,
      );

  setUp(() {
    api = _GatedLibraryApi()
      ..seriesEpisodes['s1'] = [
        ep(0, 1),
        ep(1, 1, played: true),
        ep(1, 2, played: true),
        ep(1, 3),
        ep(1, 4),
        ep(2, 1),
      ];
    for (final item in api.seriesEpisodes['s1']!) {
      api.episodeBytes[item.id] = 1200000000;
    }
    offline = FakeOfflineController();
    userData = {};
  });

  Future<void> pump(
    WidgetTester tester, {
    JellyfinItem? season,
    int? free = 100 * _gb,
    Size size = const Size(360, 780),
  }) async {
    await pumpAppRouter(
      tester,
      GoRouter(routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => unawaited(showOfflineDownloadDialog(context,
                    series: series, season: season)),
                child: const Text('apri'),
              ),
            ),
          ),
        ),
        GoRoute(
            path: downloadedRoute,
            builder: (_, _) => const Scaffold(body: Text('pagina scaricati'))),
      ]),
      overrides: [
        libraryApiProvider.overrideWithValue(api),
        sessionControllerProvider.overrideWith(
            () => FakeSessionController(const SessionSignedIn(testUser))),
        userDataOverridesProvider.overrideWith(() => _Overrides(userData)),
        ...offlineTestOverrides(offline, free: free),
      ],
      surfaceSize: size,
    );
    await tester.tap(find.text('apri'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    // Episodi e spazio arrivano uno dopo l'altro.
    await tester.pump();
    await tester.pump();
  }

  Finder tile(String title) => find.widgetWithText(WfChoiceTile, title);

  void expectTile(WidgetTester tester, String title,
      {required String episodes, String? size, required bool selected}) {
    final widget = tester.widget<WfChoiceTile>(tile(title));
    expect((widget.description, widget.trailing, widget.selected),
        (episodes, size, selected));
  }

  bool enabled(WidgetTester tester) =>
      tester.widget<WfButton>(find.byType(WfButton)).onPressed != null;

  testWidgets('stagione: numeri, pesi e spazio; parte dai non visti',
      (tester) async {
    await pump(tester, season: season1);
    expect(find.text('Scarica Chernobyl'), findsOneWidget);
    expectTile(tester, 'Solo i non visti',
        episodes: '2 episodi', size: '2,4 GB', selected: true);
    expectTile(tester, 'Tutti',
        episodes: '4 episodi', size: '4,8 GB', selected: false);
    expect(find.text('Spazio libero'), findsOneWidget);
    expect(find.text('100,0 GB'), findsOneWidget);

    await tester.tap(tile('Tutti'));
    await tester.pump();
    await tester.tap(find.text('Scarica 4 episodi'));
    await tester.pumpAndSettle();
    expect(offline.downloads, [
      ['e11', 'e12', 'e13', 'e14']
    ]);
    expect(find.text('Scarica Chernobyl'), findsNothing);
    expect(find.text('Download avviato: lo trovi in Scaricati.'),
        findsOneWidget);
    await tester.tap(find.text('Vai agli scaricati'));
    await tester.pumpAndSettle();
    expect(find.text('pagina scaricati'), findsOneWidget);
  });

  testWidgets('tutta la serie: senza gli speciali', (tester) async {
    await pump(tester, season: season1);
    await tester.tap(find.text('Tutta la serie'));
    await tester.pump();
    expectTile(tester, 'Tutti',
        episodes: '5 episodi', size: '6,0 GB', selected: false);
    await tester.tap(find.text('Scarica 3 episodi'));
    await tester.pumpAndSettle();
    expect(offline.downloads, [
      ['e13', 'e14', 'e21']
    ]);
  });

  testWidgets('gli speciali: dalla loro stagione, o se c\'è solo quella',
      (tester) async {
    await pump(tester, season: specials);
    expect(find.text('Scarica 1 episodio'), findsOneWidget);
    expect(offlineEpisodesOf([(item: ep(0, 1), bytes: 1)], null),
        hasLength(1));
  });

  testWidgets('senza una stagione: solo la serie intera', (tester) async {
    await pump(tester);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.text('Scarica 3 episodi'), findsOneWidget);
  });

  testWidgets('"visto" segue anche le modifiche appena fatte', (tester) async {
    userData = {
      'e13': const UserItemData(played: true),
      'e11': const UserItemData(),
    };
    await pump(tester, season: season1);
    await tester.tap(find.text('Scarica 2 episodi'));
    await tester.pumpAndSettle();
    expect(offline.downloads, [
      ['e11', 'e14']
    ]);
  });

  testWidgets('tutti visti: la scelta è spenta, si parte da Tutti',
      (tester) async {
    userData = {
      'e13': const UserItemData(played: true),
      'e14': const UserItemData(played: true),
    };
    await pump(tester, season: season1);
    expectTile(tester, 'Solo i non visti',
        episodes: '0 episodi', selected: false);
    expect(tester.widget<WfChoiceTile>(tile('Solo i non visti')).onTap, isNull);
    expect(find.text('Scarica 4 episodi'), findsOneWidget);
  });

  testWidgets('scaricati e in coda non si contano; quelli fermi sì',
      (tester) async {
    offline = FakeOfflineController([
      testOfflineEntry(itemId: 'e11', status: OfflineStatus.ready),
      testOfflineEntry(itemId: 'e12'),
      testOfflineEntry(itemId: 'e13', status: OfflineStatus.paused)
          .copyWith(receivedBytes: 200000000),
      testOfflineEntry(itemId: 'e14', status: OfflineStatus.failed)
          .copyWith(failure: OfflineFailure.unplayable),
    ]);
    await pump(tester, season: season1);
    expectTile(tester, 'Tutti',
        episodes: '1 episodio', size: '1,0 GB', selected: false);
  });

  testWidgets('niente da scaricare', (tester) async {
    offline = FakeOfflineController([
      for (var i = 1; i <= 4; i++)
        testOfflineEntry(itemId: 'e1$i', status: OfflineStatus.ready),
    ]);
    await pump(tester, season: season1);
    expect(find.text('Già scaricati'), findsOneWidget);
    expect(find.byType(WfButton), findsNothing);
  });

  testWidgets('non ci sta: spento e in rosso; con meno episodi si può',
      (tester) async {
    // 2,4 GB e 1 di margine ci stanno, 4,8 no.
    await pump(tester, season: season1, free: 4 * _gb);
    expect(enabled(tester), isTrue);
    await tester.tap(tile('Tutti'));
    await tester.pump();
    expect(enabled(tester), isFalse);
    expect(
        find.text('Servono 5,8 GB liberi, ne hai 4,0 GB. '
            'Cancella qualcosa e riprova.'),
        findsOneWidget);
    expect(find.text('Spazio libero'), findsNothing);
  });

  testWidgets('spazio ignoto: si può scaricare', (tester) async {
    await pump(tester, season: season1, free: null);
    expect(find.text('Spazio libero'), findsNothing);
    expect(enabled(tester), isTrue);
  });

  testWidgets('caricamento, poi errore con Riprova', (tester) async {
    final gate = api.gate = Completer<void>();
    await pump(tester, season: season1);
    expect(find.byType(LoadingView), findsOneWidget);
    api.error = const ServerUnreachableException();
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(LoadingView), findsNothing);
    api.error = null;
    await tester.tap(find.text('Riprova'));
    await tester.pumpAndSettle();
    expect(find.text('Scarica 2 episodi'), findsOneWidget);
  });

  testWidgets('PC: una finestra', (tester) async {
    await pump(tester, season: season1, size: const Size(1440, 900));
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('Scarica 2 episodi'), findsOneWidget);
  });

  testWidgets('360 px con i testi al 130%: niente overflow', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pump(tester, season: season1, free: 2 * _gb);
    expect(tester.takeException(), isNull);
    expect(find.byType(BottomSheet), findsOneWidget);
    for (final chip in find.byType(ChoiceChip).evaluate()) {
      expect(chip.size!.height, greaterThanOrEqualTo(44));
    }
    expect(tester.getSize(find.byType(WfButton)).height,
        greaterThanOrEqualTo(44));
  });
}
