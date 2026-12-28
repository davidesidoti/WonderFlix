import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:wonderflix/core/offline/background_offline_transfer.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_transfer.dart';

const _total = 1000;
const _id = 'u1/m1';
const _taskId = 'u1%2Fm1';

/// Cosa fa il sistema quando gli si chiede una pausa.
enum _PauseMode {
  /// Va in pausa subito.
  now,

  /// Dice di sì ma non succede niente: il download aspetta la rete.
  silent,

  /// Rifiuta: aspetta un nuovo tentativo.
  refused,
}

/// Il pacchetto e il sistema, in memoria. Come quello vero, `cancel` cancella
/// il file parziale che conosce e i record li scrivono gli eventi.
class _FakeDownloads implements BackgroundDownloads {
  _FakeDownloads(this.temp);

  final Directory temp;
  final active = <String, DownloadTask>{};
  final paused = <String>{};
  final partials = <String, ResumeData>{};
  final saved = <String, TaskRecord>{};
  final enqueued = <DownloadTask>[];
  final resumed = <DownloadTask>[];
  final cancelled = <String>[];
  final missed = <TaskStatusUpdate>[];
  var pauseMode = _PauseMode.now;
  var accepts = true;
  var stopped = false;
  void Function(TaskStatusUpdate)? _onStatus;
  void Function(TaskProgressUpdate)? _onProgress;

  void emit(Task task, TaskStatus status, [TaskException? exception]) {
    saved[task.taskId] =
        TaskRecord(task as DownloadTask, status, 0, _total, exception);
    if (status.isFinalState) active.remove(task.taskId);
    if (status == TaskStatus.paused) {
      active.remove(task.taskId);
      paused.add(task.taskId);
    }
    _onStatus?.call(TaskStatusUpdate(task, status, exception));
  }

  void progress(Task task, double value) =>
      _onProgress!(TaskProgressUpdate(task, value, _total));

  /// Crea un file parziale di [bytes] byte.
  File addPartial(DownloadTask task, int bytes) {
    final file = File('${temp.path}/bgd_${task.taskId.hashCode}')
      ..writeAsBytesSync(List.filled(bytes, 1));
    partials[task.taskId] = ResumeData(task, file.path, bytes);
    return file;
  }

  @override
  Future<void> start({
    required String tempDirectory,
    required OfflineNotificationTexts texts,
    required void Function(TaskStatusUpdate update) onStatus,
    required void Function(TaskProgressUpdate update) onProgress,
  }) async {
    _onStatus = onStatus;
    _onProgress = onProgress;
  }

  @override
  Future<void> deliverMissed() async {
    for (final update in [...missed]) {
      emit(update.task, update.status, update.exception);
    }
    missed.clear();
  }

  @override
  Future<Set<String>> activeIds() async => active.keys.toSet();

  @override
  Future<List<TaskRecord>> records() async => saved.values.toList();

  @override
  Future<void> saveRecord(TaskRecord record) async =>
      saved[record.taskId] = record;

  @override
  Future<void> removeRecord(String taskId) async => saved.remove(taskId);

  @override
  Future<bool> enqueue(DownloadTask task) async {
    if (!accepts) return false;
    enqueued.add(task);
    active[task.taskId] = task;
    emit(task, TaskStatus.enqueued);
    return true;
  }

  @override
  Future<bool> resume(DownloadTask task) async {
    if (!partials.containsKey(task.taskId) ||
        active.containsKey(task.taskId)) {
      return false;
    }
    resumed.add(task);
    paused.remove(task.taskId);
    active[task.taskId] = task;
    emit(task, TaskStatus.enqueued);
    return true;
  }

  @override
  Future<bool> pause(String taskId) async {
    switch (pauseMode) {
      case _PauseMode.now:
        emit(active[taskId]!, TaskStatus.paused);
        return true;
      case _PauseMode.silent:
        return true;
      case _PauseMode.refused:
        return false;
    }
  }

