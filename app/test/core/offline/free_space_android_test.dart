import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wonderflix/core/offline/free_space_android.dart';

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  const channel = MethodChannel('test/device');
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('chiede i byte liberi e totali nel percorso', () async {
    MethodCall? received;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received = call;
      return [5000000000, 64000000000];
    });
    expect(await diskSpaceOnAndroid('/data/offline', channel: channel),
        (free: 5000000000, total: 64000000000));
    expect(received!.method, 'diskSpace');
    expect(received!.arguments, {'path': '/data/offline'});
  });

  test('un errore, o il canale che manca, vale null', () async {
    messenger.setMockMethodCallHandler(channel,
        (call) async => throw PlatformException(code: 'stat_failed'));
    expect(await diskSpaceOnAndroid('/data', channel: channel), isNull);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await diskSpaceOnAndroid('/data', channel: channel), isNull);
  });
}
