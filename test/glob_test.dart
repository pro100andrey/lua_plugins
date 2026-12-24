import 'dart:math';

import 'package:lua_plugins/src/glob.dart';
import 'package:test/test.dart';

/// What the matcher replaces.
bool byExpression(String pattern, String name) => RegExp(
  '^${RegExp.escape(pattern).replaceAll(r'\*', '.*').replaceAll(r'\?', '.')}\$',
  dotAll: true,
).hasMatch(name);

void main() {
  test('matches as a regular expression of the same pattern does', () {
    final random = Random(20261224);
    String text(String letters) => [
      for (var i = random.nextInt(8); i > 0; i--)
        letters[random.nextInt(letters.length)],
    ].join();
    for (var i = 0; i < 20000; i++) {
      final pattern = text('ab.*?');
      final name = text('ab.*');
      expect(
        Glob(pattern).matches(name),
        byExpression(pattern, name),
        reason: '"$pattern" "$name"',
      );
    }
  });
}
