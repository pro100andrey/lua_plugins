/// Messages between the host and a plugin worker.
///
/// A frame is a 32-bit length and one encoded value. The host reads data
/// written by a process it does not trust, so decoding checks every length
/// and throws [FormatException] on anything unexpected.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:math';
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
// id (0 for start), value, [[message, traceback], ...], bytes of Lua memory
const msgResult = 3;
const msgCall = 4; // call id, request id, module, function, args

const _null = 0;
const _false = 1;
const _true = 2;
const _int = 3;
const _double = 4;
const _string = 5;
const _blob = 6;
const _list = 7;
const _map = 8;

/// The size and the encoded [message]. Throws an [ArgumentError] where it has
/// something that does not cross, or is too large.
Uint8List encodeFrame(Object? message) => (_Encoder()..value(message)).frame();

class _Encoder {
  var _out = Uint8List(256);
  late var _data = ByteData.sublistView(_out);
  var _length = 4; // Room for the frame size.

  Uint8List frame() {
    _data.setUint32(0, _length - 4);
    return Uint8List.sublistView(_out, 0, _length);
  }

  int _reserve(int size) {
    final start = _length;
    final length = _length = start + size;
    if (length > _out.length) {
      if (length > maxFrameSize + 4) throw ArgumentError('value is too large');
      _out = Uint8List(length * 2)..setRange(0, start, _out);
      _data = ByteData.sublistView(_out);
    }
    return start;
  }

  // `_out[_reserve(1)] = x` would write to the buffer that was there before it
  // grew: Dart takes `_out` first.
  void _byte(int value) {
    final at = _reserve(1);
    _out[at] = value;
  }

  void _header(int tag, int count) {
    final at = _reserve(5);
    _out[at] = tag;
    _data.setUint32(at + 1, count);
  }

  void _text(String value) {
    final size = value.length;
    _header(_string, size);
    final at = _reserve(size);
    final out = _out;
    for (var i = 0; i < size; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0x80) {
        _length = at - 5;
        final bytes = utf8.encode(value);
        _header(_string, bytes.length);
        final start = _reserve(bytes.length);
        _out.setAll(start, bytes);
        return;
      }
      out[at + i] = unit;
    }
  }

  void value(Object? value, [int depth = 0]) {
    if (depth > _maxDepth) throw ArgumentError('value is nested too deeply');
    switch (value) {
      case null:
        _byte(_null);
      case String():
        _text(value);
      case bool():
        _byte(value ? _true : _false);
      case int():
        final at = _reserve(9);
        _out[at] = _int;
        _data.setInt64(at + 1, value);
      case double():
        final at = _reserve(9);
        _out[at] = _double;
        _data.setFloat64(at + 1, value);
      case Uint8List():
        _header(_blob, value.length);
        final at = _reserve(value.length);
        _out.setAll(at, value);
      case Map():
        _header(_map, value.length);
        value.forEach((key, item) {
          this.value(key, depth + 1);
          this.value(item, depth + 1);
        });
      case Iterable():
        final items = value is List<Object?> ? value : value.toList();
        final count = items.length;
        _header(_list, count);
        for (var i = 0; i < count; i++) {
          this.value(items[i], depth + 1);
        }
      case Function():
        throw ArgumentError('functions cannot leave the plugin process');
      default:
        throw ArgumentError('cannot pass ${value.runtimeType} to a plugin');
    }
  }
}

/// The value in [bytes], from [start] to [end].
Object? decodeBody(Uint8List bytes, [int start = 0, int? end]) {
  final decoder = _Decoder(bytes, start, end ?? bytes.length);
  final message = decoder.value(0);
  if (decoder._at != decoder._end) {
    throw const FormatException('Trailing data');
  }
  return message;
}

class _Decoder {
  _Decoder(this._bytes, this._at, this._end)
    : _data = ByteData.sublistView(_bytes),
      _unclaimed = _end - _at;

  final Uint8List _bytes;
  final ByteData _data;
  final int _end;
  int _at;

  /// Bytes not spoken for by the items announced so far, where each takes one
  /// at least. Lists within lists cannot each claim what is left: 80 of them
  /// would make the host allocate for 80 messages.
  int _unclaimed;

  /// Keys that came before, by their bytes. The rows of a table all have the
  /// same few: one string for each is less to make and to keep.
  List<String?>? _keys;
  static const _keySlots = 64;
  static const _longestKey = 24;

  int _take(int size) {
    final start = _at;
    if (size > _end - start) throw const FormatException('Truncated message');
    _at = start + size;
    return start;
  }

  int _length() {
    final length = _data.getUint32(_take(4));
    if (length > _end - _at) throw const FormatException('Truncated message');
    return length;
  }

  /// A number of items, each of [size] bytes at least.
  int _count(int size) {
    final count = _data.getUint32(_take(4));
    if ((_unclaimed -= count * size) < 0) {
      throw const FormatException('Truncated message');
    }
    return count;
  }

