import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../../app/providers.dart';
import '../../core/jellyfin/api_exception.dart';
import '../../core/jellyfin/item_models.dart';
import '../../core/jellyfin/json_fields.dart';
import '../../core/offline/offline_models.dart';
import '../../core/offline/offline_store.dart';
import '../../core/offline/offline_transfer.dart';
import '../../core/offline/transfer_rate.dart';
import '../../core/platform/host_platform.dart';
import '../auth/session_controller.dart';
import '../library/library_providers.dart';
import '../library/user_data.dart';
import '../player/player_providers.dart';
import 'offline_playback.dart';
import 'offline_preparation.dart';

final _log = Logger('offline');

/// Disco e download di questo dispositivo.
class OfflineServices {
  const OfflineServices({
    required this.store,
    required this.transfer,
    this.requestNotifications,
  });

  final OfflineStore store;
  final OfflineTransfer transfer;

  /// Chiede il permesso delle notifiche dove serve (Android 13+): senza, il
  /// download va avanti ma non si vede ad app chiusa.
  final Future<void> Function()? requestNotifications;
}

/// `null` dove non si scarica (TV, web, test). Lo sostituisce
/// `platformOverrides`, insieme a `offlineLibraryProvider`.
final offlineServicesProvider =
    FutureProvider<OfflineServices?>((ref) async => null);

/// Sul telefono si scarica solo con il Wi-Fi, se l'utente non cambia idea
/// (spec offline §6).
class OfflineWifiOnly extends Notifier<bool> {
  static const _key = 'offline.wifiOnly';

  @override
  bool build() =>
      ref.watch(hostPlatformProvider) == HostPlatform.android &&
      (ref.watch(sharedPreferencesProvider).getBool(_key) ?? true);

  /// Vale anche per i download già in coda.
  Future<void> set(bool value) async {
    if (value == state) return;
    state = value;
    await ref.read(sharedPreferencesProvider).setBool(_key, value);
    if (!ref.mounted) return;
    await ref.read(offlineControllerProvider.notifier).restartActive();
  }
}

final offlineWifiOnlyProvider =
    NotifierProvider<OfflineWifiOnly, bool>(OfflineWifiOnly.new);

/// Qui si possono tenere titoli scaricati (non sulla TV né nel browser).
final offlineAvailableProvider = Provider<bool>(
    (ref) => ref.watch(offlineServicesProvider).value != null);

/// L'utente può scaricare adesso: c'è il server e ne ha il permesso.
final canDownloadOfflineProvider = Provider<bool>((ref) {
  if (!ref.watch(offlineAvailableProvider)) return false;
  final session = ref.watch(sessionControllerProvider);
  return session is SessionSignedIn && session.user.enableContentDownloading;
});

/// Il disco dei titoli scaricati; si rilegge quando cambiano i titoli pronti.
final offlineSpaceProvider = FutureProvider.autoDispose<DiskSpace?>((ref) async {
  ref.watch(offlineControllerProvider.select((state) => state.library));
  final services = await ref.watch(offlineServicesProvider.future);
  return services?.store.space();
});

final offlinePreparerProvider = Provider<OfflinePreparer>((ref) =>
    OfflinePreparer(
      library: ref.watch(libraryApiProvider),
      playback: ref.watch(playbackApiProvider),
      http: ref.watch(jellyfinHttpProvider),
      images: ref.watch(imageUrlsProvider),
    ));

class OfflineState {
  const OfflineState({
    this.loaded = false,
    this.entries = const [],
    this.library = const EmptyOfflineLibrary(),
    this.remaining,
  });

  /// Letto il disco: prima, un elenco vuoto non vuol dire "niente".
  final bool loaded;

  /// I titoli dell'utente attuale, dal primo aggiunto. In quelli in corso
  /// `receivedBytes` è l'avanzamento dal vivo.
  final List<OfflineEntry> entries;

  /// Cambia solo quando cambiano i titoli pronti: ogni immagine la osserva.
  final OfflineLibrary library;

  /// Quanto manca al download in corso (uno alla volta), se si sa.
  final Duration? remaining;

  /// Byte sul disco dei titoli dell'utente, parziali compresi.
  int get usedBytes =>
      entries.fold(0, (sum, entry) => sum + entry.receivedBytes);

  OfflineEntry? entry(String itemId) {
    final key = jellyfinIdKey(itemId);
    return entries
        .where((entry) => jellyfinIdKey(entry.itemId) == key)
        .firstOrNull;
  }
}

/// I titoli scaricati (spec offline §6). Un titolo passa da:
/// 1. voce in coda, salvata subito: resta anche se l'app si chiude;
/// 2. preparazione, una alla volta: dati, tracce, sottotitoli, immagini;
/// 3. video, nella coda di [OfflineTransfer];
/// 4. controllo della dimensione, poi pronto.
class OfflineController extends Notifier<OfflineState> {
  OfflineController({this.preparationDelays = defaultPreparationDelays});

