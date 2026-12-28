import 'dart:io';

import '../platform/host_platform.dart';
import '../system/desktop_entry.dart' show dataHomeFrom;

/// Cartella dei titoli scaricati sul PC: su Linux
/// `$XDG_DATA_HOME/wonderflix/offline`, su Windows
/// `%LOCALAPPDATA%\WonderFlix\offline`. Un [profile] di sviluppo
/// (`devProfile`) ha la sua, `offline-<profilo>`.
///
/// Lancia [StateError] se mancano le variabili d'ambiente: una cartella
/// temporanea perderebbe i film. Android ha la sua strada.
String offlineRootPath({
  required Map<String, String> env,
  required HostPlatform platform,
  required String? profile,
}) {
  final (base, app) = switch (platform) {
    HostPlatform.linux => (dataHomeFrom(env), 'wonderflix'),
    HostPlatform.windows => (env['LOCALAPPDATA'], 'WonderFlix'),
    _ => throw UnsupportedError('solo Linux e Windows'),
  };
  if (base == null || base.isEmpty) {
    throw StateError('nessuna cartella dei dati nelle variabili d\'ambiente');
  }
  final sep = Platform.pathSeparator;
  final folder = profile == null ? 'offline' : 'offline-$profile';
  return '$base$sep$app$sep$folder';
}
