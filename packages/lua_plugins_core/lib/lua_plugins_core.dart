/// Runs plugins in Lua in worker processes, with no native code in this one.
///
/// [WorkerPlugin.start] is one plugin in one process, whose program is built
/// from `package:lua_plugins`. Timers, permissions and restarts are left to the
/// caller: the `PluginHost` of that package has them.
library;

export 'src/lua_exception.dart' show LuaException;
export 'src/plugin_instance.dart';
export 'src/plugin_source.dart';
export 'src/worker_plugin.dart';
