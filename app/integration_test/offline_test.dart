// Prova usa e getta: l'app vera con un Jellyfin finto. PHASE=1 scarica,
// PHASE=2 (un altro avvio) guarda senza rete, torna in rete e cancella.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:wonderflix/app/app.dart';
import 'package:wonderflix/core/offline/offline_models.dart';
import 'package:wonderflix/features/auth/session_controller.dart';
import 'package:wonderflix/features/offline/offline_controller.dart';
import 'package:wonderflix/features/offline/offline_playback.dart';
import 'package:wonderflix/features/offline/ui/downloaded_screen.dart';
import 'package:wonderflix/features/offline/ui/offline_button.dart';
import 'package:wonderflix/features/player/player_controller.dart';
import 'package:wonderflix/features/player/player_screen.dart';
import 'package:wonderflix/main.dart' as app;
import 'package:wonderflix/ui/wf_buttons.dart';
import 'package:wonderflix/ui/wf_choice_tile.dart';

final env = Platform.environment;
final here = env['E2E_DIR']!;
final film = 'f1${'0' * 30}';
final series = '51${'0' * 30}';
String episode(int n) => 'e$n${'0' * 30}';
const originals = {'f1': 'film.mkv', 'e1': 'ep.mkv', 'e2': 'ep.mkv', 'e3': 'dts.mkv'};

Process? server;

