import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../../core/jellyfin/api_exception.dart';
import '../../core/jellyfin/item_models.dart';
import '../../core/jellyfin/json_fields.dart';
import '../../core/offline/offline_progress.dart';
import '../../core/offline/offline_store.dart';
import '../auth/session_controller.dart';
import '../library/library_providers.dart';
import '../library/user_data.dart';
import '../player/player_providers.dart';
import 'offline_controller.dart';

final _log = Logger('offline');

/// I progressi dei titoli guardati dal dispositivo, finché il server non li
/// ha (spec offline §7). Si salvano sul disco a ogni [record]; [sync] li manda
/// all'accesso, alla fine di ogni visione e poi ogni [retryDelay].
///
/// Vince la visione più recente: se sul server ce n'è una dopo la nostra, la
/// nostra si scarta.
class OfflineProgressQueue extends Notifier<void> {
  static const retryDelay = Duration(minutes: 2);

  /// Utente → titolo → progresso, solo per l'utente letto.
  final _pending = <String, Map<String, OfflineProgress>>{};
  final _loading = <String, Future<void>>{};

  /// Le scritture dello stesso file si fanno una alla volta.
  Future<void> _saving = Future.value();
  Future<void>? _syncing;
  Timer? _retry;

  /// Preso subito: l'ultimo [record] arriva quando l'app si sta chiudendo e i
  /// provider non si leggono più.
  Future<OfflineStore?> _store = Future.value();

  @override
  void build() {
    _store = ref
        .read(offlineServicesProvider.future)
        .then((services) => services?.store, onError: (Object _) => null);
    ref.listen(sessionControllerProvider, (previous, session) {
      final userId = session.userId;
      if (userId == null) return;
      if (previous?.userId != userId) {
        unawaited(_onUser(userId));
      } else if (previous is SessionOffline && session is SessionSignedIn) {
        unawaited(sync());
      }
    });
    ref.onDispose(() => _retry?.cancel());
    final userId = ref.read(sessionControllerProvider).userId;
    if (userId != null) {
      unawaited(Future.microtask(() => _onUser(userId)));
    }
  }

  Future<void> _load(String userId) =>
      _loading[jellyfinIdKey(userId)] ??= () async {
        final store = await _store;
        if (store == null) return;
        final saved = await store.loadProgress(userId);
        // Quello registrato durante la lettura è più nuovo.
        _of(userId).addAll({
          for (final progress in saved)
            jellyfinIdKey(progress.itemId): progress,
          ..._of(userId),
        });
      }();

  Map<String, OfflineProgress> _of(String userId) =>
      _pending[jellyfinIdKey(userId)] ??= {};

  /// Anche senza rete: qui [sync] non fa niente.
  Future<void> _onUser(String userId) async {
    await _load(userId);
    if (!ref.mounted || _of(userId).isEmpty) return;
    // Il server non li sa ancora: "Riprendi" deve partire da qui.
    if (ref.read(sessionControllerProvider).userId == userId) {
      final overrides = ref.read(userDataOverridesProvider);
      ref.read(userDataOverridesProvider.notifier).applyAll({
        for (final progress in _of(userId).values)
          progress.itemId: progress
              .applyTo(overrides[progress.itemId] ?? const UserItemData()),
      });
    }
    await sync();
  }

  /// Dove si è arrivati adesso in [item]. Non lancia.
  Future<void> record(String userId, JellyfinItem item, Duration position,
      {bool watched = false}) async {
    final store = await _store;
    if (store == null) return;
    await _load(userId);
    _of(userId)[jellyfinIdKey(item.id)] = OfflineProgress.of(
      item.id,
      position: position,
      runtime: item.runtime,
      at: clock.now(),
      watched: watched,
    );
    await _save(store, userId);
  }

  /// Dimentica [userId], tolto da questo dispositivo: il suo file lo
  /// cancella `OfflineController.deleteUser`.
  Future<void> forget(String userId) async {
    _pending.remove(jellyfinIdKey(userId));
    _loading.remove(jellyfinIdKey(userId));
    await _saving;
  }

  Future<void> _save(OfflineStore store, String userId) =>
      _saving = _saving.then((_) async {
        try {
          await store.saveProgress(userId, _of(userId).values.toList());
        } on Object catch (error) {
          _log.warning('progressi non salvati: ${error.runtimeType}');
        }
      });

  /// Manda i progressi dell'utente attuale. Non lancia; quello che non passa
  /// resta per la prossima volta.
  Future<void> sync() =>
      _syncing ??= _sync().whenComplete(() => _syncing = null);

  Future<void> _sync() async {
    if (!ref.mounted) return;
    final session = ref.read(sessionControllerProvider);
    if (session is! SessionSignedIn) return;
    final userId = session.user.id;
    final store = await _store;
    if (store == null) return;
    await _load(userId);
    var changed = false;
    for (final MapEntry(:key, value: progress)
        in Map.of(_of(userId)).entries) {
      if (!ref.mounted || !_signedInAs(userId)) return;
      try {
        await _send(userId, progress);
      } on NotFoundException {
        _log.info('progresso di un titolo che non è più sul server');
      } on ApiException catch (error) {
        _log.info('progressi non mandati: ${error.runtimeType}');
        _retryLater();
        break;
      }
      // Registrato di nuovo mentre lo si mandava: resta il nuovo.
      if (identical(_of(userId)[key], progress)) {
        _of(userId).remove(key);
        changed = true;
      }
    }
    if (changed) await _save(store, userId);
  }

  bool _signedInAs(String userId) {
    final session = ref.read(sessionControllerProvider);
    return session is SessionSignedIn && session.user.id == userId;
  }

  Future<void> _send(String userId, OfflineProgress progress) async {
    final itemId = progress.itemId;
    final server = await ref.read(playbackApiProvider).userData(userId, itemId);
    final last = server.lastPlayedDate;
    final UserItemData result;
    if (last != null && last.isAfter(progress.at)) {
      result = server;
    } else {
      result = await ref.read(libraryApiProvider).saveProgress(
            userId,
            itemId,
            positionTicks: progress.positionTicks,
            played: progress.played,
            lastPlayed: progress.at,
          );
    }
    if (!ref.mounted) return;
    // Alla prossima apertura senza rete la coda sarà vuota: lo sa il titolo.
    await ref
        .read(offlineControllerProvider.notifier)
        .rememberUserData(userId, itemId, result);
    if (!ref.mounted || !_signedInAs(userId)) return;
    ref.read(userDataOverridesProvider.notifier).apply(itemId, result);
    ref.read(userDataRevisionProvider.notifier).bump();
  }

  void _retryLater() {
    if (_retry?.isActive ?? false) return;
    _retry = Timer(retryDelay, () => unawaited(sync()));
  }
}

final offlineProgressQueueProvider =
    NotifierProvider<OfflineProgressQueue, void>(OfflineProgressQueue.new);