  /// Spazio da lasciare libero dopo i download.
  static const spareBytes = 1000 * 1000 * 1000;

  /// Attese tra i tentativi di preparazione quando manca la rete.
  static const defaultPreparationDelays = [
    Duration(seconds: 2),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];

  final List<Duration> preparationDelays;

  /// Ogni quanto riprovano i titoli fermi per la rete, ad app aperta: un
  /// riavvio del server dura più dei tentativi di un download.
  static const networkRetryDelay = Duration(minutes: 2);

  /// Di tutti gli utenti: i download di un profilo vanno avanti anche mentre
  /// se ne usa un altro.
  final _entries = <String, OfflineEntry>{};

  /// Di ogni titolo in preparazione, quando finisce.
  final _preparing = <String, Future<void>>{};

  /// Sveglia l'attesa tra due tentativi di preparazione.
  Completer<void>? _wakePreparation;

  /// Cancellazioni in corso: chi riaggiunge lo stesso titolo le aspetta.
  final _deleting = <String, Future<void>>{};

  /// Token con cui è partito ogni download.
  final _sentHeaders = <String, String?>{};

  /// Titoli già ripreparati da soli perché il file sul server è cambiato: la
  /// seconda volta decide l'utente.
  final _repreparedOnce = <String>{};
  Timer? _networkRetry;
  OfflineServices? _services;
  Future<void>? _loading;
  StreamSubscription<OfflineTransferEvent>? _subscription;
  bool _preparationRunning = false;

  /// Di chi sono i titoli mostrati, anche senza rete.
  String? _userId;

  /// Il client ha il token di [_userId]: solo allora si chiede al server.
  bool _online = false;
  List<String> _readyIds = const [];

  /// Finito di leggere il disco, anche se non ci è riuscito.
  final _read = Completer<void>();
  TransferRate _rate = TransferRate();
  String? _rateId;
  bool _askedNotifications = false;

  @override
  OfflineState build() {
    ref
      ..listen(sessionControllerProvider, (_, session) => _onSession(session))
      ..listen(userDataOverridesProvider, _onUserData);
    final session = ref.read(sessionControllerProvider);
    _userId = session.userId;
    _online = session is SessionSignedIn;
    ref.onDispose(() {
      unawaited(_subscription?.cancel());
      _networkRetry?.cancel();
      _wake();
    });
    unawaited(Future.microtask(_load));
    return const OfflineState();
  }

  Future<void> _load() => _loading ??= () async {
        try {
          final services = await ref.read(offlineServicesProvider.future);
          if (services == null || !ref.mounted) return;
          for (final entry in await services.store.load()) {
            _entries[entry.id] = entry;
          }
          if (!ref.mounted) return;
          // Prima di ascoltare: gli eventi dei download finiti ad app chiusa
          // arrivano già durante `restore`.
          _services = services;
          _subscription = services.transfer.events.listen(_onEvent);
          final active = await _restoreTransfers(services);
          if (!ref.mounted) return;
          // Tolti ad app chiusa a metà: il sistema li sta ancora scaricando.
          for (final id in active.where((id) => !_entries.containsKey(id))) {
            await services.transfer.cancel(id, targetPath: null);
          }
          for (final entry in _entries.values.toList()) {
            if (entry.ready && !await services.store.videoIntact(entry)) {
              _log.warning('video di un titolo pronto mancante');
              await _update(
                  entry.id,
                  (current) => current.copyWith(
                      status: OfflineStatus.failed,
                      failure: OfflineFailure.changed,
                      receivedBytes: 0));
            }
          }
          _publish(loaded: true);
          _read.complete();
          // Interrotti dalla chiusura dell'app, non dall'utente: ripartono.
          for (final id in _entries.keys.toList()) {
            final entry = _entries[id];
            if (entry != null &&
                entry.prepared &&
                !active.contains(id) &&
                _isActive(entry.status)) {
              await _checkInterrupted(entry);
            }
          }
          await _resumeFailed(OfflineFailure.network);
          unawaited(_prepareNext());
        } on Object catch (error) {
          _log.warning('titoli scaricati non letti: ${error.runtimeType}');
          // Senza disco non c'è niente da mostrare, ma non si aspetta oltre.
          if (!_read.isCompleted) _publish(loaded: true);
        } finally {
          if (!_read.isCompleted) _read.complete();
        }
      }();

