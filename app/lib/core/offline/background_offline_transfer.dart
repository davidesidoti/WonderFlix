import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:logging/logging.dart';

import 'offline_models.dart';
import 'offline_transfer.dart';

final _log = Logger('offline');

/// Testi delle notifiche di sistema, già nella lingua dell'app. Il titolo è
/// quello del download; accanto a [running] va la percentuale.
class OfflineNotificationTexts {
  const OfflineNotificationTexts({
    required this.running,
    required this.paused,
    required this.complete,
    required this.error,
  });

  final String running;
  final String paused;
  final String complete;
  final String error;
}

/// Quello che il server dice di un file, senza scaricarlo.
class OfflineProbeResult {
  const OfflineProbeResult(this.statusCode, {this.totalBytes, this.lastModified});

  final int statusCode;
  final int? totalBytes;

  /// L'header `Last-Modified`, com'è.
  final String? lastModified;
}

/// Chiede al server un solo byte del file. `null` se non risponde.
typedef OfflineProbe = Future<OfflineProbeResult?> Function(
    Uri url, Map<String, String> headers);

/// La parte di `background_downloader` che serve qui: nei test è finta.
/// Gli id sono quelli dei `Task`.
abstract class BackgroundDownloads {
  /// Da chiamare prima del resto. Le funzioni ricevono ogni evento, anche
  /// quelli rimasti da consegnare ([deliverMissed]).
  Future<void> start({
    required String tempDirectory,
    required OfflineNotificationTexts texts,
    required void Function(TaskStatusUpdate update) onStatus,
    required void Function(TaskProgressUpdate update) onProgress,
  });

  /// Consegna gli eventi arrivati ad app chiusa.
  Future<void> deliverMissed();

  /// In coda, in corso o in attesa di un nuovo tentativo; non quelli in pausa.
  Future<Set<String>> activeIds();

  /// Tutti i download non finiti di cui si sa qualcosa.
  Future<List<TaskRecord>> records();
  Future<void> saveRecord(TaskRecord record);
  Future<void> removeRecord(String taskId);

  Future<bool> enqueue(DownloadTask task);

  /// Riparte da [partial], ma con l'indirizzo e gli header di [task].
  Future<bool> resume(DownloadTask task);

  /// `false` se il sistema non può metterlo in pausa ora, per esempio tra un
  /// tentativo e l'altro.
  Future<bool> pause(String taskId);

  /// `false` se il sistema non lo conosce (e allora non manda eventi).
  Future<bool> cancel(String taskId);

  /// I byte già scaricati di un download fermo.
  Future<ResumeData?> partial(String taskId);
  Future<void> savePartial(ResumeData partial);

  /// Dimentica dove sono i byte, senza toccare il file.
  Future<void> forgetPartial(String taskId);

  /// Smette di ricevere eventi; i download del sistema vanno avanti.
  Future<void> stop();
}

/// Download dei video su Android: la coda è quella nativa di
/// `background_downloader`, un file alla volta, e va avanti ad app chiusa.
///
/// Il pacchetto lascia il file finito in `<targetPath>.part`; il nome vero lo
/// prende qui, solo se la dimensione è esatta. I byte parziali stanno in
/// [tempDirectory], mai nella cache: il sistema la svuota quando vuole.
///
/// Gli header, quindi il token, restano nel database del pacchetto (spazio
/// privato dell'app, spec §6) finché il download non finisce o si annulla.
class BackgroundOfflineTransfer implements OfflineTransfer {
  BackgroundOfflineTransfer({
    required this.tempDirectory,
    required this.texts,
    BackgroundDownloads? downloads,
    OfflineProbe probe = probeOfflineFile,
    this.timings = const OfflineTransferTimings(),
  })  : _downloads = downloads ?? PackageBackgroundDownloads(),
        _probe = probe;

  /// Sullo stesso disco dei file finiti: così l'ultimo passo è rinominare.
  final String tempDirectory;
  final OfflineNotificationTexts texts;
  final OfflineTransferTimings timings;
  final BackgroundDownloads _downloads;
  final OfflineProbe _probe;

  final _events = StreamController<OfflineTransferEvent>.broadcast();
  Future<void>? _started;
  bool _disposed = false;

  /// Un comando alla volta per download.
  final _commands = <String, Future<void>>{};

  /// Gli eventi del sistema si trattano uno alla volta, in ordine.
  Future<void> _handled = Future.value();

