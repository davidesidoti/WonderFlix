import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/offline_root.dart';
import 'package:wonderflix/core/platform/host_platform.dart';

void main() {
  final sep = Platform.pathSeparator;
  // Assoluto sul sistema dei test: `XDG_DATA_HOME` relativo non vale.
  final base = Directory.systemTemp.absolute.path;

  test('Linux: sotto XDG_DATA_HOME, o ~/.local/share', () {
    expect(
        offlineRootPath(
            env: {'XDG_DATA_HOME': base, 'HOME': 'altro'},
            platform: HostPlatform.linux,
            profile: null),
        '$base${sep}wonderflix${sep}offline');
    expect(
        offlineRootPath(
            env: {'HOME': base}, platform: HostPlatform.linux, profile: null),
        '$base$sep.local${sep}share${sep}wonderflix${sep}offline');
  });

  test('Windows: sotto LOCALAPPDATA', () {
    expect(
        offlineRootPath(
            env: {'LOCALAPPDATA': base},
            platform: HostPlatform.windows,
            profile: null),
        '$base${sep}WonderFlix${sep}offline');
  });

  test('un profilo di sviluppo ha la sua cartella', () {
    for (final (platform, variable) in [
      (HostPlatform.linux, 'XDG_DATA_HOME'),
      (HostPlatform.windows, 'LOCALAPPDATA'),
    ]) {
      expect(
          offlineRootPath(
              env: {variable: base}, platform: platform, profile: 'due'),
          endsWith('${sep}offline-due'));
    }
  });

  test('senza variabili lancia StateError', () {
    for (final platform in [HostPlatform.linux, HostPlatform.windows]) {
      expect(
          () => offlineRootPath(
              env: const {}, platform: platform, profile: null),
          throwsStateError);
    }
    expect(
        () => offlineRootPath(
            env: const {'LOCALAPPDATA': ''},
            platform: HostPlatform.windows,
            profile: null),
        throwsStateError);
  });

  test('Android non passa da qui', () {
    expect(
        () => offlineRootPath(
            env: {'HOME': base},
            platform: HostPlatform.android,
            profile: null),
        throwsUnsupportedError);
  });
}
