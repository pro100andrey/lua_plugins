import 'dart:io';
import 'dart:math';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:lua_plugins/src/wire.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('a worker', () {
    setUpAll(() => build('bin/plugin_worker.dart', 'build/worker'));

    test('ends on broken frames from its host', () async {
      final random = Random(seed);
      final start = encodeFrame([
        msgStart,
        {
          'requireSandbox': false, 'id': 'p', 'version': '1', //
          'sources': {'main': 'host.on("e", function(x) return x end)'},
          'values': <String, Object?>{}, 'modules': <String, Object?>{},
          'memory': 1 << 24, 'instructions': 100000,
          'timeoutMilliseconds': 2000,
        },
      ]);
      Future<int> run(List<int> input) async {
        final process = await Process.start(
          '$workerPath$exe',
          const [],
          // As the host starts it: Windows refuses an environment of nothing.
          environment: {
            if (Platform.isWindows)
              'SystemRoot': Platform.environment['SystemRoot'] ?? '',
          },
          includeParentEnvironment: false,
        );
        process.stdin.done.ignore();
        process.stdout.drain<void>().ignore();
        process.stderr.drain<void>().ignore();
        process.stdin.add(input);
        process.stdin.close().ignore();
        return process.exitCode.timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return -999;
          },
        );
      }

      expect(await run(start), 0); // End of input.
      final inputs = [
        for (var i = 0; i < 20; i++) broken(random, start),
        for (var i = 0; i < 20; i++)
          [
            ...start,
            ...broken(
              random,
              encodeFrame([msgEmit, 1, 'e', randomValue(random)]),
            ),
          ],
        for (var i = 0; i < 20; i++)
          [...start, ...encodeFrame(randomValue(random))],
      ];
      final codes = <int>[];
      for (var i = 0; i < inputs.length; i += 10) {
        codes.addAll(await Future.wait(inputs.skip(i).take(10).map(run)));
      }
      // It ends by itself: never stuck, never by a crash in native code.
      expect(codes, isNot(contains(-999)));
      expect(codes, isNot(contains(-11)), reason: '$codes');
      expect(codes, isNot(contains(-6)), reason: '$codes');
    });
  });

  group('a host', () {
    late PluginHost host;
    final errors = <String>[];

    Future<Plugin> load(List<String> misbehaviour) {
      errors.clear();
      host = PluginHost(
        worker: PluginWorker(
          Platform.resolvedExecutable,
          arguments: ['test/fake_worker.dart', ...misbehaviour],
          allowWithoutOsSandbox: true,
        ),
        limits: const PluginLimits(timeout: Duration(seconds: 4)),
        modules: [
          HostModule(
            '',
            (_) => {'form': (args) async => 1, 'big': (args) => 'x' * 100000},
          ),
        ],
        onError: (_, _, e) => errors.add('$e'),
        onPrint: (_, _) {},
      );
      return host.load(plugin(''));
    }

    tearDown(() => host.dispose());

    for (final (mode, reason) in [
      ('silent', 'did not finish'),
      ('stray-result', 'Unexpected message'),
      ('unknown-function', 'Unknown function'),
      ('oversized', 'Frame is too large'),
      ('empty-frame', 'Empty frame'),
      ('eager', 'Message out of turn'),
      // It sends call after call and reads none of the answers.
      ('endless', 'does not read'),
    ]) {
      test('ends one that is $mode', () async {
        await expectLater(load([mode]), luaError(reason));
      });
    }

    test('ends one that answers twice', () async {
      final loaded = await load(['twice']);
      await until(() => loaded.state == PluginState.crashed);
    });

    test('ends one that sends random bytes', () async {
      for (var i = 0; i < 8; i++) {
        await expectLater(
          load(['garbage', '${seed + i}']),
          throwsA(isA<PluginCrash>()),
        );
        host.dispose();
      }
    });

    test('ends one that goes silent after a call', () async {
      final loaded = await load(['mute']);
      final result = await host.emitTo('p', 'e');
      expect(result.errors.single.message, contains('did not finish'));
      expect(loaded.state, PluginState.crashed);
    });
  });
}
