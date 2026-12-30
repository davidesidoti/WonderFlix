import 'package:flutter_riverpod/misc.dart';
import 'package:wonderflix/core/jellyfin/item_models.dart';
import 'package:wonderflix/core/jellyfin/json_fields.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';

import 'offline_fakes.dart';

/// `OfflineController` senza disco né rete: le voci le mette il test, e ogni
/// comando si registra e cambia subito lo stato.
class FakeOfflineController extends OfflineController {
  FakeOfflineController([this.initial = const []]);

  final List<OfflineEntry> initial;

  /// Id chiesti a [download], una lista per chiamata.
  final downloads = <List<String>>[];
  final paused = <String>[];
  final resumed = <String>[];
  final deleted = <String>[];

  @override
  OfflineState build() => OfflineState(loaded: true, entries: initial);

  void put(OfflineEntry entry) => _set([
        for (final other in state.entries)
          if (other.id != entry.id) other,
        entry,
      ]);

  void _set(List<OfflineEntry> entries) =>
      state = OfflineState(loaded: true, entries: entries);

  void _change(String itemId, OfflineStatus status) {
    final entry = state.entry(itemId);
    if (entry != null) put(entry.copyWith(status: status, failure: null));
  }

  @override
  Future<void> download(List<JellyfinItem> items,
      {Map<String, int> sizes = const {}}) async {
    downloads.add([for (final item in items) item.id]);
    for (final item in items) {
      put(OfflineEntry(
        userId: 'u1',
        itemId: item.id,
        itemJson: {'Id': item.id, 'Name': item.name, 'Type': item.kind.apiName},
        addedAt: DateTime.utc(2026, 12, 28),
      ));
    }
  }

  @override
  Future<void> pause(String itemId) async {
    paused.add(itemId);
    _change(itemId, OfflineStatus.paused);
  }

  @override
  Future<void> resume(String itemId) async {
    resumed.add(itemId);
    _change(itemId, OfflineStatus.queued);
  }

  bool deletedAll = false;

  @override
  Future<({int bytes, int count})> summaryOfAll() async =>
      (count: state.entries.length, bytes: state.usedBytes);

  @override
  Future<void> deleteAll() async {
    deletedAll = true;
    _set(const []);
  }

  @override
  Future<void> deleteEntries(Iterable<OfflineEntry> entries) =>
      delete([for (final entry in entries) entry.itemId]);

  @override
  Future<void> delete(Iterable<String> itemIds) async {
    deleted.addAll(itemIds);
    final keys = itemIds.map(jellyfinIdKey).toSet();
    _set([
      for (final entry in state.entries)
        if (!keys.contains(jellyfinIdKey(entry.itemId))) entry,
    ]);
  }
}

/// Il dispositivo può scaricare, con [free] byte liberi (`null`: non si sa).
List<Override> offlineTestOverrides(FakeOfflineController controller,
        {int? free = 100 * 1000 * 1000 * 1000}) =>
    [
      offlineServicesProvider.overrideWith((ref) async => OfflineServices(
            store: FakeOfflineStore()..free = free,
            transfer: FakeOfflineTransfer(),
          )),
      offlineControllerProvider.overrideWith(() => controller),
    ];
