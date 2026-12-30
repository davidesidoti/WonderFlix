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
  int permissionRequests = 0;

  @override
  Future<void> requestNotifications() async => permissionRequests++;

  final running = <String, DownloadTask>{};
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

  /// Le chiamate a `hold`, con chi era attivo.
  final holds = <(bool, Set<String>)>[];
  void Function(TaskStatusUpdate)? _onStatus;
  void Function(TaskProgressUpdate)? _onProgress;

  void emit(Task task, TaskStatus status, [TaskException? exception]) {
    saved[task.taskId] =
        TaskRecord(task as DownloadTask, status, 0, _total, exception);
    if (status.isFinalState) running.remove(task.taskId);
    if (status == TaskStatus.paused) {
      running.remove(task.taskId);
      paused.add(task.taskId);
    }
    _onStatus?.call(TaskStatusUpdate(task, status, exception));
  }

  void progress(Task task, double value) =>
      _onProgress!(TaskProgressUpdate(task, value, _total));

  /// Il file che il sistema sta scrivendo, di cui non ha ancora detto nulla.
  File writeTemp(DownloadTask task, int bytes) =>
      File('${temp.path}/${task.taskId}')
        ..writeAsBytesSync(List.filled(bytes, 1));

  /// Un file parziale di [bytes] byte, noto al sistema.
  File addPartial(DownloadTask task, int bytes) {
    final file = writeTemp(task, bytes);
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
  Future<Map<String, DownloadTask>> active() async => {...running};

  @override
  Future<void> hold(bool held) async =>
      holds.add((held, running.keys.toSet()));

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
    running[task.taskId] = task;
    emit(task, TaskStatus.enqueued);
    return true;
  }

  @override
  Future<bool> resume(DownloadTask task) async {
    if (!partials.containsKey(task.taskId) ||
        running.containsKey(task.taskId)) {
      return false;
    }
    resumed.add(task);
    paused.remove(task.taskId);
    running[task.taskId] = task;
    emit(task, TaskStatus.enqueued);
    return true;
  }

  @override
  Future<bool> pause(String taskId) async {
    switch (pauseMode) {
      case _PauseMode.now:
        emit(running[taskId]!, TaskStatus.paused);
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
    final task = running.remove(taskId) ??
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
        unsureBytes: 100,
      );

  /// Lascia finire eventi e file.
  Future<void> settle([int milliseconds = 30]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  List<String> seen() => [
        for (final event in events)
          switch (event) {
            OfflineTransferQueued() => 'queued',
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
      await transfer.enqueue(request());
      await settle();
      expect(downloads.enqueued, hasLength(1));
      expect(probes, hasLength(1));
      expect(seen(), ['queued']);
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
      for (final (result, failure) in const [
        (OfflineProbeResult(401), 'unauthorized'),
        (OfflineProbeResult(403), 'forbidden'),
        (OfflineProbeResult(404), 'notFound'),
        (OfflineProbeResult(200, totalBytes: 321), 'network'),
      ]) {
        events.clear();
        probeResult = result;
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
      expect(seen(), ['queued', 'failed unknown']);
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

    test('la pagina di una rete da sbloccare: i byte restano', () async {
      for (final page in const [
        OfflineProbeResult(200,
            totalBytes: 321,
            lastModified: 'Tue, 02 Jan 2024 00:00:00 GMT',
            contentType: 'text/html; charset=utf-8'),
        OfflineProbeResult(200, totalBytes: 321),
        OfflineProbeResult(200),
      ]) {
        events.clear();
        probeResult = page;
        await transfer.enqueue(request());
        await settle();
        expect(seen(), ['failed network']);
        expect(partial.lengthSync(), 400);
        expect(downloads.partials, contains(_taskId));
      }
    });

    test('un server senza Range, con un file diverso: cambiato', () async {
      probeResult = const OfflineProbeResult(200,
          totalBytes: 2000,
          lastModified: 'Tue, 02 Jan 2024 00:00:00 GMT',
          contentType: 'video/x-matroska');
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['failed changed']);
      expect(partial.existsSync(), isFalse);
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

  group('nuovo accesso', () {
    late DownloadTask first;

    setUp(() async {
      await transfer.enqueue(request());
      first = downloads.enqueued.single;
      await settle();
      events.clear();
      probes.clear();
    });

    void expectSwapped(DownloadTask task) {
      expect(task.headers, {
        'Authorization': 'token-2',
        'If-Range': 'Mon, 01 Jan 2024 00:00:00 GMT',
      });
      expect(task.creationTime, first.creationTime, reason: 'stesso posto');
      expect(downloads.running[_taskId], same(task));
      // La coda è rimasta ferma finché non è tornato al suo posto.
      expect(downloads.holds.first.$1, isTrue);
      expect(downloads.holds.last.$1, isFalse);
      expect(downloads.holds.last.$2, contains(_taskId));
      expect(probes, isEmpty);
    }

    test('in attesa: header nuovi, stesso posto, nessun evento', () async {
      await transfer.enqueue(request(token: 'token-2'));
      await settle();
      expectSwapped(downloads.enqueued.last);
      expect(seen(), isEmpty);
    });

    test('in attesa con dei byte: restano', () async {
      final partial = downloads.addPartial(first, 400);
      await transfer.enqueue(request(token: 'token-2'));
      await settle();
      expectSwapped(downloads.resumed.single);
      expect(downloads.partials[_taskId]!.requiredStartByte, 400);
      expect(partial.lengthSync(), 400);
      expect(seen(), isEmpty);
    });

    test('in corso: si ferma e riparte dai suoi byte', () async {
      downloads.emit(first, TaskStatus.running);
      final partial = downloads.addPartial(first, 400);
      await settle();
      await transfer.enqueue(request(token: 'token-2'));
      await settle();
      expectSwapped(downloads.resumed.single);
      expect(partial.lengthSync(), 400);
      expect(seen(), ['started']);
    });

    test('tra un tentativo e l\'altro, anche se intanto dà 401', () async {
      downloads
        ..addPartial(first, 400)
        ..emit(first, TaskStatus.waitingToRetry);
      await transfer.enqueue(request(token: 'token-2'));
      await settle();
      expectSwapped(downloads.resumed.single);
      expect(seen(), isEmpty);
    });

    test('una pausa intanto vince', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(first, TaskStatus.running)
        ..addPartial(first, 400);
      await settle();
      unawaited(transfer.enqueue(request(token: 'token-2')));
      await settle();
      unawaited(transfer.pause(_id));
      await settle();
      downloads.emit(first, TaskStatus.paused);
      await settle();
      expect(seen(), ['started', 'paused 400']);
      expect(downloads.running, isEmpty);
      expect(downloads.holds.last.$1, isFalse);
    });

    test('finito proprio allora: completo', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(first, TaskStatus.running);
      await settle();
      unawaited(transfer.enqueue(request(token: 'token-2')));
      await settle();
      writePart(_total);
      downloads.emit(first, TaskStatus.complete);
      await settle();
      expect(seen(), ['started', 'completed']);
      expect(downloads.holds.last.$1, isFalse);
    });
  });

  group('vale l\'ultima richiesta', () {
    late DownloadTask task;

    setUp(() async {
      await transfer.enqueue(request());
      task = downloads.enqueued.single;
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running)
        ..addPartial(task, 400);
      await settle();
      events.clear();
    });

    test('pausa e ripresa: in coda, dopo l\'evento della pausa', () async {
      await transfer.pause(_id);
      unawaited(transfer.enqueue(request()));
      await settle();
      expect(seen(), isEmpty);
      downloads.emit(task, TaskStatus.paused);
      await settle();
      expect(seen(), ['paused 400', 'queued']);
      expect(downloads.running, contains(_taskId));
    });

    test('pausa, ripresa, pausa: resta fermo', () async {
      await transfer.pause(_id);
      unawaited(transfer.enqueue(request()));
      await settle();
      unawaited(transfer.pause(_id));
      await settle();
      downloads.emit(task, TaskStatus.paused);
      await settle(200);
      expect(seen().toSet(), {'paused 400'});
      expect(downloads.resumed, isEmpty);
      expect(downloads.running, isEmpty);
    });

    test('annullato durante il controllo del server: non parte', () async {
      final gate = Completer<void>();
      final second = BackgroundOfflineTransfer(
        tempDirectory: temp.path,
        texts: transfer.texts,
        downloads: downloads,
        probe: (_, _) async {
          await gate.future;
          return probeResult;
        },
      );
      addTearDown(second.dispose);
      second.events.listen(events.add);
      unawaited(second.enqueue(request(name: 'm2')));
      await settle();
      final cancelled = second.cancel('u1/m2', targetPath: target('m2'));
      gate.complete();
      await cancelled;
      await settle();
      expect(downloads.enqueued, hasLength(1));
      expect(seen(), isEmpty);
    });

    test('annullato e riaggiunto: riparte da zero', () async {
      unawaited(transfer.cancel(_id, targetPath: target()));
      await transfer.enqueue(request());
      await settle();
      expect(seen(), ['queued']);
      expect(downloads.enqueued, hasLength(2));
      expect(downloads.resumed, isEmpty);
    });
  });

  group('eventi', () {
    late DownloadTask task;

    setUp(() async {
      await transfer.enqueue(request());
      task = downloads.enqueued.single;
      await settle();
      events.clear();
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
      events.clear();
      downloads.cancelled.clear();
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
      expect(downloads.running, isEmpty);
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
      expect(downloads.running, isEmpty);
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
      expect(downloads.running, isEmpty);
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
      events.clear();
      await transfer.cancel(_id, targetPath: target());
      await settle();
      expect(seen(), isEmpty);
      expect(downloads.running, isEmpty);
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
      expect(downloads.running, isEmpty);
    });

    test('finito proprio mentre lo si annulla: nessun evento', () async {
      await transfer.enqueue(request());
      final task = downloads.enqueued.single;
      await settle();
      events.clear();
      final part = writePart(_total);
      downloads.emit(task, TaskStatus.complete);
      await transfer.cancel(_id, targetPath: target());
      await settle();
      // Se arriva prima la fine il titolo è completo, mai "cambiato".
      expect(seen(), anyOf(isEmpty, ['completed']));
      expect(part.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
    });

    test('senza sapere dov\'era', () async {
      await transfer.enqueue(request());
      final part = writePart(10);
      await transfer.cancel(_id, targetPath: null);
      expect(part.existsSync(), isFalse);
      expect(downloads.saved, isEmpty);
      await transfer.cancel('u1/altro', targetPath: null);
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
        ..running.clear()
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
        ..running.clear()
        ..saved[_taskId] = TaskRecord(task, TaskStatus.complete, 1, _total);
      expect(await restart(), isEmpty);
      await settle();
      expect(seen(), ['completed']);
    });

    test('fermato dal sistema: riparte dai byte che ci sono', () async {
      downloads
        ..addPartial(task, 400)
        ..running.clear();
      expect(await restart(), {_id});
      expect(downloads.resumed.single.creationTime, task.creationTime);
    });

    test('fermato dal sistema prima dei primi byte: riparte', () async {
      downloads.running.clear();
      expect(await restart(), {_id});
      expect(downloads.enqueued, hasLength(2));
    });

    test('il sistema lo toglie poco dopo l\'avvio: riparte lo stesso',
        () async {
      expect(await restart(), {_id});
      downloads.running.clear();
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

    test('pausa dalla notifica ad app chiusa: arriva prima della fine',
        () async {
      downloads
        ..addPartial(task, 400)
        ..running.clear()
        ..missed.add(TaskStatusUpdate(task, TaskStatus.paused));
      expect(await restart(), isEmpty);
      await settle(0);
      expect(seen(), ['paused 400']);
      await settle(200);
      expect(seen(), ['paused 400']);
      expect(downloads.resumed, isEmpty);
    });

    test('il pacchetto spezzava un download: non è una pausa', () async {
      downloads
        ..addPartial(task, 400)
        ..missed.add(TaskStatusUpdate(task, TaskStatus.paused));
      final restored = restart();
      await settle(20);
      // Dopo un secondo lo rimette in coda.
      downloads.running[_taskId] = task;
      downloads.emit(task, TaskStatus.enqueued);
      expect(await restored, {_id});
      expect(seen(), isEmpty);
    });

    test('app chiusa di colpo: riprende poco prima della fine del file',
        () async {
      downloads.emit(task, TaskStatus.running);
      final file = downloads.writeTemp(task, 400);
      downloads.running.clear();
      expect(await restart(), {_id});
      final resumed = downloads.resumed.single;
      expect(resumed.headers['If-Range'], 'Mon, 01 Jan 2024 00:00:00 GMT');
      expect(resumed.creationTime, task.creationTime);
      expect(downloads.partials[_taskId]!.requiredStartByte, 300);
      expect(File(downloads.partials[_taskId]!.tempFilepath).absolute.uri,
          file.absolute.uri);
      expect(file.lengthSync(), 300);
    });

    test('app chiusa di colpo dopo una ripresa: conta il file, non la pausa',
        () async {
      downloads.addPartial(task, 150);
      downloads.writeTemp(task, 900);
      downloads.running.clear();
      await restart();
      expect(downloads.partials[_taskId]!.requiredStartByte, 800);
    });

    test('dopo la chiusura, una pausa prima che riparta tiene i byte',
        () async {
      final file = downloads.writeTemp(task, 400);
      await restart();
      downloads.pauseMode = _PauseMode.silent;
      await transfer.pause(_id);
      await settle(150);
      expect(seen(), ['paused 300']);
      expect(file.lengthSync(), 300);
      expect(downloads.partials[_taskId]!.requiredStartByte, 300);
    });

    test('la pausa chiesta prima della chiusura vale ancora', () async {
      downloads
        ..pauseMode = _PauseMode.silent
        ..emit(task, TaskStatus.running);
      await settle();
      await transfer.pause(_id);
      downloads.pauseMode = _PauseMode.now;
      await restart();
      await settle();
      expect(downloads.running, isEmpty);
      expect(seen(), ['paused 0']);
    });

    test('byte di cui non si sa la versione: si cancellano', () async {
      final orphan = File('${temp.path}/u1%2Fm2')
        ..writeAsBytesSync(List.filled(500, 1));
      await transfer.enqueue(request(name: 'm2'));
      expect(orphan.existsSync(), isFalse);
      expect(downloads.resumed, isEmpty);
    });

    test('i file di nessun download si tolgono subito', () async {
      final used = downloads.writeTemp(task, 400);
      final orphan = File('${temp.path}/u1%2Fm9')..writeAsStringSync('x');
      final random = File('${temp.path}/com.bbflight.background_downloader12')
        ..writeAsStringSync('x');
      await restart();
      expect(used.existsSync(), isTrue);
      expect(orphan.existsSync(), isFalse);
      expect(random.existsSync(), isFalse);
    });
  });

  test('dispose non ferma i download del sistema', () async {
    await transfer.enqueue(request());
    await transfer.dispose();
    expect(downloads.stopped, isTrue);
    expect(downloads.running, contains(_taskId));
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
    // Quelli di DownloadGuard.kt.
    expect(disk('java.io.IOException: wonderflix: changed'),
        OfflineFailure.changed);
    expect(disk('java.io.IOException: wonderflix: notFound'),
        OfflineFailure.notFound);
    expect(disk('java.io.IOException: wonderflix: network'),
        OfflineFailure.network);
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
