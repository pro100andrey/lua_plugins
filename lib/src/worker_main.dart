import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'bindings.dart';
import 'lua_runtime.dart';
import 'plugin_instance.dart';
import 'plugin_source.dart';
import 'wire.dart';

/// Entry point of the worker executable: runs one plugin, talking to the host
/// over stdin and stdout.
///
/// Everything the worker waits for arrives on stdin, so it blocks there
/// instead of using the event loop. That lets a synchronous host function be
/// called from any place in Lua, as it can be in-process.
Future<void> runPluginWorker() async {
  // The VM allocates executable memory for the first native callback, which the
  // sandbox forbids. Later callbacks reuse it.
  LuaRuntime().dispose();
  final sandboxed = lb_sandbox() != 0;
  await _Worker(sandboxed).run();
}

class _Worker {
  _Worker(this._sandboxed);

  final bool _sandboxed;
  final _queue = Queue<List<Object?>>();
  final _calls = <int, Completer<Object?>>{};
  var _nextCall = 0;
  var _alarmSeconds = 0;
  late LocalPlugin _plugin;

  Future<void> run() async {
    while (true) {
      final message = _queue.isEmpty ? _receive() : _queue.removeFirst();
      lb_alarm(_alarmSeconds);
      _handle(message);
      // Let Lua code resumed by the message run before blocking again.
      await Future<void>(() {});
      lb_alarm(0);
    }
  }

  void _handle(List<Object?> message) {
    switch (message) {
      case [msgStart, final Map<Object?, Object?> config]:
        _respond(0, _start(config));
      case [msgEmit, final int id, final String event, final payload]:
        _respond(id, _plugin.emit(event, payload));
      case [msgReply, final int id, final bool ok, final value]:
        final call = _calls.remove(id)!;
        ok ? call.complete(value) : call.completeError(value as String);
      default:
        throw StateError('Unexpected message from the host');
    }
  }

  Future<EmitResult> _start(Map<Object?, Object?> config) async {
    if (config['requireSandbox'] == true && !_sandboxed) {
      throw 'the OS sandbox is not available on this system';
    }
    final timeout = config['timeoutSeconds'] as int;
    // The host kills a stuck worker first; this is for when the host is gone.
    _alarmSeconds = timeout + 1;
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
              name: isAsync
                  ? (args) async => _callAsync(module, name, args)
                  : (args) => _callSync(module, name, args),
          },
      },
      PluginLimits(
        memory: config['memory'] as int,
        instructions: config['instructions'] as int,
      ),
      print: (args) => _callSync('', 'print', args),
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
  }

  int _sendCall(String module, String name, List<Object?> args) {
    final id = _nextCall++;
    _send([msgCall, id, module, name, args]);
    return id;
  }

  Future<Object?> _callAsync(String module, String name, List<Object?> args) {
    final completer = Completer<Object?>();
    _calls[_sendCall(module, name, args)] = completer;
    return completer.future;
  }

  Object? _callSync(String module, String name, List<Object?> args) {
    final id = _sendCall(module, name, args);
    while (true) {
      final message = _receive();
      if (message case [
        msgReply,
        final int reply,
        final bool ok,
        final value,
      ] when reply == id) {
        return ok ? value : throw value as String;
      }
      _queue.add(message);
    }
  }

  List<Object?> _receive() {
    final size = decodeFrameSize(_read(4));
    return decodeBody(_read(size)) as List<Object?>;
  }

  Uint8List _read(int size) => using((arena) {
    final data = arena<Uint8>(size);
    if (lb_read(data, size) == 0) exit(0); // The host closed the pipe.
    return Uint8List.fromList(data.asTypedList(size));
  });

  void _send(List<Object?> message) {
    final frame = encodeFrame(message);
    using((arena) {
      final data = arena<Uint8>(frame.length);
      data.asTypedList(frame.length).setAll(0, frame);
      if (lb_write(data, frame.length) == 0) exit(0);
    });
  }
}
