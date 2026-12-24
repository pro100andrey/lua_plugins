import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:lua_plugins_core/lua_plugins_core.dart';
import 'package:lua_plugins_core/wire.dart';

import 'bindings.dart';
import 'local_plugin.dart';
import 'lua_runtime.dart';

/// Entry point of a worker process: runs one plugin, talking to the host over
/// stdin and stdout. Never returns.
///
/// A program that is its own worker calls this before it does anything else:
/// what it has opened or read by then stays within reach of the sandbox.
///
/// Everything the worker waits for arrives on stdin, so it blocks there
/// instead of using the event loop. That lets a synchronous host function be
/// called from any place in Lua, as it can be in-process.
Future<void> runPluginWorker() async {
  if (!luaAvailable) {
    stderr.writeln('the Lua library of lua_plugins is missing');
    await stderr.flush();
    exit(70);
  }
  // The VM allocates executable memory for the first native callback, which the
  // sandbox forbids. Later callbacks reuse it.
  LuaRuntime().dispose();
  final sandboxed = lb_sandbox() != 0;
  await _Worker(sandboxed).run();
}

/// The [PluginPort] of the host, reached by synchronous calls.
class _RemotePort implements PluginPort {
  _RemotePort(this._call);

  final void Function(String name, List<Object?> args) _call;

  @override
  void print(String text) => _call('print', [text]);

  @override
  void subscribe(String pattern) => _call('on', [pattern]);

  @override
  void startTimer(int id, num seconds, {required bool repeats}) =>
      _call('timer', [id, seconds, repeats]);

  @override
  void stopTimer(int id) => _call('cancel', [id]);
}

class _Worker {
  _Worker(this._sandboxed);

  final bool _sandboxed;
  final _queue = Queue<List<Object?>>();
  final _calls = <int, Completer<Object?>>{};
  var _nextCall = 0;
  var _alarmSeconds = 0;
  late LocalPlugin _plugin;

  // A message is done with when its answer is sent: a result, or a call that
  // the handler now waits for.
  var _answered = false;
  Completer<void>? _turn;

  Future<void> run() async {
    while (true) {
      final message = _queue.isEmpty ? _receive() : _queue.removeFirst();
      lb_alarm(_alarmSeconds);
      _answered = false;
      _handle(message);
      // Lua code resumed by the message runs in microtasks: not to be blocked
      // by a read before it is through. A Timer would cost an event loop turn
      // for every message.
      if (!_answered) await (_turn = Completer<void>()).future;
      lb_alarm(0);
    }
  }

  void _handle(List<Object?> message) {
    switch (message) {
      case [msgStart, final Map<Object?, Object?> config]:
        _respond(0, _start(config));
      case [msgEmit, final int id, final String event, final payload]:
        _respond(id, _plugin.emit(event, payload, asked: id));
      case [msgFire, final int id, final int timer]:
        _respond(id, _plugin.fire(timer, asked: id));
      case [msgReply, final int id, final bool ok, final value]:
        final call = _calls.remove(id)!;
        ok ? call.complete(value) : call.completeError(value as String);
      default:
        throw StateError('Unexpected message from the host');
    }
  }

