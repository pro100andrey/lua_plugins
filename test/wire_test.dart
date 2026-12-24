import 'package:lua_plugins/src/wire.dart';
import 'package:test/test.dart';

void main() {
  test('frames grow at any byte, also at a nil or a boolean', () {
    for (var size = 200; size < 320; size++) {
      final message = ['x' * size, null, true, false, null];
      expect(decodeBody(encodeFrame(message).sublist(4)), message);
    }
  });
}
