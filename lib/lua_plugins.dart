/// Plugins written in Lua for Dart programs.
///
/// A [PluginHost] loads plugins, gives them functions by [HostModule]s, and
/// delivers events to them. With a [PluginWorker] each runs in a sandboxed
/// process of its own. [LuaRuntime] is the engine alone.
library;

export 'src/lua_runtime.dart'
    show HostFunction, LuaException, LuaFunction, LuaRuntime, luaAvailable;
export 'src/api/http.dart' show HttpLimits, httpModule;
export 'src/api/json.dart';
export 'src/api/storage.dart';
export 'src/host_module.dart';
export 'src/plugin_host.dart';
export 'src/plugin_instance.dart' show EmitResult, PluginCrash, PluginLimits;
export 'src/plugin_source.dart';
export 'src/rate_limit.dart' show RateLimit;
export 'src/worker_main.dart' show runPluginWorker;
export 'src/worker_plugin.dart' show PluginWorker;
