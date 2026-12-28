import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:logging/logging.dart';

import '../platform/host_platform.dart';
import '../platform/platform_info.dart' show currentHostPlatform;
import 'offline_models.dart';
import 'offline_transfer.dart';

final _log = Logger('offline');

/// Download dei video sul PC (Windows, Linux), ad app aperta. La coda sta
/// solo in memoria: il token, negli header, non finisce mai su disco.
///
/// I byte vanno in `<targetPath>.part`; accanto, `.part.modified` ha il
/// `Last-Modified` della versione da cui vengono. Senza quello non si
/// riprende: non si saprebbe se il file sul server è ancora lo stesso.
class DioOfflineTransfer implements OfflineTransfer {
  DioOfflineTransfer({
    HttpClientAdapter? adapter,
    HostPlatform? platform,
    List<Duration> retryDelays = defaultRetryDelays,
    Duration stallTimeout = const Duration(seconds: 60),
    Duration progressInterval = const Duration(milliseconds: 500),
  })  : _platform = platform ?? currentHostPlatform(),
        _retryDelays = retryDelays,
        _progressInterval = progressInterval,
        _dio = Dio(BaseOptions(
          connectTimeout: const Duration(seconds: 20),
          // Vale fino agli header e poi tra un pezzo e l'altro.
          receiveTimeout: stallTimeout,
          responseType: ResponseType.stream,
          // Ogni stato si guarda in [_save].
          validateStatus: (_) => true,
        )) {
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  /// Attese tra un tentativo e l'altro; il conto riparte se sono arrivati
  /// byte nuovi.
  static const defaultRetryDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];

  final Dio _dio;
  final HostPlatform _platform;
  final List<Duration> _retryDelays;
  final Duration _progressInterval;
  final _events = StreamController<OfflineTransferEvent>.broadcast();

  /// In attesa, in ordine di arrivo.
  final _waiting = <_Job>[];

  /// L'unico che scrive. Resta qui finché non ha chiuso i suoi file, anche
  /// dopo una pausa: così lo stesso titolo rimesso subito in coda aspetta.
  _Job? _running;

  /// Pulizie in corso di download non attivi: chi riparte le aspetta.
  final _cleaning = <String, Future<void>>{};
  Future<void>? _disposed;

  @override
  Stream<OfflineTransferEvent> get events => _events.stream;

  /// La coda non sopravvive all'app: all'avvio è vuota.
  @override
  Future<Set<String>> restore() async {
    final running = _running;
    return {
      if (running != null && running.stop == null) running.id,
      for (final job in _waiting) job.id,
    };
  }

  @override
  Future<void> enqueue(OfflineTransferRequest request) async {
    if (_disposed != null) return;
    final running = _running;
    if (running != null && running.id == request.id && running.stop == null) {
      // Valgono dal prossimo tentativo: la risposta in corso è già aperta.
      running.headers = request.headers;
      return;
    }
    final waiting = _waiting.where((job) => job.id == request.id).firstOrNull;
    if (waiting != null) {
      waiting.headers = request.headers;
      return;
    }
    _waiting.add(_Job(request));
    // Se quello di prima si sta ancora fermando, lo dice [_run] dopo la pausa.
    if (running?.id != request.id) _emit(OfflineTransferQueued(request.id));
    _startNext();
  }

  /// Un id che non è in coda non ha niente da fermare: nessun evento.
  @override
  Future<void> pause(String id) async {
    if (_disposed != null) return;
    final waiting = _takeWaiting(id);
    final running = _running?.id == id ? _running : null;
    if (waiting != null) {
      // I byte che un annullamento sta togliendo non contano più.
      final removing =
          _cleaning.containsKey(id) || running?.stop == _Stop.cancel;
      _emit(OfflineTransferPaused(
          id, removing ? 0 : _partialLength(waiting.request.targetPath)));
    }
    if (running != null) {
      running.requestStop(_Stop.pause);
      await running.done.future;
    }
  }

