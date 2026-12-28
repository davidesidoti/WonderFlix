import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import 'offline_store.dart';

final _log = Logger('offline');

/// Lo spazio del disco di [path], che deve esistere. `null` se non si può
/// sapere.
Future<DiskSpace?> diskSpaceOnAndroid(
  String path, {
  MethodChannel channel = const MethodChannel('wonderflix/device'),
}) async {
  try {
    final values =
        await channel.invokeListMethod<int>('diskSpace', {'path': path});
    return switch (values) {
      [final free, final total] => (free: free, total: total),
      _ => null,
    };
  } on Object catch (error) {
    // Senza il messaggio: ha il percorso.
    _log.warning('spazio del disco non leggibile: ${error.runtimeType}');
    return null;
  }
}
