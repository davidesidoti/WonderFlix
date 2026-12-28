import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/free_space_io.dart';
import 'package:wonderflix/core/platform/host_platform.dart';

void main() {
  Future<int?> onLinux(String stdout, {int exitCode = 0}) => freeSpaceAt(
        '/dati',
        platform: HostPlatform.linux,
        run: (_, _, {environment}) async =>
            ProcessResult(1, exitCode, stdout, ''),
      );

  test('Linux: legge i byte liberi da df', () async {
    late List<Object?> call;
    final free = await freeSpaceAt(
      '/dati/i miei film',
      platform: HostPlatform.linux,
      run: (executable, arguments, {environment}) async {
        call = [executable, arguments, environment];
        return ProcessResult(1, 0, '      Avail\n84139175936\n', '');
      },
    );
    expect(free, 84139175936);
    expect(call, [
      'df',
      ['-B1', '--output=avail', '--', '/dati/i miei film'],
      {'LC_ALL': 'C'},
    ]);
  });

  test('Linux: null se df non riesce o risponde altro', () async {
    expect(await onLinux('Avail\n1000\n', exitCode: 1), isNull);
    expect(await onLinux(''), isNull);
    expect(await onLinux('Avail\n'), isNull);
    expect(await onLinux('Avail\n    -\n'), isNull);
    expect(
        await freeSpaceAt('/dati',
            platform: HostPlatform.linux,
            run: (_, _, {environment}) =>
                throw const ProcessException('df', [])),
        isNull);
  });

  test('Android e web: null, senza lanciare comandi', () async {
    for (final platform in [
      HostPlatform.android,
      HostPlatform.androidTv,
      HostPlatform.web,
    ]) {
      expect(
          await freeSpaceAt('/dati',
              platform: platform,
              run: (_, _, {environment}) => fail('comando lanciato')),
          isNull);
    }
  });

  // Quello vero del sistema dei test: `df` su Linux, FFI su Windows.
  test('il disco vero ha dello spazio; una cartella che non c\'è no', () async {
    final temp = Directory.systemTemp.path;
    expect(await freeSpaceAt(temp), greaterThan(0));
    final missing = '$temp${Platform.pathSeparator}wf-non-esiste'
        '${Platform.pathSeparator}x';
    expect(await freeSpaceAt(missing), isNull);
  });
}
