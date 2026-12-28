import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart' show mapEquals;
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
  const OfflineProbeResult(this.statusCode,
      {this.totalBytes, this.lastModified, this.contentType});

  final int statusCode;
  final int? totalBytes;

  /// L'header `Last-Modified`, com'è.
  final String? lastModified;
  final String? contentType;

  /// Perché non si può scaricare un file di [expectedBytes]; `null` se si può,
  /// o se non si capisce.
  OfflineFailure? failure(int expectedBytes) {
    final total = totalBytes;
    switch (statusCode) {
      case 401 || 403 || 404:
        return offlineFailureFromStatus(statusCode);
      case 206:
        return total == null || total == expectedBytes
            ? null
            : OfflineFailure.changed;
      case 200:
        // La pagina di una rete da sbloccare, o di manutenzione: non dice
        // niente del file.
        final page = contentType?.startsWith('text/html') ?? false;
        if (page || (total != expectedBytes && lastModified == null)) {
          return OfflineFailure.network;
        }
        return total == null || total == expectedBytes
            ? null
            : OfflineFailure.changed;
      default:
        return null;
    }
  }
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

  /// Chiede il permesso delle notifiche, se manca (Android 13+). Non lancia.
  Future<void> requestNotifications();

  /// Consegna gli eventi arrivati ad app chiusa.
  Future<void> deliverMissed();

  /// In coda, in corso o in attesa di un nuovo tentativo; non quelli in pausa.
  Future<Map<String, DownloadTask>> active();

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

  /// Finché è `true` la coda non avvia altri download.
  Future<void> hold(bool held);

  /// Smette di ricevere eventi; i download del sistema vanno avanti.
  Future<void> stop();
}