  @override
  Future<void> cancel(String id, {required String? targetPath}) {
    _takeWaiting(id);
    final running = _running;
    if (running != null && running.id == id) {
      // Toglie i byte chi li sta scrivendo, dopo aver chiuso il file.
      running.requestStop(_Stop.cancel);
      return running.done.future;
    }
    if (targetPath == null) return Future.value();
    final previous = _cleaning[id] ?? Future<void>.value();
    final cleaning = previous.then((_) => _removeQuietly(_partial(targetPath)));
    _cleaning[id] = cleaning;
    return cleaning.whenComplete(() {
      if (identical(_cleaning[id], cleaning)) _cleaning.remove(id);
    });
  }

  /// Ferma tutto senza eventi; i byte restano per la prossima volta.
  @override
  Future<void> dispose() => _disposed ??= _dispose();

  Future<void> _dispose() async {
    _waiting.clear();
    final running = _running;
    if (running != null) {
      running.requestStop(_Stop.dispose);
      await running.done.future;
    }
    await Future.wait(_cleaning.values.toList());
    _dio.close(force: true);
    // Non si aspetta: un ascoltatore in pausa la terrebbe ferma.
    unawaited(_events.close());
  }

  _Job? _takeWaiting(String id) {
    final index = _waiting.indexWhere((job) => job.id == id);
    return index < 0 ? null : _waiting.removeAt(index);
  }

  void _emit(OfflineTransferEvent event) {
    if (_disposed == null) _events.add(event);
  }

  void _startNext() {
    if (_running != null || _waiting.isEmpty) return;
    final job = _running = _waiting.removeAt(0);
    unawaited(_run(job));
  }

  /// Un download dall'inizio alla fine. Non lancia mai: la coda deve andare
  /// avanti qualunque cosa succeda.
  Future<void> _run(_Job job) async {
    OfflineTransferEvent? end;
    try {
      await _cleaning[job.id];
      await _transfer(job);
      end = OfflineTransferCompleted(job.id);
    } on _Stopped {
      // L'evento, se serve, dipende da chi l'ha fermato.
    } on _Failed catch (error) {
      end = OfflineTransferFailed(job.id, error.failure);
    } on FileSystemException catch (error) {
      // Senza il percorso: basta il codice del sistema.
      _log.warning('download: errore del disco ${error.osError?.errorCode}');
      end = OfflineTransferFailed(
          job.id,
          _isDiskFull(error)
              ? OfflineFailure.noSpace
              : OfflineFailure.unknown);
    } on Object catch (error) {
      _log.warning('download: errore inatteso ${error.runtimeType}');
      end = OfflineTransferFailed(job.id, OfflineFailure.unknown);
    }
    if (job.stop == _Stop.cancel) {
      await _removeQuietly([
        ..._partial(job.request.targetPath),
        // Finito proprio mentre lo si annullava: nessuno lo sa.
        if (job.renamed) job.request.targetPath,
      ]);
    } else {
      if (end is OfflineTransferFailed) {
        _log.info('download fermo: ${end.failure.name}');
        if (end.failure != OfflineFailure.changed) _lastProgress(job);
      }
      _emit(end ??
          OfflineTransferPaused(
              job.id, _partialLength(job.request.targetPath)));
    }
    if (_waiting.any((waiting) => waiting.id == job.id)) {
      _emit(OfflineTransferQueued(job.id));
    }
    // Da qui in poi niente attese: chi chiama vede il download o in corso o
    // finito, mai a metà.
    _running = null;
    job.done.complete();
    _startNext();
  }

  /// Termina solo con il file al suo posto; altrimenti lancia.
  Future<void> _transfer(_Job job) async {
    job.throwIfStopped();
    final request = job.request;
    if (request.totalBytes <= 0) throw const _Failed(OfflineFailure.unknown);
    if (await _sizeOf(request.targetPath) == request.totalBytes) {
      await _removeQuietly(_partial(request.targetPath));
      return;
    }
    job.throwIfStopped();
    _emit(OfflineTransferStarted(job.id));
    await File(request.targetPath).parent.create(recursive: true);
    job.best = await _sizeOf(_partPath(request.targetPath)) ?? 0;
    var retries = 0;
    while (true) {
      job.throwIfStopped();
      job.advanced = false;
      final OfflineFailure failure;
      try {
        await _attempt(job);
        return;
      } on FileSystemException catch (error) {
        if (!_isLocked(error)) rethrow;
        failure = OfflineFailure.unknown;
        _log.info('download interrotto: file occupato');
      } on _Retry catch (error) {
        failure = OfflineFailure.network;
        _log.info('download interrotto: ${error.reason}');
      } on DioException catch (error) {
        failure = OfflineFailure.network;
        // Solo il tipo: il resto ha l'indirizzo e gli header.
        _log.info('download interrotto: ${error.type.name}');
      } on IOException catch (error) {
        failure = OfflineFailure.network;
        _log.info('download interrotto: ${error.runtimeType}');
      }
      // Una pausa arriva qui come richiesta annullata: non è un errore.
      job.throwIfStopped();
      if (job.advanced) retries = 0;
      if (retries == _retryDelays.length) throw _Failed(failure);
      await job.wait(_retryDelays[retries++]);
    }
  }

