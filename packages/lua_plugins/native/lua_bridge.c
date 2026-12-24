/*
 * Bridge between Lua 5.4 and Dart.
 *
 * Lua raises errors with longjmp, which must never cross a Dart frame. So:
 *   - Dart host functions report errors by return code; lua_error is called
 *     here, after the Dart frame has returned;
 *   - Lua code runs only inside lb_resume (a protected call);
 *   - the memory limit applies only while Lua code runs. API calls made by
 *     Dart are unprotected, so an allocation refused there would abort().
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

/* Linked into the same library as Lua: export its API, do not import it. */
#define LUA_LIB

#include "lauxlib.h"
#include "lua.h"
#include "lua_bridge.h"
#include "lualib.h"

/* Return codes of the Dart callback. */
#define HOST_ERROR (-1) /* error value is on top of the stack */
#define HOST_AWAIT (-2) /* suspend; resumed later with (ok, value) */

static void *limited_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
  lb_host *h = ud;
  size_t old = ptr ? osize : 0; /* for new blocks osize is a type tag */
  if (nsize == 0) {
    free(ptr);
    h->used -= old;
    return NULL;
  }
  if (h->enforce && nsize > old && h->used - old + nsize > h->limit)
    return NULL;
  void *p = realloc(ptr, nsize);
  if (p) h->used = h->used - old + nsize;
  return p;
}

LB_EXPORT void lb_stop(lua_State *L) {
  lb_host_of(L)->budget = 0;
  lb_exhausted(L);
}

static int on_panic(lua_State *L) {
  const char *msg = lua_tostring(L, -1);
  fprintf(stderr, "lua_bridge: unprotected Lua error: %s\n", msg ? msg : "?");
  return 0;
}

/* Raises the value on top of the stack, adding "file:line:" to strings. */
int lb_raise(lua_State *L) {
  if (lua_type(L, -1) == LUA_TSTRING) {
    luaL_where(L, 1);
    lua_insert(L, -2);
    lua_concat(L, 2);
  }
  return lua_error(L);
}

static int finish_await(lua_State *L, int status, lua_KContext ctx) {
  (void)status;
  (void)ctx;
  if (!lua_toboolean(L, -2)) return lb_raise(L);
  return 1;
}

static const char await_marker;

LB_EXPORT int lb_can_wait(lua_State *L) {
  return lua_isyieldable(L) && lb_host_of(L)->barriers == 0;
}

int lb_wait(lua_State *L) {
  /* The marker tells the coroutines that this yield is not the plugin's. */
  lua_pushlightuserdata(L, (void *)&await_marker);
  return lua_yieldk(L, 1, 0, finish_await);
}

static int call_host(lua_State *L) {
  lb_host *h = lb_host_of(L);
  int enforce = h->enforce;
  h->enforce = 0;
  int n = h->callback(L, (int)lua_tointeger(L, lua_upvalueindex(1)));
  h->enforce = enforce;
  if (n == HOST_AWAIT) return lb_wait(L);
  if (n < 0) return lb_raise(L);
  return n;
}

/* Finalizers run with hooks disabled, so the budget would not apply. */
static int safe_setmetatable(lua_State *L) {
  if (lua_type(L, 2) == LUA_TTABLE) {
    lua_pushliteral(L, "__gc");
    if (lua_rawget(L, 2) != LUA_TNIL)
      return luaL_error(L, "__gc is not available to plugins");
    lua_pop(L, 1);
  }
  return lua_tocfunction(L, lua_upvalueindex(1))(L);
}

static void remove_field(lua_State *L, const char *table, const char *field) {
  lua_getglobal(L, table);
  lua_pushnil(L);
  lua_setfield(L, -2, field);
  lua_pop(L, 1);
}

/* Told of a coroutine that is resumed where nothing can wait. */
static int count_barrier(lua_State *L) {
  lb_host_of(L)->barriers += (int)lua_tointeger(L, 1);
  return 0;
}

/* Whether this thread is the one that the host runs a call on. */
static int is_root(lua_State *L) {
  lua_pushboolean(L, lb_host_of(L)->root == L);
  return 1;
}

/* Keeps a yield for a host call going up through the coroutines of a plugin:
   without this it would end at the first `coroutine.resume` of its own. What
   waits for the host is not for the plugin to resume, and neither are the
   threads of the host, which it knows from `coroutine.running`. */
