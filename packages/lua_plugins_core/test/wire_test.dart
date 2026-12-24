import 'dart:math';

import 'package:lua_plugins_core/wire.dart';
import 'package:test/test.dart';

import 'random_values.dart';

void main() {
  group('frames', () {
    test('grow at any byte, also at a nil or a boolean', () {
      for (var size = 200; size < 320; size++) {
        final message = ['x' * size, null, true, false, null];
        expect(decodeBody(encodeFrame(message).sublist(4)), message);
      }
    });

    test('survive being split anywhere', () {
      final random = Random(seed);
      final messages = [for (var i = 0; i < 200; i++) randomValue(random)];
      final bytes = [for (final m in messages) ...encodeFrame(m)];
      final parser = FrameParser();
      final received = <Object?>[];
      for (var at = 0; at < bytes.length;) {
        final next = min(bytes.length, at + 1 + random.nextInt(40));
        parser.add(bytes.sublist(at, next), received.add);
        at = next;
      }
      expect(received, messages);
    });

    test('that are broken give a FormatException and nothing else', () {
      final random = Random(seed);
      var refused = 0;
      for (var i = 0; i < 20000; i++) {
        final bytes = broken(random, encodeFrame(randomValue(random)));
        try {
          FrameParser().add(bytes, (_) {});
        } on FormatException {
          refused++;
        }
      }
      expect(refused, greaterThan(1000));
    });
  });
}
