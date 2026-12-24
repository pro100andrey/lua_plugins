// They compile, which takes long on a slow machine.
@Timeout(Duration(minutes: 4))
library;

import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('a program without the native library says so', () async {
    final built = await Process.run('dart', [
      'build', 'cli', '--target', 'test/bare_program.dart', //
      '-o', 'build/bare',
    ], runInShell: Platform.isWindows);
    if (built.exitCode != 0) fail('${built.stdout}${built.stderr}');

    Future<String> run(String program) async {
      final result = await Process.run(program, const []);
      return '${result.stdout}${result.stderr}exit ${result.exitCode}';
    }

    expect(
      await run('build/bare/bundle/bin/bare_program$exe'),
      'answered\nexit 0',
    );

    // The bundle without the Lua library, as a careless packaging leaves it.
    final dir = await Directory.systemTemp.createTemp('lua_bare');
    addTearDown(() => dir.delete(recursive: true));
    for (final part in ['bin', 'lib']) {
      await Directory(p.join(dir.path, part)).create();
      await for (final file in Directory('build/bare/bundle/$part').list()) {
        final name = p.basename(file.path);
        if (name.contains('lua_bridge')) continue;
        await (file as File).copy(p.join(dir.path, part, name));
      }
    }
    final bare = p.join(dir.path, 'bin', 'bare_program$exe');
    if (!Platform.isWindows) await Process.run('chmod', ['+x', bare]);
    expect(await run(bare), contains('is not part of this program'));
    expect(await run(bare), endsWith('exit 0'));
    // What needs no Lua goes on.
    expect(PluginManifest.parse('{"id": "a", "version": "1"}').id, 'a');
  });
}