static const char coroutines[] =
    "local HOST, barrier, isroot = ...\n"
    "local create, resume, status, close, yield, isyieldable, running =\n"
    "  coroutine.create, coroutine.resume, coroutine.status, coroutine.close,\n"
    "  coroutine.yield, coroutine.isyieldable, coroutine.running\n"
    "local error, type = error, type\n"
    "local waiting = setmetatable({}, { __mode = 'k' })\n"
    "local BUSY = 'cannot resume a coroutine that waits for the host'\n"
    "\n"
    "local function busy(co)\n"
    "  return waiting[co] and status(co) == 'suspended'\n"
    "end\n"
    "\n"
    "local function pass(co, ok, ...)\n"
    "  if ok and (...) == HOST then\n"
    "    waiting[co] = true\n"
    "    local answered, value = yield(HOST)\n"
    "    waiting[co] = nil\n"
    "    return pass(co, resume(co, answered, value))\n"
    "  end\n"
    "  return ok, ...\n"
    "end\n"
    "\n"
    "local function leave(...)\n"
    "  barrier(-1)\n"
    "  return ...\n"
    "end\n"
    "\n"
    "local function step(co, ...)\n"
    "  if busy(co) then return false, BUSY end\n"
    "  if isyieldable() then return pass(co, resume(co, ...)) end\n"
    "  if type(co) ~= 'thread' then return resume(co) end -- raises\n"
    "  -- Below gsub or sort nothing can wait: the call to the host is refused.\n"
    "  barrier(1)\n"
    "  return leave(resume(co, ...))\n"
    "end\n"
    "\n"
    "local function unwrap(co, ok, ...)\n"
    "  if ok then return ... end\n"
    "  if status(co) == 'dead' then close(co) end\n"
    "  error((...), 0)\n"
    "end\n"
    "\n"
    "coroutine.resume = step\n"
    "\n"
    "function coroutine.wrap(f)\n"
    "  if type(f) ~= 'function' then error('function expected', 2) end\n"
    "  local co = create(f)\n"
    "  return function(...) return unwrap(co, step(co, ...)) end\n"
    "end\n"
    "\n"
    "function coroutine.status(co)\n"
    "  if busy(co) then return 'normal' end\n"
    "  return status(co)\n"
    "end\n"
    "\n"
    "function coroutine.running()\n"
    "  local co, main = running()\n"
    "  if isroot() then waiting[co] = true end\n"
    "  return co, main\n"
    "end\n"
    "\n"
    "function coroutine.close(co)\n"
    "  if busy(co) then error(BUSY, 2) end\n"
    "  return close(co)\n"
    "end\n";

/* Called with two functions: one gives the compiled module of a name, or a text
   that says why there is none; the other writes a text. */
static const char plugin_prelude[] =
    "local compile, write = ...\n"
    "local concat, pack, tostring, type =\n"
    "  table.concat, table.pack, tostring, type\n"
    "local error, pcall = error, pcall\n"
    "\n"
    "function print(...)\n"
    "  local values = pack(...)\n"
    "  for i = 1, values.n do values[i] = tostring(values[i]) end\n"
    "  write(concat(values, '\\t'))\n"
    "end\n"
    "\n"
    "local loaded, loading = {}, {}\n"
    "\n"
    "function require(name)\n"
    "  if type(name) ~= 'string' then\n"
    "    error('the name of a module is a string', 2)\n"
    "  end\n"
    "  local value = loaded[name]\n"
    "  if value == loading then\n"
    "    error(\"circular require of '\" .. name .. \"'\", 2)\n"
    "  elseif value == nil then\n"
    "    local chunk = compile(name)\n"
    "    if type(chunk) == 'string' then error(chunk, 2) end\n"
    "    loaded[name] = loading\n"
    "    local ok, result = pcall(chunk, name)\n"
    "    if not ok then\n"
    "      loaded[name] = nil\n"
    "      error(result, 0)\n"
    "    end\n"
    "    if result == nil then result = true end\n"
    "    loaded[name] = result\n"
    "    value = result\n"
    "  end\n"
    "  return value\n"
    "end\n";

LB_EXPORT const char *lb_plugin_prelude(void) { return plugin_prelude; }

/* Of the library `os` what tells the time, and nothing that reaches files,
   programs or the environment. */
static void open_time(lua_State *L) {
  static const char *const names[] = {"clock", "date", "difftime", "time"};
  lua_newtable(L);
  luaL_requiref(L, LUA_OSLIBNAME, luaopen_os, 0);
  for (int i = 0; i < 4; i++) {
    lua_getfield(L, -1, names[i]);
    lua_setfield(L, -3, names[i]);
  }
  lua_pop(L, 1);
  lua_setglobal(L, LUA_OSLIBNAME);
  /* luaL_requiref keeps the whole library here. */
  lua_getfield(L, LUA_REGISTRYINDEX, LUA_LOADED_TABLE);
  lua_pushnil(L);
  lua_setfield(L, -2, LUA_OSLIBNAME);
  lua_pop(L, 1);
}

