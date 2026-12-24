// They compile, which takes long on a slow machine.
@Timeout(Duration(minutes: 4))
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support.dart';

void main() {
  Future<ProcessResult> run(List<String> args) => Process.run('dart', [
    'run', 'lua_plugins:build_worker', ...args, //
  ], runInShell: Platform.isWindows);

  test('the command writes a program that is a worker', () async {
    final dir = await Directory.systemTemp.createTemp('lua_build');
    addTearDown(() => dir.delete(recursive: true));
    final file = '${dir.path}/new/folder/worker';
    for (var time = 0; time < 2; time++) {
      final result = await run([file]);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    }
    expect(
      Directory('${dir.path}/new/folder').listSync().map((e) => e.uri.path),
      [endsWith('/worker$exe')],
    );
    final worker = await Process.start('$file$exe', const []);
    await worker.stdin.close();
    expect(await worker.exitCode, 0);
  });

  test('the command without a file says how it is called', () async {
    for (final args in [
      <String>[],
      ['--help'],
      ['a', 'b'],
    ]) {
      final result = await run(args);
      expect(result.stderr, contains('usage: dart run lua_plugins:build_work'));
      expect(result.exitCode, 64);
    }
  });
}
