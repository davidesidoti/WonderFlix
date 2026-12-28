import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../../app/providers.dart';
import '../../core/jellyfin/api_exception.dart';
import '../../core/jellyfin/auth_api.dart';
import '../../core/jellyfin/auth_models.dart';
import '../../core/jellyfin/json_fields.dart';
import '../../core/jellyfin/user_image_api.dart';
import '../../core/storage/profile_store.dart';
import '../offline/offline_controller.dart';
import '../offline/offline_progress_queue.dart';
import '../player/player_active.dart';
import '../profiles/profile_preferences.dart';
import '../settings/device_push_controller.dart';
import 'auth_service.dart';
import 'profiles_state.dart';

final _log = Logger('session');

sealed class SessionState {
  const SessionState();
}

/// Ripristino della sessione in corso (schermata di avvio).
final class SessionStarting extends SessionState {
  const SessionStarting();
}

/// Schermata di accesso (spec K §9.3).
final class SessionSignedOut extends SessionState {
  const SessionSignedOut(
      {this.expired = false, this.reloginUserId, this.adding = false});

  /// `true` se il token del profilo non vale più: l'avviso "Sessione scaduta".
  final bool expired;

  /// Il profilo che rifà l'accesso ("Accedi di nuovo", spec K §9.4): il suo
  /// nome già scritto. Il DeviceId è nuovo, come per ogni accesso.
  final String? reloginUserId;

  /// Si aggiunge un profilo (spec K §9.5).
  final bool adding;
}

final class SessionUnreachable extends SessionState {
  const SessionUnreachable({
    this.retryUserId,
    this.reason = UnreachableReason.notResponding,
  });

  final UnreachableReason reason;

  /// Il profilo scelto in "Chi guarda?" che non si è aperto: "Riprova" apre
  /// di nuovo quello. `null`: si riparte da `restore` (che con un solo
  /// profilo lo riapre già).
  final String? retryUserId;
}

/// "Chi guarda?" (spec K §9.3): più profili salvati, nessuno aperto.
final class SessionChoosingProfile extends SessionState {
  const SessionChoosingProfile();
}

final class SessionSignedIn extends SessionState {
  const SessionSignedIn(this.user);
  final JellyfinUser user;
}

/// Senza server, ma con dei titoli scaricati da [profile] (spec offline §8):
/// si guardano quelli e basta. Il client non ha credenziali.
final class SessionOffline extends SessionState {
  const SessionOffline(this.profile,
      {this.reason = UnreachableReason.offline});
  final StoredProfile profile;
  final UnreachableReason reason;
}

extension SessionUser on SessionState {
  /// Di chi sono i dati mostrati, anche senza rete. Per chiedere qualcosa al
  /// server serve [SessionSignedIn].
  String? get userId => switch (this) {
        SessionSignedIn(:final user) => user.id,
        SessionOffline(:final profile) => profile.userId,
        _ => null,
      };
}

class SessionController extends Notifier<SessionState> {
  @override
  SessionState build() {
    final http = ref.watch(jellyfinHttpProvider);
    final auth = ref.watch(authServiceProvider);
    http.onUnauthorized = _onUnauthorized;
    // Ogni profilo salvato arriva subito all'interfaccia, anche quello di un
    // accesso che finisce dopo "Annulla".
    auth.onProfilesChanged = _publishProfiles;
    ref.onDispose(() {
      http.onUnauthorized = null;
      auth.onProfilesChanged = null;
    });
    return const SessionStarting();
  }

  AuthService get _auth => ref.read(authServiceProvider);

  /// Dal contenitore: i titoli scaricati seguono la sessione, e con `ref`
  /// Riverpod ci vedrebbe un giro. Si usano solo dentro le azioni, mai in
  /// [build].
  OfflineController get _offline =>
      ref.container.read(offlineControllerProvider.notifier);
  OfflineProgressQueue get _offlineProgress =>
      ref.container.read(offlineProgressQueueProvider.notifier);

  /// Un risultato che arriva dopo un cambio di stato (per esempio "Cambia
  /// profilo" dallo splash) si scarta: l'utente ha già scelto altro.
  Future<void> restore() async {
    final before = state;
    SessionState next;
    try {
      next = await _orOffline(await _auth.restore());
    } on Object {
      // Difesa in profondità: nessun errore imprevisto deve bloccare l'avvio
      // sulla schermata di splash.
      next = const SessionUnreachable();
    }
    if (!ref.mounted || !identical(state, before)) return;
    _apply(next);
  }

