import 'dart:async';

import 'glob.dart';
import 'lua_runtime.dart';
import 'plugin_source.dart';

/// A host function as a running plugin reaches it. [asked] is what the request
/// that runs the calling handler was sent with.
class BoundFunction {
  const BoundFunction(this.call, {required this.isAsync});

  final FutureOr<Object?> Function(Object? asked, List<Object?> args) call;
  final bool isAsync;
}

/// Functions by module name and function name; the module `''` is `host`
/// itself.
typedef BoundModules = Map<String, Map<String, BoundFunction>>;

/// The last non-null handler result and the errors of failed handlers.
typedef EmitResult = ({Object? value, List<LuaException> errors});

/// The process of a plugin crashed or broke a limit.
class PluginCrash extends LuaException {
  /// A crash with what is known of it.
  PluginCrash(super.message);
}

/// What a plugin may use.
class PluginLimits {
  /// The limits, each with its default.
  const PluginLimits({
    this.memory = 16 * 1024 * 1024,
    this.instructions = 10000000,
    this.timeout = const Duration(seconds: 10),
    this.sleepTimeout = const Duration(seconds: 2),
    this.handlers = 64,
    this.timers = 16,
    this.subscriptions = 256,
    this.crashes = 3,
    this.crashWindow = const Duration(minutes: 10),
  });

  /// Bytes of Lua memory.
  final int memory;

  /// VM instructions per handler call.
  final int instructions;

  /// Running time of a handler, or of the load of a plugin; the time a host
  /// function takes is not counted. A worker is also ended when it stays busy
  /// this long without coming back, as a loop inside a C function does.
  final Duration timeout;

  /// How long the `sleep` handlers have, host calls included.
  final Duration sleepTimeout;

  /// Events and timers handled at once; more are refused.
  final int handlers;

  /// Timers that stand at once.
  final int timers;

  /// Patterns given to `host.on`.
  final int subscriptions;

  /// A plugin whose process fails [crashes] times within [crashWindow] is
  /// disabled until it is loaded again.
  final int crashes;

  /// The time that [crashes] are counted over.
  final Duration crashWindow;
}

/// What a running copy of a plugin asks of the host, beside its modules. Each
/// method throws to refuse.
abstract interface class PluginPort {
  void print(String text);
  void subscribe(String pattern);
  void startTimer(int id, num seconds, {required bool repeats});
  void stopTimer(int id);
}

/// A running copy of a plugin, wherever it runs.
abstract interface class PluginInstance {
  Future<EmitResult> emit(String event, Object? payload, {Object? asked});

  /// Runs the function of a timer.
  Future<EmitResult> fire(int timer, {Object? asked});

  /// Completes when the copy ends by its own fault.
  Future<PluginCrash> get crashed;

  void dispose();
}

/// A plugin running in the current process.
class LocalPlugin implements PluginInstance {
  LocalPlugin._(this._runtime, this._port);

  /// [values] are plain data put in `host` as it is.
  static Future<LocalPlugin> start(
    PluginSource source,
    BoundModules modules,
    PluginLimits limits,
    PluginPort port, {
    Map<String, Object?> values = const {},
    Object? asked,
  }) async {
    final runtime = LuaRuntime(
      memoryLimit: limits.memory,
      instructionLimit: limits.instructions,
      timeLimit: limits.timeout,
    );
    final plugin = LocalPlugin._(runtime, port);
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

    Object? print(List<Object?> args) {
      port.print('${args.firstOrNull}');
      return null;
    }

    Map<String, HostFunction> bind(Map<String, BoundFunction> functions) => {
      for (final MapEntry(key: name, value: function) in functions.entries)
        // The type tells the runtime whether a function is async.
        name: function.isAsync
            ? (args) async => function.call(runtime.callTag, args)
            : (args) => function.call(runtime.callTag, args),
    };

    try {
      runtime.compile(_prelude, name: 'prelude').callSync([compile, print]);
      runtime.setGlobal('host', {
        ...values,
        'id': manifest.id,
        'version': manifest.version,
        'on': plugin._on,
        'after': (List<Object?> args) => plugin._timer(args, repeats: false),
        'every': (List<Object?> args) => plugin._timer(args, repeats: true),
        'cancel': plugin._cancel,
        for (final MapEntry(key: module, value: functions) in modules.entries)
          if (module.isNotEmpty) module: bind(functions),
        ...bind(modules[''] ?? const {}),
      });
      await runtime
          .compile('require("main")', name: manifest.id)
          .call(const [], asked);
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
  final PluginPort _port;
  final _handlers = <(Glob, LuaFunction)>[];
  final _timers = <int, ({LuaFunction function, bool repeats})>{};
  var _nextTimer = 1;

  @override
  Future<PluginCrash> get crashed => Completer<PluginCrash>().future;

  Object? _on(List<Object?> args) {
    if (args case [final String pattern, final LuaFunction handler]) {
      _port.subscribe(pattern);
      _handlers.add((Glob(pattern), handler));
      return null;
    }
    throw 'usage: host.on(event, function)';
  }

  Object? _timer(List<Object?> args, {required bool repeats}) {
    if (args case [final num seconds, final LuaFunction function]) {
      final id = _nextTimer++;
      _port.startTimer(id, seconds, repeats: repeats);
      _timers[id] = (function: function, repeats: repeats);
      return id;
    }
    throw 'usage: host.${repeats ? 'every' : 'after'}(seconds, function)';
  }

  Object? _cancel(List<Object?> args) {
    final id = args.firstOrNull;
    if (id is! int) throw 'usage: host.cancel(id)';
    if (_timers.remove(id) != null) _port.stopTimer(id);
    return null;
  }

  @override
  Future<EmitResult> emit(String event, Object? payload, {Object? asked}) =>
      _run(
        [
          for (final (glob, handler) in _handlers)
            if (glob.matches(event)) handler,
        ],
        [payload, event],
        asked,
      );

  @override
  Future<EmitResult> fire(int timer, {Object? asked}) {
    final entry = _timers[timer];
    if (entry != null && !entry.repeats) _timers.remove(timer);
    return _run([if (entry != null) entry.function], const [], asked);
  }

  /// One after another, in the order they were registered.
  Future<EmitResult> _run(
    List<LuaFunction> functions,
    List<Object?> args,
    Object? asked,
  ) async {
    Object? value;
    final errors = <LuaException>[];
    for (final function in functions) {
      try {
        value = await function.call(args, asked) ?? value;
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
