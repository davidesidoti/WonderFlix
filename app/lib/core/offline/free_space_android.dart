import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

final _log = Logger('offline');

/// Byte liberi per l'app nel disco di [path], che deve esistere. `null` se
/// non si può sapere.
Future<int?> freeSpaceOnAndroid(
  String path, {
  MethodChannel channel = const MethodChannel('wonderflix/device'),
}) async {
  try {
    return await channel.invokeMethod<int>('freeSpace', {'path': path});
  } on Object catch (error) {
    // Senza il messaggio: ha il percorso.
    _log.warning('spazio libero non leggibile: ${error.runtimeType}');
    return null;
  }
}
