import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:test/test.dart';

const workerPath = 'build/worker/bundle/bin/plugin_worker';
const probePath = 'build/probe/bundle/bin/sandbox_probe';
final exe = Platform.isWindows ? '.exe' : '';

/// By how much the short limits of tests are longer: a worker has to start
/// within them, which takes some milliseconds, but up to a second on Windows.
final patience = Platform.isWindows ? 4 : 1;

Matcher luaError(String text) => throwsA(
  isA<LuaException>().having((e) => e.message, 'message', contains(text)),
);

PluginSource plugin(
  String main, {
  String id = 'p',
  String version = '1',
  Set<String> permissions = const {},
  Map<String, String> modules = const {},
}) => PluginSource(
  PluginManifest(id: id, version: version, permissions: permissions),
  {'main': main, ...modules},
);

Future<void> build(String target, String output) async {
  final result = await Process.run('dart', [
    'build', 'cli', '--target', target, '-o', output, //
  ], runInShell: Platform.isWindows);
  if (result.exitCode != 0) fail('${result.stdout}${result.stderr}');
}

Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('condition was not met');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> pause(int milliseconds) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

/// Random values of the kinds that cross the pipe.
Object? randomValue(Random random, [int depth = 0]) => switch (random.nextInt(
  depth < 4 ? 9 : 7,
)) {
  0 => null,
  1 => random.nextBool(),
  2 => random.nextInt(1 << 32) - (1 << 31),
  3 => random.nextDouble(),
  4 => 'x' * random.nextInt(300),
  5 => 'ж' * random.nextInt(100),
  6 => Uint8List(random.nextInt(50)),
  7 => [
    for (var i = random.nextInt(6); i > 0; i--) randomValue(random, depth + 1),
  ],
  _ => {
    for (var i = random.nextInt(6); i > 0; i--)
      '$i': randomValue(random, depth + 1),
  },
};

/// Changes, cuts or repeats a few bytes.
Uint8List broken(Random random, Uint8List bytes) {
  final out = [...bytes];
  for (var i = 1 + random.nextInt(4); i > 0 && out.isNotEmpty; i--) {
    final at = random.nextInt(out.length);
    switch (random.nextInt(4)) {
      case 0:
        out[at] = random.nextInt(256);
      case 1:
        out.removeRange(at, min(out.length, at + 1 + random.nextInt(9)));
      case 2:
        out.insertAll(at, out.sublist(at, min(out.length, at + 9)));
      case 3:
        out.insertAll(at, [0xff, 0xff, 0xff, 0xff]);
    }
  }
  return Uint8List.fromList(out);
}

const seed = 20261224;