/// Download dei video su Android: la coda è quella nativa di
/// `background_downloader`, un file alla volta, e va avanti ad app chiusa.
///
/// Il pacchetto lascia il file finito in `<targetPath>.part`; il nome vero lo
/// prende qui, solo se la dimensione è esatta. I byte parziali stanno in
/// [tempDirectory], mai nella cache: il sistema la svuota quando vuole. Il nome
/// del file è l'id del download (`DownloadGuard.kt`): così, anche se l'app si
/// chiude di colpo, si sa di chi sono i byte.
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
    this.unsureBytes = 16 << 20,
  })  : _downloads = downloads ?? PackageBackgroundDownloads(),
        _probe = probe;

  /// Sullo stesso disco dei file finiti: così l'ultimo passo è rinominare. Solo
  /// per questo: i file che non sono di un download si cancellano.
  final String tempDirectory;
  final OfflineNotificationTexts texts;
  final OfflineTransferTimings timings;

  /// Quanto si toglie dalla fine di un file interrotto di colpo: gli ultimi
  /// byte possono non essere arrivati al disco. Come in `DownloadGuard.kt`.
  final int unsureBytes;
  final BackgroundDownloads _downloads;
  final OfflineProbe _probe;

  /// Senza, i download vanno avanti lo stesso ma non si vedono ad app chiusa.
  Future<void> requestNotifications() => _downloads.requestNotifications();

  final _events = StreamController<OfflineTransferEvent>.broadcast();
  Future<void>? _started;
  bool _disposed = false;

  /// Le richieste ancora da eseguire, per download: conta l'ultima.
  final _requests = <String, _Requests>{};

  /// Un lavoro alla volta per download.
  final _locks = <String, Future<void>>{};

  /// Gli eventi di ogni download si trattano in ordine.
  final _handling = <String, Future<void>>{};

  /// Ultimo stato visto di ogni download.
  final _status = <String, TaskStatus>{};

  /// Download che si stanno fermando.
  final _stops = <String, _Stop>{};

  /// Pause non chieste da qui, da confermare.
  final _suspects = <String, _Suspect>{};

  /// Annullati da qui: il loro evento `canceled` non è dell'utente.
  final _cancels = <String, Completer<void>>{};

  /// Durante [restore] arrivano gli eventi di quando l'app era chiusa.
  bool _delivering = false;
  bool _missedPause = false;
  int _holds = 0;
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

  // ------------------------------------------------------------------- avvio

  @override
  Future<Set<String>> restore() async {
    await _start();
    _missedPause = false;
    _delivering = true;
    try {
      await _downloads.deliverMissed();
    } finally {
      _delivering = false;
    }
    await _drain();
    // Se il sistema non aveva chiuso l'app, può essere il pacchetto che spezza
    // un download lungo (vedi [_Suspect]).
    if (_missedPause) await Future<void>.delayed(timings.confirmPause);
    final active = await _recover(atStart: true);
    await _drain();
    await _deleteOrphans();
    // All'avvio il pacchetto toglie per conto suo i download interrotti dal
    // sistema, e può farlo dopo il controllo qui sopra: se ne fa un altro.
    if (!_disposed) {
      _lateCheck?.cancel();
      _lateCheck = Timer(timings.lateCheck, () => unawaited(_recoverLate()));
    }
    return {for (final taskId in active) _idOf(taskId)};
  }

  Future<void> _recoverLate() async {
    try {
      await _recover(atStart: false);
    } on Object catch (error) {
      _log.warning('controllo dei download non riuscito: ${error.runtimeType}');
    }
  }

  /// Rimette in coda i download che dovrebbero essere attivi ma che il sistema
  /// non ha più, chiude quelli finiti e restituisce gli attivi.
  Future<Set<String>> _recover({required bool atStart}) async {
    final active = {...(await _downloads.active()).keys};
    for (final record in await _downloads.records()) {
      final task = record.task;
      final taskId = record.taskId;
      if (task is! DownloadTask) continue;
      if (active.contains(taskId)) {
        final paused = record.status == TaskStatus.paused;
        _status.putIfAbsent(
            taskId, () => paused ? TaskStatus.running : record.status);
        // L'app si è chiusa prima che la pausa avesse effetto.
        if (atStart && paused) {
          unawaited(pause(_idOf(taskId)).catchError((Object _) {}));
        }
        continue;
      }
      switch (record.status) {
        case TaskStatus.enqueued:
        case TaskStatus.running:
        case TaskStatus.waitingToRetry:
          await _exclusive(taskId, () async {
            // Nel frattempo può essere finito, o l'utente può aver deciso.
            if (_superseded(taskId)) return;
            if ((await _downloads.active()).containsKey(taskId)) {
              active.add(taskId);
              return;
            }
            if ((await _record(taskId))?.status != record.status) return;
            final again = task.copyWith(
                retries: _retries, retriesRemaining: _retries);
            if (await _give(again, await _findPartial(taskId))) {
              active.add(taskId);
            } else {
              _emit(OfflineTransferPaused(
                  _idOf(taskId), await _stoppedBytes(taskId)));
            }
          });
        case TaskStatus.complete:
          await _handle(taskId, () => _finish(task));
        case TaskStatus.paused:
          // Anche dalla notifica, ad app chiusa.
          if (atStart && !_superseded(taskId)) {
            _emit(OfflineTransferPaused(
                _idOf(taskId), await _stoppedBytes(taskId)));
          }
        case TaskStatus.canceled:
        case TaskStatus.failed:
        case TaskStatus.notFound:
          await _exclusive(taskId, () async {
            if (await _outdated(taskId)) return;
            if (await _findPartial(taskId) == null) await _forget(taskId);
          });
      }
    }
    return active;
  }

  /// I file che non sono di nessun download. Prima l'elenco, poi i download: un
  /// file creato nel mezzo è di un download che si vede.
  Future<void> _deleteOrphans() async {
    try {
      final files = await Directory(tempDirectory)
          .list(followLinks: false)
          .where((file) => file is File)
          .toList();
      final used = <String>{};
      for (final taskId in {
        ..._requests.keys,
        ...(await _downloads.active()).keys,
        for (final record in await _downloads.records()) record.taskId,
      }) {
        used.add(taskId);
        final partial = await _downloads.partial(taskId);
        if (partial != null) used.add(_fileName(partial.tempFilepath));
      }
      for (final file in files) {
        if (!used.contains(_fileName(file.path))) await file.delete();
      }
    } on FileSystemException {
      // Si riprova al prossimo avvio.
    }
  }

  // --------------------------------------------------------------- richieste

  @override
  Future<void> enqueue(OfflineTransferRequest request) =>
      _request(_Enqueue(_taskIdOf(request.id), request));

  @override
  Future<void> pause(String id) => _request(_PauseRequest(_taskIdOf(id)));

  @override
  Future<void> cancel(String id, {required String? targetPath}) =>
      _request(_Cancel(_taskIdOf(id), targetPath));

  /// Una richiesta nuova prende il posto di quella non ancora eseguita; un
  /// annullamento invece si esegue sempre, perché toglie i byte.
  Future<void> _request(_Request request) {
    final taskId = request.taskId;
    final requests = _requests.putIfAbsent(taskId, _Requests.new);
    requests.next?.finish();
    requests.next = null;
    if (request is _Cancel) {
      requests.cancel?.finish();
      requests.cancel = request;
      // Inutile aspettare che si fermi da solo.
      _stops[taskId]?.end(_StopOutcome.over);
    } else {
      requests.next = request;
    }
    if (!requests.running) {
      requests.running = true;
      unawaited(_runRequests(taskId, requests));
    }
    return request.done.future;
  }

  Future<void> _runRequests(String taskId, _Requests requests) async {
    while (true) {
      final request = requests.take();
      if (request == null) {
        _requests.remove(taskId);
        return;
      }
      if (_disposed) {
        request.finish();
        continue;
      }
      try {
        await _start();
        await _exclusive(
            taskId,
            () => switch (request) {
                  _Enqueue() => _runEnqueue(request),
                  _PauseRequest() => _runPause(request),
                  _Cancel() => _purge(taskId, request.targetPath),
                });
        request.finish();
      } on Object catch (error, stack) {
        if (request.done.isCompleted) {
          _log.warning('pausa non riuscita: ${error.runtimeType}');
        }
        request.fail(error, stack);
      }
    }
  }

  /// È arrivata un'altra richiesta: quella in corso si ferma dov'è.
  bool _superseded(String taskId) =>
      _disposed || (_requests[taskId]?.waiting ?? false);

  Future<void> _runEnqueue(_Enqueue enqueue) async {
    final request = enqueue.request;
    final taskId = enqueue.taskId;
    final current = await _activeTask(taskId);
    if (current == null) return _launch(taskId, request);
    if (_sameRequest(current, request)) return;
    // Già in coda, ma con gli header di prima. Il pacchetto non li cambia a un
    // download attivo: si toglie e si rimette allo stesso posto. Intanto la
    // coda sta ferma, o partirebbe il prossimo.
    await _hold();
    try {
      final outcome = _status[taskId] == TaskStatus.running
          ? await _stopRunning(taskId)
          : await _detach(taskId);
      if (outcome == _StopOutcome.over || _superseded(taskId)) return;
      await _launch(taskId, request, replaces: current);
    } finally {
      await _release();
    }
  }

  Future<void> _hold() async {
    if (_holds++ == 0) await _downloads.hold(true);
  }

  Future<void> _release() async {
    if (--_holds == 0) await _downloads.hold(false);
  }

  static bool _sameRequest(DownloadTask task, OfflineTransferRequest request) =>
      task.url == request.url.toString() &&
      task.requiresWiFi == request.wifiOnly &&
      _TaskInfo.of(task)?.totalBytes == request.totalBytes &&
      mapEquals({...task.headers}..remove(_ifRange), request.headers);

  /// Avvia un download che il sistema non ha. Con [replaces] ne prende il posto
  /// in coda, senza eventi.
  Future<void> _launch(String taskId, OfflineTransferRequest request,
      {DownloadTask? replaces}) async {
    final target = request.targetPath;
    final total = request.totalBytes;
    if (await _fileLength(target) == total) {
      await _purge(taskId, target);
      return _emit(OfflineTransferCompleted(request.id));
    }
    // Finito ad app chiusa, ma l'app si è fermata prima di rinominarlo.
    if (await _promote(taskId, _partPath(target), target, totalBytes: total)) {
      return _emit(OfflineTransferCompleted(request.id));
    }

    var partial = await _findPartial(taskId);
    if (partial != null) {
      final expected = _TaskInfo.of(partial.task)?.totalBytes;
      // Con `Range` da qui il server risponderebbe 416: c'è già tutto.
      if (expected == total && partial.requiredStartByte == total) {
        if (await _promote(taskId, partial.tempFilepath, target,
            totalBytes: total)) {
          return _emit(OfflineTransferCompleted(request.id));
        }
      }
      // Il server ora dichiara un'altra dimensione: i byte sono di un altro
      // file.
      if (expected != total || partial.requiredStartByte >= total) {
        await _purge(taskId, target);
        partial = null;
      }
    }

    OfflineProbeResult? probe;
    if (replaces == null) {
      // Un rifiuto si vede subito. Se il server non risponde decide il
      // sistema, che aspetta la rete.
      probe = await _probe(request.url, request.headers);
      if (_superseded(taskId)) return;
      final failure = probe?.failure(total);
      if (failure != null) {
        if (failure == OfflineFailure.changed) await _purge(taskId, target);
        return _emit(OfflineTransferFailed(request.id, failure));
      }
      // Prima di darlo al sistema, che può avviarlo subito.
      _emit(OfflineTransferQueued(request.id));
    }

    // Jellyfin non manda ETag: `If-Range` con la data della versione da cui
    // vengono i byte fa rispondere 200, da zero, se il file è cambiato. Senza
    // `Range` (primo avvio) il server lo ignora.
    final resuming = partial != null && partial.requiredStartByte > 0;
    final version = resuming
        ? partial.task.headers[_ifRange]
        : probe?.lastModified ?? replaces?.headers[_ifRange];
    final task =
        _taskFor(taskId, request, version, replaces?.creationTime);
    if (!await _give(task, partial)) {
      _log.warning('download non accettato dal sistema');
      _emit(OfflineTransferFailed(request.id, OfflineFailure.unknown));
    }
  }

  /// Dà [task] al sistema, dai byte di [partial] se ce ne sono.
  Future<bool> _give(DownloadTask task, ResumeData? partial) async {
    final taskId = task.taskId;
    // Se è in pausa il sistema lo conosce ancora: annullandolo si toglie anche
    // la notifica, con il suo pulsante. Prima si staccano i byte.
    await _downloads.forgetPartial(taskId);
    await _cancelInSystem(taskId);
    if (partial == null || partial.requiredStartByte == 0) {
      return _downloads.enqueue(task);
    }
    await _truncate(partial.tempFilepath, partial.requiredStartByte);
    await _downloads.savePartial(ResumeData(task, partial.tempFilepath,
        partial.requiredStartByte, partial.eTag));
    return _downloads.resume(task);
  }

  static const _ifRange = 'If-Range';
  static const _retries = 8;

  DownloadTask _taskFor(String taskId, OfflineTransferRequest request,
      String? version, DateTime? creation) {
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
      retries: _retries,
      // 5, 10, 20, 40, 80, 160, 300, 300 s: circa un quarto d'ora, il tempo di
      // un riavvio del server. Il conto riparte se arrivano byte nuovi.
      options: TaskOptions(
        retryConfig: const RetryConfig(
          maxTotalRetries: 200,
          firstRetryDelay: Duration(seconds: 5),
          maxRetryDelay: Duration(minutes: 5),
        ),
      ),
      creationTime: creation ?? _nextCreation(),
    );
  }

  /// La coda va per ora di creazione, al millisecondo: due uguali andrebbero
  /// in ordine di id.
  DateTime _nextCreation() {
    final now = DateTime.now();
    final next = _lastCreation.add(const Duration(milliseconds: 1));
    return _lastCreation = now.isAfter(next) ? now : next;
  }

  // -------------------------------------------------------------- fermarsi

  Future<void> _runPause(_PauseRequest request) async {
    final taskId = request.taskId;
    if (await _activeTask(taskId) != null) {
      // Se l'app si chiude prima che abbia effetto, all'avvio si rifà.
      final record = await _record(taskId);
      if (record != null) {
        await _downloads.saveRecord(TaskRecord(record.task, TaskStatus.paused,
            record.progress, record.expectedFileSize));
      }
      // Può volerci fino a un minuto, se il sistema sta aspettando il server:
      // chi chiama non aspetta, vede la fine da [events].
      final outcome =
          await _stopRunning(taskId, onRequested: request.finish);
      if (outcome == _StopOutcome.over) return;
    }
    final bytes = await _stoppedBytes(taskId);
    if (await _downloads.partial(taskId) == null) await _forget(taskId);
    _emit(OfflineTransferPaused(_idOf(taskId), bytes));
  }

  /// Ferma un download attivo tenendo i byte. [_StopOutcome.over] se intanto è
  /// finito o è stato annullato: allora non c'è altro da fare.
  Future<_StopOutcome> _stopRunning(String taskId,
      {void Function()? onRequested}) async {
    final stop = _stops[taskId] = _Stop();
    // L'annullamento può essere arrivato un attimo prima.
    if (_requests[taskId]?.cancel != null) stop.end(_StopOutcome.over);
    try {
      final accepted = await _downloads.pause(taskId);
      onRequested?.call();
      // Tra un tentativo e l'altro il pacchetto rifiuta la pausa.
      final outcome =
          accepted ? await _waitForStop(taskId, stop) : _StopOutcome.stuck;
      if (stop.over) return _StopOutcome.over;
      return outcome == _StopOutcome.stuck ? await _detach(taskId) : outcome;
    } finally {
      _stops.remove(taskId);
    }
  }

  Future<_StopOutcome> _waitForStop(String taskId, _Stop stop) async {
    Future<_StopOutcome> within(Duration limit) => stop.outcome.future
        .timeout(limit, onTimeout: () => _StopOutcome.stuck);
    // Consegnato al sistema ma non ancora partito (aspetta la rete o il Wi-Fi):
    // la pausa arriverebbe solo alla partenza.
    if (_status[taskId] != TaskStatus.running) {
      final outcome = await within(timings.pauseWaiting);
      if (outcome != _StopOutcome.stuck ||
          _status[taskId] != TaskStatus.running) {
        return outcome;
      }
    }
    // In corso: la pausa si applica quando il server risponde o scade.
    return within(timings.pauseRunning);
  }

  /// Toglie dal sistema un download che non sta scaricando, tenendo i byte: si
  /// stacca il file parziale, si annulla e lo si riattacca.
  Future<_StopOutcome> _detach(String taskId) async {
    final partial = await _findPartial(taskId);
    await _downloads.forgetPartial(taskId);
    await _cancelInSystem(taskId);
    if (_stops[taskId]?.over ?? false) return _StopOutcome.over;
    if (partial != null && partial.requiredStartByte > 0) {
      await _truncate(partial.tempFilepath, partial.requiredStartByte);
      await _downloads.savePartial(partial);
      final total = _TaskInfo.of(partial.task)?.totalBytes ?? 0;
      await _downloads.saveRecord(TaskRecord(
        partial.task,
        TaskStatus.paused,
        total > 0 ? partial.requiredStartByte / total : 0,
        total,
      ));
    }
    return _StopOutcome.stopped;
  }

  /// Toglie il download, i suoi byte e i dati salvati, quindi il token.
  Future<void> _purge(String taskId, String? targetPath) async {
    // Se il pacchetto lo rimette in coda da solo, va tolto anche quello.
    await _suspects.remove(taskId)?.real;
    final partial = await _downloads.partial(taskId);
    final known = partial?.task ?? (await _record(taskId))?.task;
    final target =
        targetPath ?? (known == null ? null : _TaskInfo.of(known)?.targetPath);
    await _cancelInSystem(taskId);
    await _downloads.forgetPartial(taskId);
    if (partial != null) await _deleteTemp(_fileName(partial.tempFilepath));
    if (target != null) await _deleteFile(_partPath(target));
    await _forget(taskId);
    _status.remove(taskId);
  }

  /// Il record ha il token: non resta dopo la fine.
  Future<void> _forget(String taskId) async {
    await _downloads.removeRecord(taskId);
    await _deleteTemp(taskId);
  }

  /// Annulla e aspetta l'evento: se arrivasse dopo un nuovo avvio sembrerebbe
  /// riferito a quello.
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
    for (final suspect in [..._suspects.values]) {
      suspect.end(real: false);
    }
    for (final stop in [..._stops.values]) {
      stop.end(_StopOutcome.over);
    }
    if (_started != null) await _downloads.stop();
    await _events.close();
  }

  // ------------------------------------------------------------------ eventi

  void _onProgress(TaskProgressUpdate update) {
    final total = _TaskInfo.of(update.task)?.totalBytes ?? 0;
    // Fuori da 0-1 sono stati, che arrivano già con [_receive].
    if (total <= 0 || update.progress < 0 || update.progress >= 1) return;
    _emit(OfflineTransferProgress(
        _idOf(update.task.taskId), (update.progress * total).round()));
  }

  /// Subito, senza fila: chi sta fermando o annullando il download aspetta
  /// proprio questo evento.
  void _receive(TaskStatusUpdate update) {
    final task = update.task;
    if (task is! DownloadTask) return;
    final taskId = task.taskId;
    final status = update.status;
    final cancel = _cancels[taskId];
    if (cancel != null && status == TaskStatus.canceled) {
      if (!cancel.isCompleted) cancel.complete();
      return;
    }
    _status[taskId] = status;
    _suspects.remove(taskId)?.end(real: false);
    final stop = _stops[taskId];
    if (stop != null) {
      switch (status) {
        case TaskStatus.complete:
        case TaskStatus.canceled:
          stop.end(_StopOutcome.over);
        case TaskStatus.waitingToRetry:
          // Fermato prima di avere byte da riprendere, il pacchetto lo dà per
          // fallito e riproverebbe.
          return stop.end(_StopOutcome.stuck);
        case TaskStatus.paused:
        case TaskStatus.failed:
        case TaskStatus.notFound:
          // Che si sia fermato con un errore non conta.
          return stop.end(_StopOutcome.stopped);
        case TaskStatus.enqueued:
        case TaskStatus.running:
          return;
      }
    }
    switch (status) {
      case TaskStatus.enqueued:
      case TaskStatus.waitingToRetry:
        break;
      case TaskStatus.running:
        _emit(OfflineTransferStarted(_idOf(taskId)));
      case TaskStatus.complete:
        unawaited(_handle(taskId, () => _finish(task)));
      case TaskStatus.failed:
      case TaskStatus.notFound:
        unawaited(_handle(taskId, () => _fail(task, update)));
      case TaskStatus.canceled:
        unawaited(_handle(taskId, () => _cancelledOutside(taskId)));
      case TaskStatus.paused:
        // Quelle di prima dell'avvio le guarda [restore].
        if (_delivering) {
          _missedPause = true;
          return;
        }
        final suspect = _suspects[taskId] = _Suspect(timings.confirmPause);
        unawaited(_handle(taskId, () => _confirmPause(taskId, suspect)));
    }
  }

  Future<void> _confirmPause(String taskId, _Suspect suspect) async {
    if (!await suspect.real) return;
    await _exclusive(taskId, () async {
      // Una richiesta dell'app se n'è già occupata.
      if (!identical(_suspects[taskId], suspect)) return;
      _suspects.remove(taskId);
      if ((await _downloads.active()).containsKey(taskId)) return;
      _emit(OfflineTransferPaused(_idOf(taskId), await _stoppedBytes(taskId)));
    });
  }

  /// Il download attivo. Dopo una pausa non chiesta da qui aspetta di sapere se
  /// il pacchetto sta per rimetterlo in coda: agire prima vorrebbe dire averne
  /// due sullo stesso file.
  Future<DownloadTask?> _activeTask(String taskId) async {
    await _suspects.remove(taskId)?.real;
    return (await _downloads.active())[taskId];
  }

  /// Annullato dalla notifica: i byte non ci sono più.
  Future<void> _cancelledOutside(String taskId) => _exclusive(taskId, () async {
        if (await _outdated(taskId)) return;
        await _forget(taskId);
        _emit(OfflineTransferPaused(_idOf(taskId), 0));
      });

  /// L'evento di fine è del giro di prima: mentre aspettava il suo turno il
  /// download è ripartito, o è stato annullato (e il record non c'è più).
  Future<bool> _outdated(String taskId) async =>
      (await _downloads.active()).containsKey(taskId) ||
      await _record(taskId) == null;

  Future<void> _finish(DownloadTask task) => _exclusive(task.taskId, () async {
        final taskId = task.taskId;
        if (await _outdated(taskId)) return;
        final info = _TaskInfo.of(task);
        if (info == null) return _forget(taskId);
        final id = _idOf(taskId);
        final part = _partPath(info.targetPath);
        if (await _promote(taskId, part, info.targetPath,
                totalBytes: info.totalBytes) ||
            // Rinominato, ma l'app si è fermata prima di togliere il record.
            await _fileLength(info.targetPath) == info.totalBytes) {
          await _forget(taskId);
          return _emit(OfflineTransferCompleted(id));
        }
        if (await _fileLength(part) == info.totalBytes) {
          // Intero, ma non si è potuto rinominare: il prossimo `enqueue`
          // riprova.
          return _emit(OfflineTransferFailed(id, OfflineFailure.unknown));
        }
        _log.warning('video scaricato di dimensione diversa da quella attesa');
        await _purge(taskId, info.targetPath);
        _emit(OfflineTransferFailed(id, OfflineFailure.changed));
      });

  Future<void> _fail(DownloadTask task, TaskStatusUpdate update) =>
      _exclusive(task.taskId, () async {
        final taskId = task.taskId;
        if (await _outdated(taskId)) return;
        final id = _idOf(taskId);
        final info = _TaskInfo.of(task);
        final partial = await _downloads.partial(taskId);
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
          await _forget(taskId);
        }
        // La descrizione resta fuori: può avere la risposta del server.
        _log.warning('download non riuscito: ${failure.name}');
        _emit(OfflineTransferFailed(id, failure));
      });

  // -------------------------------------------------------------------- byte

  Future<TaskRecord?> _record(String taskId) async =>
      (await _downloads.records())
          .where((record) => record.taskId == taskId)
          .firstOrNull;

  /// I byte di un download fermo. Il pacchetto li segna solo quando si ferma
  /// da sé: se l'app si è chiusa di colpo il file, che ha l'id nel nome, ne ha
  /// di più. Senza sapere di che versione sono, si cancella.
  Future<ResumeData?> _findPartial(String taskId) async {
    final saved = await _downloads.partial(taskId);
    final path = _tempPath(taskId);
    final sure = (await _fileLength(path) ?? 0) - unsureBytes;
    if (sure <= (saved?.requiredStartByte ?? 0) ||
        (saved != null &&
            saved.tempFilepath.isNotEmpty &&
            _fileName(saved.tempFilepath) != taskId)) {
      return saved;
    }
    final task = saved?.task ?? (await _record(taskId))?.task;
    final info = task == null ? null : _TaskInfo.of(task);
    if (task == null || info == null || sure >= info.totalBytes) {
      await _deleteTemp(taskId);
      return saved?.tempFilepath.isEmpty ?? true ? saved : null;
    }
    return ResumeData(task, path, sure, saved?.eTag);
  }

  Future<int> _stoppedBytes(String taskId) async =>
      (await _findPartial(taskId))?.requiredStartByte ?? 0;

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
    await _forget(taskId);
    return true;
  }

  Future<void> _truncate(String path, int length) async {
    if ((await _fileLength(path) ?? 0) <= length) return;
    final file = await File(path).open(mode: FileMode.append);
    try {
      await file.truncate(length);
    } finally {
      await file.close();
    }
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

  /// Solo dentro [tempDirectory]: il nome può venire dal database.
  Future<void> _deleteTemp(String name) async {
    if (name.isNotEmpty) await _deleteFile(_tempPath(name));
  }

  String _tempPath(String name) =>
      '$tempDirectory${Platform.pathSeparator}$name';

  // --------------------------------------------------------------- strumenti

  void _emit(OfflineTransferEvent event) {
    if (!_disposed) _events.add(event);
  }

  Future<void> _handle(String taskId, Future<void> Function() action) {
    final current = (_handling[taskId] ?? Future.value())
        .then((_) => action())
        .catchError((Object error) {
      _log.warning('evento di download non gestito: ${error.runtimeType}');
    });
    _handling[taskId] = current;
    unawaited(current.whenComplete(() {
      if (identical(_handling[taskId], current)) _handling.remove(taskId);
    }));
    return current;
  }

  /// Aspetta gli eventi già arrivati, compresi quelli nati nel frattempo.
  Future<void> _drain() async {
    while (_handling.isNotEmpty) {
      await Future.wait([..._handling.values]);
    }
  }

  Future<void> _exclusive(String taskId, Future<void> Function() action) {
    final current =
        (_locks[taskId] ?? Future.value()).then((_) => action());
    // Il prossimo parte anche se questo fallisce.
    final settled = current.then<void>((_) {}, onError: (_) {});
    _locks[taskId] = settled;
    unawaited(settled.whenComplete(() {
      if (identical(_locks[taskId], settled)) _locks.remove(taskId);
    }));
    return current;
  }

  static String _fileName(String path) =>
      path.substring(path.lastIndexOf(RegExp(r'[/\\]')) + 1);

  static String _partPath(String targetPath) => '$targetPath.part';

  /// Gli id hanno una barra (`utente/titolo`): qui sono anche nomi di file.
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
}

