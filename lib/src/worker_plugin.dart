import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lua_runtime.dart';
import 'plugin_instance.dart';
import 'plugin_source.dart';
import 'wire.dart';

/// Where to find the worker executable, built with
/// `dart build cli --target bin/plugin_worker.dart`.
class PluginWorker {
  const PluginWorker(this.executable, {this.allowWithoutOsSandbox = false});

  /// On Windows `.exe` may be left out. There the worker must stay in the
  /// `bin` directory of its bundle; the first start lets AppContainers read
  /// that bundle.
  final String executable;

  /// The worker confines itself with seccomp on Linux, an AppContainer on
  /// Windows and Seatbelt on macOS. If that fails, plugins are refused unless
  /// this is set.
  final bool allowWithoutOsSandbox;
}

/// A plugin in a process of its own. After a crash or a timeout the process is
/// started again by the next event, up to [_maxCrashes] times.
class WorkerPlugin implements PluginInstance {
  WorkerPlugin._(this._worker, this._source, this._modules, this._limits);

  static Future<WorkerPlugin> start(
    PluginWorker worker,
    PluginSource source,
    HostModules modules,
    PluginLimits limits, {
    required HostFunction print,
  }) async {
    final plugin = WorkerPlugin._(worker, source, {
      ...modules,
      '': {'print': print},
    }, limits);
    await plugin._ensureProcess();
    return plugin;
  }

  static const _maxCrashes = 3;

  final PluginWorker _worker;
  final PluginSource _source;
  final HostModules _modules;
  final PluginLimits _limits;

  Future<_WorkerProcess>? _process;
  var _crashes = 0;
  var _disposed = false;

  @override
  Future<EmitResult> emit(String event, Object? payload) async {
    try {
      final process = await _ensureProcess();
      return await process.emit(event, payload);
    } on LuaException catch (e) {
      return (value: null, errors: [e]);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _process?.then((process) => process.kill('was unloaded')).ignore();
  }

  Future<_WorkerProcess> _ensureProcess() {
    if (_disposed) throw LuaException('plugin was unloaded');
    if (_crashes >= _maxCrashes) {
      throw LuaException('plugin is disabled after $_crashes crashes');
    }
    return _process ??= _startProcess();
  }

  Future<_WorkerProcess> _startProcess() async {
    try {
      final process = await _WorkerProcess.spawn(_worker, _modules, _limits);
      unawaited(
        process.died.then((_) {
          _process = null;
          _crashes++;
        }),
      );
      await process.load(
        _source,
        requireSandbox: !_worker.allowWithoutOsSandbox,
      );
      return process;
    } catch (_) {
      _process = null;
      rethrow;
    }
  }
}

/// One worker process. It is not trusted: any malformed or unexpected message
/// gets it killed.
class _WorkerProcess {
  _WorkerProcess._(this._process, this._modules, this._limits) {
    // Writing to a dead process fails; its death is reported by exitCode.
    _process.stdin.done.ignore();
    _process.stdout.listen(_onData);
    _process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
      text,
    ) {
      if (_stderr.length < 2000) _stderr.write(text);
    });
    _process.exitCode.then((code) {
      final details = _stderr.isEmpty ? '' : ': ${'$_stderr'.trim()}';
      kill('exited with code $code$details');
    });
  }

  static Future<_WorkerProcess> spawn(
    PluginWorker worker,
    HostModules modules,
    PluginLimits limits,
  ) async {
    // The environment may hold secrets.
    final path = worker.executable;
    final process = await Process.start(
      Platform.isWindows && !path.endsWith('.exe') ? '$path.exe' : path,
      const [],
      environment: {
        if (Platform.isWindows)
          'SystemRoot': Platform.environment['SystemRoot'] ?? '',
      },
      includeParentEnvironment: false,
    );
    return _WorkerProcess._(process, modules, limits);
  }

  final Process _process;
  final HostModules _modules;
  final PluginLimits _limits;
  final _parser = FrameParser();
  final _stderr = StringBuffer();
  final _requests = <int, Completer<EmitResult>>{};
  final _died = Completer<void>();
  var _nextRequest = 0;
  var _callsInFlight = 0;

  Future<void> get died => _died.future;

  Future<void> load(PluginSource source, {required bool requireSandbox}) async {
    final result = await _request(
      (_) => [
        msgStart,
        {
          'requireSandbox': requireSandbox,
          'id': source.manifest.id,
          'version': source.manifest.version,
          'sources': source.modules,
          'modules': {
            for (final MapEntry(key: name, value: functions)
                in _modules.entries)
              if (name.isNotEmpty)
                name: functions.map((name, f) => MapEntry(name, isAsync(f))),
          },
          'memory': _limits.memory,
          'instructions': _limits.instructions,
          'timeoutSeconds': (_limits.timeout.inMilliseconds / 1000).ceil(),
        },
      ],
    );
    if (result.errors.isNotEmpty) {
      kill('failed to load');
      throw result.errors.first;
    }
  }

  Future<EmitResult> emit(String event, Object? payload) =>
      _request((id) => [msgEmit, id, event, payload]);

  void kill(String reason) {
    if (_died.isCompleted) return;
    _died.complete();
    _process.kill(ProcessSignal.sigkill);
    for (final request in _requests.values) {
      request.completeError(LuaException('plugin process $reason'));
    }
    _requests.clear();
  }

  Future<EmitResult> _request(List<Object?> Function(int id) message) async {
    if (_died.isCompleted) throw LuaException('plugin process is gone');
    final id = _nextRequest++;
    final frame = encodeFrame(message(id));
    final request = _requests[id] = Completer();
    final timer = Timer(_limits.timeout, () {
      kill('did not finish in ${_limits.timeout.inMilliseconds} ms');
    });
    _process.stdin.add(frame);
    try {
      return await request.future;
    } finally {
      timer.cancel();
    }
  }

  void _onData(List<int> chunk) {
    if (_died.isCompleted) return;
    try {
      _parser.add(chunk, _onMessage);
    } on FormatException catch (e) {
      kill('sent invalid data: ${e.message}');
    }
  }

  void _onMessage(Object? message) {
    if (_died.isCompleted) return;
    switch (message) {
      case [msgResult, final int id, final value, final List<Object?> errors]
          when _requests.containsKey(id):
        _requests.remove(id)!.complete((
          value: value,
          errors: [
            for (final error in errors)
              if (error case [final String message, final String? traceback])
                LuaException(message, traceback)
              else
                throw const FormatException('Invalid error'),
          ],
        ));
      case [
        msgCall,
        final int id,
        final String module,
        final String name,
        final List<Object?> args,
      ]:
        final function = _modules[module]?[name];
        if (function == null) throw const FormatException('Unknown function');
        // Each running handler waits for one async call at most, and only one
        // of them can be in a synchronous call.
        if (_callsInFlight > _requests.length) {
          throw const FormatException('Too many calls');
        }
        _callsInFlight++;
        _answer(id, function, args);
      default:
        throw const FormatException('Unexpected message');
    }
  }

  Future<void> _answer(
    int id,
    HostFunction function,
    List<Object?> args,
  ) async {
    List<Object?> failure(Object e) {
      // The text may echo arguments of any size; the frame must fit.
      final text = e is LuaException ? e.message : '$e';
      final length = text.length < 4000 ? text.length : 4000;
      return [msgReply, id, false, text.substring(0, length)];
    }

    List<int> frame;
    try {
      frame = encodeFrame([msgReply, id, true, await function(args)]);
    } catch (e) {
      frame = encodeFrame(failure(e));
    }
    _callsInFlight--;
    if (!_died.isCompleted) _process.stdin.add(frame);
  }
}