  /// Gli id ancora attivi, dopo aver ricevuto gli eventi in sospeso.
  Future<Set<String>> _restoreTransfers(OfflineServices services) async {
    var active = const <String>{};
    try {
      active = await services.transfer.restore();
    } on Object catch (error) {
      _log.warning('coda dei download non letta: ${error.runtimeType}');
    }
    await Future<void>.delayed(Duration.zero);
    return active;
  }

  static bool _isActive(OfflineStatus status) =>
      status == OfflineStatus.queued || status == OfflineStatus.running;

  /// Un download attivo quando l'app si è chiusa. Può essere finito proprio
  /// prima di segnarlo; altrimenti si rimette in coda, ma solo se il token è
  /// di questo utente: per gli altri aspetta il loro accesso.
  Future<void> _checkInterrupted(OfflineEntry entry) async {
    final services = _services!;
    if (await services.store.videoIntact(entry)) {
      return _finish(entry);
    }
    if (_canTransfer(entry)) {
      await _transfer(entry);
    } else {
      await _update(
          entry.id, (current) => current.copyWith(status: OfflineStatus.queued));
    }
  }

  bool _isCurrentUser(OfflineEntry entry) {
    final userId = _userId;
    return userId != null &&
        jellyfinIdKey(entry.userId) == jellyfinIdKey(userId);
  }

  /// Visto, punto di ripresa, cuore: tutto quello che l'app viene a sapere si
  /// salva anche con il titolo, per quando mancherà la rete.
  void _onUserData(
      Map<String, UserItemData>? before, Map<String, UserItemData> now) {
    final userId = _userId;
    if (userId == null) return;
    for (final MapEntry(key: itemId, value: data) in now.entries) {
      if (!identical(before?[itemId], data)) {
        unawaited(rememberUserData(userId, itemId, data));
      }
    }
  }

  /// Dell'utente attuale, con il suo token nel client.
  bool _canTransfer(OfflineEntry entry) => _online && _isCurrentUser(entry);

  void _onSession(SessionState session) {
    final userId = session.userId;
    final online = session is SessionSignedIn;
    if (userId == _userId && online == _online) return;
    _userId = userId;
    _online = online;
    // Non si fa aspettare il profilo nuovo per i tentativi di quello vecchio.
    _wake();
    _publish();
    if (online) unawaited(_resumeAfterLogin());
  }

  /// Dopo un accesso ripartono i titoli fermi per il token scaduto o per la
  /// rete, e quelli rimasti ad aspettare questo profilo. Quelli già in coda
  /// ricevono il token nuovo ([OfflineTransfer.enqueue]).
  Future<void> _resumeAfterLogin() async {
    await _load();
    final services = _services;
    if (services == null) return;
    for (final id in _entries.keys.toList()) {
      // Riletta a ogni giro: intanto l'utente può averla fermata o tolta.
      final entry = _entries[id];
      if (entry != null &&
          _canTransfer(entry) &&
          entry.prepared &&
          _isActive(entry.status)) {
        await _transfer(entry);
      }
    }
    await _resumeFailed(OfflineFailure.unauthorized);
    await _resumeFailed(OfflineFailure.network);
    unawaited(_prepareNext());
  }

  /// Rilegge dal server punto di ripresa e "visto" dei titoli (o solo di
  /// [only]): senza rete valgono questi, e intanto si può aver guardato su un
  /// altro dispositivo. Quelli per cui [except] è `true` hanno dati più nuovi
  /// qui.
  Future<void> refreshUserData(
      {OfflineEntry? only, bool Function(String itemId)? except}) async {
    unawaited(_load());
    await _read.future;
    final userId = _userId;
    if (!ref.mounted || userId == null || !_online) return;
    final asked = {
      for (final entry in only == null ? _currentEntries() : [only])
        entry.id: entry,
    };
    if (asked.isEmpty) return;
    try {
      final items = await ref.read(libraryApiProvider).itemsByIds(
          userId, [for (final entry in asked.values) entry.itemId]);
      if (!ref.mounted || _userId != userId) return;
      for (final item in items) {
        final id = offlineId(userId, item.id);
        // Cambiati mentre il server rispondeva: i suoi sono più vecchi.
        if (!identical(_entries[id]?.itemJson, asked[id]?.itemJson) ||
            (except?.call(item.id) ?? false)) {
          continue;
        }
        await rememberUserData(userId, item.id, item.userData);
      }
    } on Object catch (error) {
      _log.info('dati utente dei titoli non riletti: ${error.runtimeType}');
    }
  }

  /// I dati utente di un titolo dell'utente attuale, appena letto il disco.
  Future<UserItemData?> userDataOf(String userId, String itemId) async {
    unawaited(_load());
    await _read.future;
    return _entries[offlineId(userId, itemId)]?.item.userData;
  }