  /// Ultimo stato visto di ogni download.
  final _status = <String, TaskStatus>{};
  final _pauses = <String, _Pause>{};

  /// Annullati da qui: il loro evento `canceled` non è dell'utente.
  final _cancels = <String, Completer<void>>{};
  final _timers = <String, Timer>{};
  Timer? _lateCheck;
  DateTime _lastCreation = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  Stream<OfflineTransferEvent> get events => _events.stream;

  Future<void> _start() => _started ??= () async {
        try {
          await Directory(tempDirectory).create(recursive: true);
          await _downloads.start(
            tempDirectory: tempDirectory,
            texts: texts,
            onStatus: _receive,
            onProgress: _onProgress,
          );
        } on Object {
          // La prossima chiamata riprova.
          _started = null;
          rethrow;
        }
      }();

  @override
  Future<Set<String>> restore() async {
    await _start();
    await _downloads.deliverMissed();
    await _drain();
    final active = await _recoverKilled();
    await _deleteOrphans();
    // All'avvio il pacchetto toglie per conto suo i download interrotti dal
    // sistema, e può farlo dopo il controllo qui sopra: se ne fa un altro.
    if (!_disposed) {
      _lateCheck = Timer(timings.lateCheck, () => unawaited(_recoverLate()));
    }
    return {for (final taskId in active) _idOf(taskId)};
  }

  Future<void> _recoverLate() async {
    try {
      await _recoverKilled();
    } on Object catch (error) {
      _log.warning('controllo dei download non riuscito: ${error.runtimeType}');
    }
  }

  /// Rimette in coda i download che dovrebbero essere attivi ma che il sistema
  /// non ha più, chiude quelli finiti e restituisce gli attivi.
  Future<Set<String>> _recoverKilled() async {
    final active = {...await _downloads.activeIds()};
    for (final record in await _downloads.records()) {
      final task = record.task;
      final taskId = record.taskId;
      if (task is! DownloadTask) continue;
      if (active.contains(taskId)) {
        _status.putIfAbsent(taskId, () => record.status);
        continue;
      }
      switch (record.status) {
        case TaskStatus.enqueued:
        case TaskStatus.running:
        case TaskStatus.waitingToRetry:
          await _exclusive(taskId, () async {
            // Nel frattempo l'utente può averlo fermato, o può essere finito.
            if (_pauses.containsKey(taskId)) return;
            if ((await _downloads.activeIds()).contains(taskId)) {
              active.add(taskId);
              return;
            }
            final current = (await _downloads.records())
                .where((other) => other.taskId == taskId)
                .firstOrNull;
            if (current == null || current.status != record.status) return;
            final partial = await _downloads.partial(taskId);
            final again = task.copyWith(retriesRemaining: task.retries);
            final accepted = partial == null
                ? await _downloads.enqueue(again)
                : await _downloads.resume(again);
            if (accepted) {
              active.add(taskId);
            } else {
              _emit(OfflineTransferPaused(
                  _idOf(taskId), partial?.requiredStartByte ?? 0));
            }
          });
        case TaskStatus.complete:
          await _handle(() => _finish(task));
        case TaskStatus.paused:
          break;
        case TaskStatus.canceled:
        case TaskStatus.failed:
        case TaskStatus.notFound:
          if (await _downloads.partial(taskId) == null) {
            await _downloads.removeRecord(taskId);
          }
      }
    }
    return active;
  }

  /// File parziali che nessun download userà più: restano se il sistema chiude
  /// l'app a metà. Quello in corso si scrive di continuo, quindi è recente.
  Future<void> _deleteOrphans() async {
    try {
      final used = <String>{};
      for (final taskId in {
        ...await _downloads.activeIds(),
        for (final record in await _downloads.records()) record.taskId,
      }) {
        final partial = await _downloads.partial(taskId);
        if (partial != null) used.add(_fileName(partial.tempFilepath));
      }
      final limit = DateTime.now().subtract(timings.orphanAge);
      await for (final file
          in Directory(tempDirectory).list(followLinks: false)) {
        if (file is! File || used.contains(_fileName(file.path))) continue;
        if ((await file.lastModified()).isBefore(limit)) await file.delete();
      }
    } on FileSystemException {
      // Si riprova al prossimo avvio.
    }
  }

