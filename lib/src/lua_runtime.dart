import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'bindings.dart';

/// A Dart function callable from Lua. Returning a [Future] suspends the
/// calling Lua code until it completes; a thrown error becomes a Lua error.
typedef HostFunction = FutureOr<Object?> Function(List<Object?> args);

/// Whether [function] is known to return a [Future] without calling it.
bool isAsync(HostFunction function) =>
    function is Future<Object?> Function(List<Object?>);

class LuaException implements Exception {
  LuaException(this.message, [this.traceback]);

  final String message;
  final String? traceback;

  @override
  String toString() => 'LuaException: ${traceback ?? message}';
}

/// A Lua function held by Dart. Released when garbage collected.
class LuaFunction {
  LuaFunction._(this._runtime, this._ref) {
    _runtime._finalizer.attach(this, _ref);
  }

  final LuaRuntime _runtime;
  final int _ref;

  /// Calls the function; it may await async host functions.
  Future<Object?> call([List<Object?> args = const []]) =>
      _runtime._call(_ref, args);

  /// Calls the function; awaiting an async host function in it is an error.
  Object? callSync([List<Object?> args = const []]) =>
      _runtime._callSync(_ref, args);
}

/// A Lua thread kept alive by a registry reference.
class _LuaThread {
  _LuaThread(this.state, this.ref);

  final L state;
  final int ref;
}

/// One entry from Dart into Lua. It runs on its own Lua thread, so several
/// suspended calls can coexist in one runtime.
class _Call {
  _Call(this.pooled, this.budget, {required this.canAwait})
    : thread = pooled.state;

  final _LuaThread pooled;
  final L thread;
  final bool canAwait;
  int budget;

  /// Returned normally, so its thread can be used again.
  bool finished = false;
  Future<Object?>? awaiting;
}

/// An isolated, sandboxed Lua state.
class LuaRuntime {
  LuaRuntime({
    int memoryLimit = 16 * 1024 * 1024,
    this.instructionLimit = 10000000,
  }) {
    _state = lb_new(memoryLimit, _callback.nativeFunction);
    if (_state == nullptr) {
      _callback.close();
      throw StateError('Cannot create a Lua state');
    }
    _callback.keepIsolateAlive = false;
  }

  static const _maxDepth = 64;
  static const _scratchSize = 1024;

  /// Reused by every call: nresults, budget, string length, string bytes.
  final _nresults = calloc<Int32>();
  final _budget = calloc<Int64>();
  final _length = calloc<Size>();
  final _scratch = calloc<Uint8>(_scratchSize);

  /// Finished threads, ready to run another call.
  final _idle = <_LuaThread>[];

  /// VM instructions one call may execute, not counting time spent awaiting.
  final int instructionLimit;

  late final L _state;
  late final _callback = NativeCallable<HostCallback>.isolateLocal(
    _onHostCall,
    exceptionalReturn: hostError,
  );
  final _hostFunctions = <HostFunction>[];
  final _hostFunctionIds = Map<HostFunction, int>.identity();

  // Finalizers run between event loop turns, never while Lua is running.
  late final _finalizer = Finalizer<int>(_unref);

  var _disposed = false;

  /// The call being executed, if any.
  _Call? _current;

  /// The Lua thread that is calling into Dart right now, or [nullptr].
  L _caller = nullptr;

  int get memoryUsed {
    _checkUsable();
    return lb_memory_used(_state);
  }

  void setGlobal(String name, Object? value) {
    _checkUsable();
    _guardStack(_state, () {
      lua_rawgeti(_state, luaRegistryIndex, luaGlobalsRef);
      _push(_state, name);
      _push(_state, value);
      lua_rawset(_state, -3);
    });
  }

  /// Compiles [source] (text only, no bytecode) without running it.
  LuaFunction compile(String source, {String name = 'chunk'}) {
    _checkUsable();
    final code = utf8.encode(source);
    return _guardStack(_state, () {
      final status = luaL_loadbufferx(
        _state,
        code.address,
        code.length,
        _cString('@$name').address,
        _cString('t').address,
      );
      if (status != luaOk) throw LuaException(_errorText(_state));
      return _toDart(_state, -1) as LuaFunction;
    });
  }

  Future<Object?> run(String source, {String name = 'chunk'}) =>
      compile(source, name: name).call();

  void dispose() {
    if (_disposed) return;
    if (_current != null) throw StateError('Lua is running');
    _disposed = true;
    lb_close(_state);
    _callback.close();
    calloc
      ..free(_nresults)
      ..free(_budget)
      ..free(_length)
      ..free(_scratch);
  }

  // Calls into Lua.

  Future<Object?> _call(int ref, List<Object?> args) async {
    final call = _start(ref, args, canAwait: true);
    try {
      var nargs = args.length;
      while (true) {
        final result = _resume(call, nargs);
        final awaiting = call.awaiting;
        if (awaiting == null) return result;
        call.awaiting = null;

        Object? value;
        Object? error;
        try {
          value = await awaiting;
        } catch (e) {
          error = e;
        }
        if (_disposed) throw LuaException('Lua runtime was disposed');
        nargs = _pushOutcome(call.thread, value, error);
      }
    } finally {
      _release(call);
    }
  }