  /// Salva con il titolo i suoi dati utente di adesso.
  Future<void> rememberUserData(
      String userId, String itemId, UserItemData data) async {
    unawaited(_load());
    await _read.future;
    await _update(offlineId(userId, itemId), (current) {
      final json = data.toJson();
      if (mapEquals(json, current.item.userData.toJson())) return current;
      return current.copyWith(itemJson: {...current.itemJson, 'UserData': json});
    });
  }

  /// [userId] ha dei titoli da guardare senza rete.
  Future<bool> hasReady(String userId) async {
    unawaited(_load());
    await _read.future;
    return _of(userId).any((entry) => entry.ready);
  }

  /// Quanti titoli ha [userId] su questo dispositivo, anche in corso, e
  /// quanto occupano: si dice prima di togliere il profilo.
  Future<({int count, int bytes})> summary(String userId) async {
    unawaited(_load());
    await _read.future;
    return _total(_of(userId));
  }

  /// Come [summary], di tutti i profili: si dice prima di disinstallare.
  Future<({int count, int bytes})> summaryOfAll() async {
    unawaited(_load());
    await _read.future;
    return _total(_entries.values);
  }

  static ({int count, int bytes}) _total(Iterable<OfflineEntry> entries) => (
        count: entries.length,
        bytes: entries.fold(0, (sum, entry) => sum + entry.receivedBytes),
      );

  Iterable<OfflineEntry> _of(String userId) {
    final key = jellyfinIdKey(userId);
    return _entries.values.where((entry) => jellyfinIdKey(entry.userId) == key);
  }

  /// Rimette in coda i titoli dell'utente attuale fermi per [failure].
  Future<void> _resumeFailed(OfflineFailure failure) async {
    for (final id in _entries.keys.toList()) {
      final entry = _entries[id];
      if (entry != null &&
          _canTransfer(entry) &&
          entry.status == OfflineStatus.failed &&
          entry.failure == failure) {
        await resume(entry.itemId);
      }
    }
  }

  void _retryNetworkLater() {
    if (_networkRetry?.isActive ?? false) return;
    _networkRetry = Timer(networkRetryDelay,
        () => unawaited(_resumeFailed(OfflineFailure.network)));
  }

