import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'lua_exception.dart';
import 'plugin_instance.dart';
import 'plugin_source.dart';
import 'wire.dart';

/// How to start a worker process: the program that
/// `dart run lua_plugins:build_worker <file>` builds.
class PluginWorker {
  /// Starts [executable] with [arguments] for each plugin.
  const PluginWorker(
    this.executable, {
    this.arguments = const [],
    this.allowWithoutOsSandbox = false,
  });

  /// The program. On Windows `.exe` may be left out, and the first start lets
  /// AppContainers read the file.
  final String executable;

  /// What the program is started with.
  final List<String> arguments;

  /// The worker confines itself with seccomp on Linux, an AppContainer on
  /// Windows and Seatbelt on macOS. If that fails, plugins are refused unless
  /// this is set.
  final bool allowWithoutOsSandbox;
}

/// One plugin in one worker process. The process is not trusted: any malformed
/// or unexpected message gets it killed.
///
/// It ends when its input is closed, also where this program was killed.
class WorkerPlugin implements PluginInstance {
  WorkerPlugin._(this._process, this._modules, this._limits) {
    // Writing to a dead process fails; its death is reported by exitCode.
    _process.stdin.done.ignore();
    _process.stdout.listen(_onData);
    _process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
      text,
    ) {
      final room = 2000 - _stderr.length;
      _stderr.write(text.length > room ? text.substring(0, room) : text);
    });
    _process.exitCode.then((code) {
      final details = _stderr.isEmpty ? '' : ': ${'$_stderr'.trim()}';
      _kill('exited with code $code$details');
    });
  }

  /// Starts [worker] and runs the `main` of [source] in it. Throws a
  /// [LuaException] if that fails, a [PluginCrash] if the process does.
  ///
  /// The plugin has [modules] and [values], which are plain data, in `host`.
  /// What `main` asks of [port] and of the modules comes before this
  /// completes.
  static Future<WorkerPlugin> start(
    PluginWorker worker,
    PluginSource source,
    PluginPort port, {
    BoundModules modules = const {},
    Map<String, Object?> values = const {},
    PluginLimits limits = const PluginLimits(),
  }) async {
    final path = worker.executable;
    final Process process;
    try {
      process = await Process.start(
        Platform.isWindows && !path.endsWith('.exe') ? '$path.exe' : path,
        worker.arguments,
        // The environment may hold secrets.
        environment: {
          if (Platform.isWindows)
            'SystemRoot': Platform.environment['SystemRoot'] ?? '',
          // For `os.date`; it says no more than the clock does.
          'TZ': ?Platform.environment['TZ'],
        },
        includeParentEnvironment: false,
      );
    } on ProcessException catch (e) {
      throw PluginCrash('cannot start the plugin worker: ${e.message}');
    }
    final plugin = WorkerPlugin._(process, {
      ...modules,
      _portModule: _portFunctions(port),
    }, limits);
    try {
      final result = await plugin._request(
        null,
        (_) => [
          msgStart,
          {
            'wire': wireVersion,
            'requireSandbox': !worker.allowWithoutOsSandbox,
            'id': source.manifest.id,
            'version': source.manifest.version,
            'sources': source.modules,
            'values': values,
            'modules': {
              for (final MapEntry(key: name, value: functions)
                  in modules.entries)
                name: functions.map((name, f) => MapEntry(name, f.isAsync)),
            },
            'memory': limits.memory,
            'instructions': limits.instructions,
            'timeoutMilliseconds': limits.timeout.inMilliseconds,
          },
        ],
      );
      if (result.errors.isNotEmpty) throw result.errors.first;
      return plugin;
    } catch (_) {
      plugin.dispose();
      rethrow;
    }
  }

  /// Carries the calls of [PluginPort]; no module can have this name.
  static const _portModule = '@';

  static Map<String, BoundFunction> _portFunctions(PluginPort port) {
    BoundFunction sync(void Function(List<Object?> args) body) =>
        BoundFunction((_, args) {
          body(args);
          return null;
        }, isAsync: false);
    Never refuse() => throw const FormatException('Invalid arguments');
    return {
      'print': sync((args) => port.print('${args.firstOrNull}')),
      'on': sync((args) {
        final pattern = args.firstOrNull;
        port.subscribe(pattern is String ? pattern : refuse());
      }),
      'timer': sync((args) {
        if (args case [final int id, final num seconds, final bool repeats]) {
          port.startTimer(id, seconds, repeats: repeats);
        } else {
          refuse();
        }
      }),
      'cancel': sync((args) {
        final id = args.firstOrNull;
        port.stopTimer(id is int ? id : refuse());
      }),
    };
  }

  final Process _process;
  final BoundModules _modules;
  final PluginLimits _limits;
  final _parser = FrameParser();
  final _stderr = StringBuffer();
  final _requests = <int, ({Completer<EmitResult> done, Object? asked})>{};
  // Synchronous: the host drops this copy before anyone learns of the crash.
  final _crashed = Completer<PluginCrash>.sync();
  var _dead = false;
  var _nextRequest = 0;
  var _memoryUsed = 0;

  // The worker answers every message with exactly one: a call or a result. So
  // it runs while it owes an answer, unless it waits for a synchronous call.
  // With results taken for waiting requests only, the requests are as many as
  // the answers owed and the calls in flight: a handler cannot wait for
  // nothing, and calls cannot pile up.
  var _turns = 0;
  var _syncCalls = 0;
  Timer? _watchdog;

  // A worker that stops reading must not fill the memory of the host.
  static const _maxQueued = 4 * maxFrameSize;
  static const _flushAfter = 64 * 1024;
  var _unflushed = 0;

  /// What waits for a flush to end, while one runs.
  List<Uint8List>? _outbox;

  /// The id of the process.
  int get pid => _process.pid;

  @override
  int get memoryUsed => _memoryUsed;

  @override
  Future<PluginCrash> get crashed => _crashed.future;

  @override
  Future<EmitResult> emit(String event, Object? payload, {Object? asked}) =>
      _request(asked, (id) => [msgEmit, id, event, payload]);

  @override
  Future<EmitResult> fire(int timer, {Object? asked}) =>
      _request(asked, (id) => [msgFire, id, timer]);

  @override
  void dispose() => _end('plugin was unloaded');

  void _kill(String reason) {
    if (_dead) return;
    final crash = PluginCrash('plugin process $reason');
    _end(crash.message, crash);
    _crashed.complete(crash);
  }

  void _end(String message, [LuaException? error]) {
    if (_dead) return;
    _dead = true;
    _watchdog?.cancel();
    _process.kill(ProcessSignal.sigkill);
    for (final request in _requests.values) {
      request.done.completeError(error ?? LuaException(message));
    }
    _requests.clear();
  }

  Future<EmitResult> _request(
    Object? asked,
    List<Object?> Function(int id) message,
  ) {
    if (_dead) return Future.error(LuaException('plugin process is gone'));
    final id = _nextRequest++;
    final Uint8List frame;
    try {
      frame = encodeFrame(message(id));
    } on ArgumentError catch (e) {
      return Future.error(
        LuaException('cannot send to the plugin: ${errorText(e)}'),
      );
    }
    final done = Completer<EmitResult>();
    _requests[id] = (done: done, asked: asked);
    _send(frame);
    return done.future;
  }

  void _send(Uint8List frame) {
    _turns++;
    _write(frame);
    _watch();
  }

  /// Writes through until much is on the way; then each further frame waits
  /// until the pipe has taken what is there.
  void _write(Uint8List frame) {
    _unflushed += frame.length;
    if (_unflushed > _maxQueued) return _kill('does not read what it is sent');
    final outbox = _outbox;
    if (outbox != null) return outbox.add(frame);
    _process.stdin.add(frame);
    if (_unflushed > _flushAfter) _flush();
  }

  Future<void> _flush() async {
    final outbox = _outbox = <Uint8List>[];
    final sent = _unflushed;
    try {
      await _process.stdin.flush();
    } on IOException {
      // The process is gone; its exit code says so.
    }
    _outbox = null;
    _unflushed -= sent;
    if (_dead) return;
    for (final frame in outbox) {
      _process.stdin.add(frame);
    }
    if (_unflushed > _flushAfter) _flush();
  }

  /// Starts the watchdog when the worker gets to run and stops it when it
  /// waits; more messages do not give a busy worker more time.
  void _watch() {
    if (_dead) return;
    if (_turns == 0 || _syncCalls > 0) {
      _watchdog?.cancel();
      _watchdog = null;
    } else {
      _watchdog ??= Timer(_limits.timeout, () {
        _kill('did not finish in ${_limits.timeout.inMilliseconds} ms');
      });
    }
  }

  void _onData(List<int> chunk) {
    if (_dead) return;
    try {
      _parser.add(chunk, _onMessage);
    } on FormatException catch (e) {
      _kill('sent invalid data: ${e.message}');
    } catch (e) {
      _kill('sent invalid data: $e');
    }
  }

  void _onMessage(Object? message) {
    if (_dead) return;
    if (_turns == 0) throw const FormatException('Message out of turn');
    _turns--;
    // The next turn gets its full time.
    _watchdog?.cancel();
    _watchdog = null;
    switch (message) {
      case [
            msgResult,
            final int id,
            final value,
            final List<Object?> errors,
            final int memory,
          ]
          when _requests.containsKey(id):
        final result = (
          value: value,
          errors: [
            for (final error in errors)
              if (error case [final String message, final String? traceback])
                LuaException(message, traceback)
              else
                throw const FormatException('Invalid error'),
          ],
        );
        _memoryUsed = memory;
        _requests.remove(id)!.done.complete(result);
      case [
        msgCall,
        final int id,
        final int request,
        final String module,
        final String name,
        final List<Object?> args,
      ]:
        final function = _modules[module]?[name];
        if (function == null) throw const FormatException('Unknown function');
        _answer(id, function, _requests[request]?.asked, args);
      default:
        throw const FormatException('Unexpected message');
    }
    _watch();
  }

  /// A synchronous function is answered at once, with no future made.
  void _answer(
    int id,
    BoundFunction function,
    Object? asked,
    List<Object?> args,
  ) {
    if (function.isAsync) {
      _answerLater(id, function, asked, args);
      return;
    }
    _syncCalls++;
    Uint8List frame;
    try {
      final result = function.call(asked, args);
      if (result is Future<Object?>) {
        // The worker is blocked: it would hold up every other handler.
        result.ignore();
        throw 'a host function that returns a Future must be declared async';
      }
      frame = encodeFrame([msgReply, id, true, result]);
    } catch (e) {
      frame = _failure(id, e);
    }
    _syncCalls--;
    if (!_dead) _send(frame);
  }

  Future<void> _answerLater(
    int id,
    BoundFunction function,
    Object? asked,
    List<Object?> args,
  ) async {
    Uint8List frame;
    try {
      frame = encodeFrame([
        msgReply,
        id,
        true,
        await function.call(asked, args),
      ]);
    } catch (e) {
      frame = _failure(id, e);
    }
    if (!_dead) _send(frame);
  }

  static Uint8List _failure(int id, Object error) {
    // The text may echo arguments of any size; the frame must fit.
    final text = errorText(error);
    final length = text.length < 4000 ? text.length : 4000;
    return encodeFrame([msgReply, id, false, text.substring(0, length)]);
  }
}
