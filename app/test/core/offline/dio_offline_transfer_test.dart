import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:wonderflix/core/offline/dio_offline_transfer.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_transfer.dart';
import 'package:wonderflix/core/platform/host_platform.dart';

final _v1 = DateTime.utc(2026, 1, 2, 3, 4, 5);

/// Un server vero su loopback, con le regole di `PhysicalFile` di ASP.NET:
/// `Range`, `If-Range` sulla data, `Last-Modified`, niente `ETag`.
class _Server {
  _Server._(this._http) {
    _http.listen((request) => _serve(request).catchError((Object _) {}));
  }

  static Future<_Server> start() async =>
      _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _http;
  List<int> bytes = List.generate(100000, (i) => (i * 7 + i ~/ 256) % 256);
  DateTime modified = _v1;

  /// `Range` di ogni richiesta (`null` se non c'era), e gli altri header.
  final ranges = <String?>[];
  final headers = <HttpHeaders>[];

  /// Per la richiesta numero n (da 0): `true` se ha già risposto lui.
  Future<bool> Function(int n, HttpRequest request)? intercept;

  /// Quanti byte del corpo mandare prima di chiudere la connessione, o di
  /// lasciarla ferma ([stall]). `null`: tutti.
  int? Function(int n) cutAfter = (_) => null;
  bool stall = false;
  bool supportsRange = true;
  int open = 0;
  int maxOpen = 0;
  final _stalled = <Socket>[];

  Uri url([String id = 'm1']) => Uri.parse(
      'http://${_http.address.address}:${_http.port}/Items/$id/Download');

  Future<void> _serve(HttpRequest request) async {
    final n = ranges.length;
    ranges.add(request.headers.value('range'));
    headers.add(request.headers);
    if (await intercept?.call(n, request) ?? false) return;
    final response = request.response;
    var start = 0;
    final range = RegExp(r'^bytes=(\d+)-$')
        .firstMatch(request.headers.value('range') ?? '');
    final ifRange = request.headers.value('if-range');
    // ASP.NET serve l'intervallo anche se il file ha una data più vecchia.
    final sameFile =
        ifRange == null || !modified.isAfter(HttpDate.parse(ifRange));
    if (supportsRange && range != null && sameFile) {
      start = int.parse(range[1]!);
      if (start >= bytes.length) {
        response.statusCode = 416;
        response.headers.set('content-range', 'bytes */${bytes.length}');
        await response.close();
        return;
      }
      response.statusCode = 206;
      response.headers.set('content-range',
          'bytes $start-${bytes.length - 1}/${bytes.length}');
    }
    response.headers.set('last-modified', HttpDate.format(modified));
    await send(response, bytes.sublist(start), cut: cutAfter(n));
  }

  Future<void> send(HttpResponse response, List<int> body, {int? cut}) async {
    response.contentLength = body.length;
    maxOpen = max(maxOpen, ++open);
    try {
      if (cut == null) {
        response.add(body);
        await response.close();
        return;
      }
      final socket = await response.detachSocket();
      socket.add(body.sublist(0, min(cut, body.length)));
      await socket.flush();
      if (stall) {
        _stalled.add(socket);
        await socket.drain<void>().catchError((Object _) {});
      } else {
        await socket.close();
      }
    } finally {
      open--;
    }
  }

  Future<void> close() async {
    for (final socket in _stalled) {
      socket.destroy();
    }
    await _http.close(force: true);
  }
}

/// Disco che fallisce su un file: `code` è l'errore del sistema.
final class _FailingDisk extends IOOverrides {
  _FailingDisk(this.path, this.code);

  final String path;
  final int code;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == this.path ? _FailingFile(file, code) : file;
  }
}

/// Disco che ci mette un po' a cancellare un file.
final class _SlowDelete extends IOOverrides {
  _SlowDelete(this.path);

  final String path;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == this.path ? _SlowFile(file) : file;
  }
}

class _SlowFile extends Fake implements File {
  _SlowFile(this.file);

  final File file;

