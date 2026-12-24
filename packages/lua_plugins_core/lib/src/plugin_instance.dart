import 'dart:async';

import 'lua_exception.dart';
import 'worker_plugin.dart';

/// A function of the host as a running plugin reaches it.
class BoundFunction {
  /// Calls [call] for the plugin.
  const BoundFunction(this.call, {required this.isAsync});

  /// `asked` is what the request that runs the calling handler was sent with,
  /// null while the plugin is started.
  final FutureOr<Object?> Function(Object? asked, List<Object?> args) call;

  /// Whether [call] returns a [Future]. A worker has to know beforehand: the
  /// plugin waits for the answer, and its other handlers go on.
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

/// What a plugin may use. A [WorkerPlugin] holds its plugin to [memory],
/// [instructions] and [timeout]; the rest is for whoever drives it, such as the
/// `PluginHost` of `package:lua_plugins`.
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

  /// Instructions of Lua per handler call. They are reckoned where the code
  /// jumps and where it enters a function, so this ends what would run for
  /// ever, and is no exact measure.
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
  /// The plugin printed [text].
  void print(String text);

  /// The plugin has a handler for the events that [pattern] matches.
  void subscribe(String pattern);

  /// The plugin waits for [PluginInstance.fire] of [id] in [seconds], or each
  /// time they have passed.
  void startTimer(int id, num seconds, {required bool repeats});

  /// The plugin waits for the timer [id] no more.
  void stopTimer(int id);
}

/// A running copy of a plugin, wherever it runs.
abstract interface class PluginInstance {
  /// Runs the handlers of [event], one after another. The functions of the host
  /// they call are told [asked].
  Future<EmitResult> emit(String event, Object? payload, {Object? asked});

  /// Runs the function of a timer.
  Future<EmitResult> fire(int timer, {Object? asked});

  /// Bytes of Lua memory that the copy held when it last ran.
  int get memoryUsed;

  /// Completes when the copy ends by its own fault.
  Future<PluginCrash> get crashed;

  /// Ends the copy at once.
  void dispose();
}
