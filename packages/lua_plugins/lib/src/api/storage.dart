import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:lua_plugins_core/wire.dart';
import 'package:path/path.dart' as p;

import '../host_module.dart';
import '../rate_limit.dart';

/// Persistent key-value storage, separate for every plugin:
///
/// ```lua
/// host.storage.set("key", value)  -- nil removes the key
/// host.storage.get("key")
/// host.storage.keys("prefix")     -- sorted
/// host.storage.usage()            -- { used = bytes, quota = bytes }
/// ```
///
/// Keys are strings, values are what JSON holds: an empty table is kept as an
/// object. [quota] counts the bytes of keys and values as JSON.
///
/// Changes are written together, [saveDelay] after the first one, and when the
/// running copy of the plugin ends. A crash of the application loses what was
/// not written yet.
///
/// The file of a plugin is `plugin-<id>.json` in [directory], or what [file]
/// gives for its id.
HostModule storageModule(
  String directory, {
  int quota = 1024 * 1024,
  Duration saveDelay = const Duration(milliseconds: 500),
  RateLimit rateLimit = const RateLimit(200, perSecond: 50),
  File Function(String id)? file,
}) {
  if (quota > maxFrameSize ~/ 2) throw ArgumentError.value(quota, 'quota');
  final stores = <String, _Store>{};
  void saveAll() {
    Object? failure;
    for (final store in stores.values) {
      try {
        store.save();
      } on FileSystemException catch (e) {
        failure ??= e; // The other plugins still get their data saved.
      }
    }
    if (failure != null) throw failure;
  }

  return HostModule(
    'storage',
    permission: 'storage',
    rateLimit: rateLimit,
    onDispose: saveAll,
    (plugin) {
      // The old and the new version of a reloaded plugin share one store.
      final store = stores[plugin.id] ??= _Store(
        // The prefix avoids names that Windows reserves, such as "con".
        file?.call(plugin.id) ??
            File(p.join(directory, 'plugin-${plugin.id}.json')),
        quota,
        saveDelay,
      );
      plugin.onEnd(store.flush);
      return {
        'get': (args) => store.get(_key(args)),
        'set': (args) {
          store.set(_key(args), args.elementAtOrNull(1));
          return null;
        },
        'keys': (args) => store.keys(switch (args.firstOrNull) {
          null => '',
          final String prefix => prefix,
          _ => throw 'storage.keys expects a string',
        }),
        'usage': (_) => {'used': store.used, 'quota': quota},
      };
    },
  );
}

String _key(List<Object?> args) {
  final key = args.firstOrNull;
  if (key is! String) throw 'storage key must be a string';
  if (key.length > 256) throw 'storage key is too long';
  return key;
}

class _Store {
  _Store(this._file, this._quota, this._saveDelay);

  final File _file;
  final int _quota;
  final Duration _saveDelay;
  final _sizes = <String, int>{};
  var _used = 0;
  Timer? _timer;
  var _isDirty = false;
  var _saveFailed = false;

  late final Map<String, Object?> _values = _load();

  int get used {
    _values; // Loads the file on first use.
    return _used;
  }

  Object? get(String key) => _values[key];

  List<String> keys(String prefix) =>
      _values.keys.where((key) => key.startsWith(prefix)).toList()..sort();

  void set(String key, Object? value) {
    final values = _values;
    final size = value == null ? 0 : _size(key, value);
    final used = _used - (_sizes[key] ?? 0) + size;
    if (value != null && used > _quota) {
      throw 'storage quota of $_quota bytes exceeded';
    }
    // The last save had nobody to report to. Accept changes again only when
    // the earlier ones are on disk.
    if (_saveFailed) _retry();

    if (value == null) {
      values.remove(key);
      _sizes.remove(key);
    } else {
      values[key] = value;
      _sizes[key] = size;
    }
    _used = used;
    _isDirty = true;
    _timer ??= Timer(_saveDelay, flush);
  }

  void _retry() {
    try {
      save();
    } on FileSystemException {
      throw 'storage cannot be written';
    }
  }

  /// Saves now, keeping a failure for the next change to report.
  void flush() {
    try {
      save();
    } on FileSystemException {
      _saveFailed = true;
    }
  }

  /// Writes a new file and renames it, so a crash cannot leave half a file.
  void save() {
    _timer?.cancel();
    _timer = null;
    if (!_isDirty) return;
    _file.parent.createSync(recursive: true);
    final temporary = File('${_file.path}.new');
    temporary.writeAsStringSync(jsonEncode(_values), flush: true);
    temporary.renameSync(_file.path);
    _isDirty = false;
    _saveFailed = false;
  }

  static int _size(String key, Object? value) {
    // JSON would take the bytes of a string that is not UTF-8 for a list.
    bool isBinary(Object? value) => switch (value) {
      Uint8List() => true,
      List() => value.any(isBinary),
      Map() => value.values.any(isBinary),
      _ => false,
    };
    try {
      if (isBinary(value)) throw 'this value cannot be stored';
      return utf8.encode(jsonEncode(key)).length +
          utf8.encode(jsonEncode(value)).length;
    } on JsonUnsupportedObjectError {
      throw 'this value cannot be stored';
    }
  }

  Map<String, Object?> _load() {
    if (!_file.existsSync()) return {};
    final Map<String, Object?> values;
    try {
      values = (jsonDecode(_file.readAsStringSync()) as Map).cast();
      for (final MapEntry(:key, :value) in values.entries) {
        _used += _sizes[key] = _size(key, value);
      }
    } catch (_) {
      throw 'storage cannot be read';
    }
    return {...values};
  }
}