sealed class _Request {
  _Request(this.taskId);

  final String taskId;
  final done = Completer<void>();

  void finish() {
    if (!done.isCompleted) done.complete();
  }

  void fail(Object error, StackTrace stack) {
    if (!done.isCompleted) done.completeError(error, stack);
  }
}

class _Enqueue extends _Request {
  _Enqueue(super.taskId, this.request);

  final OfflineTransferRequest request;
}

class _PauseRequest extends _Request {
  _PauseRequest(super.taskId);
}

class _Cancel extends _Request {
  _Cancel(super.taskId, this.targetPath);

  final String? targetPath;
}

class _Requests {
  _Cancel? cancel;
  _Request? next;
  bool running = false;

  bool get waiting => cancel != null || next != null;

  _Request? take() {
    final first = cancel ?? next;
    if (first is _Cancel) {
      cancel = null;
    } else {
      next = null;
    }
    return first;
  }
}

enum _StopOutcome {
  /// Fermo, con i byte che aveva.
  stopped,

  /// Finito o annullato: non c'è altro da fare.
  over,

  /// Il sistema non lo mette in pausa: va staccato.
  stuck,
}

class _Stop {
  final outcome = Completer<_StopOutcome>();
  bool over = false;

  void end(_StopOutcome value) {
    if (value == _StopOutcome.over) over = true;
    if (!outcome.isCompleted) outcome.complete(value);
  }
}

