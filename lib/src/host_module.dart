import 'lua_runtime.dart';
import 'plugin_source.dart';
import 'rate_limit.dart';

/// The plugin a module is built for and what it was granted.
class PluginContext {
  PluginContext(this.manifest, this.granted);

  final PluginManifest manifest;

  /// Permissions that were both declared and approved.
  final Set<String> granted;

  String get id => manifest.id;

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

/// A group of functions visible to plugins as `host.<name>`.
class HostModule {
  const HostModule(
    this.name,
    this.functions, {
    this.permission,
    this.rateLimit,
    this.onDispose,
  });

  final String name;

  /// Called for every loaded version of a plugin, as permissions may change.
  /// State that must survive a reload belongs outside, keyed by plugin id.
  final Map<String, HostFunction> Function(PluginContext plugin) functions;

  /// What a plugin must be granted; null means always available.
  final String? permission;

  /// Shared by all functions of the module, separate for every plugin.
  final RateLimit? rateLimit;

  /// Called by `PluginHost.dispose`, after all plugins are unloaded.
  final void Function()? onDispose;
}