  Future<EmitResult> _start(Map<Object?, Object?> config) async {
    if (config['wire'] != wireVersion) {
      throw 'this worker was built with another version of lua_plugins_core '
          'than its host';
    }
    if (config['requireSandbox'] == true && !_sandboxed) {
      final reason = lb_sandbox_reason().cast<Utf8>().toDartString();
      throw 'the OS sandbox is not available on this system'
          '${reason.isEmpty ? '' : ': $reason'}';
    }
    final timeout = Duration(
      milliseconds: config['timeoutMilliseconds'] as int,
    );
    // The host kills a stuck worker first; this is for when the host is gone.
    _alarmSeconds = (timeout.inMilliseconds / 1000).ceil() + 1;
    lb_alarm(_alarmSeconds);

    _plugin = await LocalPlugin.start(
      PluginSource(
        PluginManifest(
          id: config['id'] as String,
          version: config['version'] as String,
        ),
        (config['sources'] as Map).cast(),
      ),
      {
        for (final MapEntry(key: module as String, value: functions as Map)
            in (config['modules'] as Map).entries)
          module: {
            for (final MapEntry(key: name as String, value: isAsync as bool)
                in functions.entries)
              name: BoundFunction(
                isAsync
                    ? (request, args) =>
                          _callAsync(request as int, module, name, args)
                    : (request, args) =>
                          _callSync(request as int, module, name, args),
                isAsync: isAsync,
              ),
          },
      },
      PluginLimits(
        memory: config['memory'] as int,
        instructions: config['instructions'] as int,
        timeout: timeout,
      ),
      // No handler is running while the port is told anything that matters.
      _RemotePort((name, args) => _callSync(0, '@', name, args)),
      values: (config['values'] as Map).cast(),
      asked: 0,
    );
    return (value: null, errors: const <LuaException>[]);
  }

  Future<void> _respond(int id, Future<EmitResult> pending) async {
    EmitResult result;
    try {
      result = await pending;
    } on LuaException catch (e) {
      result = (value: null, errors: [e]);
    } catch (e) {
      result = (value: null, errors: [LuaException('$e')]);
    }
    List<Object?> message(Object? value, List<LuaException> errors) => [
      msgResult,
      id,
      value,
      [
        for (final e in errors) [e.message, e.traceback],
      ],
    ];
    try {
      _send(message(result.value, result.errors));
    } on ArgumentError catch (e) {
      _send(message(null, [LuaException('cannot return the result: $e')]));
    }
    _endTurn();
  }

  void _endTurn() {
    _answered = true;
    _turn?.complete();
    _turn = null;
  }

  int _sendCall(int request, String module, String name, List<Object?> args) {
    final id = _nextCall++;
    _send([msgCall, id, request, module, name, args]);
    return id;
  }

  Future<Object?> _callAsync(
    int request,
    String module,
    String name,
    List<Object?> args,
  ) {
    final completer = Completer<Object?>();
    _calls[_sendCall(request, module, name, args)] = completer;
    _endTurn();
    return completer.future;
  }

  Object? _callSync(
    int request,
    String module,
    String name,
    List<Object?> args,
  ) {
    final id = _sendCall(request, module, name, args);
    lb_alarm(0);
    while (true) {
      final message = _receive();
      if (message case [
        msgReply,
        final int reply,
        final bool ok,
        final value,
      ] when reply == id) {
        lb_alarm(_alarmSeconds);
        return ok ? value : throw value as String;
      }
      _queue.add(message);
    }
  }

  // Kept from message to message: one buffer for both ways.
  var _size = 4096;
  late var _buffer = calloc<Uint8>(_size);
  late var _view = _buffer.asTypedList(_size);

  void _reserve(int size) {
    if (size <= _size && (_size <= _keep || size > _keep)) return;
    calloc.free(_buffer);
    _size = size > 4096 ? size : 4096;
    _buffer = calloc<Uint8>(_size);
    _view = _buffer.asTypedList(_size);
  }

  /// A larger buffer is given back with the next small message.
  static const _keep = 1 << 16;

  List<Object?> _receive() {
    final size = decodeFrameSize(_read(4));
    return decodeBody(_read(size)) as List<Object?>;
  }

  /// A view of the buffer, good until the next read or write.
  Uint8List _read(int size) {
    _reserve(size);
    // The host closed the pipe.
    if (lb_read(_buffer, size) == 0) exit(0);
    return Uint8List.sublistView(_view, 0, size);
  }

  void _send(List<Object?> message) {
    final frame = encodeFrame(message);
    _reserve(frame.length);
    _view.setRange(0, frame.length, frame);
    if (lb_write(_buffer, frame.length) == 0) exit(0);
  }
}
