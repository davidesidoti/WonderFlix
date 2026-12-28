import 'offline_models.dart';

/// Un file da scaricare.
class OfflineTransferRequest {
  const OfflineTransferRequest({
    required this.id,
    required this.url,
    required this.headers,
    required this.targetPath,
    required this.totalBytes,
    required this.title,
    this.wifiOnly = false,
  });

  /// [OfflineEntry.id].
  final String id;

  /// Senza token: sta negli [headers].
  final Uri url;
  final Map<String, String> headers;

  /// Percorso assoluto del file finito. Compare solo a download completo e
  /// verificato; prima i byte stanno in un file parziale.
  final String targetPath;

  /// Dimensione attesa: un file di un'altra misura è un errore
  /// ([OfflineFailure.changed]).
  final int totalBytes;

  /// Nome per la notifica di sistema.
  final String title;

  /// Solo reti non a consumo (sul telefono).
  final bool wifiOnly;
}

sealed class OfflineTransferEvent {
  const OfflineTransferEvent(this.id);

  final String id;
}

/// Accettato da `enqueue`: aspetta il suo turno. Arriva dopo l'eventuale
/// [OfflineTransferPaused] di una pausa precedente, così l'ultimo evento dice
/// sempre lo stato vero.
final class OfflineTransferQueued extends OfflineTransferEvent {
  const OfflineTransferQueued(super.id);
}

/// Il download è partito, o ripartito.
final class OfflineTransferStarted extends OfflineTransferEvent {
  const OfflineTransferStarted(super.id);
}

final class OfflineTransferProgress extends OfflineTransferEvent {
  const OfflineTransferProgress(super.id, this.receivedBytes);

  final int receivedBytes;
}

/// Fermato dall'utente, o dal sistema senza un errore: i byte restano e un
/// nuovo `enqueue` riprende da lì.
final class OfflineTransferPaused extends OfflineTransferEvent {
  const OfflineTransferPaused(super.id, this.receivedBytes);

  final int receivedBytes;
}

/// Il file è al suo posto, con la dimensione attesa.
final class OfflineTransferCompleted extends OfflineTransferEvent {
  const OfflineTransferCompleted(super.id);
}

/// Finiti i tentativi. I byte restano, tranne con [OfflineFailure.changed].
final class OfflineTransferFailed extends OfflineTransferEvent {
  const OfflineTransferFailed(super.id, this.failure);

  final OfflineFailure failure;
}

/// Scarica i video, uno alla volta e nell'ordine di arrivo.
/// - PC: `DioOfflineTransfer`, ad app aperta.
/// - Android: `BackgroundOfflineTransfer`, anche ad app chiusa: la coda è del
///   sistema, così una stagione continua con il telefono bloccato.
abstract class OfflineTransfer {
  /// Broadcast. Gli eventi di un download finito ad app chiusa arrivano dopo
  /// [restore].
  Stream<OfflineTransferEvent> get events;

  /// All'avvio, una volta, con un ascoltatore già su [events]: riprende i
  /// contatti con i download del sistema. Restituisce gli id ancora in coda
  /// o in corso. Una pausa fatta dalla notifica ad app chiusa è già arrivata
  /// come [OfflineTransferPaused] quando si completa.
  Future<Set<String>> restore();

  /// Mette in coda [request], dal punto in cui era se ci sono già dei byte, e
  /// manda [OfflineTransferQueued]. Se l'id è già in coda o in corso resta al
  /// suo posto, senza eventi, ma da qui in poi usa gli `headers` nuovi: dopo
  /// un altro accesso il token di prima non vale più.
  ///
  /// Vale l'ultima richiesta tra `enqueue`, [pause] e [cancel], anche se le
  /// precedenti non hanno ancora finito.
  Future<void> enqueue(OfflineTransferRequest request);

  /// Anche su un id in attesa. Finisce con [OfflineTransferPaused].
  Future<void> pause(String id);

  /// Toglie il download e i byte parziali, senza eventi. [targetPath] serve a
  /// trovare i byte di un download non più in coda; `null` se non si sa più
  /// dov'era.
  Future<void> cancel(String id, {required String? targetPath});

  Future<void> dispose();
}
