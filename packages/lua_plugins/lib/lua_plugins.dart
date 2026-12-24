/// Plugins written in Lua for Dart programs.
///
/// A [PluginHost] loads plugins, gives them functions by [HostModule]s, and
/// delivers events to them. With a [PluginWorker] each runs in a sandboxed
/// process of its own. [LuaRuntime] is the engine alone.
library;

export 'package:lua_plugins_core/lua_plugins_core.dart'
    show
        EmitResult,
        LuaException,
        PluginCrash,
        PluginLimits,
        PluginManifest,
        PluginSource,
        PluginWorker;

export 'src/api/http.dart' show HttpLimits, httpModule;
export 'src/api/json.dart';
export 'src/api/storage.dart';
export 'src/host_module.dart';
export 'src/lua_runtime.dart'
    show HostFunction, LuaFunction, LuaRuntime, luaAvailable;
export 'src/plugin_host.dart';
export 'src/rate_limit.dart' show RateLimit;
export 'src/worker_main.dart' show runPluginWorker;
