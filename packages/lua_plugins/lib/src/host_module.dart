import 'dart:async';

import 'package:lua_plugins_core/lua_plugins_core.dart';

import 'lua_runtime.dart';
import 'rate_limit.dart';

/// A [HostFunction] that is also given what the request behind the calling
/// handler was sent with (`PluginHost.emitTo`), or null: who to ask back.
typedef AskingFunction =
    FutureOr<Object?> Function(Object? asked, List<Object?> args);

/// The plugin a module is built for and what it was granted. One for each
/// running copy of the plugin.
class PluginContext {
  /// Made by the host; of use in tests of a module.
  PluginContext(this.manifest, this.granted);

  /// The manifest of the plugin.
  final PluginManifest manifest;

  /// Permissions that were both declared and approved.
  final Set<String> granted;

  final _onEnd = <void Function()>[];
  var _ended = false;

  /// The id of the plugin.
  String get id => manifest.id;

  /// Whether this copy of the plugin is gone.
  bool get ended => _ended;

  /// Runs [action] when this copy ends: on sleep, crash, unload and reload.
  /// What it started for the plugin, such as a program, is stopped here.
  void onEnd(void Function() action) {
    if (_ended) {
      action();
    } else {
      _onEnd.add(action);
    }
  }

  /// Called by the host. If some actions fail, the first error is thrown.
  void end() {
    if (_ended) return;
    _ended = true;
    Object? failure;
    for (final action in _onEnd) {
      try {
        action();
      } catch (e) {
        failure ??= e;
      }
    }
    _onEnd.clear();
    if (failure != null) throw failure;
  }

  /// Whether [permission] was granted, as a whole or for some scope.
  bool has(String permission) =>
      granted.contains(permission) || scopes(permission).isNotEmpty;

  /// Scopes of [permission]: `http:a.com` and `http:b.com` give both hosts.
  Set<String> scopes(String permission) => {
    for (final entry in granted)
      if (entry.startsWith('$permission:'))
        entry.substring(permission.length + 1),
  };
}

/// A group of functions visible to plugins as `host.<name>`, or, with the
/// name `''`, as functions of `host` itself.
///
/// A function that returns a [Future] must be declared `async`, or have
/// `Future<Object?>` as its return type: a worker has to know beforehand.
class HostModule {
  /// A module with the functions that [functions] makes for a plugin.
  const HostModule(
    this.name,
    Map<String, HostFunction> Function(PluginContext plugin) this.functions, {
    this.permission,
    this.rateLimit,
    this.onDispose,
  }) : asking = null;

  /// A module whose functions are told who asked.
  const HostModule.asking(
    this.name,
    Map<String, AskingFunction> Function(PluginContext plugin) this.asking, {
    this.permission,
    this.rateLimit,
    this.onDispose,
  }) : functions = null;

  /// The field of `host` the functions are in, or `''` for `host` itself.
  final String name;

  /// Called for every running copy of a plugin, as permissions may change.
  /// State that must survive belongs outside, keyed by plugin id.
  final Map<String, HostFunction> Function(PluginContext plugin)? functions;

  /// In place of [functions], see [HostModule.asking].
  final Map<String, AskingFunction> Function(PluginContext plugin)? asking;

  /// What a plugin must be granted; null means always available.
  final String? permission;

  /// Shared by all functions of the module, separate for every plugin.
  final RateLimit? rateLimit;

  /// Called by `PluginHost.dispose`, after all plugins are unloaded.
  final void Function()? onDispose;
}
