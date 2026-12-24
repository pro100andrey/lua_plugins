import 'dart:io';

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
