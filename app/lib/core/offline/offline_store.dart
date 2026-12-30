import 'offline_models.dart';
import 'offline_progress.dart';

/// Byte liberi per l'utente e byte totali di un disco.
typedef DiskSpace = ({int free, int total});

/// Dove stanno i titoli scaricati: `<radice>/<utente>/<titolo>/`, con
/// `entry.json`, il video e gli altri file.
abstract class OfflineStore {
  /// Le voci leggibili di tutti gli utenti. Una cartella illeggibile si salta
  /// e resta sul disco: potrebbe essere di una versione più nuova. Quelle
  /// segnate da [markDeleted] si tolgono.
  Future<List<OfflineEntry>> load();

  /// Scrive `entry.json` in modo atomico: dopo un'interruzione c'è la voce
  /// vecchia o quella nuova, mai una a metà.
  Future<void> save(OfflineEntry entry);

  /// Percorso assoluto di [name] nella cartella della voce. Lancia
  /// [ArgumentError] se [name] non è un nome semplice.
  String pathOf(OfflineEntry entry, String name);

  Future<void> writeAsset(OfflineEntry entry, String name, List<int> bytes);

  /// `true` se il video c'è e ha la dimensione attesa.
  Future<bool> videoIntact(OfflineEntry entry);

  /// Segna sul disco che la voce è da togliere: da qui in poi [load] non la
  /// restituisce più, e finisce lei la pulizia se [delete] non ci arriva (app
  /// chiusa, file aperto da un altro programma).
  Future<void> markDeleted(OfflineEntry entry);

  /// [markDeleted] e poi via i file.
  Future<void> delete(OfflineEntry entry);

  /// Toglie tutto quello che ha scaricato [userId].
  Future<void> deleteUser(String userId);

  /// Toglie tutto, di ogni utente: si disinstalla l'app.
  Future<void> deleteAll();

  /// I progressi di [userId] che il server non ha ancora. Restano anche se il
  /// titolo si cancella. Un file illeggibile vale come nessuno.
  Future<List<OfflineProgress>> loadProgress(String userId);

  Future<void> saveProgress(String userId, List<OfflineProgress> progress);

  /// Byte occupati dalla voce, download parziale compreso.
  Future<int> usedBytes(OfflineEntry entry);

  /// Il disco dove si salvano i titoli; `null` se non si può sapere.
  Future<DiskSpace?> space();
}
