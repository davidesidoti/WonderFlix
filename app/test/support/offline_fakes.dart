import 'dart:async';

import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/core/offline/offline_progress.dart';
import 'package:wonderflix/core/offline/offline_store.dart';
import 'package:wonderflix/core/offline/offline_transfer.dart';

/// Una voce preparata del film di prova: sorgente `ms1`, video `video.mkv`.
OfflineEntry testOfflineEntry({
  String userId = 'u1',
  String itemId = 'm1',
  OfflineStatus status = OfflineStatus.queued,
  int totalBytes = 1000,
}) =>
    OfflineEntry(
      userId: userId,
      itemId: itemId,
      itemJson: {'Id': itemId, 'Name': 'Film', 'Type': 'Movie'},
      sourceJson: const {
        'Id': 'ms1',
        'SupportsDirectPlay': true,
        'MediaStreams': <Object>[],
      },
      videoFile: 'video.mkv',
      status: status,
      totalBytes: totalBytes,
      addedAt: DateTime.utc(2026, 12, 28),
    );

/// `OfflineStore` in memoria.
class FakeOfflineStore implements OfflineStore {
  final entries = <String, OfflineEntry>{};

  /// `<id della voce>/<nome>` → byte.
  final files = <String, List<int>>{};
  int? free;

  /// Se valorizzato, [save] e [writeAsset] lanciano questo errore.
  Object? error;

  /// Voci il cui video risulta intatto.
  final intact = <String>{};

  @override
  Future<List<OfflineEntry>> load() async => entries.values.toList();

  @override
  Future<void> save(OfflineEntry entry) async {
    final failure = error;
    if (failure != null) throw failure;
    entries[entry.id] = entry;
  }

  @override
  String pathOf(OfflineEntry entry, String name) =>
      '/offline/${entry.id}/$name';

  @override
  Future<void> writeAsset(
      OfflineEntry entry, String name, List<int> bytes) async {
    final failure = error;
    if (failure != null) throw failure;
    files['${entry.id}/$name'] = bytes;
  }

  @override
  Future<bool> videoIntact(OfflineEntry entry) async =>
      intact.contains(entry.id);

  /// Voci segnate da togliere: su un disco vero non si rileggono più.
  final deleted = <String>{};

  /// Se valorizzato, [delete] lancia questo errore per questi id.
  Set<String> undeletable = {};

  @override
  Future<void> markDeleted(OfflineEntry entry) async {
    deleted.add(entry.id);
    entries.remove(entry.id);
  }

  @override
  Future<void> delete(OfflineEntry entry) async {
    await markDeleted(entry);
    if (undeletable.contains(entry.id)) throw StateError('file aperto');
    entries.remove(entry.id);
    files.removeWhere((path, _) => path.startsWith('${entry.id}/'));
  }

  bool deletedAll = false;

  @override
  Future<void> deleteAll() async => deletedAll = true;

  @override
  Future<void> deleteUser(String userId) async {
    final prefix = offlineId(userId, '');
    entries.removeWhere((id, _) => id.startsWith(prefix));
    files.removeWhere((path, _) => path.startsWith(prefix));
  }

  final progress = <String, List<OfflineProgress>>{};

  @override
  Future<List<OfflineProgress>> loadProgress(String userId) async =>
      progress[userId] ?? const [];

  @override
  Future<void> saveProgress(
          String userId, List<OfflineProgress> entries) async =>
      progress[userId] = entries;

  @override
  Future<int> usedBytes(OfflineEntry entry) async => entry.receivedBytes;

  @override
  Future<DiskSpace?> space() async {
    final free = this.free;
    return free == null ? null : (free: free, total: free * 2);
  }
}

/// `OfflineTransfer` che registra le chiamate; gli eventi li manda il test.
class FakeOfflineTransfer implements OfflineTransfer {
  final controller = StreamController<OfflineTransferEvent>.broadcast();
  final enqueued = <OfflineTransferRequest>[];
  final paused = <String>[];
  final cancelled = <String>[];
  Set<String> active = {};

  @override
  Stream<OfflineTransferEvent> get events => controller.stream;

  @override
  Future<Set<String>> restore() async => active;

  /// Come i veri: accettata la richiesta, l'evento.
  @override
  Future<void> enqueue(OfflineTransferRequest request) async {
    enqueued.add(request);
    controller.add(OfflineTransferQueued(request.id));
  }

  @override
  Future<void> pause(String id) async => paused.add(id);

  @override
  Future<void> cancel(String id, {required String? targetPath}) async =>
      cancelled.add(id);

  @override
  Future<void> dispose() => controller.close();
}
