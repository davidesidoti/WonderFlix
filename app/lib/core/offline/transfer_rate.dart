/// Velocità di un download negli ultimi secondi, per dire quanto manca.
class TransferRate {
  static const window = Duration(seconds: 20);

  /// Prima, la stima salterebbe troppo.
  static const minimum = Duration(seconds: 3);

  final _samples = <({DateTime at, int bytes})>[];

  void add(DateTime at, int bytes) {
    // Meno byte di prima: ricominciato da capo.
    if (_samples.isNotEmpty && bytes < _samples.last.bytes) _samples.clear();
    _samples.add((at: at, bytes: bytes));
    // Resta un campione fuori dalla finestra: la misura la copre tutta.
    while (_samples.length > 2 && at.difference(_samples[1].at) >= window) {
      _samples.removeAt(0);
    }
  }

  /// Quanto manca a [totalBytes]; `null` se non si sa ancora o se è fermo.
  Duration? remaining(int totalBytes) {
    if (_samples.length < 2) return null;
    final elapsed = _samples.last.at.difference(_samples.first.at);
    final bytes = _samples.last.bytes - _samples.first.bytes;
    if (elapsed < minimum || bytes <= 0) return null;
    final missing = totalBytes - _samples.last.bytes;
    if (missing <= 0) return Duration.zero;
    return Duration(
        milliseconds: (missing / bytes * elapsed.inMilliseconds).round());
  }
}