  void _wake() {
    final waiting = _wakePreparation;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  /// Scarica [items] (film o episodi), in ordine. Quelli già presenti
  /// ripartono se erano fermi. [sizes]: le dimensioni già note, per id.
  Future<void> download(List<JellyfinItem> items,
      {Map<String, int> sizes = const {}}) async {
    await _load();
    final services = _services;
    final userId = _userId;
    if (services == null || userId == null) return;
    if (!_askedNotifications) {
      _askedNotifications = true;
      unawaited(services.requestNotifications?.call());
    }
    for (final item in items) {
      if (item.kind != ItemKind.movie && item.kind != ItemKind.episode) {
        throw ArgumentError.value(item.kind, 'items', 'non è un video');
      }
      final id = offlineId(userId, item.id);
      await _deleting[id];
      if (!ref.mounted || _userId != userId) return;
      final existing = _entries[id];
      if (existing != null) {
        if (existing.status == OfflineStatus.paused ||
            existing.status == OfflineStatus.failed) {
          await resume(item.id);
        }
        continue;
      }
      final entry = OfflineEntry(
        userId: userId,
        itemId: item.id,
        itemJson: _stub(item),
        totalBytes: sizes[item.id] ?? 0,
        addedAt: clock.now(),
      );
      _entries[id] = entry;
      _publish();
      await _save(entry);
    }
    unawaited(_prepareNext());
  }

  /// Quanto basta a mostrare la voce finché la preparazione non legge tutto.
  static Map<String, dynamic> _stub(JellyfinItem item) => {
        'Id': item.id,
        'Name': item.name,
        'Type': item.kind.apiName,
        'SeriesId': ?item.seriesId,
        'SeriesName': ?item.seriesName,
        'SeasonId': ?item.seasonId,
        'IndexNumber': ?item.indexNumber,
        'ParentIndexNumber': ?item.parentIndexNumber,
        'RunTimeTicks': ?item.runTimeTicks,
        'ProductionYear': ?item.productionYear,
        'SeriesPrimaryImageTag': ?item.seriesPrimaryImageTag,
        'ImageTags': item.imageTags,
        'BackdropImageTags': item.backdropTags,
      };

  Future<void> pause(String itemId) async {
    final entry = _current(itemId);
    if (entry == null || !_isActive(entry.status)) return;
    if (entry.prepared) {
      // Lo stato arriva con `OfflineTransferPaused`; se il download non è più
      // in coda l'evento non arriva, quindi lo si segna già qui.
      await _update(entry.id,
          (current) => current.copyWith(status: OfflineStatus.paused));
      await _services?.transfer.pause(entry.id);
    } else {
      await _update(entry.id,
          (current) => current.copyWith(status: OfflineStatus.paused));
    }
  }

  /// Ferma tutti i download dell'utente, in corso e in coda.
  Future<void> pauseAll() async {
    // Dall'ultimo: fermando prima quello in corso partirebbe il successivo.
    for (final entry in _currentEntries().reversed) {
      await pause(entry.itemId);
    }
  }

  /// Fa ripartire quelli in pausa, nell'ordine in cui erano stati aggiunti.
  Future<void> resumeAll() async {
    for (final entry in _currentEntries()) {
      if (entry.status == OfflineStatus.paused) await resume(entry.itemId);
    }
  }

  /// Dà ai download attivi le impostazioni di adesso, senza fermarli né
  /// cambiare l'ordine ([OfflineTransfer.enqueue]).
  Future<void> restartActive() async {
    await _load();
    for (final id in _entries.keys.toList()) {
      final entry = _entries[id];
      if (entry != null &&
          _canTransfer(entry) &&
          entry.prepared &&
          _isActive(entry.status)) {
        await _transfer(entry);
      }
    }
  }

  List<OfflineEntry> _currentEntries() =>
      [for (final entry in _entries.values) if (_isCurrentUser(entry)) entry];

  Future<void> resume(String itemId) async {
    final entry = _current(itemId);
    if (entry == null || entry.ready) return;
    final next = await _update(
        entry.id,
        // Il file sul server non è più quello di prima, o quella versione
        // non c'è più: si rilegge tutto.
        (current) => current.failure == OfflineFailure.changed ||
                current.failure == OfflineFailure.notFound
            ? current.unprepared()
            : current.copyWith(status: OfflineStatus.queued, failure: null));
    // Senza server resta in coda fino al ritorno della rete.
    if (next == null || !_canTransfer(next)) return;
    if (next.prepared) {
      await _transfer(next);
    } else {
      unawaited(_prepareNext());
    }
  }

  /// Toglie i titoli dell'utente attuale, video compreso.
  Future<void> delete(Iterable<String> itemIds) =>
      deleteEntries([for (final itemId in itemIds) ?_current(itemId)]);

  /// Toglie proprio [entries]: chi ha confermato può aver cambiato profilo, e
  /// un altro può avere gli stessi titoli.
  Future<void> deleteEntries(Iterable<OfflineEntry> entries) async {
    for (final entry in entries.toList()) {
      final current = _entries[entry.id];
      if (current != null) await _delete(current);
    }
  }

  /// Toglie tutto quello che ha scaricato [userId]: all'uscita dal profilo.
  Future<void> deleteUser(String userId) async {
    await _load();
    final key = jellyfinIdKey(userId);
    for (final entry in _entries.values.toList()) {
      if (jellyfinIdKey(entry.userId) == key) await _delete(entry);
    }
    // Anche le cartelle che non si leggono.
    await _services?.store.deleteUser(userId);
  }

  /// Toglie tutto, di ogni profilo: si disinstalla l'app.
  Future<void> deleteAll() async {
    await _load();
    await deleteEntries(_entries.values);
    // Anche le cartelle che non si leggono.
    await _services?.store.deleteAll();
  }

  Future<void> _delete(OfflineEntry entry) {
    final services = _services;
    if (services == null) return Future.value();
    // Via subito dalla memoria: preparazione ed eventi in arrivo si fermano.
    _entries.remove(entry.id);
    _repreparedOnce.remove(entry.id);
    _sentHeaders.remove(entry.id);
    _publish();
    _wake();
    final deletion = _deleteFiles(services, entry);
    _deleting[entry.id] = deletion;
    return deletion.whenComplete(() {
      if (identical(_deleting[entry.id], deletion)) _deleting.remove(entry.id);
    });
  }

  /// Non lancia: un titolo che non si toglie non ferma gli altri. Prima di
  /// ogni attesa la cancellazione è già scritta sul disco: se l'app si chiude,
  /// la finisce il prossimo avvio.
  Future<void> _deleteFiles(
      OfflineServices services, OfflineEntry entry) async {
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } on Object catch (error) {
        _log.warning('titolo non tolto del tutto: ${error.runtimeType}');
      }
    }