  /// Apre un profilo da "Chi guarda?" (spec K §9.4). Un errore imprevisto
  /// vale come server irraggiungibile; "Riprova" riapre questo profilo.
  /// Come in [restore], un risultato arrivato dopo un cambio di stato (per
  /// esempio "Cambia profilo" durante un tentativo) si scarta.
  Future<void> openProfile(String userId) async {
    final before = state;
    SessionState next;
    try {
      next = await _orOffline(await _auth.openProfile(userId),
          retryUserId: userId);
    } on Object {
      next = SessionUnreachable(retryUserId: userId);
    }
    if (!ref.mounted || !identical(state, before)) return;
    _apply(next);
  }

  /// Come [_stateFor], ma senza server si aprono i titoli scaricati del
  /// profilo, se ne ha di pronti.
  Future<SessionState> _orOffline(RestoreResult result,
      {String? retryUserId}) async {
    if (result is RestoreServerUnreachable) {
      final profile = _auth.book.byId(result.userId ?? '');
      if (profile != null &&
          await _offline.hasReady(profile.userId)) {
        return SessionOffline(profile, reason: result.reason);
      }
    }
    return _stateFor(result, retryUserId: retryUserId);
  }

  /// Riprova il server da [SessionOffline]; se non risponde lo stato non
  /// cambia. Mentre si guarda un video non fa nulla: niente deve
  /// interromperlo.
  Future<void> retryOnline() async {
    final before = state;
    if (before is! SessionOffline || ref.read(playerActiveProvider)) return;
    final RestoreResult result;
    try {
      result = await _auth.openProfile(before.profile.userId);
    } on Object catch (error) {
      _log.warning('nuovo tentativo non riuscito: ${error.runtimeType}');
      return;
    }
    if (!ref.mounted || !identical(state, before)) return;
    if (result is RestoreServerUnreachable) return;
    // Un video aperto durante il tentativo: un accesso riuscito non lo tocca,
    // un profilo scaduto lo chiuderebbe. Ci pensa il prossimo tentativo.
    if (result is! RestoredSession && ref.read(playerActiveProvider)) return;
    _apply(_stateFor(result));
  }

  /// Lancia [ApiException] o `ProfileLimitException`: la UI mostra il
  /// messaggio.
  Future<void> loginWithPassword(String username, String password) async {
    _signedIn(await _auth.loginWithPassword(username, password));
  }

  /// Come [loginWithPassword], ma senza azzerare le credenziali attive
  /// finché l'accesso non riesce.
  Future<void> switchAccountWithPassword(
      String username, String password) async {
    _signedIn(await _auth.switchAccountWithPassword(username, password));
  }

  void quickConnectApproved(JellyfinUser user) => _signedIn(user);

  /// Un accesso finito: si apre solo se è il profilo aperto di
  /// `AuthService`. Un accesso superato mentre aspettava il server
  /// ("Annulla", un profilo aperto, un accesso venuto dopo) è salvato ma non
  /// aperto: compare in "Chi guarda?" e la sessione resta com'è.
  void _signedIn(JellyfinUser user) {
    final active = _auth.activeUserId;
    if (active != null && jellyfinIdKey(active) == jellyfinIdKey(user.id)) {
      _apply(SessionSignedIn(user));
    } else {
      _publishProfiles();
    }
  }

  /// La schermata di accesso si apre (spec K §9.2): il client prende un
  /// DeviceId nuovo, anche per "Accedi di nuovo". Quick Connect lo usa già
  /// per la richiesta del codice.
  void prepareLogin() => _auth.prepareLogin();

  /// Cambio di profilo (spec K §9.7): le credenziali spariscono, il token
  /// resta salvato, e tutto quello che dipende dall'utente si azzera come
  /// all'uscita. Chi chiama esce prima dal watch party.
  void switchProfile() {
    _auth.deactivate();
    _apply(_afterLeaving());
  }

  /// "Aggiungi profilo" (spec K §9.5): come un cambio, poi l'accesso.
  void addProfile() {
    _auth.deactivate();
    _apply(const SessionSignedOut(adding: true));
  }

  /// "Accedi di nuovo" su un profilo scaduto (spec K §9.4).
  void relogin(String userId) {
    _auth.deactivate();
    _apply(SessionSignedOut(expired: true, reloginUserId: userId));
  }

  /// "Annulla" nell'accesso: di nuovo "Chi guarda?" (spec K §9.3). Il
  /// DeviceId preparato per l'accesso esce dal client.
  void cancelLogin() {
    _auth.deactivate();
    _apply(_afterLeaving());
  }