  Future<void> _attempt(_Job job) async {
    final request = job.request;
    final part = File(_partPath(request.targetPath));
    var offset = await _sizeOf(part.path) ?? 0;
    if (offset > request.totalBytes) {
      await _discard(request);
      offset = job.best = 0;
    }
    if (offset < request.totalBytes) {
      final modified = offset == 0 ? null : await _readModified(request);
      if (modified == null) offset = 0;
      job.received = offset;
      await _fetch(job, offset, modified);
    }
    // Riaperto apposta: può essere completo da una volta prima, con l'app
    // chiusa tra l'ultimo byte e la rinomina.
    final file = await part.open(mode: FileMode.writeOnlyAppend);
    try {
      if (await file.length() != request.totalBytes) {
        throw const _Retry('file parziale cambiato');
      }
      await file.flush();
    } finally {
      await file.close();
    }
    job.throwIfStopped();
    await part.rename(request.targetPath);
    job
      ..renamed = true
      ..received = request.totalBytes;
    await _removeQuietly([_modifiedPath(request.targetPath)]);
    _lastProgress(job);
  }

  Future<void> _fetch(_Job job, int offset, DateTime? modified) async {
    final token = CancelToken();
    job
      ..throwIfStopped()
      ..token = token;
    try {
      final response = await _dio.getUri<ResponseBody>(
        job.request.url,
        cancelToken: token,
        options: Options(headers: {
          ...job.headers,
          // Un proxy che comprime cambierebbe il conto dei byte.
          HttpHeaders.acceptEncodingHeader: 'identity',
          if (modified != null) ...{
            HttpHeaders.rangeHeader: 'bytes=$offset-',
            HttpHeaders.ifRangeHeader: HttpDate.format(modified),
          },
        }),
      );
      await _save(job, response, offset, modified);
    } finally {
      job.token = null;
      // Senza, dio continuerebbe a ricevere un corpo lasciato a metà.
      token.cancel();
    }
  }

  /// Scrive la risposta nel file parziale. Aggiunge solo a una 206 che parte
  /// dal punto esatto, della stessa versione del file.
  Future<void> _save(_Job job, Response<ResponseBody> response, int offset,
      DateTime? modified) async {
    final request = job.request;
    final part = File(_partPath(request.targetPath));
    String? header(String name) => response.headers[name]?.firstOrNull;
    final served = _parseDate(header(HttpHeaders.lastModifiedHeader));
    final otherVersion =
        modified != null && served != null && served != modified;
    // Un file nuovo riparte da zero: i suoi byte sono tutti nuovi.
    if (otherVersion) job.best = 0;

    final RandomAccessFile file;
    switch (response.statusCode) {
      case HttpStatus.partialContent:
        final range = _ContentRange.parse(header('content-range'));
        final total = range?.total;
        if (total != null && total != request.totalBytes) {
          await _discard(request);
          throw const _Failed(OfflineFailure.changed);
        }
        // `If-Range` non basta: ASP.NET accetta anche un file con una data
        // più vecchia, come quello rimesso da un backup.
        if (modified == null ||
            otherVersion ||
            total == null ||
            range?.start != offset) {
          await _discard(request);
          throw const _Retry('intervallo non utilizzabile');
        }
        file = await part.open(mode: FileMode.writeOnlyAppend);
      case HttpStatus.ok:
        // Una pagina di un proxy o della rete dell'albergo, non il video: i
        // byte già presi restano.
        if (header(HttpHeaders.contentTypeHeader)
                ?.toLowerCase()
                .startsWith('text/html') ??
            false) {
          throw const _Retry('una pagina al posto del video');
        }
        final length =
            int.tryParse(header(HttpHeaders.contentLengthHeader) ?? '');
        if (length != null && length != request.totalBytes) {
          await _discard(request);
          throw const _Failed(OfflineFailure.changed);
        }
        offset = 0;
        file = await _restart(request, served);
      case HttpStatus.requestedRangeNotSatisfiable:
        final total = _ContentRange.parse(header('content-range'))?.total;
        await _discard(request);
        if (total != null && total != request.totalBytes) {
          throw const _Failed(OfflineFailure.changed);
        }
        throw const _Retry('intervallo rifiutato');
      case final status:
        throw _errorFor(status);
    }

    var received = job.received = offset;
    try {
      if (await file.length() != offset) {
        throw const _Retry('file parziale cambiato');
      }
      await for (final Uint8List chunk in response.data!.stream) {
        received += chunk.length;
        if (received > request.totalBytes) break;
        await file.writeFrom(chunk);
        job.addReceived(received);
        job.throwIfStopped();
        _progress(job);
      }
    } finally {
      await file.close();
    }
    if (received > request.totalBytes) {
      await _discard(request);
      throw const _Failed(OfflineFailure.changed);
    }
    // Se il file sul server è davvero più corto, lo dirà la 416 alla
    // prossima richiesta.
    if (received < request.totalBytes) {
      throw const _Retry('risposta incompleta');
    }
  }