    await attempt(() => services.store.markDeleted(entry));
    await _preparing[entry.id];
    final video = entry.videoFile;
    if (video != null) {
      await attempt(() => services.transfer.cancel(entry.id,
          targetPath: services.store.pathOf(entry, video)));
    }
    await attempt(() => services.store.delete(entry));
  }

  OfflineEntry? _current(String itemId) {
    final userId = _userId;
    return userId == null ? null : _entries[offlineId(userId, itemId)];
  }

  // ------------------------------------------------------------ preparazione

  /// Prepara i titoli in coda, uno alla volta. Solo dell'utente attuale: il
  /// client ha il suo token.
  Future<void> _prepareNext() async {
    if (_preparationRunning || _services == null) return;
    _preparationRunning = true;
    try {
      while (ref.mounted) {
        final entry = _entries.values
            .where((entry) =>
                entry.status == OfflineStatus.queued &&
                !entry.prepared &&
                _canTransfer(entry))
            .firstOrNull;
        if (entry == null) return;
        final done = Completer<void>();
        _preparing[entry.id] = done.future;
        try {
          await _prepare(entry);
        } finally {
          _preparing.remove(entry.id);
          done.complete();
        }
      }
    } finally {
      _preparationRunning = false;
    }
  }

  Future<void> _prepare(OfflineEntry entry) async {
    try {
      final result = await _withRetries(entry);
      if (result == null) return;
      final (preparation, assets) = result;
      final prepared = await _update(
          entry.id,
          (current) => current.copyWith(
                itemJson: preparation.itemJson,
                seriesJson: preparation.seriesJson,
                sourceJson: preparation.sourceJson,
                segments: preparation.segments,
                assets: assets,
                videoFile: preparation.videoFile,
                totalBytes: preparation.totalBytes,
              ));
      // Fermato durante la preparazione: resta pronto per la ripresa.
      if (prepared == null ||
          prepared.status != OfflineStatus.queued ||
          !_canTransfer(prepared)) {
        return;
      }
      await _transfer(prepared);
    } on Object catch (error) {
      final failure = _failureOf(error);
      _log.warning('titolo non preparato: ${failure.name}');
      await _update(
          entry.id,
          (current) => current.status == OfflineStatus.queued
              ? current.copyWith(status: OfflineStatus.failed, failure: failure)
              : current);
      if (failure == OfflineFailure.network) _retryNetworkLater();
    }
  }

  static OfflineFailure _failureOf(Object error) => switch (error) {
        OfflinePreparationException(:final failure) => failure,
        UnauthorizedException() => OfflineFailure.unauthorized,
        ForbiddenException() => OfflineFailure.forbidden,
        NotFoundException() => OfflineFailure.notFound,
        ServerUnreachableException() || ServerErrorException() =>
          OfflineFailure.network,
        _ => OfflineFailure.unknown,
      };

  /// Ancora in coda, e dell'utente di cui il client ha il token.
  bool _wanted(OfflineEntry entry) =>
      ref.mounted &&
      _entries[entry.id]?.status == OfflineStatus.queued &&
      _canTransfer(entry);

  /// I dati del titolo e i file salvati; `null` se nel frattempo non serve
  /// più.
  Future<(OfflinePreparation, Map<String, String>)?> _withRetries(
      OfflineEntry entry) async {
    for (var attempt = 0;; attempt++) {
      if (!_wanted(entry)) return null;
      try {
        final preparation = await ref
            .read(offlinePreparerProvider)
            .prepare(entry.userId, entry.itemId);
        if (!_wanted(entry)) return null;
        // Anche se non ci sta: si dice quanto serve.
        await _update(
            entry.id,
            (current) =>
                current.copyWith(totalBytes: preparation.totalBytes));
        await _checkSpace(preparation.totalBytes);
        final assets = await _saveAssets(entry, preparation);
        return assets == null ? null : (preparation, assets);
      } on ApiException catch (error) {
        if (!_wanted(entry)) return null;
        final temporary = _failureOf(error) == OfflineFailure.network;
        if (!temporary || attempt == preparationDelays.length) rethrow;
        final wake = _wakePreparation = Completer<void>();
        final timer = Timer(preparationDelays[attempt], () {
          if (!wake.isCompleted) wake.complete();
        });
        await wake.future;
        timer.cancel();
      }
    }
  }

  /// [entry] ha ancora da scaricare e il suo spazio è già contato in
  /// [spaceNeeded].
  static bool reservesSpace(OfflineEntry entry) =>
      !entry.ready &&
      (entry.prepared || entry.status != OfflineStatus.failed) &&
      entry.totalBytes > 0;

  static int _missingBytes(Iterable<OfflineEntry> entries) => entries.fold(0,
      (sum, entry) => sum + max(0, entry.totalBytes - entry.receivedBytes));

  /// Quanto spazio libero serve per aggiungere altri [bytes]: conta anche
  /// quello che i titoli già aggiunti devono ancora scaricare e il margine.
  int spaceNeeded(int bytes) =>
      bytes + _missingBytes(_entries.values.where(reservesSpace)) + spareBytes;

  /// Conta solo i titoli già preparati, che vengono prima di questo.
  Future<void> _checkSpace(int bytes) async {
    final free = (await _services!.store.space())?.free;
    final before = _missingBytes(_entries.values
        .where((entry) => entry.prepared && !entry.ready));
    if (free != null && free < bytes + before + spareBytes) {
      throw const OfflinePreparationException(OfflineFailure.noSpace);
    }
  }

  /// I file accanto al video. Senza un'immagine il titolo si guarda lo
  /// stesso; un sottotitolo esterno invece mancherebbe proprio quando serve.
  /// Se manca la rete si riprova dall'inizio: dopo la preparazione nessuno le
  /// chiederebbe più. `null` se nel frattempo non serve più.
  Future<Map<String, String>?> _saveAssets(
      OfflineEntry entry, OfflinePreparation preparation) async {
    final store = _services!.store;
    final preparer = ref.read(offlinePreparerProvider);
    final saved = <String, String>{};
    for (final asset in preparation.assets) {
      if (!_wanted(entry)) return null;
      final key = asset.key;
      try {
        final bytes = await preparer.fetch(asset);
        if (!_wanted(entry)) return null;
        if (bytes.isEmpty) continue;
        await store.writeAsset(entry, asset.name, bytes);
        if (key != null) saved[key] = asset.name;
      } on ApiException catch (error) {
        if (key == null ||
            error is UnauthorizedException ||
            error is ServerUnreachableException) {
          rethrow;
        }
        _log.info('immagine non salvata: ${error.runtimeType}');
      }
    }
    return saved;
  }

  // ------------------------------------------------------------ video

  /// Mette in coda il video. Non lancia: un errore ferma solo questo titolo.
  Future<void> _transfer(OfflineEntry entry) async {
    final services = _services!;
    try {
      final preparer = ref.read(offlinePreparerProvider);
      final item = entry.item;
      final series = item.seriesName;
      final headers = preparer.downloadHeaders;
      _sentHeaders[entry.id] = headers['Authorization'];
      await services.transfer.enqueue(OfflineTransferRequest(
        id: entry.id,
        url: preparer.downloadUrl(entry),
        headers: headers,
        targetPath: services.store.pathOf(entry, entry.videoFile!),
        totalBytes: entry.totalBytes,
        title: series == null ? item.name : '$series · ${item.name}',
        wifiOnly: ref.read(offlineWifiOnlyProvider),
      ));
    } on Object catch (error) {
      _log.warning('download non avviato: ${error.runtimeType}');
      await _update(
          entry.id,
          (current) => current.copyWith(
              status: OfflineStatus.failed, failure: OfflineFailure.unknown));
    }
  }

  void _onEvent(OfflineTransferEvent event) {
    final entry = _entries[event.id];
    if (entry == null || entry.ready || !ref.mounted) return;
    switch (event) {
      case OfflineTransferProgress(:final receivedBytes):
        // Solo in memoria: su disco basta il valore dei cambi di stato.
        _entries[entry.id] = entry.copyWith(receivedBytes: receivedBytes);
        if (_rateId != entry.id) _resetRate(entry.id);
        _rate.add(clock.now(), receivedBytes);
        if (_isCurrentUser(entry)) _publish();
      case OfflineTransferQueued():
        unawaited(_update(
            entry.id,
            (current) => current.status == OfflineStatus.queued
                ? current
                : current.copyWith(
                    status: OfflineStatus.queued, failure: null)));
      case OfflineTransferStarted():
        _resetRate(entry.id);
        unawaited(_update(
            entry.id,
            (current) => current.copyWith(
                status: OfflineStatus.running, failure: null)));
      case OfflineTransferPaused(:final receivedBytes):
        unawaited(_update(
            entry.id,
            (current) => current.copyWith(
                status: OfflineStatus.paused, receivedBytes: receivedBytes)));
      case OfflineTransferFailed(:final failure):
        unawaited(_onFailed(entry, failure));
      case OfflineTransferCompleted():
        unawaited(_finish(entry));
    }
  }

  Future<void> _onFailed(OfflineEntry entry, OfflineFailure failure) async {
    final failed = await _update(
        entry.id,
        (current) => current.copyWith(
            status: OfflineStatus.failed,
            failure: failure,
            receivedBytes: failure == OfflineFailure.changed ? 0 : null));
    if (failed == null || failed.status != OfflineStatus.failed) return;
    switch (failure) {
      case OfflineFailure.network:
        _retryNetworkLater();
      case OfflineFailure.unauthorized when _canTransfer(entry):
        // Partito con il token di prima, mentre l'utente rientrava.
        final current =
            ref.read(offlinePreparerProvider).downloadHeaders['Authorization'];
        if (current != _sentHeaders[entry.id]) await resume(entry.itemId);
      case OfflineFailure.changed when _canTransfer(entry):
        if (_repreparedOnce.add(entry.id)) await resume(entry.itemId);
      default:
        break;
    }
  }

  /// Pronto solo se il file sul disco ha davvero la dimensione attesa.
  Future<void> _finish(OfflineEntry entry) async {
    final intact = await _services?.store.videoIntact(entry) ?? false;
    if (!intact) return _onFailed(entry, OfflineFailure.changed);
    _repreparedOnce.remove(entry.id);
    await _update(
        entry.id,
        (current) => current.copyWith(
            status: OfflineStatus.ready,
            failure: null,
            receivedBytes: current.totalBytes,
            completedAt: clock.now()));
    // Intanto si può averlo guardato in streaming.
    final ready = _entries[entry.id];
    if (ready != null && _canTransfer(ready)) {
      unawaited(refreshUserData(only: ready));
    }
  }

  // ------------------------------------------------------------ stato

  /// Cambia la voce [id] in memoria e poi su disco. `null` se non c'è più.
  Future<OfflineEntry?> _update(
      String id, OfflineEntry Function(OfflineEntry current) change) async {
    final current = _entries[id];
    if (current == null || !ref.mounted) return null;
    final next = change(current);
    if (identical(next, current)) return current;
    _entries[id] = next;
    _publish();
    await _save(next);
    return _entries[id];
  }

  /// Un errore del disco non ferma niente: la voce resta giusta in memoria, e
  /// al prossimo avvio si riparte da quella salvata prima.
  Future<void> _save(OfflineEntry entry) async {
    try {
      await _services!.store.save(entry);
    } on Object catch (error) {
      _log.warning('voce non salvata: ${error.runtimeType}');
    }
  }

  void _resetRate(String id) {
    _rateId = id;
    _rate = TransferRate();
  }

  Duration? _remaining() {
    final entry = _entries[_rateId];
    return entry == null ||
            entry.status != OfflineStatus.running ||
            !_isCurrentUser(entry)
        ? null
        : _rate.remaining(entry.totalBytes);
  }

  void _publish({bool? loaded}) {
    if (!ref.mounted) return;
    final entries = [
      for (final entry in _entries.values)
        if (_isCurrentUser(entry)) entry,
    ];
    final ready = [for (final entry in entries) if (entry.ready) entry.id];
    var library = state.library;
    if (!_sameIds(ready, _readyIds)) {
      _readyIds = ready;
      final store = _services?.store;
      library = ready.isEmpty || store == null
          ? const EmptyOfflineLibrary()
          : _ReadyLibrary(
              store,
              [for (final entry in entries) if (entry.ready) entry],
              (id) => _entries[id]);
    }
    state = OfflineState(
      loaded: loaded ?? state.loaded,
      entries: List.unmodifiable(entries),
      library: library,
      remaining: _remaining(),
    );
  }

  static bool _sameIds(List<String> a, List<String> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);
}