  Object? value(int depth) {
    if (depth > _maxDepth) throw const FormatException('Message is too deep');
    switch (_bytes[_take(1)]) {
      case _null:
        return null;
      case _false:
        return false;
      case _true:
        return true;
      case _int:
        return _data.getInt64(_take(8));
      case _double:
        return _data.getFloat64(_take(8));
      case _string:
        final length = _length();
        final start = _take(length);
        return utf8.decoder.convert(_bytes, start, start + length);
      case _blob:
        final length = _length();
        final start = _take(length);
        return _bytes.sublist(start, start + length);
      case _list:
        final length = _count(1);
        final list = List<Object?>.filled(length, null, growable: true);
        for (var i = 0; i < length; i++) {
          list[i] = value(depth + 1);
        }
        return list;
      case _map:
        final length = _count(2);
        final map = length > smallMap ? largeMap() : <Object?, Object?>{};
        for (var i = 0; i < length; i++) {
          final key = _key() ?? value(depth + 1);
          map[key] = value(depth + 1);
        }
        return map;
      default:
        throw const FormatException('Unknown value tag');
    }
  }

  /// Reads a key if it is a short text in ASCII, else reads nothing.
  String? _key() {
    final at = _at;
    if (_end - at < 5 || _bytes[at] != _string) return null;
    final length = _data.getUint32(at + 1);
    final start = at + 5;
    if (length > _longestKey || length > _end - start) return null;
    final end = start + length;
    var hash = length;
    for (var i = start; i < end; i++) {
      final unit = _bytes[i];
      if (unit >= 0x80) return null;
      hash = (hash * 31 + unit) & 0xffffff;
    }
    final keys = _keys ??= List.filled(_keySlots, null);
    final slot = (hash ^ hash >> 6) & (_keySlots - 1);
    _at = end;
    final known = keys[slot];
    if (known != null && _same(known, start, length)) return known;
    return keys[slot] = String.fromCharCodes(_bytes, start, end);
  }

  bool _same(String key, int start, int length) {
    if (key.length != length) return false;
    for (var i = 0; i < length; i++) {
      if (key.codeUnitAt(i) != _bytes[start + i]) return false;
    }
    return true;
  }
}

/// The most entries of a map made as usual.
const smallMap = 256;

/// A map for more entries than [smallMap], whose keys a plugin chose.
///
/// It can choose them so that their hash codes are the same: 20000 such numbers
/// take a map of Dart seconds, and a message holds a hundred times as many. So
/// the place of a key hangs here on a number that changes with each process.
Map<Object?, Object?> largeMap() =>
    LinkedHashMap(equals: (a, b) => a == b, hashCode: _hash);

const _prime = 0x7fffffff;
final _secret = 1 + Random.secure().nextInt(_prime - 1);
final _number = ByteData(8);

/// The polynomial with the parts of the key as coefficients, at [_secret].
int _hash(Object? key) {
  switch (key) {
    case String():
      var hash = key.length;
      for (var i = 0; i < key.length; i++) {
        hash = (hash * _secret + key.codeUnitAt(i)) % _prime;
      }
      return hash;
    case num():
      // Equal keys, equal codes: 1 is 1.0.
      if (key is double && key == key.truncateToDouble() && key.abs() < 1e18) {
        return _hash(key.toInt());
      }
      key is int
          ? _number.setInt64(0, key)
          : _number.setFloat64(0, key as double);
      final high = _number.getUint32(0) % _prime;
      return ((high * _secret + _number.getUint32(4)) % _prime * _secret) %
          _prime;
    default:
      return key.hashCode;
  }
}

/// Splits a byte stream into messages.
class FrameParser {
  final _header = Uint8List(4);

  /// What came of a frame that goes on in the next chunk; null while that is
  /// its [_header].
  Uint8List? _body;
  var _filled = 0;

  void add(List<int> chunk, void Function(Object? message) onMessage) {
    final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    var at = 0;
    while (at < bytes.length) {
      final body = _body;
      final into = body ?? _header;
      final left = bytes.length - at;
      final missing = into.length - _filled;
      final count = left < missing ? left : missing;
      into.setRange(_filled, _filled + count, bytes, at);
      _filled += count;
      at += count;
      if (_filled < into.length) return;

      _filled = 0;
      if (body != null) {
        _body = null;
        onMessage(decodeBody(body));
        continue;
      }
      final size = _frameSize(into);
      // Most frames are whole in a chunk, and need no copy.
      if (size <= bytes.length - at) {
        final start = at;
        at += size;
        onMessage(decodeBody(bytes, start, at));
      } else {
        _body = Uint8List(size);
      }
    }
  }

  static int _frameSize(Uint8List header) {
    final size = ByteData.sublistView(header).getUint32(0);
    if (size > maxFrameSize) throw const FormatException('Frame is too large');
    if (size == 0) throw const FormatException('Empty frame');
    return size;
  }
}
