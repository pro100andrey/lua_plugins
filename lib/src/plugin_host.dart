import 'dart:async';
import 'dart:io';

import 'package:watcher/watcher.dart';

import 'host_module.dart';
import 'lua_runtime.dart';
import 'plugin_instance.dart';
import 'plugin_source.dart';
import 'rate_limit.dart';
import 'worker_plugin.dart';

class Plugin {
  Plugin._(this._manifest);

  PluginManifest _manifest;

  /// By module name; kept here so that a reload does not reset them.
  final _limits = <String, TokenBucket>{};
  final _printLimit = TokenBucket(const RateLimit(200, perSecond: 20));
  late PluginInstance _instance;
  Future<void> _lastReload = Future.value();
  StreamSubscription<void>? _watch;
  Timer? _debounce;

  /// Events being handled by the current instance.
  var _active = <Future<void>>{};

  PluginManifest get manifest => _manifest;

  Future<EmitResult> _emit(String event, Object? payload) {
    final active = _active;
    final result = _instance.emit(event, payload);
    active.add(result);
    return result.whenComplete(() => active.remove(result));
  }

  /// Switches to [next]; the old instance first finishes what it is doing.
  void _replace(PluginManifest manifest, PluginInstance next) {
    final old = _instance;
    Future.wait([..._active]).whenComplete(old.dispose).ignore();
    _active = {};
    _manifest = manifest;
    _instance = next;
  }

  void _dispose() {
    _watch?.cancel();
    _debounce?.cancel();
    _instance.dispose();
  }
}

/// Loads plugins and delivers events to them. A failure in one plugin does not
/// affect the others.
class PluginHost {
  PluginHost({
    required this.modules,
    this.worker,
    this.approve = _denyAll,
    this.onError = _logError,
    this.onPrint = _logPrint,
    this.limits = const PluginLimits(),
  });

  final List<HostModule> modules;

  /// Runs each plugin in its own sandboxed process. Required for plugins from
  /// strangers: without it a plugin can hang the application.
  final PluginWorker? worker;

  /// Decides whether a permission requested by a plugin is granted. Asked
  /// again on reload, as a new version may request more.
  final bool Function(PluginManifest plugin, String permission) approve;

  /// Receives errors of event handlers. Failed automatic reloads are reported
  /// with the event `reload`.
  final void Function(Plugin plugin, String event, Object error) onError;

  /// Receives the output of `print`.
  final void Function(PluginManifest plugin, String text) onPrint;

  final PluginLimits limits;

  final _plugins = <String, Plugin>{};
  final _loading = <String>{};

  Iterable<Plugin> get plugins => _plugins.values;

  /// Loads a plugin from a directory with `plugin.json` and `main.lua`. With
  /// [watch] it is reloaded whenever a file in the directory changes.
  Future<Plugin> loadDirectory(String directory, {bool watch = false}) async {
    final plugin = await load(await PluginSource.read(directory));
    if (watch) {
      final watcher = DirectoryWatcher(directory);
      plugin._watch = watcher.events.listen((_) {
        // Editors save in several steps.
        plugin._debounce?.cancel();
        plugin._debounce = Timer(const Duration(milliseconds: 100), () async {
          try {
            final source = await PluginSource.read(directory);
            await reload(plugin.manifest.id, source);
          } catch (e) {
            onError(plugin, 'reload', e);
          }
        });
      }, onError: (Object e) => onError(plugin, 'reload', e));
      await watcher.ready;
    }
    return plugin;
  }

  Future<Plugin> load(PluginSource source) async {
    final manifest = source.manifest;
    if (_plugins.containsKey(manifest.id) || !_loading.add(manifest.id)) {
      throw StateError('Plugin ${manifest.id} is already loaded');
    }
    try {
      final plugin = Plugin._(manifest);
      plugin._instance = await _start(source, plugin);
      return _plugins[manifest.id] = plugin;
    } finally {
      _loading.remove(manifest.id);
    }
  }

