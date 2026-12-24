import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

const own = 'build/own/bundle/bin/own_program';

void main() {
  setUpAll(() => build('test/own_program.dart', 'build/own'));

  Future<String> run(String executable, [List<String> args = const []]) async {
    final result = await Process.run(executable, args);
    return '${result.stdout}${result.stderr}exit ${result.exitCode}';
  }

  test('a program can be its own worker', () async {
    expect(await run('$own$exe'), 'answered\nexit 0');
  });

  test('its worker is as confined as one apart', () async {
    final host = PluginHost(
      modules: [],
      worker: const PluginWorker(own, arguments: ['plugin-worker']),
    );
    addTearDown(host.dispose);
    await host.load(plugin(''));
    final children = await Process.run('pgrep', [
      '-P', '$pid', '-f', 'own_program', //
    ]);
    final worker = '${children.stdout}'.trim();
    expect(File('/proc/$worker/environ').readAsStringSync(), isEmpty);
    for (final task in Directory('/proc/$worker/task').listSync()) {
      final status = File('${task.path}/status').readAsStringSync();
      expect(status, contains('Seccomp:\t2'));
    }
  }, testOn: 'linux');

  test('without the native library it says so', () async {
    // The bundle without the Lua library, as a careless packaging leaves it.
    final dir = await Directory.systemTemp.createTemp('lua_bare');
    addTearDown(() => dir.delete(recursive: true));
    for (final part in ['bin', 'lib']) {
      await Directory(p.join(dir.path, part)).create();
      await for (final file in Directory('build/own/bundle/$part').list()) {
        final name = p.basename(file.path);
        if (name.contains('lua_bridge')) continue;
        await (file as File).copy(p.join(dir.path, part, name));
      }
    }
    final bare = p.join(dir.path, 'bin', 'own_program$exe');
    if (!Platform.isWindows) await Process.run('chmod', ['+x', bare]);

    const missing = 'is not part of this program';
    expect(await run(bare, ['in-process']), contains(missing));
    final asWorker = await run(bare);
    expect(asWorker, contains('the Lua library of lua_plugins is missing'));
    expect(asWorker, endsWith('exit 0'));
    // What needs no Lua goes on.
    expect(PluginManifest.parse('{"id": "a", "version": "1"}').id, 'a');
  });
}
