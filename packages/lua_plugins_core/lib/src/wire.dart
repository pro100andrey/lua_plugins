/// Messages between the host and a plugin worker.
///
/// A frame is a 32-bit length and one encoded value. The host reads data
/// written by a process it does not trust, so decoding checks every length
/// and throws [FormatException] on anything unexpected.
library;

import 'dart:convert';
import 'dart:typed_data';

/// What both sides must agree on: raised with any change of the messages.
const wireVersion = 1;

const maxFrameSize = 16 * 1024 * 1024;
const _maxDepth = 80; // Lua values may be 64 levels deep, plus the envelope.

// Host to worker.
const msgStart = 0; // config
const msgEmit = 1; // id, event, payload
const msgReply = 2; // call id, ok, value or error text
const msgFire = 5; // id, timer

// Worker to host.
const msgResult = 3; // id (0 for start), value, [[message, traceback], ...]
const msgCall = 4; // call id, request id, module, function, args

const _null = 0;
const _false = 1;
const _true = 2;
const _int = 3;
const _double = 4;
const _string = 5;
const _bytes = 6;
const _list = 7;
const _map = 8;

Uint8List encodeFrame(Object? message) {
  var out = Uint8List(256);
  var data = ByteData.sublistView(out);
  var length = 4; // Room for the frame size.

  int reserve(int size) {
    final start = length;
    length += size;
    if (length > out.length) {
      if (length > maxFrameSize + 4) throw ArgumentError('value is too large');
      final grown = Uint8List(length * 2)..setRange(0, start, out);
      out = grown;
      data = ByteData.sublistView(out);
    }
    return start;
  }

  // `out[reserve(1)] = x` would write to the buffer that was there before it
  // grew: Dart takes `out` first.
  void byte(int value) {
    final at = reserve(1);
    out[at] = value;
  }

  void header(int tag, int count) {
    final at = reserve(5);
    out[at] = tag;
    data.setUint32(at + 1, count);
  }

  void text(String value) {
    final size = value.length;
    header(_string, size);
    final at = reserve(size);
    for (var i = 0; i < size; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0x80) {
        length = at - 5;
        final bytes = utf8.encode(value);
        header(_string, bytes.length);
        final start = reserve(bytes.length);
        out.setAll(start, bytes);
        return;
      }
      out[at + i] = unit;
    }
  }

  void write(Object? value, int depth) {
    if (depth > _maxDepth) throw ArgumentError('value is nested too deeply');
    switch (value) {
      case null:
        byte(_null);
      case bool():
        byte(value ? _true : _false);
      case int():
        final at = reserve(9);
        out[at] = _int;
        data.setInt64(at + 1, value);
      case double():
        final at = reserve(9);
        out[at] = _double;
        data.setFloat64(at + 1, value);
      case String():
        text(value);
      case Uint8List():
        header(_bytes, value.length);
        final at = reserve(value.length);
        out.setAll(at, value);
      case Iterable():
        final items = value.toList();
        header(_list, items.length);
        for (final item in items) {
          write(item, depth + 1);
        }
      case Map():
        header(_map, value.length);
        value.forEach((key, item) {
          write(key, depth + 1);
          write(item, depth + 1);
        });
      case Function():
        throw ArgumentError('functions cannot leave the plugin process');
      default:
        throw ArgumentError('cannot pass ${value.runtimeType} to a plugin');
    }
  }

  write(message, 0);
  data.setUint32(0, length - 4);
  return Uint8List.sublistView(out, 0, length);
}

int decodeFrameSize(Uint8List header) {
  final size = ByteData.sublistView(header).getUint32(0);
  if (size > maxFrameSize) throw const FormatException('Frame is too large');
  return size;
}

Object? decodeBody(Uint8List body) {
  final data = ByteData.sublistView(body);
  var offset = 0;

  int take(int size) {
    if (size > body.length - offset) {
      throw const FormatException('Truncated message');
    }
    final start = offset;
    offset += size;
    return start;
  }

  Uint8List bytes() {
    final length = data.getUint32(take(4));
    final start = take(length);
    return Uint8List.sublistView(body, start, start + length);
  }

  Object? read(int depth) {
    if (depth > _maxDepth) throw const FormatException('Message is too deep');
    switch (body[take(1)]) {
      case _null:
        return null;
      case _false:
        return false;
      case _true:
        return true;
      case _int:
        return data.getInt64(take(8));
      case _double:
        return data.getFloat64(take(8));
      case _string:
        return utf8.decode(bytes());
      case _bytes:
        return Uint8List.fromList(bytes());
      case _list:
        final length = data.getUint32(take(4));
        final list = <Object?>[];
        for (var i = 0; i < length; i++) {
          list.add(read(depth + 1));
        }
        return list;
      case _map:
        final length = data.getUint32(take(4));
        final map = <Object?, Object?>{};
        for (var i = 0; i < length; i++) {
          final key = read(depth + 1);
          map[key] = read(depth + 1);
        }
        return map;
      default:
        throw const FormatException('Unknown value tag');
    }
  }

  final message = read(0);
  if (offset != body.length) throw const FormatException('Trailing data');
  return message;
}

/// Splits a byte stream into messages.
class FrameParser {
  var _buffer = Uint8List(4);
  var _filled = 0;
  var _inBody = false;

  void add(List<int> chunk, void Function(Object? message) onMessage) {
    var offset = 0;
    while (offset < chunk.length) {
      final left = chunk.length - offset;
      final missing = _buffer.length - _filled;
      final count = left < missing ? left : missing;
      _buffer.setRange(_filled, _filled + count, chunk, offset);
      _filled += count;
      offset += count;
      if (_filled < _buffer.length) return;

      final complete = _buffer;
      _filled = 0;
      if (_inBody) {
        _inBody = false;
        _buffer = Uint8List(4);
        onMessage(decodeBody(complete));
      } else {
        final size = decodeFrameSize(complete);
        if (size == 0) throw const FormatException('Empty frame');
        _inBody = true;
        _buffer = Uint8List(size);
      }
    }
  }
}
