/// For a Windows that keeps sandboxed programs from their own path, as that of
/// GitHub does until its mount manager is opened. The other tests need one that
/// does not, so this file is run apart: `dart run tool/xtask.dart refusal`.
@TestOn('windows')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support.dart';

void main() {
  setUpAll(() => build('test/own_program.dart', 'build/own'));

  test('no worker starts, and the error says why', () async {
    final result = await Process.run(
      'build/own/bundle/bin/own_program.exe',
      const [],
    );
    expect(
      '${result.stdout}${result.stderr}',
      allOf(
        contains('the OS sandbox is not available on this system'),
        contains('does not tell a sandboxed program its own path'),
        isNot(contains('answered')),
      ),
    );
  });
}