final offlineControllerProvider =
    NotifierProvider<OfflineController, OfflineState>(OfflineController.new);

/// I titoli pronti in un momento: se cambiano se ne fa una nuova. I dati di
/// ognuno (il punto di ripresa) sono invece sempre quelli di adesso.
class _ReadyLibrary implements OfflineLibrary {
  _ReadyLibrary(this._store, List<OfflineEntry> entries, this._live)
      : _entries = {
          for (final entry in entries) jellyfinIdKey(entry.itemId): entry,
        } {
    for (final entry in entries) {
      for (final MapEntry(key: url, value: name) in entry.assets.entries) {
        try {
          _assets[url] = _store.pathOf(entry, name);
        } on ArgumentError {
          // Un nome non valido: quell'immagine si chiede alla rete.
        }
      }
    }
  }

  final OfflineStore _store;
  final Map<String, OfflineEntry> _entries;
  final OfflineEntry? Function(String id) _live;
  final _assets = <String, String>{};

  OfflineEntry _now(OfflineEntry entry) {
    final live = _live(entry.id);
    return live != null && live.ready ? live : entry;
  }

  @override
  OfflineEntry? readyEntry(String itemId) {
    final entry = _entries[jellyfinIdKey(itemId)];
    return entry == null ? null : _now(entry);
  }

  @override
  String filePath(OfflineEntry entry, String name) =>
      _store.pathOf(entry, name);

  @override
  OfflineEntry? nextEpisode(OfflineEntry entry) =>
      offlineNeighbors(_entries.values.map(_now), entry).next;

  @override
  OfflineEntry? previousEpisode(OfflineEntry entry) =>
      offlineNeighbors(_entries.values.map(_now), entry).previous;

  @override
  String? assetPath(String url) => _assets[url];
}
