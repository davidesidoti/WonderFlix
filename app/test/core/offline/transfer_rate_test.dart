import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/transfer_rate.dart';

void main() {
  final start = DateTime.utc(2026, 12, 28);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));

  test('dalla velocità degli ultimi secondi', () {
    final rate = TransferRate()..add(at(0), 0);
    expect(rate.remaining(1000), isNull);
    rate.add(at(1), 10);
    expect(rate.remaining(1000), isNull, reason: 'troppo presto');
    rate.add(at(4), 40);
    expect(rate.remaining(1000), const Duration(seconds: 96));
  });

  test('conta solo la finestra: un rallentamento si vede', () {
    final rate = TransferRate();
    for (var s = 0; s <= 10; s++) {
      rate.add(at(s), s * 100);
    }
    for (var s = 11; s <= 60; s++) {
      rate.add(at(s), 1000 + (s - 10));
    }
    expect(rate.remaining(2050), const Duration(seconds: 1000));
  });

  test('fermo o ricominciato: nessuna stima; finito: zero', () {
    final rate = TransferRate()
      ..add(at(0), 500)
      ..add(at(10), 500);
    expect(rate.remaining(1000), isNull);
    rate.add(at(11), 5);
    expect(rate.remaining(1000), isNull);
    rate.add(at(21), 1000);
    expect(rate.remaining(1000), Duration.zero);
  });
}
