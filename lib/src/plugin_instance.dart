import 'lua_runtime.dart';
import 'plugin_source.dart';

/// Functions by module name and function name.
typedef HostModules = Map<String, Map<String, HostFunction>>;

/// The last non-null handler result and the errors of failed handlers.
typedef EmitResult = ({Object? value, List<LuaException> errors});

class PluginLimits {
  const PluginLimits({
    this.memory = 16 * 1024 * 1024,
    this.instructions = 10000000,
    this.timeout = const Duration(seconds: 10),
  });

  /// Bytes of Lua memory.
  final int memory;

  /// VM instructions per handler call.
  final int instructions;

  /// Time to load a plugin or to handle one event, including async host
  /// functions. Enforced only for plugins in a worker process.
  final Duration timeout;
}

/// A loaded plugin, wherever it runs.
abstract interface class PluginInstance {
  Future<EmitResult> emit(String event, Object? payload);
  void dispose();
}

/// A plugin running in the current process.
class LocalPlugin implements PluginInstance {
  LocalPlugin._(this._runtime);

  static Future<LocalPlugin> start(
    PluginSource source,
    HostModules modules,
    PluginLimits limits, {
    required HostFunction print,
  }) async {
    final runtime = LuaRuntime(
      memoryLimit: limits.memory,
      instructionLimit: limits.instructions,
    );
    final plugin = LocalPlugin._(runtime);
    final manifest = source.manifest;

    // Returns the compiled module or an error message.
    Object? compile(List<Object?> args) {
      final name = args[0];
      final code = source.modules[name];
      if (code == null) return "module '$name' not found";
      final path = '${(name as String).replaceAll('.', '/')}.lua';
      try {
        return runtime.compile(code, name: '${manifest.id}/$path');
      } on LuaException catch (e) {
        return e.message;
      }
    }

    try {
      runtime.compile(_prelude, name: 'prelude').callSync([compile, print]);
      runtime.setGlobal('host', {
        'id': manifest.id,
        'version': manifest.version,
        'on': plugin._on,
        ...modules,
      });
      await runtime.run('require("main")', name: manifest.id);
      return plugin;
    } catch (_) {
      runtime.dispose();
      rethrow;
    }
  }

  static const _prelude = '''
local compile, write = ...
local concat, pack, tostring, type = table.concat, table.pack, tostring, type
local error, pcall = error, pcall

function print(...)
  local values = pack(...)
  for i = 1, values.n do values[i] = tostring(values[i]) end
  write(concat(values, "\\t"))
end

local loaded, loading = {}, {}

function require(name)
  local value = loaded[name]
  if value == loading then
    error("circular require of '" .. name .. "'", 2)
  elseif value == nil then
    local chunk = compile(name)
    if type(chunk) == "string" then error(chunk, 2) end
    loaded[name] = loading
    local ok, result = pcall(chunk, name)
    if not ok then
      loaded[name] = nil
      error(result, 0)
    end
    if result == nil then result = true end
    loaded[name] = result
    value = result
  end
  return value
end
''';

  final LuaRuntime _runtime;
  final _handlers = <String, List<LuaFunction>>{};

  Object? _on(List<Object?> args) {
    if (args case [final String event, final LuaFunction handler]) {
      (_handlers[event] ??= []).add(handler);
      return null;
    }
    throw 'usage: host.on(event, function)';
  }

  @override
  Future<EmitResult> emit(String event, Object? payload) async {
    Object? value;
    final errors = <LuaException>[];
    for (final handler in [...?_handlers[event]]) {
      try {
        value = await handler.call([payload]) ?? value;
      } on LuaException catch (e) {
        errors.add(e);
      } catch (e) {
        errors.add(LuaException('$e'));
      }
    }
    return (value: value, errors: errors);
  }

  @override
  void dispose() => _runtime.dispose();
}