  @override
  Future<void> enqueue(OfflineTransferRequest request) async {
    await _start();
    final taskId = _taskIdOf(request.id);
    // Una pausa ancora in corso va finita: poi si riprende da lì.
    await _pauses[taskId]?.done.future;
    await _exclusive(taskId, () => _enqueue(taskId, request));
  }

  Future<void> _enqueue(String taskId, OfflineTransferRequest request) async {
    if (await _isActive(taskId)) return;
    if (await _fileLength(request.targetPath) == request.totalBytes) {
      await _purge(taskId, request.targetPath);
      return _emit(OfflineTransferCompleted(request.id));
    }
    // Finito ad app chiusa, ma l'app si è fermata prima di rinominarlo.
    if (await _promote(
        taskId, _partPath(request.targetPath), request.targetPath,
        totalBytes: request.totalBytes)) {
      return _emit(OfflineTransferCompleted(request.id));
    }

    var partial = await _downloads.partial(taskId);
    if (partial != null) {
      final expected = _TaskInfo.of(partial.task)?.totalBytes;
      // Il server ora dichiara un'altra dimensione: i byte sono di un altro
      // file.
      if (expected != request.totalBytes ||
          partial.requiredStartByte > request.totalBytes) {
        await _purge(taskId, request.targetPath);
        partial = null;
      } else if (partial.requiredStartByte == request.totalBytes) {
        // C'è già tutto: con `Range` il server risponderebbe 416.
        if (await _promote(taskId, partial.tempFilepath, request.targetPath,
            totalBytes: request.totalBytes)) {
          return _emit(OfflineTransferCompleted(request.id));
        }
        await _purge(taskId, request.targetPath);
        partial = null;
      }
    }

    // Un rifiuto si vede subito, invece che dopo tutti i tentativi del
    // sistema. Se il server non risponde decide il sistema, che aspetta la rete.
    final probe = await _probe(request.url, request.headers);
    if (_disposed) return;
    if (probe != null) {
      final failure = switch (probe.statusCode) {
        401 || 403 || 404 => offlineFailureFromStatus(probe.statusCode),
        _ when (probe.totalBytes ?? request.totalBytes) != request.totalBytes =>
          OfflineFailure.changed,
        _ => null,
      };
      if (failure != null) {
        if (failure == OfflineFailure.changed) {
          await _purge(taskId, request.targetPath);
        }
        return _emit(OfflineTransferFailed(request.id, failure));
      }
    }

    // Jellyfin non manda ETag: `If-Range` con la data della versione da cui
    // vengono i byte fa rispondere 200, da zero, se il file è cambiato. Senza
    // `Range` (primo avvio) il server lo ignora.
    final resuming = partial != null && partial.requiredStartByte > 0;
    final version =
        resuming ? partial.task.headers[_ifRange] : probe?.lastModified;
    final task = _taskFor(taskId, request, version);
    final accepted = partial == null
        ? await _downloads.enqueue(task)
        : await _downloads.resume(task);
    if (!accepted) {
      _log.warning('download non accettato dal sistema');
      _emit(OfflineTransferFailed(request.id, OfflineFailure.unknown));
    }
  }

  static const _ifRange = 'If-Range';

  DownloadTask _taskFor(
      String taskId, OfflineTransferRequest request, String? version) {
    final part = _partPath(request.targetPath);
    final separator = part.lastIndexOf(RegExp(r'[/\\]'));
    return DownloadTask(
      taskId: taskId,
      url: request.url.toString(),
      headers: {...request.headers, _ifRange: ?version},
      baseDirectory: BaseDirectory.root,
      directory: part
          .substring(0, separator)
          .replaceFirst(RegExp('^[A-Za-z]:'), ''),
      filename: part.substring(separator + 1),
      group: PackageBackgroundDownloads.group,
      displayName: request.title,
      metaData: _TaskInfo(request.targetPath, request.totalBytes).encode(),
      updates: Updates.statusAndProgress,
      requiresWiFi: request.wifiOnly,
      allowPause: true,
      // 0: su Android 14+ è un trasferimento avviato dall'utente.
      priority: 0,
      retries: 8,
      // 5, 10, 20, 40, 80, 160, 300, 300 s: circa un quarto d'ora, il tempo di
      // un riavvio del server. Il conto riparte se arrivano byte nuovi.
      options: TaskOptions(
        retryConfig: const RetryConfig(
          maxTotalRetries: 200,
          firstRetryDelay: Duration(seconds: 5),
          maxRetryDelay: Duration(minutes: 5),
        ),
      ),
      creationTime: _nextCreation(),
    );
  }