  /// Replaces a plugin with a new version. If that fails to load, the old one
  /// keeps running and the error is thrown. Lua variables are lost.
  Future<void> reload(String id, PluginSource source) {
    final plugin =
        _plugins[id] ?? (throw StateError('Plugin $id is not loaded'));
    if (source.manifest.id != id) {
      throw ArgumentError(
        'Plugin id changed from $id to ${source.manifest.id}',
      );
    }
    final reload = plugin._lastReload.then((_) async {
      final next = await _start(source, plugin);
      if (_plugins[id] != plugin) {
        next.dispose();
        throw StateError('Plugin $id was unloaded');
      }
      plugin._replace(source.manifest, next);
    });
    plugin._lastReload = reload.catchError((_) {});
    return reload;
  }

  void unload(String id) => _plugins.remove(id)?._dispose();

  /// Runs handlers of [event] in all plugins concurrently. Returns the last
  /// non-null handler result of each plugin, by plugin id.
  Future<Map<String, Object?>> emit(String event, [Object? payload]) async {
    final results = <String, Object?>{};
    await Future.wait([
      for (final plugin in plugins.toList())
        plugin._emit(event, payload).then((result) {
          if (result.value != null) results[plugin.manifest.id] = result.value;
          for (final error in result.errors) {
            onError(plugin, event, error);
          }
        }),
    ]);
    return results;
  }

  /// Unloads all plugins, then closes the modules. If some of them fail, for
  /// example to save data, the first error is thrown at the end.
  void dispose() {
    _plugins.keys.toList().forEach(unload);
    Object? failure;
    for (final module in modules) {
      try {
        module.onDispose?.call();
      } catch (e) {
        failure ??= e;
      }
    }
    if (failure != null) throw failure;
  }

  Future<PluginInstance> _start(PluginSource source, Plugin plugin) {
    final manifest = source.manifest;
    final context = PluginContext(manifest, {
      for (final permission in manifest.permissions)
        if (approve(manifest, permission)) permission,
    });
    final allowed = {
      for (final module in modules)
        module.name: _functions(module, context, plugin),
    };
    var isMuted = false;
    Object? print(List<Object?> args) {
      if (plugin._printLimit.take()) {
        isMuted = false;
        onPrint(manifest, '${args.firstOrNull}');
      } else if (!isMuted) {
        isMuted = true;
        onPrint(manifest, '(too much output, some is dropped)');
      }
      return null;
    }

    return switch (worker) {
      null => LocalPlugin.start(source, allowed, limits, print: print),
      final worker => WorkerPlugin.start(
        worker,
        source,
        allowed,
        limits,
        print: print,
      ),
    };
  }

  static Map<String, HostFunction> _functions(
    HostModule module,
    PluginContext context,
    Plugin plugin,
  ) {
    final functions = module.functions(context);
    final permission = module.permission;
    if (permission != null && !context.has(permission)) {
      return {
        for (final name in functions.keys)
          name: (_) => throw 'permission "$permission" is not granted',
      };
    }
    final limit = module.rateLimit;
    if (limit == null) return functions;

    final bucket = plugin._limits[module.name] ??= TokenBucket(limit);
    void count() {
      if (!bucket.take()) throw 'too many calls to host.${module.name}';
    }

    return {
      for (final MapEntry(key: name, value: function) in functions.entries)
        // The type tells whether a function is async, see [isAsync].
        name: isAsync(function)
            ? (args) async {
                count();
                return function(args);
              }
            : (args) {
                count();
                return function(args);
              },
    };
  }

  static bool _denyAll(PluginManifest plugin, String permission) => false;

  static void _logError(Plugin plugin, String event, Object error) =>
      stderr.writeln('[${plugin.manifest.id}] $event: $error');

  static void _logPrint(PluginManifest plugin, String text) =>
      stdout.writeln('[${plugin.id}] $text');
}