  Object? _callSync(int ref, List<Object?> args) {
    final call = _start(ref, args, canAwait: false);
    try {
      return _resume(call, args.length);
    } finally {
      _release(call);
    }
  }

  _Call _start(int ref, List<Object?> args, {required bool canAwait}) {
    _checkUsable();
    final pooled = _idle.isNotEmpty
        ? _idle.removeLast()
        : _LuaThread(lua_newthread(_state), luaL_ref(_state, luaRegistryIndex));
    final thread = pooled.state;
    try {
      _reserve(thread, args.length + 1);
      lua_rawgeti(thread, luaRegistryIndex, ref);
      for (final arg in args) {
        _push(thread, arg);
      }
    } catch (_) {
      _unref(pooled.ref);
      rethrow;
    }
    return _Call(pooled, instructionLimit, canAwait: canAwait);
  }

  /// Runs [call] until it returns, fails or sets [_Call.awaiting].
  Object? _resume(_Call call, int nargs) {
    final thread = call.thread;
    final outerCall = _current;
    final outerCaller = _caller;
    _current = call;
    _caller = nullptr;
    try {
      _budget.value = call.budget;
      final status = lb_resume(thread, outerCaller, nargs, _nresults, _budget);
      final count = _nresults.value;
      if (outerCaller == nullptr) call.budget = _budget.value;
      if (status == luaYield) {
        if (call.awaiting != null) return null;
        throw LuaException('coroutine.yield called outside a coroutine');
      }
      if (status != luaOk) {
        final message = _errorText(thread);
        luaL_traceback(thread, thread, _cString(message).address, 0);
        throw LuaException(message, _errorText(thread));
      }
      call.finished = true;
      return count == 0 ? null : _toDart(thread, -count);
    } finally {
      _current = outerCall;
      _caller = outerCaller;
    }
  }

  // Calls from Lua.

  int _onHostCall(L thread, int id) {
    final outerCaller = _caller;
    _caller = thread;
    try {
      final function = _hostFunctions[id];
      final call = _current!;
      final blocker = !call.canAwait
          ? 'async host function called from a synchronous call'
          : thread != call.thread
          ? 'async host function called from a plugin coroutine'
          : lua_isyieldable(thread) == 0
          ? 'async host function called across a C boundary'
          : null;
      // Refuse before any side effect if the type says it is async.
      if (blocker != null && isAsync(function)) {
        throw blocker;
      }

      final args = [
        for (var i = 1, n = lua_gettop(thread); i <= n; i++) _toDart(thread, i),
      ];
      final result = function(args);
      if (result is Future<Object?>) {
        if (blocker != null) {
          result.ignore();
          throw blocker;
        }
        call.awaiting = result;
        return hostAwait;
      }
      _push(thread, result);
      return 1;
    } catch (e) {
      _pushError(thread, e);
      return hostError;
    } finally {
      _caller = outerCaller;
    }
  }

  /// Pushes the (ok, value) pair expected by `finish_await` in the bridge.
  int _pushOutcome(L thread, Object? value, Object? error) {
    final top = lua_gettop(thread);
    _reserve(thread, 2);
    if (error == null) {
      try {
        lua_pushboolean(thread, 1);
        _push(thread, value);
        return 2;
      } catch (e) {
        error = e;
        lua_settop(thread, top);
      }
    }
    lua_pushboolean(thread, 0);
    _pushError(thread, error);
    return 2;
  }

  void _pushError(L thread, Object error) =>
      _push(thread, error is LuaException ? error.message : '$error');

  // Values.

  void _push(L state, Object? value, [int depth = 0]) {
    if (depth > _maxDepth) {
      throw ArgumentError('value is nested too deeply or cyclic');
    }
    _reserve(state, 3);
    switch (value) {
      case null:
        lua_pushnil(state);
      case bool():
        lua_pushboolean(state, value ? 1 : 0);
      case int():
        lua_pushinteger(state, value);
      case double():
        lua_pushnumber(state, value);
      case String():
        _pushString(state, value);
      case Uint8List():
        lua_pushlstring(state, value.address, value.length);
      case LuaFunction():
        if (!identical(value._runtime, this)) {
          throw ArgumentError('function belongs to another Lua runtime');
        }
        lua_rawgeti(state, luaRegistryIndex, value._ref);
      case HostFunction():
        final id = _hostFunctionIds.putIfAbsent(value, () {
          _hostFunctions.add(value);
          return _hostFunctions.length - 1;
        });
        lb_push_host_function(state, id);
      case Iterable():
        final top = lua_gettop(state);
        lua_createtable(state, 0, 0);
        var i = 0;
        for (final item in value) {
          _pushItem(state, top, item, depth);
          lua_rawseti(state, -2, ++i);
        }
      case Map():
        final top = lua_gettop(state);
        lua_createtable(state, 0, value.length);
        for (final MapEntry(:key, value: item) in value.entries) {
          // Lua rejects these keys with an error, which must not happen here.
          if (key == null || (key is double && key.isNaN)) {
            lua_settop(state, top);
            throw ArgumentError('$key cannot be a Lua table key');
          }
          _pushItem(state, top, key, depth);
          _pushItem(state, top, item, depth);
          lua_rawset(state, -3);
        }
      default:
        throw ArgumentError('cannot pass ${value.runtimeType} to Lua');
    }
  }

