import 'dart:math';
import 'dart:typed_data';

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

    test('cannot claim more items than they have bytes', () {
      // Lists within lists, each said to fill what is left.
      final bytes = BytesBuilder();
      for (var left = 1 << 20; bytes.length < 60 * 5; left -= 5) {
        bytes
          ..addByte(7)
          ..add([
            for (var shift = 24; shift >= 0; shift -= 8) left - 5 >> shift,
          ]);
      }
      bytes.add(Uint8List((1 << 20) - bytes.length));
      expect(
        () => decodeBody(bytes.takeBytes()),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'text',
            'Truncated message',
          ),
        ),
      );
    });

    test('with keys chosen to fall together are read as fast as others', () {
      final texts = _sameHash();
      for (final keys in [
        [for (var i = 1; i <= 100000; i++) i * 0x100000001],
        [for (var i = 1; i <= 100000; i++) i << 16],
        texts,
      ]) {
        final message = largeMap();
        for (final (i, key) in keys.indexed) {
          message[key] = i;
        }
        final frame = encodeFrame(message).sublist(4);
        final watch = Stopwatch()..start();
        final read = decodeBody(frame)! as Map;
        expect(watch.elapsedMilliseconds, lessThan(2000));
        expect(read.length, message.length);
        final last = message.entries.last;
        expect(read[last.key], last.value);
      }
    });

    test('with many keys are read like those with few', () {
      final random = Random(seed);
      final message = <Object?, Object?>{
        for (var i = 0; i < 2000; i++) ...{
          random.nextInt(1 << 32) - (1 << 31): i,
          random.nextDouble() * 1e6: '$i',
          'key $i': i.isEven,
          'ж$i': null,
        },
        true: 1,
        double.infinity: 2,
      };
      expect(decodeBody(encodeFrame(message).sublist(4)), message);
      expect((largeMap()..[1] = 'one')[1.0], 'one');
      expect((largeMap()..[-0.0] = 'nothing')[0], 'nothing');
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

/// 32768 texts with one hash code: at each of 15 places stands one of two parts
/// that were tried until they led to the same.
List<String> _sameHash() {
  final random = Random(1);
  var texts = [''];
  while (texts.length < 1 << 15) {
    final before = texts.first;
    final tried = <int, String>{};
    while (true) {
      final part = String.fromCharCodes([
        for (var i = 0; i < 5; i++) 97 + random.nextInt(26),
      ]);
      final other = tried[(before + part).hashCode] ??= part;
      if (other != part &&
          '$before${part}x'.hashCode == '$before${other}x'.hashCode &&
          '$before${part}yz'.hashCode == '$before${other}yz'.hashCode) {
        texts = [
          for (final text in texts) ...[text + part, text + other],
        ];
        break;
      }
    }
  }
  expect({for (final text in texts) text.hashCode}, hasLength(1));
  return texts;
}
