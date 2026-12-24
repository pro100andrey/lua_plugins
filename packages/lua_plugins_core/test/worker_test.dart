@Timeout(Duration(minutes: 2)) // it compiles a program
library;

import 'dart:io';

import 'package:lua_plugins_core/lua_plugins_core.dart';
import 'package:test/test.dart';

import 'random_values.dart';

Matcher _refusal(String text) => throwsA(
  isA<LuaException>().having((e) => e.message, 'message', contains(text)),
);

/// Writes down what the plugin asks for.
class _Port implements PluginPort {
  final patterns = <String>[];

  @override
  void print(String text) {}

  @override
  void subscribe(String pattern) => patterns.add(pattern);

  @override
  void startTimer(int id, num seconds, {required bool repeats}) {}

  @override
  void stopTimer(int id) {}
}

void main() {
  final port = _Port();
  final asked = <Object?>[];
  WorkerPlugin? running;

  // Compiled once: from its source each start would take seconds of the limit.
  late final Directory dir;
  late final fake = '${dir.path}/fake_worker.exe';
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('fake_worker');
    final built = await Process.run(Platform.resolvedExecutable, [
      'compile', 'exe', 'test/fake_worker.dart', '-o', fake, //
    ]);
    expect(built.exitCode, 0, reason: '${built.stdout}${built.stderr}');
  });
  tearDownAll(() => dir.delete(recursive: true));

  Future<WorkerPlugin> start(
    List<String> misbehaviour, {
    String? program,
  }) async => running = await WorkerPlugin.start(
    PluginWorker(program ?? fake, arguments: misbehaviour),
    PluginSource(PluginManifest(id: 'p', version: '1'), {'main': ''}),
    port,
    modules: {
      '': {
        'form': BoundFunction((by, args) async {
          asked.add(by);
          return 1;
        }, isAsync: true),
        'big': BoundFunction((_, args) => 'x' * 100000, isAsync: false),
      },
    },
    limits: const PluginLimits(timeout: Duration(seconds: 4)),
  );

  tearDown(() {
    running?.dispose();
    running = null;
    port.patterns.clear();
    asked.clear();
  });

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
    test('one that is $mode is ended', () async {
      await expectLater(start([mode]), _refusal(reason));
    });
  }

  test('one that answers twice is ended', () async {
    final plugin = await start(['twice']);
    expect(plugin.memoryUsed, 9);
    expect((await plugin.crashed).message, contains('out of turn'));
  });

  test('one that sends random bytes is ended', () async {
    for (var i = 0; i < 8; i++) {
      await expectLater(
        start(['garbage', '${seed + i}']),
        throwsA(isA<PluginCrash>()),
      );
    }
  });

  test('one that goes silent after a call is ended', () async {
    final plugin = await start(['mute']);
    expect(port.patterns, ['e']);
    final crashed = plugin.crashed;
    await expectLater(
      plugin.emit('e', null, asked: 'me'),
      _refusal('did not finish'),
    );
    expect(asked, ['me']);
    expect(await crashed, isA<PluginCrash>());
    await expectLater(plugin.emit('e', null), _refusal('is gone'));
  });

  test('one that is not there is a crash', () async {
    await expectLater(
      start([], program: 'test/no_such_program'),
      throwsA(
        isA<PluginCrash>().having(
          (e) => e.message,
          'message',
          contains('cannot start'),
        ),
      ),
    );
  });

  test('one that is disposed of has not crashed', () async {
    final plugin = await start(['idle']);
    var crashed = false;
    plugin.crashed.then((_) => crashed = true).ignore();
    if (!Platform.isWindows) {
      expect(Process.killPid(plugin.pid, ProcessSignal.sigcont), isTrue);
    }
    final waiting = expectLater(plugin.emit('e', null), _refusal('unloaded'));
    plugin.dispose();
    await waiting;
    await pumpEventQueue();
    expect(crashed, isFalse);
  });
}
