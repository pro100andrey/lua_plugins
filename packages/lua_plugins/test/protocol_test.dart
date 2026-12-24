import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:lua_plugins_core/wire.dart';
import 'package:test/test.dart';

import '../../lua_plugins_core/test/random_values.dart';
import 'support.dart';

void main() {
  group('a worker', () {
    setUpAll(() => build('bin/plugin_worker.dart', 'build/worker'));

    test('says so when it was built with another version', () async {
      final process = await Process.start('$workerPath$exe', const []);
      process.stdin.add(
        encodeFrame([
          msgStart,
          {'wire': wireVersion + 1},
        ]),
      );
      final said = Completer<Object?>();
      final parser = FrameParser();
      process.stdout.listen((bytes) => parser.add(bytes, said.complete));
      expect(await said.future.timeout(const Duration(seconds: 8)), [
        msgResult,
        0,
        null,
        [
          [contains('another version'), null],
        ],
      ]);
      await process.stdin.close();
      expect(await process.exitCode, 0);
    });

    test('ends on broken frames from its host', () async {
      final random = Random(seed);
      final start = encodeFrame([
        msgStart,
        {
          'wire': wireVersion,
          'requireSandbox': false,
          'id': 'p',
          'version': '1', //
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
}
