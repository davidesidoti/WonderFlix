import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/background_offline_transfer.dart';

/// Il pacchetto vero (nei test `defaultTargetPlatform` è Android) con la parte
/// nativa finta: qui si controlla cosa le arriva.
void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  const native = MethodChannel('com.bbflight.background_downloader');
  const background =
      MethodChannel('com.bbflight.background_downloader.background');
  const connectivity = [
    MethodChannel('dev.fluttercommunity.plus/connectivity'),
    MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
  ];
  final calls = <MethodCall>[];
  final statuses = <TaskStatus>[];
  final downloads = PackageBackgroundDownloads();

  DownloadTask task(String id) => DownloadTask(
        taskId: id,
        url: 'https://server.example/Items/$id/Download',
        filename: 'video.mkv.part',
        group: PackageBackgroundDownloads.group,
        updates: Updates.statusAndProgress,
        allowPause: true,
      );
  final active = task('active');
  final paused = task('paused');

  Object? argumentsOf(String method) =>
      calls.singleWhere((call) => call.method == method).arguments;

  setUpAll(() async {
    for (final channel in connectivity) {
      messenger.setMockMethodCallHandler(channel, (call) async => null);
    }
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pausedTasks' => [jsonEncode(paused.toJson())],
        'allTasks' => [jsonEncode(active.toJson())],
        'popStatusUpdates' || 'popProgressUpdates' => '{}',
        'getResumeData' =>
          jsonEncode(ResumeData(paused, '/temp/x', 400).toJson()),
        'enqueue' || 'resume' || 'taskRecordStore' || 'taskRecordDelete' =>
          true,
        _ => null,
      };
    });
    await downloads.start(
      tempDirectory: '/data/offline/transfers',
      texts: const OfflineNotificationTexts(
          running: 'In corso', paused: 'In pausa', complete: 'Fatto',
          error: 'Errore'),
      onStatus: (update) => statuses.add(update.status),
      onProgress: (_) {},
    );
  });

  test('una alla volta, mai nella cache, in primo piano', () {
    expect((argumentsOf('configHoldingQueue')! as List).first, 1);
    expect(argumentsOf('configTempFilePath'), '/data/offline/transfers');
    expect(argumentsOf('configUseCacheDir'), -1);
    expect(argumentsOf('configForegroundFileSize'), 0);
    // La coda riparte appena configurata: il resto dev'essere già a posto.
    expect(calls.indexWhere((call) => call.method == 'configHoldingQueue'),
        greaterThan(calls
            .indexWhere((call) => call.method == 'configTempFilePath')));
  });

  test('ogni download ha le sue notifiche, con il titolo', () async {
    await downloads.enqueue(active);
    final notifications = jsonDecode(
        (argumentsOf('enqueue')! as List)[1] as String) as Map;
    expect(notifications['running'],
        {'title': '{displayName}', 'body': 'In corso {progress}'});
    expect(notifications['paused']['body'], 'In pausa');
    expect(notifications['complete']['body'], 'Fatto');
    expect(notifications['error']['body'], 'Errore');
    expect(notifications['progressBar'], isTrue);
  });

  test('attivi: senza quelli in pausa', () async {
    expect((await downloads.active()).keys, ['active']);
  });

  test('i byte di un download fermo', () async {
    final partial = await downloads.partial('paused');
    expect(partial!.requiredStartByte, 400);
    expect(partial.tempFilepath, '/temp/x');
  });

  test('gli eventi arrivano e il record si può togliere dopo', () async {
    await messenger.handlePlatformMessage(
      background.name,
      background.codec.encodeMethodCall(MethodCall('statusUpdate',
          [jsonEncode(active.toJson()), TaskStatus.running.index])),
      (_) {},
    );
    expect(statuses, [TaskStatus.running]);
    calls.clear();
    await downloads.removeRecord('active');
    expect(argumentsOf('taskRecordDelete'), [
      null,
      null,
      ['active'],
    ]);
  });

  test('hold ferma la coda, senza spegnerla', () async {
    calls.clear();
    await downloads.hold(true);
    expect((argumentsOf('configHoldingQueue')! as List).first, 0);
  });

  test('stop: gli eventi non arrivano più', () async {
    statuses.clear();
    await downloads.stop();
    await messenger.handlePlatformMessage(
      background.name,
      background.codec.encodeMethodCall(MethodCall('statusUpdate',
          [jsonEncode(active.toJson()), TaskStatus.running.index])),
      (_) {},
    );
    expect(statuses, isEmpty);
  });
}