static int open_sandbox(lua_State *L) {
  static const luaL_Reg libs[] = {
      {LUA_GNAME, luaopen_base},       {LUA_TABLIBNAME, luaopen_table},
      {LUA_STRLIBNAME, luaopen_string}, {LUA_MATHLIBNAME, luaopen_math},
      {LUA_UTF8LIBNAME, luaopen_utf8}, {LUA_COLIBNAME, luaopen_coroutine},
      {NULL, NULL}};
  for (const luaL_Reg *lib = libs; lib->func; lib++) {
    luaL_requiref(L, lib->name, lib->func, 1);
    lua_pop(L, 1);
  }
  /* `lua_resume` makes these texts where no error can be caught: with the memory
     full that would end the process. A text that is there is not made again. */
  static const char *const texts[] = {"cannot resume non-suspended coroutine",
                                      "cannot resume dead coroutine",
                                      "C stack overflow"};
  for (int i = 0; i < 3; i++) {
    lua_pushstring(L, texts[i]);
    luaL_ref(L, LUA_REGISTRYINDEX);
  }
  open_time(L);
  /* File access, bytecode loading, GC control and writing to stdout. */
  remove_field(L, LUA_GNAME, "dofile");
  remove_field(L, LUA_GNAME, "loadfile");
  remove_field(L, LUA_GNAME, "load");
  remove_field(L, LUA_GNAME, "collectgarbage");
  remove_field(L, LUA_GNAME, "print");
  remove_field(L, LUA_STRLIBNAME, "dump");

  lua_getglobal(L, "setmetatable");
  lua_pushcclosure(L, safe_setmetatable, 1);
  lua_setglobal(L, "setmetatable");

  if (luaL_loadbufferx(L, coroutines, sizeof coroutines - 1, "@coroutine",
                       "t") != LUA_OK)
    return lua_error(L);
  lua_pushlightuserdata(L, (void *)&await_marker);
  lua_pushcfunction(L, count_barrier);
  lua_pushcfunction(L, is_root);
  lua_call(L, 3, 0);
  return 0;
}

LB_EXPORT lua_State *lb_new(int64_t memory_limit, lb_callback callback) {
  lb_host *h = calloc(1, sizeof *h);
  if (!h) return NULL;
  h->limit = (size_t)memory_limit;
  h->budget = INT64_MAX;
  h->callback = callback;
  lua_State *L = lua_newstate(limited_alloc, h);
  if (!L) {
    free(h);
    return NULL;
  }
  *(lb_host **)lua_getextraspace(L) = h;
  lua_atpanic(L, on_panic);
  lua_pushcfunction(L, open_sandbox);
  if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
    lua_close(L);
    free(h);
    return NULL;
  }
  return L;
}

/* Changes with the functions the bindings call: a way to ask whether the
   library is there at all. */
LB_EXPORT int lb_abi(void) { return 2; }

LB_EXPORT void lb_close(lua_State *L) {
  lb_host *h = lb_host_of(L);
  lua_close(L);
  free(h);
}

LB_EXPORT int64_t lb_memory_used(lua_State *L) {
  return (int64_t)lb_host_of(L)->used;
}

LB_EXPORT void lb_push_host_function(lua_State *L, int id) {
  lua_pushinteger(L, id);
  lua_pushcclosure(L, call_host, 1);
}

int lb_run(lua_State *L, lua_State *from, int nargs, int *nresults) {
  lb_host *h = lb_host_of(L);
  /* An error may have ended an earlier run between two changes of it. */
  if (!from) h->barriers = 0;
  h->root = L;
  h->enforce = 1;
  int status = lua_resume(L, from, nargs, nresults);
  h->enforce = 0;
  h->root = NULL;
  return status;
}

/*
 * Runs thread L until it finishes, fails or awaits. `from` is the thread that
 * called into Dart, or NULL; nested runs share the budget of the outer one.
 */
LB_EXPORT int lb_resume(lua_State *L, lua_State *from, int nargs,
                        int32_t *nresults, int64_t *budget) {
  lb_host *h = lb_host_of(L);
  int enforce = h->enforce;
  lua_State *root = h->root;
  int n = 0;
  if (!from) h->budget = *budget;
  int status = lb_run(L, from, nargs, &n);
  h->enforce = enforce;
  h->root = root;
  if (!from) *budget = h->budget;
  *nresults = n;
  return status;
}