/// Una pausa che l'app non ha chiesto: è il pulsante della notifica, oppure il
/// pacchetto che spezza un download lungo (i lavori in secondo piano hanno un
/// tempo massimo) e lo rimette in coda dopo un secondo.
class _Suspect {
  _Suspect(Duration limit) {
    real = _answer.future.timeout(limit, onTimeout: () => true);
  }

  final _answer = Completer<bool>();

  /// `true` se nessun altro stato è arrivato in tempo.
  late final Future<bool> real;

  void end({required bool real}) {
    if (!_answer.isCompleted) _answer.complete(real);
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
  // I motivi scritti da `DownloadGuard.kt`.
  final reason = RegExp(r'wonderflix: (\w+)').firstMatch(text)?.group(1);
  if (reason != null) return OfflineFailure.parse(reason)!;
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
        contentType: response.headers.value(HttpHeaders.contentTypeHeader),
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
  Future<void> requestNotifications() async {
    try {
      final permissions = _downloader.permissions;
      const type = PermissionType.notifications;
      if (await permissions.status(type) != PermissionStatus.granted) {
        await permissions.request(type);
      }
    } on Object catch (error) {
      _log.info('permesso delle notifiche: ${error.runtimeType}');
    }
  }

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
    await hold(false);
    // I record servono a ritrovare i download che il sistema ha perso.
    await _downloader.trackTasksInGroup(group, markDownloadedComplete: false);
  }

  @override
  Future<void> deliverMissed() => _downloader.resumeFromBackground();

  @override
  Future<void> hold(bool held) => _downloader.configure(
      globalConfig: (Config.holdingQueue, (held ? 0 : 1, null, null)));

  @override
  Future<Map<String, DownloadTask>> active() async {
    final all = await _downloader.allTasks(group: group);
    final paused = {
      for (final task in await _storage.retrieveAllPausedTasks()) task.taskId,
    };
    return {
      for (final task in all.whereType<DownloadTask>())
        if (!paused.contains(task.taskId)) task.taskId: task,
    };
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