  /// "Cambia profilo" dalla schermata del server irraggiungibile (spec K
  /// §9.4): di nuovo "Chi guarda?" (o l'accesso, senza profili), con le
  /// credenziali tolte. Serve quando l'errore è di quel profilo (per esempio
  /// un 403 per un account senza accesso da remoto) e "Riprova" non
  /// riuscirebbe mai.
  void backToProfiles() {
    _auth.deactivate();
    _apply(_afterLeaving());
  }

  /// Il profilo che si sta togliendo: il 401 della sua uscita (token già
  /// scaduto) non apre il suo accesso.
  String? _leaving;

  /// "Esci" (spec K §9.5): il profilo aperto si toglie dal PC, con le sue
  /// preferenze e i suoi titoli scaricati.
  Future<void> logout() async {
    final active = _auth.activeUserId;
    if (active == null) {
      await _auth.logout();
      _apply(_afterLeaving());
      return;
    }
    // `AuthService.logout` toglie il profilo aperto in quel momento: se
    // intanto se ne è aperto un altro si toglie lo stesso quello di prima.
    await _remove(
        active,
        () => _auth.isActive(active)
            ? _auth.logout()
            : _auth.removeProfile(active));
  }

  /// "Rimuovi" in "Gestisci profili" (spec K §9.4), con le preferenze e i
  /// titoli scaricati. Togliere il profilo aperto è un'uscita; togliere un
  /// altro profilo lascia aperto quello che c'è.
  Future<void> removeProfile(String userId) =>
      _remove(userId, () => _auth.removeProfile(userId));

  Future<void> _remove(String userId, Future<void> Function() remove) async {
    bool isOther(SessionState session) {
      final current = session.userId;
      return current != null && jellyfinIdKey(current) != jellyfinIdKey(userId);
    }

    final before = state;
    // Solo l'uscita ignora i 401: quelli del profilo aperto, mentre se ne
    // toglie un altro, valgono come sempre.
    final leaving = _auth.isActive(userId);
    if (leaving) _leaving = userId;
    try {
      await _forgetPush(userId);
      if (leaving) await _sendProgress();
      await remove();
    } finally {
      if (leaving) _leaving = null;
    }
    final now = state;
    if (isOther(before) ||
        isOther(now) ||
        (now is SessionSignedOut && !identical(now, before))) {
      // Tolto un altro profilo da una sessione, o nel frattempo si è andati
      // altrove (un altro profilo, un accesso, un 401): lo stato resta quello
      // che è.
      _publishProfiles();
    } else {
      // Subito, senza aspettare le preferenze: la shell non mostra un
      // fotogramma con quelle del PC, e senza l'ultimo profilo non c'è un "Chi
      // guarda?" vuoto.
      _apply(_afterLeaving());
    }
    await _forgetOffline(userId);
    await _forgetPreferences(userId);
  }

  /// Cambia o toglie l'immagine di un profilo salvato (spec K §10.4): con
  /// [image] la carica, senza la toglie, con le credenziali di quel profilo.
  /// Poi rilegge l'utente e aggiorna il profilo (e la sessione, se è di
  /// quell'utente). Dà l'utente riletto; `null` se il profilo non c'è.
  ///
  /// Lancia `ApiException`: 403 senza il permesso, 401 se il token non vale
  /// più. Un profilo non aperto si segna scaduto; per quello aperto ci pensa
  /// già il client (`_onUnauthorized`).
  Future<JellyfinUser?> setProfileImage(String userId,
      {ImageUpload? image}) async {
    final client = _auth.clientFor(userId);
    if (client == null) return null;
    final isActive = _auth.isActive(userId);
    try {
      final images = UserImageApi(client);
      if (image == null) {
        await images.remove(userId);
      } else {
        await images.upload(userId, image);
      }
      final user = await AuthApi(client).getMe();
      // Credenziali di un altro utente (non dovrebbe succedere): il profilo
      // non prende i dati di un altro.
      if (jellyfinIdKey(user.id) != jellyfinIdKey(userId)) return null;
      final current = state;
      if (current is SessionSignedIn &&
          jellyfinIdKey(current.user.id) == jellyfinIdKey(user.id)) {
        _apply(SessionSignedIn(user));
      }
      await _auth.updateStoredProfile(user);
      _publishProfiles();
      return user;
    } on UnauthorizedException {
      if (!isActive) {
        await _auth.markProfileExpired(userId);
        _publishProfiles();
      }
      rethrow;
    }
  }

  /// Le push del profilo che esce si tolgono dal plugin finché il suo token
  /// vale (spec V: nessuna notifica alla persona sbagliata). Un errore non
  /// ferma l'uscita.
  Future<void> _forgetPush(String userId) async {
    try {
      await ref.read(devicePushProvider.notifier).forgetUser(userId);
    } on Object catch (error) {
      _log.warning('push del profilo non tolte: ${error.runtimeType}');
    }
  }

