import 'offline_models.dart';

/// Dove stanno i titoli scaricati: `<radice>/<utente>/<titolo>/`, con
/// `entry.json`, il video e gli altri file.
abstract class OfflineStore {
  /// Le voci leggibili di tutti gli utenti. Una cartella illeggibile si salta
  /// e resta sul disco: potrebbe essere di una versione più nuova.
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

  Future<void> delete(OfflineEntry entry);

  /// Toglie tutto quello che ha scaricato [userId].
  Future<void> deleteUser(String userId);

  /// Byte occupati dalla voce, download parziale compreso.
  Future<int> usedBytes(OfflineEntry entry);

  /// Spazio libero dove si salvano i titoli; `null` se non si può sapere.
  Future<int?> freeBytes();
}
