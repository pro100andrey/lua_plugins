/// A worker that does not behave, for the tests of the host. Arguments: what
/// it does wrong, and the seed of the random bytes.
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:lua_plugins_core/wire.dart';

Future<void> main(List<String> args) async {
  final [mode, ...rest] = args;
  final parser = FrameParser();
  var received = 0;

  void send(List<Object?> message) => stdout.add(encodeFrame(message));
  void result(int id) => send([msgResult, id, null, const <Object?>[], 9]);
  void call(int id, String name, [List<Object?> arguments = const []]) =>
      send([msgCall, id, 1, '', name, arguments]);

  void answer(List<Object?> message) {
    final count = ++received;
    // The first message is the start.
    if (count == 1) {
      switch (mode) {
        case 'silent':
          break;
        case 'twice':
          result(0);
          result(0);
        case 'stray-result':
          result(7);
        case 'unknown-function':
          call(0, 'nothing');
        case 'oversized':
          stdout.add([0xff, 0xff, 0xff, 0xff]);
        case 'empty-frame':
          stdout.add([0, 0, 0, 0]);
        case 'endless':
          stdout.add([
            for (var i = 0; i < 2000; i++)
              ...encodeFrame([
                msgCall, i, 0, '', 'big', const <Object?>[], //
              ]),
          ]);
        case 'garbage':
          final random = Random(int.parse(rest.single));
          stdout.add(
            Uint8List.fromList([
              0, 0, 0, 1 + random.nextInt(60), //
              for (var i = 0; i < 80; i++)
                random.nextInt(9 + random.nextInt(9)),
            ]),
          );
        // A second call before the first one is answered.
        case 'eager':
          stdout.add([
            for (var i = 0; i < 2; i++)
              ...encodeFrame([
                msgCall, i, 0, '', 'form', const <Object?>[], //
              ]),
          ]);
        case 'mute':
          send([
            msgCall,
            0,
            0,
            '@',
            'on',
            const <Object?>['e'],
          ]);
        default:
          result(0);
      }
      return;
    }
    // Loads with a handler for `e`, asks the host something in it, and says
    // nothing after the reply.
    if (mode == 'mute' && count == 2) result(0);
    if (mode == 'mute' && count == 3) call(1, 'form');
  }

  await for (final chunk in stdin) {
    parser.add(chunk, (message) => answer(message as List<Object?>));
  }
}