  void _pushString(L state, String value) {
    final length = value.length;
    if (length <= _scratchSize) {
      var i = 0;
      for (; i < length; i++) {
        final unit = value.codeUnitAt(i);
        if (unit >= 0x80) break;
        _scratch[i] = unit;
      }
      if (i == length) {
        lua_pushlstring(state, _scratch, length);
        return;
      }
    }
    final bytes = utf8.encode(value);
    lua_pushlstring(state, bytes.address, bytes.length);
  }

  void _pushItem(L state, int top, Object? item, int depth) {
    try {
      _push(state, item, depth + 1);
    } catch (_) {
      lua_settop(state, top);
      rethrow;
    }
  }

  Object? _toDart(L state, int index, [int depth = 0]) {
    if (depth > _maxDepth) {
      throw ArgumentError('table is nested too deeply or cyclic');
    }
    _reserve(state, 3);
    switch (lua_type(state, index)) {
      case luaTNil:
        return null;
      case luaTBoolean:
        return lua_toboolean(state, index) != 0;
      case luaTNumber:
        return lua_isinteger(state, index) != 0
            ? lua_tointegerx(state, index, nullptr)
            : lua_tonumberx(state, index, nullptr);
      case luaTString:
        return _toDartString(state, index);
      case luaTFunction:
        lua_pushvalue(state, index);
        return LuaFunction._(this, luaL_ref(state, luaRegistryIndex));
      case luaTTable:
        return _toDartTable(state, lua_absindex(state, index), depth);
      default:
        throw ArgumentError('unsupported Lua value (coroutine or userdata)');
    }
  }

  /// Lua strings are byte arrays: those that are not UTF-8 become [Uint8List].
  Object _toDartString(L state, int index) {
    final data = lua_tolstring(state, index, _length);
    final bytes = data.asTypedList(_length.value);
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return Uint8List.fromList(bytes);
    }
  }

  /// Keys 1..n give a [List]; anything else, including an empty table, a [Map].
  Object _toDartTable(L state, int index, int depth) {
    final top = lua_gettop(state);
    final length = lua_rawlen(state, index);
    try {
      if (length > 0 && _keyCount(state, index, length) == length) {
        final list = List<Object?>.filled(length, null, growable: true);
        for (var i = 1; i <= length; i++) {
          lua_rawgeti(state, index, i);
          list[i - 1] = _toDart(state, -1, depth + 1);
          lua_settop(state, top);
        }
        return list;
      }
      final map = <Object?, Object?>{};
      lua_pushnil(state);
      while (lua_next(state, index) != 0) {
        final value = _toDart(state, -1, depth + 1);
        map[_toDart(state, -2, depth + 1)] = value;
        lua_settop(state, -2);
      }
      return map;
    } catch (_) {
      lua_settop(state, top);
      rethrow;
    }
  }

  /// Number of keys, counting no further than [limit] + 1.
  int _keyCount(L state, int index, int limit) {
    var count = 0;
    lua_pushnil(state);
    while (lua_next(state, index) != 0) {
      lua_settop(state, -2);
      if (++count > limit) {
        lua_settop(state, -2);
        break;
      }
    }
    return count;
  }

  // Helpers.

  String _errorText(L state) => switch (lua_type(state, -1)) {
    luaTString => switch (_toDartString(state, -1)) {
      final String text => text,
      final Object bytes => latin1.decode(bytes as Uint8List),
    },
    luaTNil => 'nil',
    luaTBoolean || luaTNumber => '${_toDart(state, -1)}',
    _ => 'error value is not a string',
  };

  T _guardStack<T>(L state, T Function() body) {
    final top = lua_gettop(state);
    try {
      return body();
    } finally {
      lua_settop(state, top);
    }
  }

  void _reserve(L state, int slots) {
    if (lua_checkstack(state, slots) == 0) {
      throw StateError('Lua stack is full');
    }
  }

  void _release(_Call call) {
    if (_disposed) return;
    if (call.finished && _idle.length < 16) {
      lua_settop(call.thread, 0);
      _idle.add(call.pooled);
    } else {
      _unref(call.pooled.ref);
    }
  }

  void _unref(int ref) {
    if (!_disposed) luaL_unref(_state, luaRegistryIndex, ref);
  }

  void _checkUsable() {
    if (_disposed) throw StateError('Lua runtime was disposed');
  }

  static Uint8List _cString(String text) =>
      Uint8List.fromList([...utf8.encode(text), 0]);
}
