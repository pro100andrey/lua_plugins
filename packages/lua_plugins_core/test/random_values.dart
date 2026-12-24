import 'dart:math';
import 'dart:typed_data';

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