  @override
  Future<bool> cancel(String taskId) async {
    cancelled.add(taskId);
    final task = active.remove(taskId) ??
        (paused.remove(taskId) ? partials[taskId]?.task : null);
    if (task == null) return false;
    final partial = partials.remove(taskId);
    if (partial != null) File(partial.tempFilepath).deleteSync();
    scheduleMicrotask(() => emit(task, TaskStatus.canceled));
    return true;
  }

  @override
  Future<ResumeData?> partial(String taskId) async => partials[taskId];

  @override
  Future<void> savePartial(ResumeData partial) async =>
      partials[partial.taskId] = partial;

  @override
  Future<void> forgetPartial(String taskId) async => partials.remove(taskId);

  @override
  Future<void> stop() async => stopped = true;
}

void main() {
  late Directory root;
  late Directory temp;
  late _FakeDownloads downloads;
  late BackgroundOfflineTransfer transfer;
  late List<OfflineTransferEvent> events;
  late List<(Uri, Map<String, String>)> probes;
  OfflineProbeResult? probeResult;

  String target([String name = 'm1']) => '${root.path}/u1/$name/video.mkv';

  OfflineTransferRequest request({
    String name = 'm1',
    String token = 'token-1',
    int totalBytes = _total,
    bool wifiOnly = false,
  }) =>
      OfflineTransferRequest(
        id: 'u1/$name',
        url: Uri.parse('https://server.example/jellyfin/Items/$name/Download'),
        headers: {'Authorization': token},
        targetPath: target(name),
        totalBytes: totalBytes,
        title: 'Film',
        wifiOnly: wifiOnly,
      );

  BackgroundOfflineTransfer create() => BackgroundOfflineTransfer(
        tempDirectory: temp.path,
        texts: const OfflineNotificationTexts(
            running: 'r', paused: 'p', complete: 'c', error: 'e'),
        downloads: downloads,
        probe: (url, headers) async {
          probes.add((url, headers));
          return probeResult;
        },
        timings: const OfflineTransferTimings(
          confirmPause: Duration(milliseconds: 60),
          pauseWaiting: Duration(milliseconds: 60),
          pauseRunning: Duration(milliseconds: 400),
          cancel: Duration(milliseconds: 200),
          lateCheck: Duration(milliseconds: 80),
        ),
      );

  /// Lascia finire eventi e file.
  Future<void> settle([int milliseconds = 30]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  List<String> seen() => [
        for (final event in events)
          switch (event) {
            OfflineTransferStarted() => 'started',
            OfflineTransferProgress(:final receivedBytes) =>
              'progress $receivedBytes',
            OfflineTransferPaused(:final receivedBytes) =>
              'paused $receivedBytes',
            OfflineTransferCompleted() => 'completed',
            OfflineTransferFailed(:final failure) => 'failed ${failure.name}',
          },
      ];

  /// Quello che il pacchetto lascia a download finito.
  File writePart(int bytes) => File('${target()}.part')
    ..createSync(recursive: true)
    ..writeAsBytesSync(List.filled(bytes, 1));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('wf-background-test');
    temp = Directory('${root.path}/transfers')..createSync();
    downloads = _FakeDownloads(temp);
    events = [];
    probes = [];
    probeResult = const OfflineProbeResult(206,
        totalBytes: _total, lastModified: 'Mon, 01 Jan 2024 00:00:00 GMT');
    transfer = create()..events.listen(events.add);
  });
  tearDown(() async {
    await transfer.dispose();
    await settle();
    await root.delete(recursive: true);
  });

  group('enqueue', () {
    test('prepara il download per il sistema', () async {
      await transfer.enqueue(request(wifiOnly: true));
      final task = downloads.enqueued.single;
      expect(task.taskId, _taskId);
      expect(task.url, 'https://server.example/jellyfin/Items/m1/Download');
      expect(task.headers, {
        'Authorization': 'token-1',
        'If-Range': 'Mon, 01 Jan 2024 00:00:00 GMT',
      });
      expect(task.filename, 'video.mkv.part');
      expect(task.baseDirectory, BaseDirectory.root);
      expect(task.allowPause, isTrue);
      expect(task.priority, 0);
      expect(task.requiresWiFi, isTrue);
      expect(task.displayName, 'Film');
      expect(task.updates, Updates.statusAndProgress);
      expect(task.options!.retryConfig!.resetRetriesOnProgress, isTrue);
    });

    test('la coda segue l\'ordine di arrivo anche nello stesso millisecondo',
        () async {
      for (final name in ['m3', 'm1', 'm2']) {
        await transfer.enqueue(request(name: name));
      }
      final times = [
        for (final task in downloads.enqueued)
          task.creationTime.millisecondsSinceEpoch,
      ];
      expect(times[0], lessThan(times[1]));
      expect(times[1], lessThan(times[2]));
    });

    test('già in coda: non fa nulla', () async {
      await transfer.enqueue(request());
      await transfer.enqueue(request(token: 'token-2'));
      expect(downloads.enqueued, hasLength(1));
      expect(probes, hasLength(1));
    });

    test('due insieme per lo stesso titolo ne avviano uno', () async {
      await Future.wait(
          [transfer.enqueue(request()), transfer.enqueue(request())]);
      expect(downloads.enqueued, hasLength(1));
    });

    test('se il server non risponde decide il sistema', () async {
      probeResult = null;
      await transfer.enqueue(request());
      expect(downloads.enqueued.single.headers, {'Authorization': 'token-1'});
    });

    test('rifiutato dal server: errore subito, niente in coda', () async {
      for (final (status, failure) in [
        (401, 'unauthorized'),
        (403, 'forbidden'),
        (404, 'notFound'),
      ]) {
        events.clear();
        probeResult = OfflineProbeResult(status);
        await transfer.enqueue(request());
        await settle();
        expect(seen(), ['failed $failure']);
      }
      expect(downloads.enqueued, isEmpty);
    });

    test('rifiutato dal sistema: errore', () async {
      downloads.accepts = false;
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['failed unknown']);
    });

    test('il file c\'è già tutto: completo senza rete', () async {
      File(target())
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.filled(_total, 1));
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['completed']);
      expect(probes, isEmpty);
    });

    test('finito ma non ancora rinominato: completo senza rete', () async {
      writePart(_total);
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['completed']);
      expect(File(target()).lengthSync(), _total);
      expect(probes, isEmpty);
    });
  });

  group('ripresa', () {
    late DownloadTask first;
    late File partial;

    setUp(() async {
      await transfer.enqueue(request());
      first = downloads.enqueued.single;
      partial = downloads.addPartial(first, 400);
      await transfer.pause(_id);
      await settle();
      events.clear();
      probes.clear();
    });

    test('dai byte che ci sono, con gli header nuovi', () async {
      // Il file sul server è cambiato: vale la data dei byte già scaricati.
      probeResult = const OfflineProbeResult(206,
          totalBytes: _total, lastModified: 'Tue, 02 Jan 2024 00:00:00 GMT');
      await transfer.enqueue(request(token: 'token-2'));
      expect(downloads.enqueued, hasLength(1));
      final task = downloads.resumed.single;
      expect(task.taskId, first.taskId);
      expect(task.headers, {
        'Authorization': 'token-2',
        'If-Range': 'Mon, 01 Jan 2024 00:00:00 GMT',
      });
      expect(task.creationTime.isAfter(first.creationTime), isTrue);
      expect(probes.single.$2, {'Authorization': 'token-2'});
      expect(partial.lengthSync(), 400);
    });

    test('token rifiutato: i byte restano', () async {
      probeResult = const OfflineProbeResult(401);
      await transfer.enqueue(request(token: 'token-2'));
      await settle();
      expect(seen(), ['failed unauthorized']);
      expect(downloads.resumed, isEmpty);
      expect(partial.lengthSync(), 400);
      expect(downloads.partials, contains(_taskId));
    });

    test('il server dichiara un\'altra dimensione: i byte si tolgono',
        () async {
      probeResult = const OfflineProbeResult(206, totalBytes: _total + 1);
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['failed changed']);
      expect(partial.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
      expect(downloads.partials, isEmpty);
    });

    test('la richiesta ha un\'altra dimensione: si riparte da zero', () async {
      probeResult = const OfflineProbeResult(206, totalBytes: 2000);
      await transfer.enqueue(request(totalBytes: 2000));
      expect(partial.existsSync(), isFalse);
      expect(downloads.resumed, isEmpty);
      expect(downloads.enqueued, hasLength(2));
    });

    test('i byte ci sono già tutti: si chiude senza rete', () async {
      partial = downloads.addPartial(first, _total);
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['completed']);
      expect(File(target()).lengthSync(), _total);
      expect(partial.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
      expect(probes, isEmpty);
    });
  });

  group('eventi', () {
    late DownloadTask task;

    setUp(() async {
      await transfer.enqueue(request());
      task = downloads.enqueued.single;
      downloads.emit(task, TaskStatus.running);
      await settle();
    });

    test('avanzamento in byte, senza i valori che sono stati', () async {
      downloads
        ..progress(task, 0.25)
        ..progress(task, -4)
        ..progress(task, 1);
      await settle();
      expect(seen(), ['started', 'progress 250']);
    });

    test('completo: il file prende il nome vero e non resta nulla', () async {
      final part = writePart(_total);
      downloads.emit(task, TaskStatus.complete);
      await settle();
      expect(seen(), ['started', 'completed']);
      expect(File(target()).lengthSync(), _total);
      expect(part.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
    });

    test('dimensione diversa: mai al suo posto, e si toglie', () async {
      for (final bytes in [_total - 1, _total + 1]) {
        events.clear();
        final part = writePart(bytes);
        downloads.emit(task, TaskStatus.complete);
        await settle();
        expect(seen(), ['failed changed']);
        expect(part.existsSync(), isFalse);
        expect(File(target()).existsSync(), isFalse);
        expect(downloads.saved, isEmpty);
      }
    });

    test('errore con dei byte: restano, e il record serve a ritrovarli',
        () async {
      final partial = downloads.addPartial(task, 400);
      downloads.emit(
          task, TaskStatus.failed, TaskHttpException('no', 401));
      await settle();
      expect(seen(), ['started', 'failed unauthorized']);
      expect(partial.lengthSync(), 400);
      expect(downloads.saved, contains(_taskId));
    });

    test('errore senza byte: non resta il record con il token', () async {
      downloads.emit(task, TaskStatus.notFound);
      await settle();
      expect(seen(), ['started', 'failed notFound']);
      expect(downloads.saved, isEmpty);
    });

    test('416: intero se i byte ci sono tutti, altrimenti cambiato', () async {
      downloads.addPartial(task, _total);
      downloads.emit(
          task, TaskStatus.failed, TaskHttpException('no', 416));
      await settle();
      expect(seen(), ['started', 'completed']);

      events.clear();
      File(target()).deleteSync();
      final partial = downloads.addPartial(task, 900);
      downloads.emit(
          task, TaskStatus.failed, TaskHttpException('no', 416));
      await settle();
      expect(seen(), ['failed changed']);
      expect(partial.existsSync(), isFalse);
    });

    test('annullato dalla notifica: in pausa senza byte, record tolto',
        () async {
      downloads.emit(task, TaskStatus.canceled);
      await settle();
      expect(seen(), ['started', 'paused 0']);
      expect(downloads.saved, isEmpty);
    });

    test('il pacchetto spezza un download lungo: non è una pausa', () async {
      downloads.addPartial(task, 400);
      downloads.emit(task, TaskStatus.paused);
      await settle();
      await downloads.resume(task);
      await settle(100);
      expect(seen(), ['started']);
    });

    test('pausa dalla notifica: arriva dopo la conferma', () async {
      downloads.addPartial(task, 400);
      downloads.emit(task, TaskStatus.paused);
      await settle(120);
      expect(seen(), ['started', 'paused 400']);
    });

    test('nei log né indirizzi né token', () async {
      final lines = <String>[];
      Logger.root.level = Level.ALL;
      final subscription = Logger.root.onRecord
          .listen((record) => lines.add('$record ${record.error}'));
      addTearDown(() {
        subscription.cancel();
        Logger.root.level = Level.INFO;
      });
      downloads.emit(
          task,
          TaskStatus.failed,
          TaskHttpException(
              'https://server.example/Items/m1/Download token-1', 500));
      await settle();
      expect(lines, isNotEmpty);
      expect(lines.join(), isNot(contains('server.example')));
      expect(lines.join(), isNot(contains('token-1')));
    });
  });

  group('pause', () {
    late DownloadTask task;

    setUp(() async {
      await transfer.enqueue(request());
      task = downloads.enqueued.single;
      await settle();
    });

    test('in attesa del suo turno', () async {
      await transfer.pause(_id);
      await settle();
      expect(seen(), ['paused 0']);
      expect(downloads.cancelled, isEmpty);
    });

    test('in corso, anche se il sistema ci mette un po\'', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running);
      await settle();
      await transfer.pause(_id);
      // Più di `pauseWaiting`: in corso non si stacca, perché il pacchetto
      // cancellerebbe i byte che sta scrivendo.
      await settle(120);
      expect(seen(), ['started']);
      expect(downloads.cancelled, isEmpty);
      downloads
        ..addPartial(task, 400)
        ..emit(task, TaskStatus.paused);
      await settle();
      expect(seen(), ['started', 'paused 400']);
    });

    test('non ancora partito: si stacca dal sistema e i byte restano',
        () async {
      downloads.pauseMode = _PauseMode.silent;
      final partial = downloads.addPartial(task, 400);
      await transfer.pause(_id);
      await settle(150);
      expect(seen(), ['paused 400']);
      expect(downloads.active, isEmpty);
      expect(partial.lengthSync(), 400);
      expect(downloads.saved[_taskId]!.status, TaskStatus.paused);

      await transfer.enqueue(request(token: 'token-2'));
      expect(downloads.resumed.single.headers['Authorization'], 'token-2');
    });

    test('tra un tentativo e l\'altro: i byte restano', () async {
      downloads.pauseMode = _PauseMode.refused;
      final partial = downloads.addPartial(task, 400);
      await transfer.pause(_id);
      await settle();
      expect(seen(), ['paused 400']);
      expect(downloads.active, isEmpty);
      expect(partial.lengthSync(), 400);
    });

    test('fermato prima dei primi byte: il pacchetto riproverebbe', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running);
      await settle();
      await transfer.pause(_id);
      downloads.emit(task, TaskStatus.waitingToRetry);
      await settle();
      expect(seen(), ['started', 'paused 0']);
      expect(downloads.active, isEmpty);
      expect(downloads.saved, isEmpty);
    });

    test('finisce con un errore: è comunque una pausa', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running);
      await settle();
      await transfer.pause(_id);
      downloads.emit(
          task, TaskStatus.failed, TaskResumeException('cannot resume'));
      await settle();
      expect(seen(), ['started', 'paused 0']);
    });

    test('finito mentre si metteva in pausa: completo, una volta sola',
        () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running);
      await settle();
      await transfer.pause(_id);
      writePart(_total);
      downloads.emit(task, TaskStatus.complete);
      await settle();
      expect(seen(), ['started', 'completed']);
    });

    test('di un download sconosciuto', () async {
      await transfer.pause('u1/altro');
      await settle();
      expect(seen(), ['paused 0']);
    });
  });

  group('cancel', () {
    test('in corso: niente byte, record o eventi', () async {
      await transfer.enqueue(request());
      final partial = downloads.addPartial(downloads.enqueued.single, 400);
      await settle();
      await transfer.cancel(_id, targetPath: target());
      await settle();
      expect(seen(), isEmpty);
      expect(downloads.active, isEmpty);
      expect(downloads.saved, isEmpty);
      expect(partial.existsSync(), isFalse);
    });

    test('fermo da un errore: il sistema non lo conosce più', () async {
      await transfer.enqueue(request());
      final task = downloads.enqueued.single;
      final partial = downloads.addPartial(task, 400);
      final part = writePart(10);
      downloads.emit(task, TaskStatus.failed, TaskConnectionException('x'));
      await settle();
      events.clear();
      await transfer.cancel(_id, targetPath: target());
      await settle();
      expect(seen(), isEmpty);
      expect(partial.existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
      expect(downloads.partials, isEmpty);
    });

    test('durante una pausa che non arriva', () async {
      await transfer.enqueue(request());
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(downloads.enqueued.single, TaskStatus.running);
      await settle();
      events.clear();
      await transfer.pause(_id);
      await transfer.cancel(_id, targetPath: target());
      await settle();
      expect(seen(), isEmpty);
      expect(downloads.active, isEmpty);
    });

    test('finito proprio mentre lo si annulla: nessun evento', () async {
      await transfer.enqueue(request());
      final task = downloads.enqueued.single;
      await settle();
      final part = writePart(_total);
      downloads.emit(task, TaskStatus.complete);
      await transfer.cancel(_id, targetPath: target());
      await settle();
      // Se arriva prima la fine il titolo è completo, mai "cambiato".
      expect(seen(), anyOf(isEmpty, ['completed']));
      expect(part.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
    });

    test('un file fuori dalla cartella dei parziali non si tocca', () async {
      final outside = File('${root.path}/entry.json')..writeAsStringSync('{}');
      await transfer.enqueue(request());
      final task = downloads.enqueued.single;
      downloads.emit(task, TaskStatus.failed, TaskConnectionException('x'));
      downloads.partials[_taskId] = ResumeData(task, outside.path, 2);
      await settle();
      await transfer.cancel(_id, targetPath: target());
      expect(outside.existsSync(), isTrue);
    });
  });

  group('restore', () {
    late DownloadTask task;

    /// Un'app nuova con il sistema com'è rimasto.
    Future<Set<String>> restart() async {
      await transfer.dispose();
      events.clear();
      transfer = create()..events.listen(events.add);
      return transfer.restore();
    }

    setUp(() async {
      await transfer.enqueue(request());
      task = downloads.enqueued.single;
      await settle();
    });

    test('restituisce gli attivi, con gli id dell\'app', () async {
      await transfer.enqueue(request(name: 'm2'));
      await transfer.pause('u1/m2');
      await settle();
      expect(await restart(), {_id});
      expect(downloads.enqueued, hasLength(2));
    });

    test('finito ad app chiusa', () async {
      writePart(_total);
      downloads
        ..active.clear()
        ..missed.add(TaskStatusUpdate(task, TaskStatus.complete));
      expect(await restart(), isEmpty);
      await settle();
      expect(seen(), ['completed']);
      expect(File(target()).lengthSync(), _total);
      expect(downloads.saved, isEmpty);
    });

    test('finito, ma l\'app si è fermata prima di rinominarlo', () async {
      writePart(_total);
      downloads
        ..active.clear()
        ..saved[_taskId] = TaskRecord(task, TaskStatus.complete, 1, _total);
      expect(await restart(), isEmpty);
      await settle();
      expect(seen(), ['completed']);
    });

    test('fermato dal sistema: riparte dai byte che ci sono', () async {
      downloads
        ..addPartial(task, 400)
        ..active.clear();
      expect(await restart(), {_id});
      expect(downloads.resumed.single.creationTime, task.creationTime);
    });

    test('fermato dal sistema prima dei primi byte: riparte', () async {
      downloads.active.clear();
      expect(await restart(), {_id});
      expect(downloads.enqueued, hasLength(2));
    });

    test('il sistema lo toglie poco dopo l\'avvio: riparte lo stesso',
        () async {
      expect(await restart(), {_id});
      downloads.active.clear();
      await settle(150);
      expect(downloads.enqueued, hasLength(2));
    });

    test('quello in pausa resta fermo', () async {
      downloads.addPartial(task, 400);
      await transfer.pause(_id);
      await settle();
      expect(await restart(), isEmpty);
      await settle(150);
      expect(downloads.resumed, isEmpty);
      expect(downloads.saved, contains(_taskId));
    });

    test('toglie i parziali di nessuno, ma non quelli in uso o recenti',
        () async {
      final used = downloads.addPartial(task, 400);
      final old = File('${temp.path}/old')..writeAsStringSync('x');
      final recent = File('${temp.path}/recent')..writeAsStringSync('x');
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      used.setLastModifiedSync(yesterday);
      old.setLastModifiedSync(yesterday);
      await restart();
      expect(used.existsSync(), isTrue);
      expect(old.existsSync(), isFalse);
      expect(recent.existsSync(), isTrue);
    });
  });

  test('dispose non ferma i download del sistema', () async {
    await transfer.enqueue(request());
    await transfer.dispose();
    expect(downloads.stopped, isTrue);
    expect(downloads.active, contains(_taskId));
    expect(downloads.cancelled, isEmpty);
  });

  test('gli errori del pacchetto', () {
    OfflineFailure disk(String text) =>
        offlineFailureFrom(TaskFileSystemException(text));
    expect(offlineFailureFrom(TaskHttpException('', 403)),
        OfflineFailure.forbidden);
    expect(offlineFailureFrom(TaskHttpException('', 503)),
        OfflineFailure.network);
    expect(offlineFailureFrom(TaskConnectionException('')),
        OfflineFailure.network);
    expect(disk('Insufficient space to store the file to be downloaded'),
        OfflineFailure.noSpace);
    expect(
        disk('java.io.IOException: write failed: ENOSPC (No space left on '
            'device)'),
        OfflineFailure.noSpace);
    expect(disk('java.net.UnknownHostException: Unable to resolve host'),
        OfflineFailure.network);
    expect(disk('java.net.ProtocolException: unexpected end of stream'),
        OfflineFailure.network);
    expect(disk('java.io.FileNotFoundException: open failed: EACCES'),
        OfflineFailure.unknown);
    expect(offlineFailureFrom(TaskException('Task was stopped by the system')),
        OfflineFailure.network);
    expect(offlineFailureFrom(null), OfflineFailure.unknown);
  });

  group('probeOfflineFile', () {
    late HttpServer server;
    late void Function(HttpRequest request) answer;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) => answer(request));
    });
    tearDown(() => server.close(force: true));

    Uri url() => Uri.parse('http://127.0.0.1:${server.port}/Items/m1/Download');

    test('un byte solo: stato, dimensione e data', () async {
      String? range;
      String? token;
      answer = (request) {
        range = request.headers.value('range');
        token = request.headers.value('authorization');
        request.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes 0-0/5000000000')
          ..headers.set('last-modified', 'Mon, 01 Jan 2024 00:00:00 GMT')
          ..write('x')
          ..close();
      };
      final result =
          await probeOfflineFile(url(), {'Authorization': 'token-1'});
      expect(range, 'bytes=0-0');
      expect(token, 'token-1');
      expect(result!.statusCode, 206);
      expect(result.totalBytes, 5000000000);
      expect(result.lastModified, 'Mon, 01 Jan 2024 00:00:00 GMT');
    });

    test('rifiuto', () async {
      answer = (request) => request.response
        ..statusCode = 401
        ..close();
      final result = await probeOfflineFile(url(), {});
      expect(result!.statusCode, 401);
      expect(result.totalBytes, isNull);
    });

    test('server spento', () async {
      final address = url();
      await server.close(force: true);
      expect(await probeOfflineFile(address, {}), isNull);
    });
  });
}
