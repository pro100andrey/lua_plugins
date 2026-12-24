import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Contents of `plugin.json`.
class PluginManifest {
  /// Throws a [FormatException] if [id] is not a valid one.
  PluginManifest({
    required this.id,
    required this.version,
    this.permissions = const {},
    this.fields = const {},
  }) {
    if (!_validId.hasMatch(id)) throw FormatException('Invalid plugin id', id);
  }

  /// Reads the text of a `plugin.json`; throws a [FormatException] if it is not
  /// one.
  factory PluginManifest.parse(String json) {
    if (jsonDecode(json)
        case {'id': final String id, 'version': final String version} &&
            final Map<String, Object?> all) {
      final permissions = all['permissions'] ?? const <Object?>[];
      if (permissions is List && permissions.every((e) => e is String)) {
        return PluginManifest(
          id: id,
          version: version,
          permissions: {...permissions.cast<String>()},
          fields: {
            for (final MapEntry(:key, :value) in all.entries)
              if (!const {'id', 'version', 'permissions'}.contains(key))
                key: value,
          },
        );
      }
    }
    throw FormatException('Invalid plugin.json', json);
  }

  // Lower case only: ids name files, and some file systems ignore case.
  static final _validId = RegExp(r'^[a-z][a-z0-9_-]{0,63}$');

  /// From 1 to 64 of `a-z 0-9 _ -`, a letter first. Nothing vouches for it: an
  /// application that installs plugins checks who wrote them.
  final String id;

  /// The version as the plugin writes it; the engine does not compare it.
  final String version;

  /// Names that modules ask for, such as `storage`, or names with a scope,
  /// such as `http:example.com`.
  final Set<String> permissions;

  /// All other fields of `plugin.json`, as they are. What they mean is for the
  /// application.
  final Map<String, Object?> fields;
}

/// A manifest and the Lua modules of a plugin. The module `main` is run when
/// the plugin is started; the others are available through `require`.
class PluginSource {
  /// Throws a [FormatException] if [modules] has no `main`.
  PluginSource(this.manifest, this.modules) {
    if (!modules.containsKey('main')) {
      throw FormatException('Plugin ${manifest.id} has no main.lua');
    }
  }

  static const _maxSize = 4 * 1024 * 1024;
  static const _maxManifest = 64 * 1024;

  /// Who the plugin is and what it asks for.
  final PluginManifest manifest;

  /// Sources by module name: `lib/util.lua` is `lib.util`.
  final Map<String, String> modules;

  /// Reads `plugin.json` and all `.lua` files. Symbolic links are ignored, so
  /// a plugin cannot pull in files from outside its directory. Throws a
  /// [FormatException] if this is no plugin or it is over 4 MiB.
  static Future<PluginSource> read(String directory) async {
    var size = 0;
    Future<String> readFile(File file) async {
      size += await file.length();
      if (size > _maxSize) {
        throw FormatException('Plugin is larger than $_maxSize bytes');
      }
      return file.readAsString();
    }

    String? manifest;
    final modules = <String, String>{};
    final entries = Directory(
      directory,
    ).list(recursive: true, followLinks: false);
    await for (final file in entries) {
      if (file is! File) continue;
      final path = p.relative(file.path, from: directory);
      if (path == 'plugin.json') {
        if (await file.length() > _maxManifest) {
          throw FormatException('plugin.json is over $_maxManifest bytes');
        }
        manifest = await readFile(file);
      } else if (p.extension(path) == '.lua') {
        final name = p.split(p.withoutExtension(path)).join('.');
        modules[name] = await readFile(file);
      }
    }
    if (manifest == null) throw FormatException('No plugin.json', directory);
    return PluginSource(PluginManifest.parse(manifest), modules);
  }
}
