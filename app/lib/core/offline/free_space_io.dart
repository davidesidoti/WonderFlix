import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';

import '../platform/host_platform.dart';
import '../platform/platform_info.dart' show currentHostPlatform;
import 'offline_store.dart';

final _log = Logger('offline');

/// Esegue un comando e ne aspetta la fine.
typedef DiskSpaceCommand = Future<ProcessResult> Function(
    String executable, List<String> arguments,
    {Map<String, String>? environment});

/// Lo spazio del disco di [path], che deve esistere. `null` se non si può
/// sapere, e fuori da Linux e Windows.
Future<DiskSpace?> diskSpaceAt(
  String path, {
  HostPlatform? platform,
  DiskSpaceCommand run = Process.run,
}) async {
  try {
    return switch (platform ?? currentHostPlatform()) {
      HostPlatform.linux => await _linuxDiskSpace(path, run),
      HostPlatform.windows => _windowsDiskSpace(path),
      _ => null,
    };
  } on Object catch (error) {
    // Senza il messaggio: ha il percorso.
    _log.warning('spazio del disco non leggibile: ${error.runtimeType}');
    return null;
  }
}

/// `df` di coreutils: i byte liberi per un utente normale e quelli totali. Una cartella di rete ferma lo bloccherebbe: 5 secondi.
Future<DiskSpace?> _linuxDiskSpace(String path, DiskSpaceCommand run) async {
  final result = await run('df', ['-B1', '--output=avail,size', '--', path],
      environment: {'LC_ALL': 'C'}).timeout(const Duration(seconds: 5));
  if (result.exitCode != 0) return null;
  // Intestazione e valori; `-` se il filesystem non lo dice.
  final lines = '${result.stdout}'.trim().split('\n');
  if (lines.length != 2) return null;
  final values =
      lines.last.trim().split(RegExp(r'\s+')).map(int.tryParse).toList();
  return switch (values) {
    [final int free, final int total] => (free: free, total: total),
    _ => null,
  };
}

/// `GetDiskFreeSpaceExW`: i primi due valori tengono conto delle quote.
DiskSpace? _windowsDiskSpace(String path) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final getDiskFreeSpaceEx = kernel32.lookupFunction<
      Int32 Function(
          Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>,
          Pointer<Uint64>)>('GetDiskFreeSpaceExW');
  return using((arena) {
    final available = arena<Uint64>();
    final total = arena<Uint64>();
    final ok = getDiskFreeSpaceEx(
        path.toNativeUtf16(allocator: arena), available, total, nullptr);
    return ok == 0 ? null : (free: available.value, total: total.value);
  });
}