  /// La coda va per ora di creazione, al millisecondo: due uguali andrebbero
  /// in ordine di id.
  DateTime _nextCreation() {
    final now = DateTime.now();
    final next = _lastCreation.add(const Duration(milliseconds: 1));
    return _lastCreation = now.isAfter(next) ? now : next;
  }

  @override
  Future<void> pause(String id) async {
    await _start();
    final taskId = _taskIdOf(id);
    await _exclusive(taskId, () async {
      if (_pauses.containsKey(taskId)) return;
      if (!await _isActive(taskId)) {
        return _emit(OfflineTransferPaused(id, await _partialBytes(taskId)));
      }
      final pause = _pauses[taskId] = _Pause();
      // Può volerci fino a un minuto, se il sistema sta aspettando il server:
      // chi chiama vede la fine da [events].
      unawaited(_completePause(taskId, pause));
    });
  }

  Future<void> _completePause(String taskId, _Pause pause) async {
    try {
      final accepted = await _downloads.pause(taskId);
      final outcome = accepted
          ? await _waitForPause(taskId, pause)
          // Tra un tentativo e l'altro il pacchetto rifiuta la pausa.
          : _PauseOutcome.stuck;
      if (outcome == _PauseOutcome.stuck) await _detach(taskId, pause);
    } on Object catch (error) {
      _log.warning('pausa non riuscita: ${error.runtimeType}');
    } finally {
      if (identical(_pauses[taskId], pause)) _pauses.remove(taskId);
      pause.done.complete();
    }
  }

  Future<_PauseOutcome> _waitForPause(String taskId, _Pause pause) async {
    Future<_PauseOutcome> within(Duration limit) => pause.outcome.future
        .timeout(limit, onTimeout: () => _PauseOutcome.stuck);
    // Consegnato al sistema ma non ancora partito (aspetta la rete o il Wi-Fi):
    // la pausa arriverebbe solo alla partenza.
    if (_status[taskId] != TaskStatus.running) {
      final outcome = await within(timings.pauseWaiting);
      if (outcome != _PauseOutcome.stuck ||
          _status[taskId] != TaskStatus.running) {
        return outcome;
      }
    }
    // In corso: la pausa si applica quando il server risponde o scade.
    return within(timings.pauseRunning);
  }

  /// Toglie dal sistema un download che non si può mettere in pausa, tenendo i
  /// byte: si stacca il file parziale, si annulla e lo si riattacca.
  Future<void> _detach(String taskId, _Pause pause) async {
    if (pause.over) return;
    final partial = await _downloads.partial(taskId);
    if (partial != null) await _downloads.forgetPartial(taskId);
    await _cancelInSystem(taskId);
    if (partial != null) {
      await _downloads.savePartial(partial);
      final total = _TaskInfo.of(partial.task)?.totalBytes ?? 0;
      await _downloads.saveRecord(TaskRecord(
        partial.task,
        TaskStatus.paused,
        total > 0 ? partial.requiredStartByte / total : 0,
        total,
      ));
    } else {
      await _downloads.removeRecord(taskId);
    }
    // Intanto può essere finito, o essere stato annullato: niente eventi.
    if (pause.over) return;
    _emit(OfflineTransferPaused(
        _idOf(taskId), partial?.requiredStartByte ?? 0));
  }

  @override
  Future<void> cancel(String id, {required String targetPath}) async {
    await _start();
    final taskId = _taskIdOf(id);
    final pause = _pauses[taskId];
    if (pause != null) {
      pause.end(_PauseOutcome.over);
      await pause.done.future;
    }
    await _exclusive(taskId, () async {
      await _isActive(taskId);
      await _purge(taskId, targetPath);
    });
  }

  /// Dopo una pausa non chiesta dall'app aspetta di sapere se il pacchetto sta
  /// per rimettere in coda il download da solo (vedi [_confirmPause]): agire
  /// prima vorrebbe dire averne due sullo stesso file.
  Future<bool> _isActive(String taskId) async {
    final timer = _timers.remove(taskId);
    if (timer != null) {
      timer.cancel();
      await Future<void>.delayed(timings.confirmPause);
    }
    return (await _downloads.activeIds()).contains(taskId);
  }