  /// Svuota il file parziale. La data vecchia si toglie prima e quella nuova
  /// si scrive a file vuoto: in nessun momento una data sta accanto ai byte
  /// di un'altra versione.
  Future<RandomAccessFile> _restart(
      OfflineTransferRequest request, DateTime? modified) async {
    final sidecar = File(_modifiedPath(request.targetPath));
    await _delete(sidecar);
    final file = await File(_partPath(request.targetPath))
        .open(mode: FileMode.writeOnly);
    try {
      if (modified != null) {
        await sidecar.writeAsString(HttpDate.format(modified), flush: true);
      }
      return file;
    } on Object {
      await file.close();
      rethrow;
    }
  }

  static Object _errorFor(int? status) => switch (status) {
        HttpStatus.unauthorized => const _Failed(OfflineFailure.unauthorized),
        HttpStatus.forbidden => const _Failed(OfflineFailure.forbidden),
        HttpStatus.notFound ||
        HttpStatus.gone =>
          const _Failed(OfflineFailure.notFound),
        HttpStatus.requestTimeout ||
        HttpStatus.tooManyRequests =>
          _Retry('stato $status'),
        // Le altre 4xx non cambiano riprovando; le 5xx sono spesso un
        // riavvio del server.
        != null && >= 400 && < 500 => const _Failed(OfflineFailure.unknown),
        _ => _Retry('stato $status'),
      };

  /// Al massimo un evento ogni [_progressInterval].
  void _progress(_Job job) {
    final sinceLast = job.sinceProgress;
    if (sinceLast.isRunning && sinceLast.elapsed < _progressInterval) return;
    sinceLast
      ..reset()
      ..start();
    _emitProgress(job);
  }

  /// Il valore finale, che [_progress] può aver saltato.
  void _lastProgress(_Job job) {
    if (job.reported != job.received) _emitProgress(job);
  }

  void _emitProgress(_Job job) {
    if (job.stop != null) return;
    job.reported = job.received;
    _emit(OfflineTransferProgress(job.id, job.received));
  }

  bool _isDiskFull(FileSystemException error) =>
      switch (error.osError?.errorCode) {
        // ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL.
        39 || 112 => _platform == HostPlatform.windows,
        // ENOSPC, EDQUOT.
        28 || 122 => _platform != HostPlatform.windows,
        _ => false,
      };

  /// ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION: su Windows l'antivirus
  /// può tenere aperto per un momento un file appena scritto.
  bool _isLocked(FileSystemException error) =>
      _platform == HostPlatform.windows &&
      const {32, 33}.contains(error.osError?.errorCode);

  static String _partPath(String targetPath) => '$targetPath.part';

  static String _modifiedPath(String targetPath) =>
      '${_partPath(targetPath)}.modified';