  /// Quanto si aspettano i progressi di un profilo che esce: senza rete si
  /// esce lo stesso.
  static const progressTimeout = Duration(seconds: 3);

  /// I progressi fatti senza rete partono finché il token vale.
  Future<void> _sendProgress() async {
    try {
      await _offlineProgress.sync().timeout(progressTimeout);
    } on Object catch (error) {
      _log.info('progressi non mandati: ${error.runtimeType}');
    }
  }

  /// I titoli scaricati sono del profilo che esce (spec offline §8).
  Future<void> _forgetOffline(String userId) async {
    try {
      await _offlineProgress.forget(userId);
      await _offline.deleteUser(userId);
    } on Object catch (error) {
      _log.warning('titoli scaricati non tolti: ${error.runtimeType}');
    }
  }

  Future<void> _forgetPreferences(String userId) async {
    try {
      await ProfilePreferences.forget(
          ref.read(sharedPreferencesProvider), userId);
    } on Object catch (error) {
      _log.warning('preferenze del profilo non cancellate: '
          '${error.runtimeType}');
    }
  }

  /// La rilettura dell'utente in corso, se c'è.
  Future<void>? _refreshing;

  /// Rilegge l'utente (spec J §12): per esempio i permessi da admin dopo un
  /// 403. Senza sessione non fa nulla. Chi la chiede mentre una è in corso
  /// riceve la stessa (più schede che prendono un 403 insieme fanno una sola
  /// lettura).
  Future<void> refreshUser() =>
      _refreshing ??= _refreshUser().whenComplete(() => _refreshing = null);

  /// Un errore lascia la sessione com'è (un 401 passa già da
  /// [_onUnauthorized]). Il risultato vale solo se la sessione è ancora
  /// quella dello stesso utente (un'uscita o un altro accesso, nel
  /// frattempo, lo scartano) e solo se qualcosa è cambiato: senza un nuovo
  /// stato il router e la shell non si ricostruiscono. Il profilo prende il
  /// nome e l'immagine nuovi.
  Future<void> _refreshUser() async {
    final before = state;
    if (before is! SessionSignedIn) return;
    try {
      final user = await _auth.currentUser();
      final now = state;
      if (now is! SessionSignedIn || now.user.id != before.user.id) return;
      if (now.user == user) return;
      _apply(SessionSignedIn(user));
      await _updateProfile(user);
    } on ApiException {
      // La sessione resta quella di prima.
    }
  }

  Future<void> _updateProfile(JellyfinUser user) async {
    try {
      await _auth.updateActiveProfile(user);
      _publishProfiles();
    } on Object catch (error) {
      _log.warning('profilo non aggiornato: ${error.runtimeType}');
    }
  }

  /// Un 401 durante la sessione: il profilo è scaduto e rifà l'accesso.
  void _onUnauthorized() {
    final current = state;
    if (current is! SessionSignedIn || current.user.id == _leaving) return;
    unawaited(_auth.markActiveExpired().then((_) => _publishProfiles(),
        onError: (Object error) =>
            _log.warning('profilo non segnato: ${error.runtimeType}')));
    _apply(SessionSignedOut(expired: true, reloginUserId: current.user.id));
  }

  /// Dove si va lasciando un profilo: "Chi guarda?" se ne restano,
  /// altrimenti l'accesso.
  SessionState _afterLeaving() => _auth.book.isEmpty
      ? const SessionSignedOut()
      : const SessionChoosingProfile();

  SessionState _stateFor(RestoreResult result, {String? retryUserId}) =>
      switch (result) {
        RestoredSession(:final user) => SessionSignedIn(user),
        NoStoredSession() => const SessionSignedOut(),
        StoredSessionExpired(:final userId) =>
          SessionSignedOut(expired: true, reloginUserId: userId),
        RestoreServerUnreachable(:final reason) =>
          SessionUnreachable(retryUserId: retryUserId, reason: reason),
        ChooseProfile() => const SessionChoosingProfile(),
      };

  void _apply(SessionState next) {
    state = next;
    _publishProfiles();
  }

  void _publishProfiles() {
    if (!ref.mounted) return;
    final current = state;
    ref.read(profilesProvider.notifier).set(ProfilesState(
        book: _auth.book,
        activeUserId: _auth.activeUserId,
        offlineUserId:
            current is SessionOffline ? current.profile.userId : null));
  }
}

final sessionControllerProvider =
    NotifierProvider<SessionController, SessionState>(SessionController.new);