  /// Toglie il download, i suoi byte e i dati salvati, quindi il token.
  Future<void> _purge(String taskId, String targetPath) async {
    final partial = await _downloads.partial(taskId);
    await _cancelInSystem(taskId);
    await _downloads.forgetPartial(taskId);
    if (partial != null) await _deleteTemp(partial.tempFilepath);
    await _deleteFile(_partPath(targetPath));
    await _downloads.removeRecord(taskId);
    _status.remove(taskId);
  }

  /// Annulla e aspetta l'evento: se arrivasse dopo un nuovo `enqueue`
  /// sembrerebbe riferito a quello.
  Future<void> _cancelInSystem(String taskId) async {
    final done = _cancels[taskId] = Completer<void>();
    try {
      if (await _downloads.cancel(taskId)) {
        await done.future.timeout(timings.cancel, onTimeout: () {});
      }
    } finally {
      _cancels.remove(taskId);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _lateCheck?.cancel();
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    for (final pause in [..._pauses.values]) {
      pause.end(_PauseOutcome.over);
    }
    if (_started != null) await _downloads.stop();
    await _events.close();
  }

  void _onProgress(TaskProgressUpdate update) {
    final total = _TaskInfo.of(update.task)?.totalBytes ?? 0;
    // Fuori da 0-1 sono stati, che arrivano già con [_onStatus].
    if (total <= 0 || update.progress < 0 || update.progress >= 1) return;
    _emit(OfflineTransferProgress(
        _idOf(update.task.taskId), (update.progress * total).round()));
  }

  void _receive(TaskStatusUpdate update) {
    final cancel = _cancels[update.task.taskId];
    if (cancel != null && update.status == TaskStatus.canceled) {
      // Annullato da qui. Senza passare dalla fila: chi annulla può esserci
      // dentro.
      if (!cancel.isCompleted) cancel.complete();
      return;
    }
    unawaited(_handle(() => _onStatus(update)));
  }

  Future<void> _onStatus(TaskStatusUpdate update) async {
    final task = update.task;
    if (task is! DownloadTask) return;
    final taskId = task.taskId;
    final id = _idOf(taskId);
    final pause = _pauses[taskId];
    _status[taskId] = update.status;
    _timers.remove(taskId)?.cancel();
    switch (update.status) {
      case TaskStatus.enqueued:
        break;
      case TaskStatus.running:
        _emit(OfflineTransferStarted(id));
      case TaskStatus.waitingToRetry:
        // Fermato prima di avere byte da riprendere, il pacchetto lo dà per
        // fallito e riproverebbe.
        pause?.end(_PauseOutcome.stuck);
      case TaskStatus.complete:
        pause?.end(_PauseOutcome.over);
        await _finish(task);
      case TaskStatus.failed:
      case TaskStatus.notFound:
        await _exclusive(taskId, () => _fail(task, update, pause));
      case TaskStatus.paused:
        if (pause != null) {
          pause.end(_PauseOutcome.over);
          _emit(OfflineTransferPaused(id, await _partialBytes(taskId)));
        } else {
          _confirmPause(taskId);
        }
      case TaskStatus.canceled:
        // Annullato dalla notifica: i byte non ci sono più.
        pause?.end(_PauseOutcome.over);
        await _downloads.removeRecord(taskId);
        _emit(OfflineTransferPaused(id, 0));
    }
  }

  /// Senza la richiesta dell'app è il pulsante della notifica, oppure il
  /// pacchetto che spezza un download lungo (i lavori in secondo piano hanno
  /// un tempo massimo) e lo rimette in coda dopo un secondo.
  void _confirmPause(String taskId) {
    _timers[taskId] = Timer(timings.confirmPause, () {
      _timers.remove(taskId);
      unawaited(_handle(() async {
        if (_status[taskId] != TaskStatus.paused) return;
        if ((await _downloads.activeIds()).contains(taskId)) return;
        _emit(OfflineTransferPaused(
            _idOf(taskId), await _partialBytes(taskId)));
      }));
    });
  }

  /// L'evento di fine è del giro di prima: mentre aspettava il suo turno il
  /// download è ripartito, o è stato annullato (e il record non c'è più).
  Future<bool> _outdated(String taskId) async =>
      (await _downloads.activeIds()).contains(taskId) ||
      !(await _downloads.records()).any((record) => record.taskId == taskId);

  Future<void> _finish(DownloadTask task) =>
      _exclusive(task.taskId, () => _finishNow(task));

  Future<void> _finishNow(DownloadTask task) async {
    final taskId = task.taskId;
    if (await _outdated(taskId)) return;
    final info = _TaskInfo.of(task);
    if (info == null) return _downloads.removeRecord(taskId);
    final id = _idOf(taskId);
    final part = _partPath(info.targetPath);
    if (await _promote(taskId, part, info.targetPath,
            totalBytes: info.totalBytes) ||
        // Rinominato, ma l'app si è fermata prima di togliere il record.
        await _fileLength(info.targetPath) == info.totalBytes) {
      await _downloads.removeRecord(taskId);
      return _emit(OfflineTransferCompleted(id));
    }
    if (await _fileLength(part) == info.totalBytes) {
      // Intero, ma non si è potuto rinominare: il prossimo `enqueue` riprova.
      return _emit(OfflineTransferFailed(id, OfflineFailure.unknown));
    }
    _log.warning('video scaricato di dimensione diversa da quella attesa');
    await _purge(taskId, info.targetPath);
    _emit(OfflineTransferFailed(id, OfflineFailure.changed));
  }

  Future<void> _fail(
      DownloadTask task, TaskStatusUpdate update, _Pause? pause) async {
    final taskId = task.taskId;
    if (await _outdated(taskId)) return;
    final id = _idOf(taskId);
    final info = _TaskInfo.of(task);
    final partial = await _downloads.partial(taskId);
    final bytes = partial?.requiredStartByte ?? 0;
    if (pause != null && !pause.over) {
      // Voleva fermarlo: che si sia fermato con un errore non conta.
      pause.end(_PauseOutcome.over);
      if (partial == null) await _downloads.removeRecord(taskId);
      return _emit(OfflineTransferPaused(id, bytes));
    }
    final failure = update.status == TaskStatus.notFound
        ? OfflineFailure.notFound
        : offlineFailureFrom(update.exception);
    if (failure == OfflineFailure.changed && info != null) {
      // 416: o i byte ci sono già tutti, o il file sul server è più corto.
      if (partial != null &&
          await _promote(taskId, partial.tempFilepath, info.targetPath,
              totalBytes: info.totalBytes)) {
        return _emit(OfflineTransferCompleted(id));
      }
      await _purge(taskId, info.targetPath);
    } else if (partial == null) {
      await _downloads.removeRecord(taskId);
    }
    // La descrizione resta fuori: può avere la risposta del server.
    _log.warning('download non riuscito: ${failure.name}');
    _emit(OfflineTransferFailed(id, failure));
  }

  /// Dà a [from] il nome definitivo se ha la dimensione giusta.
  Future<bool> _promote(String taskId, String from, String targetPath,
      {required int totalBytes}) async {
    if (from.isEmpty || await _fileLength(from) != totalBytes) return false;
    try {
      await File(targetPath).parent.create(recursive: true);
      await File(from).rename(targetPath);
    } on FileSystemException {
      return false;
    }
    await _downloads.forgetPartial(taskId);
    await _downloads.removeRecord(taskId);
    return true;
  }

  Future<int> _partialBytes(String taskId) async =>
      (await _downloads.partial(taskId))?.requiredStartByte ?? 0;

  void _emit(OfflineTransferEvent event) {
    if (!_disposed) _events.add(event);
  }

  Future<void> _handle(Future<void> Function() action) =>
      _handled = _handled.then((_) => action()).catchError((Object error) {
        _log.warning('evento di download non gestito: ${error.runtimeType}');
      });

  /// Aspetta gli eventi già arrivati, compresi quelli nati nel frattempo.
  Future<void> _drain() async {
    Future<void> last;
    do {
      last = _handled;
      await last;
    } while (!identical(last, _handled));
  }

  Future<void> _exclusive(String taskId, Future<void> Function() action) {
    final previous = _commands[taskId] ?? Future.value();
    final current = previous.then((_) => action());
    // Il prossimo comando parte anche se questo fallisce.
    final settled = current.then<void>((_) {}, onError: (_) {});
    _commands[taskId] = settled;
    unawaited(settled.whenComplete(() {
      if (identical(_commands[taskId], settled)) _commands.remove(taskId);
    }));
    return current;
  }

  Future<int?> _fileLength(String path) async {
    try {
      return await File(path).length();
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _deleteFile(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Non c'era.
    }
  }

  /// Solo dentro [tempDirectory]: il percorso viene dal database.
  Future<void> _deleteTemp(String path) async {
    if (path.isEmpty) return;
    await _deleteFile(
        '$tempDirectory${Platform.pathSeparator}${_fileName(path)}');
  }

  static String _fileName(String path) =>
      path.substring(path.lastIndexOf(RegExp(r'[/\\]')) + 1);

  static String _partPath(String targetPath) => '$targetPath.part';

  /// Gli id hanno una barra (`utente/titolo`): il pacchetto li usa in etichette
  /// e, nelle versioni vecchie, come nomi di file.
  static String _taskIdOf(String id) => Uri.encodeComponent(id);

  static String _idOf(String taskId) => Uri.decodeComponent(taskId);
}

/// Attese di [BackgroundOfflineTransfer], più corte nei test.
class OfflineTransferTimings {
  const OfflineTransferTimings({
    this.confirmPause = const Duration(seconds: 3),
    this.pauseWaiting = const Duration(seconds: 3),
    this.pauseRunning = const Duration(seconds: 75),
    this.cancel = const Duration(seconds: 2),
    this.lateCheck = const Duration(seconds: 5),
    this.orphanAge = const Duration(hours: 1),
  });

  /// Dopo quanto una pausa non chiesta dall'app vale davvero.
  final Duration confirmPause;

  /// Quanto si aspetta la pausa di un download non ancora partito.
  final Duration pauseWaiting;

  /// Quanto si aspetta la pausa di un download in corso: più dei due tempi
  /// massimi del pacchetto (connessione e risposta, 30 s ognuno).
  final Duration pauseRunning;
  final Duration cancel;
  final Duration lateCheck;
  final Duration orphanAge;
}

enum _PauseOutcome {
  /// Fermo, finito o annullato: non c'è altro da fare.
  over,

  /// Il sistema non lo mette in pausa: va staccato.
  stuck,
}

class _Pause {
  final outcome = Completer<_PauseOutcome>();

  /// Pausa conclusa, in un modo o nell'altro.
  final done = Completer<void>();
  bool over = false;

  void end(_PauseOutcome value) {
    if (value == _PauseOutcome.over) over = true;
    if (!outcome.isCompleted) outcome.complete(value);
  }
}

/// Quello che serve per chiudere un download dopo un riavvio dell'app: viaggia
/// con il `Task`.
class _TaskInfo {
  const _TaskInfo(this.targetPath, this.totalBytes);

  final String targetPath;
  final int totalBytes;

  String encode() => jsonEncode({'target': targetPath, 'total': totalBytes});

  static _TaskInfo? of(Task task) {
    try {
      final json = jsonDecode(task.metaData) as Map<String, dynamic>;
      return _TaskInfo(json['target'] as String, json['total'] as int);
    } on Object {
      return null;
    }
  }
}

OfflineFailure offlineFailureFromStatus(int statusCode) => switch (statusCode) {
      401 => OfflineFailure.unauthorized,
      403 => OfflineFailure.forbidden,
      404 || 410 => OfflineFailure.notFound,
      416 => OfflineFailure.changed,
      408 || 429 || >= 500 => OfflineFailure.network,
      _ => OfflineFailure.unknown,
    };

/// Il pacchetto dà come errore del disco ogni `IOException` di Java che non sia
/// del socket, quindi anche un nome non risolto o una risposta interrotta: si
/// distinguono dal testo.
OfflineFailure offlineFailureFrom(TaskException? exception) {
  final text = exception?.description ?? '';
  return switch (exception) {
    TaskHttpException(:final httpResponseCode) =>
      offlineFailureFromStatus(httpResponseCode),
    TaskConnectionException() => OfflineFailure.network,
    TaskFileSystemException()
        when RegExp('ENOSPC|No space left|Insufficient space')
            .hasMatch(text) =>
      OfflineFailure.noSpace,
    TaskFileSystemException()
        when RegExp('FileNotFoundException|EACCES|EROFS|EIO|ENOENT|'
                'Destination path')
            .hasMatch(text) =>
      OfflineFailure.unknown,
    TaskFileSystemException() => OfflineFailure.network,
    _ when text.contains('stopped by the system') => OfflineFailure.network,
    _ => OfflineFailure.unknown,
  };
}

/// [OfflineProbe] vera.
Future<OfflineProbeResult?> probeOfflineFile(
    Uri url, Map<String, String> headers) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..autoUncompress = false;
  try {
    return await () async {
      final request = await client.getUrl(url);
      headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final response = await request.close();
      final range = RegExp(r'/(\d+)$').firstMatch(
          response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      final length = response.contentLength;
      return OfflineProbeResult(
        response.statusCode,
        totalBytes: switch (response.statusCode) {
          206 => int.tryParse(range?.group(1) ?? ''),
          200 when length >= 0 => length,
          _ => null,
        },
        lastModified: response.headers.value(HttpHeaders.lastModifiedHeader),
      );
    }()
        .timeout(const Duration(seconds: 10));
  } on Exception catch (error) {
    // Senza il messaggio: ha l'indirizzo.
    _log.info('il server non risponde per il download: ${error.runtimeType}');
    return null;
  } finally {
    client.close(force: true);
  }
}

/// [BackgroundDownloads] vero.
class PackageBackgroundDownloads implements BackgroundDownloads {
  static const group = 'offline';

  FileDownloader get _downloader => FileDownloader();

  /// Lo stesso database nativo che usa [FileDownloader], che non dà accesso ai
  /// dati di ripresa.
  final _storage = NativePersistentStorage();

  @override
  Future<void> start({
    required String tempDirectory,
    required OfflineNotificationTexts texts,
    required void Function(TaskStatusUpdate update) onStatus,
    required void Function(TaskProgressUpdate update) onProgress,
  }) async {
    await _downloader.ready;
    _downloader
      ..registerCallbacks(
        group: group,
        taskStatusCallback: onStatus,
        taskProgressCallback: onProgress,
      )
      ..configureNotificationForGroup(
        group,
        running:
            TaskNotification('{displayName}', '${texts.running} {progress}'),
        paused: TaskNotification('{displayName}', texts.paused),
        complete: TaskNotification('{displayName}', texts.complete),
        error: TaskNotification('{displayName}', texts.error),
        progressBar: true,
      );
    await _downloader.configure(
      globalConfig: [
        (Config.requestTimeout, const Duration(seconds: 30)),
        // Il margine vero lo chiede l'app prima di iniziare; questo evita di
        // riempire il disco se nel frattempo lo spazio è finito.
        (Config.checkAvailableSpace, 256),
      ],
      androidConfig: [
        (Config.tempFilePath, tempDirectory),
        (Config.useCacheDir, Config.never),
        // Sotto Android 14, e quando il trasferimento avviato dall'utente non
        // si può usare.
        (Config.runInForeground, Config.always),
      ],
    );
    // Per ultima: attivandola la coda riparte subito.
    await _downloader
        .configure(globalConfig: (Config.holdingQueue, (1, null, null)));
    // I record servono a ritrovare i download che il sistema ha perso.
    await _downloader.trackTasksInGroup(group, markDownloadedComplete: false);
  }

  @override
  Future<void> deliverMissed() => _downloader.resumeFromBackground();

  @override
  Future<Set<String>> activeIds() async {
    final all = await _downloader.allTasks(group: group);
    final paused = await _storage.retrieveAllPausedTasks();
    return {for (final task in all) task.taskId}
        .difference({for (final task in paused) task.taskId});
  }

  @override
  Future<List<TaskRecord>> records() =>
      _downloader.database.allRecords(group: group);

  @override
  Future<void> saveRecord(TaskRecord record) =>
      _downloader.database.updateRecord(record);

  @override
  Future<void> removeRecord(String taskId) =>
      _downloader.database.deleteRecordWithId(taskId);

  @override
  Future<bool> enqueue(DownloadTask task) => _downloader.enqueue(task);

  @override
  Future<bool> resume(DownloadTask task) => _downloader.resume(task);

  @override
  Future<bool> pause(String taskId) async {
    final task = await _downloader.taskForId(taskId);
    return task is DownloadTask && await _downloader.pause(task);
  }

  @override
  Future<bool> cancel(String taskId) => _downloader.cancelTaskWithId(taskId);

  @override
  Future<ResumeData?> partial(String taskId) =>
      _storage.retrieveResumeData(taskId);

  @override
  Future<void> savePartial(ResumeData partial) =>
      _storage.storeResumeData(partial);

  @override
  Future<void> forgetPartial(String taskId) =>
      _storage.removeResumeData(taskId);

  @override
  Future<void> stop() async {
    _downloader.unregisterCallbacks(group: group);
  }
}
