import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../../app/providers.dart';
import '../../core/jellyfin/api_exception.dart';
import '../../core/jellyfin/item_models.dart';
import '../../core/jellyfin/json_fields.dart';
import '../../core/offline/offline_models.dart';
import '../../core/offline/offline_store.dart';
import '../../core/offline/offline_transfer.dart';
import '../../core/platform/host_platform.dart';
import '../auth/session_controller.dart';
import '../library/library_providers.dart';
import '../player/player_providers.dart';
import 'offline_playback.dart';
import 'offline_preparation.dart';

final _log = Logger('offline');

/// Disco e download di questo dispositivo.
class OfflineServices {
  const OfflineServices({required this.store, required this.transfer});

  final OfflineStore store;
  final OfflineTransfer transfer;
}

/// `null` dove non si scarica (TV, web, test). Lo sostituisce
/// `platformOverrides`, insieme a `offlineLibraryProvider`.
final offlineServicesProvider =
    FutureProvider<OfflineServices?>((ref) async => null);

/// Sul telefono si scarica solo con il Wi-Fi, se l'utente non cambia idea
/// (spec offline §6).
final offlineWifiOnlyProvider = Provider<bool>((ref) =>
    ref.watch(hostPlatformProvider) == HostPlatform.android &&
    (ref.watch(sharedPreferencesProvider).getBool('offline.wifiOnly') ?? true));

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
  });

  /// Letto il disco: prima, un elenco vuoto non vuol dire "niente".
  final bool loaded;

  /// I titoli dell'utente attuale, dal primo aggiunto. In quelli in corso
  /// `receivedBytes` è l'avanzamento dal vivo.
  final List<OfflineEntry> entries;

  /// Cambia solo quando cambiano i titoli pronti: ogni immagine la osserva.
  final OfflineLibrary library;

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

  /// Di tutti gli utenti: i download di un profilo vanno avanti anche mentre
  /// se ne usa un altro.
  final _entries = <String, OfflineEntry>{};

  /// Di ogni titolo in preparazione, quando finisce.
  final _preparing = <String, Future<void>>{};
  OfflineServices? _services;
  Future<void>? _loading;
  StreamSubscription<OfflineTransferEvent>? _subscription;
  bool _preparationRunning = false;
  String? _userId;
  List<String> _readyIds = const [];

  @override
  OfflineState build() {
    ref.listen(sessionControllerProvider, (_, session) => _onSession(session));
    final session = ref.read(sessionControllerProvider);
    _userId = session is SessionSignedIn ? session.user.id : null;
    ref.onDispose(() => unawaited(_subscription?.cancel()));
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
          // Interrotti dalla chiusura dell'app, non dall'utente: ripartono.
          for (final entry in _entries.values.toList()) {
            if (entry.prepared &&
                !active.contains(entry.id) &&
                _isActive(entry.status)) {
              await _checkInterrupted(entry);
            }
          }
          _publish(loaded: true);
          unawaited(_prepareNext());
        } on Object catch (error) {
          _log.warning('titoli scaricati non letti: ${error.runtimeType}');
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
    if (_isCurrentUser(entry)) {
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

  void _onSession(SessionState session) {
    final userId = session is SessionSignedIn ? session.user.id : null;
    if (userId == _userId) return;
    _userId = userId;
    _publish();
    if (userId != null) unawaited(_resumeAfterLogin());
  }

  /// Dopo un accesso ripartono i titoli fermi per il token scaduto, o rimasti
  /// ad aspettare questo profilo.
  Future<void> _resumeAfterLogin() async {
    await _load();
    final services = _services;
    if (services == null) return;
    final active = await _restoreTransfers(services);
    for (final entry in _entries.values.toList()) {
      if (!_isCurrentUser(entry) || active.contains(entry.id)) continue;
      final expired = entry.status == OfflineStatus.failed &&
          entry.failure == OfflineFailure.unauthorized;
      if (expired || (entry.prepared && _isActive(entry.status))) {
        await resume(entry.itemId);
      }
    }
    unawaited(_prepareNext());
  }

  /// Scarica [items] (film o episodi), in ordine. Quelli già presenti
  /// ripartono se erano fermi.
  Future<void> download(List<JellyfinItem> items) async {
    await _load();
    final services = _services;
    final userId = _userId;
    if (services == null || userId == null) return;
    for (final item in items) {
      if (item.kind != ItemKind.movie && item.kind != ItemKind.episode) {
        throw ArgumentError.value(item.kind, 'items', 'non è un video');
      }
      final id = offlineId(userId, item.id);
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

  Future<void> resume(String itemId) async {
    final entry = _current(itemId);
    if (entry == null || entry.ready) return;
    final next = await _update(
        entry.id,
        (current) => current.failure == OfflineFailure.changed
            ? current.unprepared()
            : current.copyWith(status: OfflineStatus.queued, failure: null));
    if (next == null) return;
    if (next.prepared) {
      await _transfer(next);
    } else {
      unawaited(_prepareNext());
    }
  }

  /// Toglie i titoli dell'utente attuale, video compreso.
  Future<void> delete(Iterable<String> itemIds) async {
    for (final itemId in itemIds.toList()) {
      final entry = _current(itemId);
      if (entry != null) await _delete(entry);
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

  Future<void> _delete(OfflineEntry entry) async {
    final services = _services;
    if (services == null) return;
    // Via subito dalla memoria: preparazione ed eventi in arrivo si fermano.
    _entries.remove(entry.id);
    _publish();
    await _preparing[entry.id];
    final video = entry.videoFile;
    if (video != null) {
      await services.transfer
          .cancel(entry.id, targetPath: services.store.pathOf(entry, video));
    }
    // Riaggiunto mentre lo si toglieva: la cartella è della voce nuova.
    if (_entries.containsKey(entry.id)) return;
    await services.store.delete(entry);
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
                _isCurrentUser(entry))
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
      final preparation = await _withRetries(entry);
      if (preparation == null) return;
      await _checkSpace(preparation.totalBytes);
      final assets = await _saveAssets(entry, preparation);
      if (assets == null) return;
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
      if (prepared == null || prepared.status != OfflineStatus.queued) return;
      await _transfer(prepared);
    } on Object catch (error) {
      final failure = _failureOf(error);
      _log.warning('titolo non preparato: ${failure.name}');
      await _update(
          entry.id,
          (current) => current.status == OfflineStatus.queued
              ? current.copyWith(status: OfflineStatus.failed, failure: failure)
              : current);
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
      _isCurrentUser(entry);

  /// `null` se nel frattempo non serve più.
  Future<OfflinePreparation?> _withRetries(OfflineEntry entry) async {
    for (var attempt = 0;; attempt++) {
      if (!_wanted(entry)) return null;
      try {
        final preparation = await ref
            .read(offlinePreparerProvider)
            .prepare(entry.userId, entry.itemId);
        return _wanted(entry) ? preparation : null;
      } on ApiException catch (error) {
        if (!_wanted(entry)) return null;
        final temporary = _failureOf(error) == OfflineFailure.network;
        if (!temporary || attempt == preparationDelays.length) rethrow;
        await Future<void>.delayed(preparationDelays[attempt]);
      }
    }
  }

  /// Conta anche quello che gli altri titoli in coda devono ancora scaricare.
  Future<void> _checkSpace(int bytes) async {
    final free = await _services!.store.freeBytes();
    if (free == null) return;
    var reserved = 0;
    for (final entry in _entries.values) {
      if (entry.prepared && !entry.ready) {
        reserved += max(0, entry.totalBytes - entry.receivedBytes);
      }
    }
    if (free < bytes + reserved + spareBytes) {
      throw const OfflinePreparationException(OfflineFailure.noSpace);
    }
  }

  /// I file accanto al video. Senza un'immagine il titolo si guarda lo
  /// stesso; un sottotitolo esterno invece mancherebbe proprio quando serve,
  /// quindi si riprova dall'inizio. `null` se nel frattempo non serve più.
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
        if (key == null || error is UnauthorizedException) rethrow;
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
      await services.transfer.enqueue(OfflineTransferRequest(
        id: entry.id,
        url: preparer.downloadUrl(entry),
        headers: preparer.downloadHeaders,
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
        if (_isCurrentUser(entry)) _publish();
      case OfflineTransferStarted():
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
        unawaited(_update(
            entry.id,
            (current) => current.copyWith(
                status: OfflineStatus.failed,
                failure: failure,
                receivedBytes:
                    failure == OfflineFailure.changed ? 0 : null)));
      case OfflineTransferCompleted():
        unawaited(_finish(entry));
    }
  }

  /// Pronto solo se il file sul disco ha davvero la dimensione attesa.
  Future<void> _finish(OfflineEntry entry) async {
    final intact = await _services?.store.videoIntact(entry) ?? false;
    await _update(
        entry.id,
        (current) => intact
            ? current.copyWith(
                status: OfflineStatus.ready,
                failure: null,
                receivedBytes: current.totalBytes,
                completedAt: clock.now())
            : current.copyWith(
                status: OfflineStatus.failed,
                failure: OfflineFailure.changed,
                receivedBytes: 0));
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
              store, [for (final entry in entries) if (entry.ready) entry]);
    }
    state = OfflineState(
      loaded: loaded ?? state.loaded,
      entries: List.unmodifiable(entries),
      library: library,
    );
  }

  static bool _sameIds(List<String> a, List<String> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);
}

final offlineControllerProvider =
    NotifierProvider<OfflineController, OfflineState>(OfflineController.new);

/// I titoli pronti in un momento: non cambia, se ne fa una nuova.
class _ReadyLibrary implements OfflineLibrary {
  _ReadyLibrary(this._store, List<OfflineEntry> entries)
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
  final _assets = <String, String>{};

  @override
  OfflineEntry? readyEntry(String itemId) => _entries[jellyfinIdKey(itemId)];

  @override
  String filePath(OfflineEntry entry, String name) =>
      _store.pathOf(entry, name);

  @override
  OfflineEntry? nextEpisode(OfflineEntry entry) =>
      offlineNeighbors(_entries.values, entry).next;

  @override
  OfflineEntry? previousEpisode(OfflineEntry entry) =>
      offlineNeighbors(_entries.values, entry).previous;

  @override
  String? assetPath(String url) => _assets[url];
}