  @override
  Future<File> delete({bool recursive = false}) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await file.delete();
    return this;
  }
}

class _FailingFile extends Fake implements File {
  _FailingFile(this.file, this.code);

  final File file;
  final int code;

  @override
  String get path => file.path;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _FailingAccess(await file.open(mode: mode), code);
}

class _FailingAccess extends Fake implements RandomAccessFile {
  _FailingAccess(this.file, this.code);

  final RandomAccessFile file;
  final int code;

  @override
  Future<int> length() => file.length();

  @override
  Future<RandomAccessFile> writeFrom(List<int> buffer,
          [int start = 0, int? end]) async =>
      throw FileSystemException('write', 'segreto', OSError('', code));

  @override
  Future<void> close() => file.close();
}

void main() {
  late Directory root;
  late _Server server;
  late DioOfflineTransfer transfer;
  late List<OfflineTransferEvent> events;

  DioOfflineTransfer create({
    HostPlatform platform = HostPlatform.linux,
    int retries = 5,
    Duration retryDelay = Duration.zero,
    Duration stallTimeout = const Duration(seconds: 20),
    Duration progressInterval = Duration.zero,
  }) {
    final created = DioOfflineTransfer(
      platform: platform,
      retryDelays: List.filled(retries, retryDelay),
      stallTimeout: stallTimeout,
      progressInterval: progressInterval,
    );
    events = [];
    created.events.listen(events.add);
    addTearDown(created.dispose);
    return created;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('wf-transfer-test');
    server = await _Server.start();
    transfer = create();
  });
  tearDown(() async {
    await transfer.dispose();
    await server.close();
    await root.delete(recursive: true);
  });

  File target([String id = 'm1']) => File(
      '${root.path}${Platform.pathSeparator}$id${Platform.pathSeparator}'
      'video.mkv');
  File part([String id = 'm1']) => File('${target(id).path}.part');
  File sidecar([String id = 'm1']) => File('${part(id).path}.modified');

  OfflineTransferRequest request([String id = 'm1', int? totalBytes]) =>
      OfflineTransferRequest(
        id: id,
        url: server.url(id),
        headers: const {'Authorization': 'MediaBrowser Token="segreto"'},
        targetPath: target(id).path,
        totalBytes: totalBytes ?? server.bytes.length,
        title: 'Film',
      );

  /// Lascia un parziale di una sessione prima.
  void leavePartial(List<int> bytes, {DateTime? modified, String id = 'm1'}) {
    part(id).createSync(recursive: true);
    part(id).writeAsBytesSync(bytes);
    if (modified != null) {
      sidecar(id).writeAsStringSync(HttpDate.format(modified));
    }
  }

  Future<void> until(bool Function() condition) async {
    final limit = Stopwatch()..start();
    while (!condition()) {
      if (limit.elapsed > const Duration(seconds: 15)) {
        fail('attesa scaduta; eventi: ${events.map((e) => e.runtimeType)}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  bool ended(OfflineTransferEvent event) =>
      event is OfflineTransferCompleted ||
      event is OfflineTransferFailed ||
      event is OfflineTransferPaused;

  Future<OfflineTransferEvent> end([String id = 'm1']) async {
    bool mine(OfflineTransferEvent event) => event.id == id && ended(event);
    await until(() => events.any(mine));
    return events.firstWhere(mine);
  }

  Future<void> expectCompleted([String id = 'm1']) async {
    expect(await end(id), isA<OfflineTransferCompleted>());
    expect(target(id).readAsBytesSync(), server.bytes);
    expect(part(id).existsSync(), isFalse);
    expect(sidecar(id).existsSync(), isFalse);
  }

  Future<void> expectFailed(OfflineFailure failure,
      [String id = 'm1']) async {
    final event = await end(id);
    expect(event, isA<OfflineTransferFailed>());
    expect((event as OfflineTransferFailed).failure, failure);
    expect(target(id).existsSync(), isFalse);
  }

  List<int> progress() => [
        for (final event in events)
          if (event is OfflineTransferProgress) event.receivedBytes,
      ];

  group('dall\'inizio alla fine', () {
    test('scarica, verifica e mette il file al suo posto', () async {
      await transfer.enqueue(request());
      expect(await transfer.restore(), {'m1'});
      await expectCompleted();
      expect(events[0], isA<OfflineTransferQueued>());
      expect(events[1], isA<OfflineTransferStarted>());
      expect(progress().last, server.bytes.length);
      expect(server.ranges, [null]);
      expect(server.headers.single.value('authorization'),
          'MediaBrowser Token="segreto"');
      expect(server.headers.single.value('accept-encoding'), 'identity');
      expect(await transfer.restore(), isEmpty);
    });

    test('un file già al suo posto è completo subito', () async {
      leavePartial([1, 2, 3], modified: _v1);
      target().writeAsBytesSync(server.bytes);
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, isEmpty);
    });

    test('un file al suo posto ma di un\'altra misura si sostituisce',
        () async {
      target()
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
      await transfer.enqueue(request());
      await expectCompleted();
    });

    test('avanzamento: pochi eventi, e sempre l\'ultimo', () async {
      // A pezzi, uno alla volta: se no il client li riceve tutti insieme.
      server.intercept = (_, request) async {
        final response = request.response
          ..contentLength = server.bytes.length;
        for (var i = 0; i < 10; i++) {
          response.add(server.bytes.sublist(i * 10000, (i + 1) * 10000));
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await response.close();
        return true;
      };
      transfer = create(progressInterval: const Duration(minutes: 1));
      await transfer.enqueue(request());
      await expectCompleted();
      expect(progress(), hasLength(2));
      expect(progress().last, server.bytes.length);
    });

    test('senza una dimensione attesa non si parte', () async {
      await transfer.enqueue(request('m1', 0));
      await expectFailed(OfflineFailure.unknown);
      expect(server.ranges, isEmpty);
    });
  });

  group('ripresa', () {
    test('dopo un\'interruzione chiede solo il resto', () async {
      server.cutAfter = (n) => n == 0 ? 40000 : null;
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, [null, 'bytes=40000-']);
      expect(server.headers.last.value('if-range'), HttpDate.format(_v1));
    });

    test('riprende il parziale di una sessione prima', () async {
      leavePartial(server.bytes.sublist(0, 1234), modified: _v1);
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=1234-']);
    });

    test('senza data, o con una data illeggibile, riparte da zero', () async {
      leavePartial(List.filled(1234, 1));
      await transfer.enqueue(request());
      await expectCompleted();
      leavePartial(List.filled(1234, 1), id: 'm2');
      sidecar('m2').writeAsBytesSync([0xff, 0x00, 0x0a]);
      await transfer.enqueue(request('m2'));
      await expectCompleted('m2');
      expect(server.ranges, [null, null]);
    });

    test('200 a una richiesta con Range: da zero', () async {
      server.supportsRange = false;
      leavePartial(List.filled(50000, 1), modified: _v1);
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=50000-']);
    });

    test('200 senza data: la data vecchia non vale per i byte nuovi',
        () async {
      leavePartial(List.filled(50000, 1), modified: _v1);
      server.intercept = (n, request) async {
        if (n > 0) return false;
        await server.send(request.response, server.bytes, cut: 10000);
        return true;
      };
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=50000-', null]);
    });

    test('file più nuovo sul server, stessa misura: da zero', () async {
      leavePartial(List.filled(50000, 1), modified: _v1);
      server
        ..modified = _v1.add(const Duration(days: 1))
        ..cutAfter = (n) => n == 0 ? 10000 : null;
      await transfer.enqueue(request());
      await expectCompleted();
      // La seconda richiesta riprende con la data nuova.
      expect(server.ranges, ['bytes=50000-', 'bytes=10000-']);
      expect(server.headers.last.value('if-range'),
          HttpDate.format(server.modified));
    });

    test('file più vecchio sul server: la 206 non si aggiunge', () async {
      leavePartial(List.filled(50000, 1), modified: _v1);
      server.modified = _v1.subtract(const Duration(days: 1));
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=50000-', null]);
    });

    for (final contentRange in [
      'bytes 49999-99999/100000',
      'bytes 50000-99999/*',
      'rotto',
      null,
    ]) {
      test('206 con Content-Range $contentRange: non si aggiunge', () async {
        leavePartial(server.bytes.sublist(0, 50000), modified: _v1);
        server.intercept = (n, request) async {
          if (n > 0) return false;
          final response = request.response..statusCode = 206;
          if (contentRange != null) {
            response.headers.set('content-range', contentRange);
          }
          await server.send(response, List.filled(50000, 9));
          return true;
        };
        await transfer.enqueue(request());
        await expectCompleted();
        expect(server.ranges, ['bytes=50000-', null]);
      });
    }

    test('parziale già completo: niente rete', () async {
      leavePartial(server.bytes, modified: _v1);
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, isEmpty);
      expect(progress(), [server.bytes.length]);
    });

    test('parziale più lungo del totale: da zero', () async {
      leavePartial([...server.bytes, 1, 2], modified: _v1);
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, [null]);
    });

    test('416 con il totale atteso: da zero', () async {
      leavePartial(server.bytes.sublist(0, 50000), modified: _v1);
      server.intercept = (n, request) async {
        if (n > 0) return false;
        request.response
          ..statusCode = 416
          ..headers.set('content-range', 'bytes */100000');
        await request.response.close();
        return true;
      };
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=50000-', null]);
    });

    test('una pagina HTML con stato 200 non cancella i byte', () async {
      leavePartial(server.bytes.sublist(0, 50000), modified: _v1);
      server.intercept = (n, request) async {
        if (n > 0) return false;
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html>Accedi al Wi-Fi</html>');
        await request.response.close();
        return true;
      };
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, ['bytes=50000-', 'bytes=50000-']);
    });
  });

  group('un\'altra dimensione', () {
    Future<void> expectChanged() async {
      await expectFailed(OfflineFailure.changed);
      expect(part().existsSync(), isFalse);
      expect(sidecar().existsSync(), isFalse);
      expect(server.ranges, hasLength(1));
    }

    test('nella 200', () async {
      await transfer.enqueue(request('m1', server.bytes.length + 1));
      await expectChanged();
    });

    test('nella 206', () async {
      leavePartial(server.bytes.sublist(0, 50000), modified: _v1);
      await transfer.enqueue(request('m1', server.bytes.length + 1));
      await expectChanged();
    });

    test('nella 416', () async {
      leavePartial(List.filled(100005, 1), modified: _v1);
      await transfer.enqueue(request('m1', 100010));
      await expectChanged();
    });

    test('più byte del previsto senza Content-Length', () async {
      server.intercept = (_, request) async {
        request.response.add(server.bytes);
        await request.response.close();
        return true;
      };
      await transfer.enqueue(request('m1', server.bytes.length - 1));
      await expectChanged();
    });
  });

  group('errori', () {
    for (final (status, failure) in [
      (401, OfflineFailure.unauthorized),
      (403, OfflineFailure.forbidden),
      (404, OfflineFailure.notFound),
    ]) {
      test('$status: fallisce subito e i byte restano', () async {
        leavePartial(server.bytes.sublist(0, 500), modified: _v1);
        server.intercept = (_, request) async {
          request.response.statusCode = status;
          await request.response.close();
          return true;
        };
        await transfer.enqueue(request());
        await expectFailed(failure);
        expect(server.ranges, hasLength(1));
        expect(part().lengthSync(), 500);
        expect(sidecar().existsSync(), isTrue);
      });
    }

    test('503: finiti i tentativi, rete', () async {
      server.intercept = (_, request) async {
        request.response.statusCode = 503;
        await request.response.close();
        return true;
      };
      await transfer.enqueue(request());
      await expectFailed(OfflineFailure.network);
      expect(server.ranges, hasLength(6));
    });

    test('server spento: rete', () async {
      final gone = request();
      await server.close();
      await transfer.enqueue(gone);
      await expectFailed(OfflineFailure.network);
    });

    test('il conto riparte quando arrivano byte nuovi', () async {
      transfer = create(retries: 1);
      server.cutAfter = (n) => n < 8 ? 10000 : null;
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, hasLength(9));
    });

    test('gli stessi byte da capo non contano come nuovi', () async {
      transfer = create(retries: 3);
      server
        ..supportsRange = false
        ..cutAfter = (_) => 10000;
      await transfer.enqueue(request());
      await expectFailed(OfflineFailure.network);
      // Il primo porta byte nuovi, poi tre tentativi.
      expect(server.ranges, hasLength(4));
      expect(part().lengthSync(), 10000);
    });

    test('dopo un file nuovo il conto parte dai suoi byte', () async {
      transfer = create(retries: 1);
      leavePartial(List.filled(90000, 1), modified: _v1);
      server
        ..modified = _v1.add(const Duration(days: 1))
        ..cutAfter = (n) => n < 4 ? 10000 : null;
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, hasLength(5));
    });

    test('una risposta scartata non resta aperta', () async {
      server
        ..stall = true
        ..intercept = (_, request) async {
          request.response.statusCode = 404;
          await server.send(request.response, server.bytes, cut: 10);
          return true;
        };
      await transfer.enqueue(request());
      await expectFailed(OfflineFailure.notFound);
      expect(server.maxOpen, 1);
      await until(() => server.open == 0);
    });

    test('connessione ferma: scade e riprende', () async {
      transfer = create(stallTimeout: const Duration(milliseconds: 300));
      server
        ..stall = true
        ..cutAfter = (n) => n == 0 ? 40000 : null;
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, [null, 'bytes=40000-']);
    });

    for (final (platform, code, failure) in [
      (HostPlatform.linux, 28, OfflineFailure.noSpace),
      (HostPlatform.windows, 112, OfflineFailure.noSpace),
      (HostPlatform.windows, 39, OfflineFailure.noSpace),
      (HostPlatform.linux, 5, OfflineFailure.unknown),
    ]) {
      test('errore $code del disco su ${platform.name}: ${failure.name}',
          () async {
        transfer = create(platform: platform);
        await IOOverrides.runWithIOOverrides(
            () => transfer.enqueue(request()),
            _FailingDisk(part().path, code));
        await transfer.enqueue(request('m2'));
        await expectFailed(failure);
        await expectCompleted('m2');
        expect(server.ranges, hasLength(2));
      });
    }

    test('Windows: un file occupato si riprova', () async {
      transfer = create(platform: HostPlatform.windows, retries: 2);
      await IOOverrides.runWithIOOverrides(
          () => transfer.enqueue(request()), _FailingDisk(part().path, 32));
      await expectFailed(OfflineFailure.unknown);
      expect(server.ranges, hasLength(3));
    });

    test('cartella impossibile da creare: evento, e la coda va avanti',
        () async {
      File('${root.path}${Platform.pathSeparator}m1').writeAsStringSync('');
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await expectFailed(OfflineFailure.unknown);
      await expectCompleted('m2');
    });

    test('nei log niente token, indirizzi o percorsi', () async {
      final previous = Logger.root.level;
      Logger.root.level = Level.ALL;
      final lines = <String>[];
      final subscription = Logger.root.onRecord.listen(
          (r) => lines.add('${r.message} ${r.error} ${r.stackTrace}'));
      addTearDown(() {
        Logger.root.level = previous;
        return subscription.cancel();
      });
      server.cutAfter = (_) => 0;
      await transfer.enqueue(request());
      await expectFailed(OfflineFailure.network);
      await IOOverrides.runWithIOOverrides(
          () => transfer.enqueue(request('m2')),
          _FailingDisk(part('m2').path, 28));
      server.cutAfter = (_) => null;
      await expectFailed(OfflineFailure.noSpace, 'm2');
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line, isNot(contains('segreto')));
        expect(line, isNot(contains('http')));
        expect(line, isNot(contains(root.path)));
      }
    });
  });

  group('coda', () {
    /// Il server manda i primi 40000 byte di ogni richiesta e poi tace.
    void stallAll() => server
      ..stall = true
      ..cutAfter = (_) => 40000;

    Future<void> receiving([String id = 'm1']) =>
        until(() => part(id).existsSync() && part(id).lengthSync() == 40000);

    void answerAll() => server.cutAfter = (_) => null;

    test('uno alla volta, in ordine', () async {
      for (final id in ['m1', 'm2', 'm3']) {
        await transfer.enqueue(request(id));
      }
      expect(await transfer.restore(), {'m1', 'm2', 'm3'});
      for (final id in ['m1', 'm2', 'm3']) {
        await expectCompleted(id);
      }
      expect(server.maxOpen, 1);
      expect([
        for (final event in events)
          if (event is OfflineTransferStarted || ended(event))
            '${event.id} ${event is OfflineTransferStarted}',
      ], [
        'm1 true', 'm1 false', 'm2 true', 'm2 false', 'm3 true', 'm3 false', //
      ]);
    });

    test('un id già in corso o in attesa non si aggiunge', () async {
      stallAll();
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      answerAll();
      await transfer.pause('m1');
      await expectCompleted('m2');
      await pumpEventQueue();
      expect(events.whereType<OfflineTransferStarted>(), hasLength(2));
      expect(server.ranges, hasLength(2));
    });

    test('pausa: i byte restano e la coda va avanti', () async {
      stallAll();
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      answerAll();
      await transfer.pause('m1');
      await expectCompleted('m2');
      final paused = await end() as OfflineTransferPaused;
      expect(paused.receivedBytes, 40000);
      expect(part().lengthSync(), 40000);
      expect(target().existsSync(), isFalse);
      events.clear();
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, [null, null, 'bytes=40000-']);
    });

    test('pausa di uno in attesa', () async {
      stallAll();
      leavePartial([1, 2, 3], modified: _v1, id: 'm2');
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      await transfer.pause('m2');
      final paused = await end('m2') as OfflineTransferPaused;
      expect(paused.receivedBytes, 3);
      expect(await transfer.restore(), {'m1'});
      expect(server.ranges, hasLength(1));
    });

    test('pausa durante l\'attesa tra due tentativi', () async {
      transfer = create(retryDelay: const Duration(hours: 1));
      server.cutAfter = (_) => 40000;
      await transfer.enqueue(request());
      await receiving();
      await until(() => server.open == 0);
      await transfer.pause('m1');
      expect(await end(), isA<OfflineTransferPaused>());
    });

    test('pausa di un id sconosciuto: niente', () async {
      await transfer.pause('altro');
      await pumpEventQueue();
      expect(events, isEmpty);
    });

    test('pausa e subito di nuovo in coda: un solo download per volta',
        () async {
      stallAll();
      await transfer.enqueue(request());
      await receiving();
      answerAll();
      for (var i = 0; i < 5; i++) {
        unawaited(transfer.pause('m1'));
        unawaited(transfer.enqueue(request()));
      }
      await until(() => events.any((e) => e is OfflineTransferCompleted));
      await pumpEventQueue();
      expect(target().readAsBytesSync(), server.bytes);
      expect(events.last, isA<OfflineTransferCompleted>());
      expect(server.ranges, [null, 'bytes=40000-']);
    });

    test('di nuovo in coda mentre si ferma: "in coda" arriva dopo la pausa',
        () async {
      stallAll();
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      final pausing = transfer.pause('m1');
      await transfer.enqueue(request());
      await pausing;
      await pumpEventQueue();
      final mine = [
        for (final event in events)
          if (event.id == 'm1' && event is! OfflineTransferProgress)
            event.runtimeType,
      ];
      expect(mine, [
        OfflineTransferQueued,
        OfflineTransferStarted,
        OfflineTransferPaused,
        OfflineTransferQueued,
      ]);
    });

    test('un enqueue ripetuto cambia solo gli header', () async {
      OfflineTransferRequest renewed(String id) {
        final old = request(id);
        return OfflineTransferRequest(
          id: old.id,
          url: old.url,
          headers: const {'Authorization': 'nuovo'},
          targetPath: old.targetPath,
          totalBytes: old.totalBytes,
          title: old.title,
        );
      }

      server.cutAfter = (n) => n == 0 ? 40000 : null;
      transfer = create(retryDelay: const Duration(milliseconds: 200));
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      events.clear();
      await transfer.enqueue(renewed('m1'));
      await transfer.enqueue(renewed('m2'));
      await pumpEventQueue();
      expect(events.whereType<OfflineTransferQueued>(), isEmpty);
      await expectCompleted('m1');
      await expectCompleted('m2');
      // Il primo tentativo era già partito; dopo vale il token nuovo.
      expect([for (final h in server.headers) h.value('authorization')],
          ['MediaBrowser Token="segreto"', 'nuovo', 'nuovo']);
      expect(server.ranges, [null, 'bytes=40000-', null]);
    });

    test('annullato in corso: byte tolti, nessun evento', () async {
      stallAll();
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      await pumpEventQueue();
      events.clear();
      answerAll();
      await transfer.cancel('m1', targetPath: target().path);
      expect(part().existsSync(), isFalse);
      expect(sidecar().existsSync(), isFalse);
      await expectCompleted('m2');
      expect(events.where((e) => e.id == 'm1'), isEmpty);
    });

    test('annullato in attesa o non in coda: via anche i resti', () async {
      stallAll();
      leavePartial([1, 2, 3], modified: _v1, id: 'm2');
      leavePartial([1, 2, 3], modified: _v1, id: 'm3');
      target('m3').writeAsBytesSync([1]);
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      events.clear();
      await transfer.cancel('m2', targetPath: target('m2').path);
      await transfer.cancel('m3', targetPath: target('m3').path);
      await transfer.cancel('m4', targetPath: target('m4').path);
      for (final id in ['m2', 'm3']) {
        expect(part(id).existsSync(), isFalse);
        expect(sidecar(id).existsSync(), isFalse);
      }
      // Un file finito non è un resto.
      expect(target('m3').existsSync(), isTrue);
      expect(events.where((e) => e.id != 'm1'), isEmpty);
      expect(await transfer.restore(), {'m1'});
    });

    test('annullato e subito di nuovo in coda: riparte da zero', () async {
      stallAll();
      await transfer.enqueue(request());
      await receiving();
      answerAll();
      unawaited(transfer.cancel('m1', targetPath: target().path));
      await transfer.enqueue(request());
      await expectCompleted();
      expect(server.ranges, [null, null]);

      leavePartial(List.filled(500, 1), modified: _v1, id: 'm2');
      unawaited(IOOverrides.runWithIOOverrides(
          () => transfer.cancel('m2', targetPath: target('m2').path),
          _SlowDelete(sidecar('m2').path)));
      await transfer.enqueue(request('m2'));
      await expectCompleted('m2');
      expect(server.ranges, [null, null, null]);
    });

    test('annullato mentre va in pausa: nessun evento', () async {
      stallAll();
      await transfer.enqueue(request());
      await receiving();
      await pumpEventQueue();
      events.clear();
      final pausing = transfer.pause('m1');
      await transfer.cancel('m1', targetPath: target().path);
      await pausing;
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(part().existsSync(), isFalse);
    });

    test('chiuso a metà: niente eventi, i byte restano', () async {
      stallAll();
      var closed = false;
      transfer.events.listen(null, onDone: () => closed = true);
      await transfer.enqueue(request());
      await transfer.enqueue(request('m2'));
      await receiving();
      await pumpEventQueue();
      events.clear();
      await transfer.dispose();
      await transfer.dispose();
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(closed, isTrue);
      expect(part().lengthSync(), 40000);
      // Dopo la chiusura le chiamate non fanno danni.
      await transfer.enqueue(request('m3'));
      await transfer.pause('m1');
      await transfer.cancel('m1', targetPath: target().path);
      expect(part().existsSync(), isFalse);
      expect(server.ranges, hasLength(1));
    });
  });
}