Future<void> startServer() async {
  server = await Process.start(
      Platform.isWindows ? 'python' : 'python3', ['$here/server.py', '18096']);
  unawaited(server!.stderr.transform(utf8.decoder).forEach(stdout.write));
  for (var i = 0; i < 40; i++) {
    try {
      await ctl('');
      return;
    } on Object {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
  throw StateError('server finto non partito');
}

Future<void> stopServer() async {
  server?.kill();
  await server?.exitCode;
  server = null;
}

Future<Map<String, dynamic>> ctl(String query) async {
  final client = HttpClient();
  try {
    final request =
        await client.getUrl(Uri.parse('http://127.0.0.1:18096/__ctl?$query'));
    final response = await request.close();
    return jsonDecode(await utf8.decodeStream(response))
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

void say(String text) => debugPrint('E2E $text');

/// Lo schermo intero, come lo vede chi guarda.
Future<void> shot(String name) async {
  final path = '$here/shots/$name.png';
  final result = Platform.isWindows
      ? await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          'Add-Type -AssemblyName System.Windows.Forms,System.Drawing; '
              r'$b=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; '
              r'$i=New-Object System.Drawing.Bitmap $b.Width,$b.Height; '
              r'$g=[System.Drawing.Graphics]::FromImage($i); '
              r'$g.CopyFromScreen($b.Location,[System.Drawing.Point]::Empty,$b.Size); '
              "\$i.Save('$path')",
        ])
      : await Process.run('import', ['-window', 'root', path]);
  if (result.exitCode != 0) say('foto $name non riuscita: ${result.stderr}');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final phase = env['PHASE'];

  late WidgetTester tester;
  ProviderContainer container() =>
      ProviderScope.containerOf(tester.element(find.byType(WonderflixApp)));

  Future<void> until(String what, bool Function() done, {int seconds = 40}) async {
    final watch = Stopwatch()..start();
    while (true) {
      try {
        if (done()) break;
      } on StateError {
        // Non ancora a schermo.
      }
      if (watch.elapsed.inSeconds >= seconds) {
        await shot('fallito');
        fail('atteso $seconds s: $what');
      }
      await tester.pump(const Duration(milliseconds: 100));
    }
    if (phase != '4' || !what.startsWith('player')) say('OK $what (${watch.elapsed.inMilliseconds} ms)');
  }

  Future<void> wait(int seconds) async {
    for (var i = 0; i < seconds * 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  void go(String route) => GoRouter.of(
          tester.element(find.byType(Navigator).last))
      .go(route);

  OfflineEntry? entry(String id) =>
      container().read(offlineControllerProvider).entry(id);
  File video(String id) {
    final e = entry(id)!;
    return File(
        container().read(offlineLibraryProvider).filePath(e, e.videoFile!));
  }

  Future<void> start() async {
    final onError = FlutterError.onError;
    unawaited(app.main());
    await until('app avviata', () => find.byType(WonderflixApp).evaluate().isNotEmpty);
    FlutterError.onError = onError;
  }

  PlayerController player() {
    final args = tester.widget<PlayerScreen>(find.byType(PlayerScreen)).args;
    return container().read(playerControllerProvider(args).notifier);
  }

  PlayerViewState view() {
    final args = tester.widget<PlayerScreen>(find.byType(PlayerScreen)).args;
    return container().read(playerControllerProvider(args));
  }

  /// Il video va davvero avanti, dal disco e senza ripieghi.
  Future<void> watch(String id, String name) async {
    Duration position = Duration.zero;
    await until('$name: player aperto', () => find.byType(PlayerScreen).evaluate().isNotEmpty);
    final sub = player().engine.positionStream.listen((p) => position = p);
    Future<void> state() async {
      final engine = player().engine as dynamic;
      final values = <String>[];
      for (final p in ['time-pos', 'pause', 'core-idle', 'paused-for-cache', 'aid', 'vid', 'sid', 'current-ao', 'current-vo', 'audio-params', 'hwdec-current', 'eof-reached', 'seeking', 'track-list/count']) {
        values.add('$p=${await engine.debugProp(p)}');
      }
      say('$name: ${view().status} playing=${view().playing} buffering=${view().buffering} pos=$position $values');
    }

    await wait(8);
    await state();
    await until('$name: va avanti', () {
      if (view().error case final error?) fail('$name: $error');
      return position > const Duration(seconds: 4);
    }, seconds: 10);
    await sub.cancel();
    expect(view().plan!.source.url, startsWith('file:'));
    expect(view().localFallback, isFalse);
    say('$name: ${view().plan!.source.url} audio=${view().audioIndex} sub=${view().subtitleIndex}');
  }

  Future<void> leave() async {
    Navigator.of(tester.element(find.byType(PlayerScreen))).maybePop();
    await until('player chiuso', () => find.byType(PlayerScreen).evaluate().isEmpty);
  }

  testWidgets('scarica', (t) async {
    tester = t;
    await startServer();
    addTearDown(stopServer);
    await ctl('rate=1500000');
    await start();
    await until('schermata di accesso', () => find.byKey(const Key('login-username')).evaluate().isNotEmpty);
    await t.enterText(find.byKey(const Key('login-username')), 'prova');
    await t.enterText(find.byKey(const Key('login-password')), 'pass');
    await wait(1);
    await t.tap(find.byKey(const Key('login-submit')));
    await until('accesso fatto', () => container().read(sessionControllerProvider) is SessionSignedIn);
    await wait(3);
    await shot('1-home');

    go('/item/$film');
    await until('pulsante Scarica', () => find.byType(OfflineButton).evaluate().isNotEmpty);
    await wait(1);
    await t.tap(find.byType(OfflineButton).first);
    await until('download in corso', () => (entry(film)?.receivedBytes ?? 0) > 1000000);
    await shot('2-download');
    // Il server sparisce a metà file.
    await stopServer();
    await wait(6);
    expect(entry(film)!.ready, isFalse);
    say('a metà: ${entry(film)!.receivedBytes} di ${entry(film)!.totalBytes}, ${entry(film)!.status}');
    await startServer();
    await ctl('rate=20000000');
    await until('film ripreso e finito', () => entry(film)!.ready, seconds: 120);

    go('/item/$series');
    await until('Scarica della serie', () => find.byIcon(LucideIcons.arrowDownToLine).evaluate().isNotEmpty);
    await wait(2);
    await t.tap(find.byIcon(LucideIcons.arrowDownToLine).first);
    final confirm = find.widgetWithIcon(WfButton, LucideIcons.arrowDownToLine);
    await until('scelta degli episodi', () => find.byType(WfChoiceTile).evaluate().length == 2);
    await wait(1);
    await shot('3-serie');
    await t.tap(confirm.last);
    await until('3 episodi pronti', () => [1, 2, 3].every((n) => entry(episode(n))?.ready ?? false), seconds: 120);

    for (final id in [film, episode(1), episode(2), episode(3)]) {
      final original = await File('$here/media/${originals[id.substring(0, 2)]}').readAsBytes();
      final copy = await video(id).readAsBytes();
      expect(copy.length, original.length);
      var same = true;
      for (var i = 0; i < copy.length && same; i++) {
        same = copy[i] == original[i];
      }
      expect(same, isTrue, reason: id);
      say('OK identico: ${video(id).path}');
    }
    go('/downloaded');
    await wait(2);
    await shot('4-scaricati');
  }, skip: phase != '1', timeout: const Timeout(Duration(minutes: 6)));

  testWidgets('guarda senza rete', (t) async {
    tester = t;
    addTearDown(stopServer);
    await start();
    await until('aperta senza rete', () => container().read(sessionControllerProvider) is SessionOffline, seconds: 60);
    await until('pagina Scaricati', () => find.byType(DownloadedScreen).evaluate().isNotEmpty);
    await wait(2);
    await shot('5-senza-rete');

    await t.tap(find.text('Film uno').first);
    await watch(film, 'film');
    await shot('6-film');
    // La rete torna a metà: il video non si ferma.
    await startServer();
    await wait(18);
    expect(find.byType(PlayerScreen), findsOneWidget);
    expect(view().playing, isTrue);
    say('OK il video continua con la rete tornata');
    await leave();
    await until('di nuovo in rete', () => container().read(sessionControllerProvider) is SessionSignedIn);
    var position = 0;
    for (var i = 0; i < 40 && position == 0; i++) {
      await wait(1);
      position = (((await ctl(''))['ud'] as Map)[film] as Map)['PlaybackPositionTicks'] as int;
    }
    expect(position, greaterThan(150000000));
    say('OK posizione sul server: ${position / 1e7} s');

    for (final n in [1, 3]) {
      unawaited(GoRouter.of(t.element(find.byType(Navigator).last)).push('/play/${episode(n)}'));
      await watch(episode(n), 'episodio $n');
      await shot('7-episodio$n');
      if (n == 1) await leave();
    }
    // Si cancella il file che si sta guardando: Windows lo tiene bloccato.
    final playing = video(episode(3)).parent;
    final offline = container().read(offlineControllerProvider.notifier);
    await offline.deleteEntries([entry(episode(3))!]);
    expect(entry(episode(3)), isNull);
    say('cartella del titolo in uso ancora lì: ${playing.existsSync()} ${playing.existsSync() ? playing.listSync().map((f) => f.path.split(Platform.pathSeparator).last).toList() : ''}');
    await wait(2);
    await leave();
    final other = video(film).parent;
    await offline.deleteEntries([entry(film)!]);
    expect(other.existsSync(), isFalse);
    say('OK film cancellato');
  }, skip: phase != '2', timeout: const Timeout(Duration(minutes: 6)));

  testWidgets('un altro avvio finisce le cancellazioni', (t) async {
    tester = t;
    await start();
    await until('aperta senza rete', () => container().read(sessionControllerProvider) is SessionOffline, seconds: 60);
    await wait(3);
    final user = video(episode(1)).parent.parent;
    final left = user.listSync().whereType<Directory>().map((d) => d.path.split(Platform.pathSeparator).last).toList()..sort();
    expect(left, [episode(1), episode(2)]);
    say('OK restano solo i due episodi: $left');
  }, skip: phase != '3', timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('tante aperture di fila', (t) async {
    tester = t;
    addTearDown(stopServer);
    await start();
    await until('aperta senza rete', () => container().read(sessionControllerProvider) is SessionOffline, seconds: 60);
    await until('titoli letti', () => entry(episode(1))?.ready ?? false);
    // Il guardiano (fasi.sh) guarda questo file: si ferma se si blocca l'app.
    final beat = File('$here/battito')..writeAsStringSync('');
    File('$here/fase4').writeAsStringSync('');
    final heart = Timer.periodic(const Duration(seconds: 5), (_) => beat.writeAsStringSync('${DateTime.now()}'));
    addTearDown(heart.cancel);
    var stuck = 0;
    Future<void> series(String name, List<String> ids, int times) async {
      var bad = 0;
      for (var i = 0; i < times; i++) {
        unawaited(GoRouter.of(t.element(find.byType(Navigator).last)).push('/play/${ids[i % ids.length]}'));
        final watch = Stopwatch()..start();
        Duration position() {
          try {
            return player().engine.position;
          } on StateError {
            return Duration.zero;
          }
        }
        Future<bool> reaches(Duration target) async {
          watch.reset();
          while (position() < target && watch.elapsed.inSeconds < 10) {
            await t.pump(const Duration(milliseconds: 50));
          }
          return position() >= target;
        }
        var step = 'apertura';
        var ok = await reaches(const Duration(milliseconds: 800));
        if (ok) {
          // Cambio di lingua durante il video.
          step = 'lingua';
          final other = view().audioIndex == 2 ? 3 : 2;
          await player().selectAudio(other);
          ok = await reaches(position() + const Duration(milliseconds: 800));
          final aid = await (player().engine as dynamic).debugProp('aid');
          if (aid != '${other - 1}' && aid != 'no') {
            ok = false;
            step = 'lingua: aid=$aid invece di ${other - 1}';
          }
        }
        if (!ok) {
          bad++;
          final engine = player().engine as dynamic;
          final values = <String>[];
          for (final p in ['path', 'time-pos', 'duration', 'pause', 'core-idle', 'idle-active', 'paused-for-cache', 'cache-buffering-state', 'aid', 'vid', 'sid', 'current-ao', 'current-vo', 'hwdec-current', 'eof-reached', 'seeking', 'vo-configured', 'estimated-frame-number', 'video-params/w', 'frame-drop-count']) {
            values.add('$p=${await engine.debugProp(p)}');
          }
          say('BLOCCATO $name #$i ($step): ${view().status} playing=${view().playing} buffering=${view().buffering} err=${view().error} $values');
          if (bad == 1) await shot('bloccato-$name');
        }
        await leave();
        if (i % 10 == 9) say('$name ${i + 1}');
      }
      stuck += bad;
      say('SERIE $name: $bad bloccati su $times');
    }

    await series('disco-senza-rete', [episode(1), episode(2)], 120);
    await startServer();
    await until('di nuovo in rete', () => container().read(sessionControllerProvider) is SessionSignedIn);
    await series('disco-in-rete', [episode(1), episode(2)], 120);
    await series('server', [episode(3), film], 40);
    expect(stuck, 0);
  }, skip: phase != '4', timeout: const Timeout(Duration(minutes: 20)));
}
