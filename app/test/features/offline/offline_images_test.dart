import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/jellyfin/image_urls.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/features/offline/offline_images.dart';
import 'package:wonderflix/features/offline/offline_playback.dart';
import 'package:wonderflix/features/player/player_providers.dart';
import 'package:wonderflix/features/player/trickplay.dart';
import 'package:wonderflix/features/player/trickplay_preview.dart';
import 'package:wonderflix/ui/wf_image.dart';

import '../../support/offline_library_fake.dart';
import '../../support/playback_fakes.dart';
import '../../support/pump_app.dart';

const _poster = 'https://media.example.com/Items/m1/Images/Primary?tag=a';
const _sheet =
    'https://media.example.com/Videos/m1/Trickplay/320/0.jpg?mediaSourceId=ms1';

/// Immagine che non si decodifica.
final _broken = MemoryImage(Uint8List.fromList([1, 2, 3]));
final _good = MemoryImage(Uint8List.fromList(transparentPng));

const _preview = TrickplayPreview(
  url: _sheet,
  info: TrickplayInfo(
    width: 320,
    height: 180,
    tileWidth: 10,
    tileHeight: 10,
    thumbnailCount: 100,
    interval: Duration(seconds: 10),
  ),
  tile: TrickplayTile(sheet: 0, column: 0, row: 0),
);

void main() {
  test('il file salvato per quell\'indirizzo, altrimenti nulla', () {
    final library = FakeOfflineLibrary()..assets[_poster] = '/offline/a.jpg';
    final container = ProviderContainer.test(overrides: [
      offlineLibraryProvider.overrideWithValue(library),
    ]);
    final saved = container.read(offlineImageProvider);
    expect((saved(_poster)! as FileImage).file.path,
        File('/offline/a.jpg').path);
    expect(saved('$_poster&maxWidth=400'), isNull);
  });

  test('senza titoli scaricati nessun file', () {
    expect(ProviderContainer.test().read(offlineImageProvider)(_poster),
        isNull);
  });

  group('WfImage', () {
    late List<String> network;

    Future<void> pump(
        WidgetTester tester, ImageProvider? Function(String url)? saved) {
      network = [];
      return pumpApp(
        tester,
        const Center(
            child: SizedBox(
                width: 40, height: 60, child: WfImage(image: ImageRef(_poster)))),
        overrides: [
          if (saved != null) offlineImageProvider.overrideWithValue(saved),
          imageBuilderProvider.overrideWithValue((image, fit) {
            network.add(image.url);
            return const SizedBox(key: Key('rete'));
          }),
        ],
      );
    }

    testWidgets('senza copia: la rete, senza altri widget', (tester) async {
      await pump(tester, null);
      expect(network, [_poster]);
      expect(
          find.descendant(
              of: find.byType(WfImage), matching: find.byType(LayoutBuilder)),
          findsNothing);
    });

    testWidgets('con la copia: il file, alla misura mostrata', (tester) async {
      await pump(tester, (url) => url == _poster ? _good : null);
      expect(network, isEmpty);
      final image =
          tester.widget<Image>(find.byType(Image)).image as ResizeImage;
      expect(image.imageProvider, _good);
      expect(image.width, (40 * tester.view.devicePixelRatio).round());
    });

    testWidgets('un file che non si legge: la rete', (tester) async {
      await pump(tester, (_) => _broken);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(network, contains(_poster));
      expect(find.byKey(const Key('rete')), findsOneWidget);
    });
  });

  group('anteprima della barra', () {
    late List<String> network;

    Future<void> pump(WidgetTester tester, ImageProvider saved) {
      network = [];
      return pumpApp(tester, const Center(child: _preview), overrides: [
        offlineImageProvider
            .overrideWithValue((url) => url == _sheet ? saved : null),
        authImageProvider.overrideWithValue((url) {
          network.add(url);
          return _good;
        }),
      ]);
    }

    testWidgets('dal file, senza chiedere al server', (tester) async {
      await pump(tester, _good);
      expect(network, isEmpty);
      final image = tester.widget<Image>(find.byType(Image));
      expect((image.image as ResizeImage).imageProvider, _good);
      expect(image.key, const ValueKey(_sheet));
    });

    testWidgets('un file che non si legge: dal server', (tester) async {
      await pump(tester, _broken);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(network, contains(_sheet));
      expect(tester.takeException(), isNull);
    });
  });
}
