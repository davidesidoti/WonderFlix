import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/jellyfin/playback_models.dart';
import 'package:wonderflix/core/offline/file_offline_store.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_progress.dart';

import '../../support/offline_fakes.dart';

void main() {
  late Directory root;
  late FileOfflineStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('wf-offline-test');
    store = FileOfflineStore(root);
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('una voce salvata si rilegge uguale', () async {
    final entry = testOfflineEntry().copyWith(
      failure: OfflineFailure.network,
      segments: const [
        MediaSegment(
            type: MediaSegmentType.intro,
            start: Duration(seconds: 5),
            end: Duration(seconds: 65)),
      ],
      assets: {'https://s/Items/m1/Images/Primary?tag=t': 'image-0.jpg'},
    );
    await store.save(entry);
    final read = (await store.load()).single;
    expect(jsonEncode(read.toJson()), jsonEncode(entry.toJson()));
    expect(read.item.name, 'Film');
    expect(read.source!.id, 'ms1');
    expect(read.segments.single.end, const Duration(seconds: 65));
  });

  test('salvataggi insieme: resta l\'ultimo, senza file temporanei', () async {
    final entry = testOfflineEntry();
    await Future.wait([
      for (var i = 1; i <= 20; i++) store.save(entry.copyWith(receivedBytes: i)),
    ]);
    expect((await store.load()).single.receivedBytes, 20);
    final names = root
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last);
    expect(names, ['entry.json']);
  });

  test('una voce rotta o più nuova si salta e resta sul disco', () async {
    await store.save(testOfflineEntry(itemId: 'good'));
    await store.save(testOfflineEntry(itemId: 'broken'));
    await store.save(testOfflineEntry(itemId: 'newer'));
    final broken = File(store.pathOf(
        testOfflineEntry(itemId: 'broken'), 'entry.json'));
    broken.writeAsStringSync('{"version":1,');
    final newer =
        File(store.pathOf(testOfflineEntry(itemId: 'newer'), 'entry.json'));
    newer.writeAsStringSync(jsonEncode(
        {...testOfflineEntry(itemId: 'newer').toJson(), 'version': 99}));
    expect((await store.load()).map((e) => e.itemId), ['good']);
    expect(broken.existsSync(), isTrue);
    expect(newer.existsSync(), isTrue);
  });

  test('il video è intatto solo con la dimensione attesa', () async {
    final entry = testOfflineEntry(totalBytes: 4);
    await store.save(entry);
    expect(await store.videoIntact(entry), isFalse);
    await store.writeAsset(entry, 'video.mkv', [1, 2, 3]);
    expect(await store.videoIntact(entry), isFalse);
    await store.writeAsset(entry, 'video.mkv', [1, 2, 3, 4]);
    expect(await store.videoIntact(entry), isTrue);
  });

  test('cancellare un titolo o un utente non tocca gli altri', () async {
    final a = testOfflineEntry(itemId: 'a');
    final b = testOfflineEntry(itemId: 'b');
    final other = testOfflineEntry(userId: 'u2', itemId: 'a');
    for (final entry in [a, b, other]) {
      await store.save(entry);
    }
    await store.delete(a);
    expect((await store.load()).map((e) => e.id), {b.id, other.id});
    await store.deleteUser('u1');
    expect((await store.load()).single.id, other.id);
    await store.deleteAll();
    expect(await store.load(), isEmpty);
    expect(store.root.existsSync(), isFalse);
    // Non lancia se non c'è niente.
    await store.deleteAll();
  });

  test('una cancellazione a metà non torna e si finisce alla lettura',
      () async {
    final entry = testOfflineEntry();
    await store.save(entry);
    await store.writeAsset(entry, 'video.mkv', [1, 2, 3]);
    await store.markDeleted(entry);
    final video = File(store.pathOf(entry, 'video.mkv'));
    expect(video.existsSync(), isTrue);
    expect(await store.load(), isEmpty);
    expect(video.parent.existsSync(), isFalse);

    // Riaggiunto dopo: la voce nuova vale.
    await store.save(entry);
    await store.markDeleted(entry);
    await store.save(entry);
    expect(await store.load(), hasLength(1));
    await store.delete(entry);
    await store.delete(entry);
    expect(await store.load(), isEmpty);
  });

  test('i progressi restano senza il titolo, e un file rotto vale zero',
      () async {
    final entry = testOfflineEntry();
    await store.save(entry);
    final progress = OfflineProgress.of('m1',
        position: const Duration(minutes: 40),
        runtime: const Duration(minutes: 100),
        at: DateTime.utc(2026, 12, 28));
    await store.saveProgress('u1', [progress]);
    await store.delete(entry);
    expect(await store.load(), isEmpty);
    final read = (await store.loadProgress('u1')).single;
    expect(read.toJson(), progress.toJson());
    expect(await store.loadProgress('u2'), isEmpty);
    File('${root.path}${Platform.pathSeparator}u1${Platform.pathSeparator}'
            'progress.json')
        .writeAsStringSync('[{');
    expect(await store.loadProgress('u1'), isEmpty);
    await store.deleteUser('u1');
    expect(root.listSync(), isEmpty);
  });

  test('nomi e id che escono dalla cartella sono rifiutati', () async {
    final entry = testOfflineEntry();
    for (final name in ['../x', 'a/b', r'a\b', '..', '', '.hidden']) {
      expect(() => store.pathOf(entry, name), throwsArgumentError,
          reason: name);
    }
    expect(() => store.save(testOfflineEntry(itemId: '../../x')),
        throwsArgumentError);
    expect(() => store.deleteUser('..'), throwsArgumentError);
  });

  test('spazio occupato e spazio libero', () async {
    final entry = testOfflineEntry();
    expect(await store.usedBytes(entry), 0);
    await store.writeAsset(entry, 'video.part', List.filled(100, 0));
    expect(await store.usedBytes(entry), 100);
    expect(await store.space(), isNull);
    expect(
        await FileOfflineStore(root, diskSpace: (_) async => (free: 42, total: 100)).space(),
        (free: 42, total: 100));
    expect(
        await FileOfflineStore(root, diskSpace: (_) => throw StateError('x'))
            .space(),
        isNull);
  });
}
