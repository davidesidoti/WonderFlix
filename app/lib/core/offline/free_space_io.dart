import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';

import '../platform/host_platform.dart';
import '../platform/platform_info.dart' show currentHostPlatform;

final _log = Logger('offline');

/// Esegue un comando e ne aspetta la fine.
typedef FreeSpaceCommand = Future<ProcessResult> Function(
    String executable, List<String> arguments,
    {Map<String, String>? environment});

/// Byte liberi per l'utente nel disco di [path], che deve esistere. `null` se
/// non si può sapere, e fuori da Linux e Windows.
Future<int?> freeSpaceAt(
  String path, {
  HostPlatform? platform,
  FreeSpaceCommand run = Process.run,
}) async {
  try {
    return switch (platform ?? currentHostPlatform()) {
      HostPlatform.linux => await _linuxFreeSpace(path, run),
      HostPlatform.windows => _windowsFreeSpace(path),
      _ => null,
    };
  } on Object catch (error) {
    // Senza il messaggio: ha il percorso.
    _log.warning('spazio libero non leggibile: ${error.runtimeType}');
    return null;
  }
}

/// `df` di coreutils: l'unica colonna chiesta sono i byte liberi per un
/// utente normale. Una cartella di rete ferma lo bloccherebbe: 5 secondi.
Future<int?> _linuxFreeSpace(String path, FreeSpaceCommand run) async {
  final result = await run('df', ['-B1', '--output=avail', '--', path],
      environment: {'LC_ALL': 'C'}).timeout(const Duration(seconds: 5));
  if (result.exitCode != 0) return null;
  // Intestazione e valore; `-` se il filesystem non lo dice.
  final lines = '${result.stdout}'.trim().split('\n');
  return lines.length == 2 ? int.tryParse(lines.last.trim()) : null;
}

/// `GetDiskFreeSpaceExW`: il primo valore tiene conto delle quote.
int? _windowsFreeSpace(String path) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final getDiskFreeSpaceEx = kernel32.lookupFunction<
      Int32 Function(
          Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>,
          Pointer<Uint64>)>('GetDiskFreeSpaceExW');
  return using((arena) {
    final available = arena<Uint64>();
    final ok = getDiskFreeSpaceEx(
        path.toNativeUtf16(allocator: arena), available, nullptr, nullptr);
    return ok == 0 ? null : available.value;
  });
}
