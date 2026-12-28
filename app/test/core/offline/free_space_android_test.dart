import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/free_space_android.dart';

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  const channel = MethodChannel('test/device');
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('chiede i byte liberi nel percorso', () async {
    MethodCall? received;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received = call;
      return 5000000000;
    });
    expect(await freeSpaceOnAndroid('/data/offline', channel: channel),
        5000000000);
    expect(received!.method, 'freeSpace');
    expect(received!.arguments, {'path': '/data/offline'});
  });

  test('un errore, o il canale che manca, vale null', () async {
    messenger.setMockMethodCallHandler(channel,
        (call) async => throw PlatformException(code: 'stat_failed'));
    expect(await freeSpaceOnAndroid('/data', channel: channel), isNull);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await freeSpaceOnAndroid('/data', channel: channel), isNull);
  });
}
