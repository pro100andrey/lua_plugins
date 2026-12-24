/// Raw bindings to Lua 5.4 and `native/lua_bridge.c`.
///
/// `lb_resume` is the only binding that runs Lua code. The others are leaf
/// calls that use raw access, so they trigger neither metamethods nor errors.
library;

import 'dart:ffi';

final class LuaState extends Opaque {}

typedef L = Pointer<LuaState>;
typedef HostCallback = Int Function(L, Int);

const luaOk = 0;
const luaYield = 1;

const luaRegistryIndex = -1000000 - 1000;
const luaGlobalsRef = 2;

const luaTNil = 0;
const luaTBoolean = 1;
const luaTNumber = 3;
const luaTString = 4;
const luaTTable = 5;
const luaTFunction = 6;

const hostError = -1;
const hostAwait = -2;

// Bridge.

@Native<Int Function()>()
external int lb_abi();

@Native<Void Function(L)>(isLeaf: true)
external void lb_push_await_marker(L state);

@Native<L Function(Int64, Pointer<NativeFunction<HostCallback>>)>()
external L lb_new(int memoryLimit, Pointer<NativeFunction<HostCallback>> cb);

@Native<Void Function(L)>()
external void lb_close(L state);

@Native<Int64 Function(L)>(isLeaf: true)
external int lb_memory_used(L state);

@Native<Void Function(L, Int)>(isLeaf: true)
external void lb_push_host_function(L state, int id);

@Native<Int Function(L, L, Int, Pointer<Int32>, Pointer<Int64>)>()
external int lb_resume(
  L state,
  L from,
  int nargs,
  Pointer<Int32> nresults,
  Pointer<Int64> budget,
);

// Worker process.

@Native<Int Function(Pointer<Uint8>, Int64)>()
external int lb_read(Pointer<Uint8> data, int length);

@Native<Int Function(Pointer<Uint8>, Int64)>()
external int lb_write(Pointer<Uint8> data, int length);

@Native<Void Function(Int)>()
external void lb_alarm(int seconds);

@Native<Int Function()>()
external int lb_sandbox();

@Native<Pointer<Char> Function()>()
external Pointer<Char> lb_sandbox_reason();

// Lua C API.

@Native<L Function(L)>(isLeaf: true)
external L lua_newthread(L state);

@Native<Int Function(L)>(isLeaf: true)
external int lua_isyieldable(L state);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_checkstack(L state, int n);

@Native<Int Function(L)>(isLeaf: true)
external int lua_gettop(L state);

@Native<Void Function(L, Int)>(isLeaf: true)
external void lua_settop(L state, int index);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_absindex(L state, int index);

@Native<Void Function(L, Int)>(isLeaf: true)
external void lua_pushvalue(L state, int index);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_type(L state, int index);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_isinteger(L state, int index);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_toboolean(L state, int index);

@Native<Int64 Function(L, Int, Pointer<Int>)>(isLeaf: true)
external int lua_tointegerx(L state, int index, Pointer<Int> isnum);

@Native<Double Function(L, Int, Pointer<Int>)>(isLeaf: true)
external double lua_tonumberx(L state, int index, Pointer<Int> isnum);

@Native<Pointer<Uint8> Function(L, Int, Pointer<Size>)>(isLeaf: true)
external Pointer<Uint8> lua_tolstring(L state, int index, Pointer<Size> len);

@Native<Uint64 Function(L, Int)>(isLeaf: true)
external int lua_rawlen(L state, int index);

@Native<Void Function(L)>(isLeaf: true)
external void lua_pushnil(L state);

@Native<Void Function(L, Int)>(isLeaf: true)
external void lua_pushboolean(L state, int value);

@Native<Void Function(L, Int64)>(isLeaf: true)
external void lua_pushinteger(L state, int value);

@Native<Void Function(L, Double)>(isLeaf: true)
external void lua_pushnumber(L state, double value);

@Native<Pointer<Uint8> Function(L, Pointer<Uint8>, Size)>(isLeaf: true)
external Pointer<Uint8> lua_pushlstring(L state, Pointer<Uint8> s, int len);

@Native<Void Function(L, Int, Int)>(isLeaf: true)
external void lua_createtable(L state, int narr, int nrec);

@Native<Void Function(L, Int)>(isLeaf: true)
external void lua_rawset(L state, int index);

@Native<Void Function(L, Int, Int64)>(isLeaf: true)
external void lua_rawseti(L state, int index, int n);

@Native<Int Function(L, Int, Int64)>(isLeaf: true)
external int lua_rawgeti(L state, int index, int n);

@Native<Int Function(L, Int)>(isLeaf: true)
external int lua_next(L state, int index);

@Native<Int Function(L, Int)>(isLeaf: true)
external int luaL_ref(L state, int table);

@Native<Void Function(L, Int, Int)>(isLeaf: true)
external void luaL_unref(L state, int table, int ref);

@Native<Int Function(L, Pointer<Uint8>, Size, Pointer<Uint8>, Pointer<Uint8>)>(
  isLeaf: true,
)
external int luaL_loadbufferx(
  L state,
  Pointer<Uint8> source,
  int size,
  Pointer<Uint8> name,
  Pointer<Uint8> mode,
);

@Native<Void Function(L, L, Pointer<Uint8>, Int)>(isLeaf: true)
external void luaL_traceback(L state, L target, Pointer<Uint8> msg, int level);
