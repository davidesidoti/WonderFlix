import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/free_space_io.dart';
import 'package:wonderflix/core/offline/offline_store.dart';
import 'package:wonderflix/core/platform/host_platform.dart';

void main() {
  Future<DiskSpace?> onLinux(String stdout, {int exitCode = 0}) => diskSpaceAt(
        '/dati',
        platform: HostPlatform.linux,
        run: (_, _, {environment}) async =>
            ProcessResult(1, exitCode, stdout, ''),
      );

  test('Linux: legge i byte liberi e totali da df', () async {
    late List<Object?> call;
    final free = await diskSpaceAt(
      '/dati/i miei film',
      platform: HostPlatform.linux,
      run: (executable, arguments, {environment}) async {
        call = [executable, arguments, environment];
        return ProcessResult(1, 0, '      Avail     1B-blocks\n84139175936 500000000000\n', '');
      },
    );
    expect(free, (free: 84139175936, total: 500000000000));
    expect(call, [
      'df',
      ['-B1', '--output=avail,size', '--', '/dati/i miei film'],
      {'LC_ALL': 'C'},
    ]);
  });

  test('Linux: null se df non riesce o risponde altro', () async {
    expect(await onLinux('Avail 1B-blocks\n1000 2000\n', exitCode: 1), isNull);
    expect(await onLinux(''), isNull);
    expect(await onLinux('Avail\n'), isNull);
    expect(await onLinux('Avail 1B-blocks\n    - -\n'), isNull);
    expect(
        await diskSpaceAt('/dati',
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
          await diskSpaceAt('/dati',
              platform: platform,
              run: (_, _, {environment}) => fail('comando lanciato')),
          isNull);
    }
  });

  // Quello vero del sistema dei test: `df` su Linux, FFI su Windows.
  test('il disco vero ha dello spazio; una cartella che non c\'è no', () async {
    final temp = Directory.systemTemp.path;
    final disk = (await diskSpaceAt(temp))!;
    expect(disk.free, greaterThan(0));
    expect(disk.total, greaterThanOrEqualTo(disk.free));
    final missing = '$temp${Platform.pathSeparator}wf-non-esiste'
        '${Platform.pathSeparator}x';
    expect(await diskSpaceAt(missing), isNull);
  });
}