  /// La data per prima: se ci si ferma a metà, i byte senza data non si
  /// riprendono.
  static List<String> _partial(String targetPath) =>
      [_modifiedPath(targetPath), _partPath(targetPath)];

  /// `null` se non è un file.
  static Future<int?> _sizeOf(String path) async {
    final stat = await FileStat.stat(path);
    return stat.type == FileSystemEntityType.file ? stat.size : null;
  }

  /// Sincrono: l'evento di pausa parte prima di qualunque altra chiamata.
  static int _partialLength(String targetPath) {
    final stat = FileStat.statSync(_partPath(targetPath));
    return stat.type == FileSystemEntityType.file ? stat.size : 0;
  }

  static Future<DateTime?> _readModified(OfflineTransferRequest request) async {
    try {
      final bytes =
          await File(_modifiedPath(request.targetPath)).readAsBytes();
      return _parseDate(latin1.decode(bytes));
    } on PathNotFoundException {
      return null;
    }
  }

  static DateTime? _parseDate(String? value) {
    if (value == null) return null;
    try {
      return HttpDate.parse(value);
    } on Exception {
      return null;
    }
  }

  static Future<void> _discard(OfflineTransferRequest request) async {
    for (final path in _partial(request.targetPath)) {
      await _delete(File(path));
    }
  }

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // Già assente.
    }
  }

  static Future<void> _removeQuietly(List<String> paths) async {
    for (final path in paths) {
      try {
        await _delete(File(path));
      } on Object catch (error) {
        _log.warning('download: file non tolto (${error.runtimeType})');
      }
    }
  }
}

/// Chi ha fermato un download; vale il più alto.
enum _Stop { pause, dispose, cancel }

class _Job {
  _Job(this.request) : headers = request.headers;

  final OfflineTransferRequest request;

  /// Quelli dell'ultimo `enqueue`: il token può cambiare durante l'attesa.
  Map<String, String> headers;
  String get id => request.id;

  _Stop? stop;

  /// Della richiesta in corso.
  CancelToken? token;
  final _stopRequested = Completer<void>();

  /// I file sono chiusi e la coda può andare avanti.
  final done = Completer<void>();

  /// Byte buoni nel file parziale.
  int received = 0;

  /// Il punto più lontano raggiunto. Un server che ignora `Range` rimanda
  /// sempre gli stessi byte: non contano come nuovi, se no i tentativi non
  /// finirebbero mai.
  int best = 0;

  /// Questo tentativo ha portato byte nuovi.
  bool advanced = false;

  /// Il file finito è al suo posto, messo da questo download.
  bool renamed = false;

  /// Ultimo avanzamento mandato.
  int reported = 0;
  final sinceProgress = Stopwatch();

  void addReceived(int total) {
    received = total;
    if (total <= best) return;
    best = total;
    advanced = true;
  }

  void requestStop(_Stop reason) {
    final current = stop;
    if (current == null || reason.index > current.index) stop = reason;
    token?.cancel();
    if (!_stopRequested.isCompleted) _stopRequested.complete();
  }

  void throwIfStopped() {
    if (stop != null) throw const _Stopped();
  }

  /// Aspetta [duration], o meno se il download viene fermato.
  Future<void> wait(Duration duration) async {
    final elapsed = Completer<void>();
    final timer = Timer(duration, elapsed.complete);
    await Future.any([elapsed.future, _stopRequested.future]);
    timer.cancel();
  }
}

class _Stopped implements Exception {
  const _Stopped();
}

/// Errore definitivo.
class _Failed implements Exception {
  const _Failed(this.failure);

  final OfflineFailure failure;
}

/// Errore che può passare da solo.
class _Retry implements Exception {
  const _Retry(this.reason);

  final String reason;
}

/// `bytes 100-999/1000`, oppure `bytes */1000` di una 416.
class _ContentRange {
  const _ContentRange(this.start, this.total);

  static _ContentRange? parse(String? value) {
    final match = RegExp(r'^bytes\s+(?:(\d+)-\d+|\*)/(\d+|\*)$')
        .firstMatch(value?.trim().toLowerCase() ?? '');
    if (match == null) return null;
    return _ContentRange(
        int.tryParse(match[1] ?? ''), int.tryParse(match[2]!));
  }

  final int? start;
  final int? total;
}
