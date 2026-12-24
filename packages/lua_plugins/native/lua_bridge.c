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
#include "lualib.h"

#if defined(_WIN32)
#define LB_EXPORT __declspec(dllexport)
#else
#define LB_EXPORT __attribute__((visibility("default")))
#endif

#define HOOK_STEP 1000

/* Return codes of the Dart callback. */
#define HOST_ERROR (-1) /* error value is on top of the stack */
#define HOST_AWAIT (-2) /* suspend; resumed later with (ok, value) */

typedef int (*lb_callback)(lua_State *L, int id);

typedef struct {
  size_t used;
  size_t limit;
  int enforce; /* nonzero while Lua code is running */
  int64_t budget; /* VM instructions left */
  lb_callback callback;
} lb_host;

/* The extra space is copied from the main thread to every new thread. */
static lb_host *host_of(lua_State *L) {
  return *(lb_host **)lua_getextraspace(L);
}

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

static void budget_hook(lua_State *L, lua_Debug *ar) {
  (void)ar;
  lb_host *h = host_of(L);
  int step = lua_gethookcount(L);
  h->budget -= step;
  if (h->budget <= 0) {
    /* Fire on every instruction from now on, so that pcall in a loop
       cannot swallow the error and go on. */
    if (step != 1) lua_sethook(L, budget_hook, LUA_MASKCOUNT, 1);
    luaL_error(L, "instruction limit exceeded");
  }
  if (step != HOOK_STEP) lua_sethook(L, budget_hook, LUA_MASKCOUNT, HOOK_STEP);
}

static int on_panic(lua_State *L) {
  const char *msg = lua_tostring(L, -1);
  fprintf(stderr, "lua_bridge: unprotected Lua error: %s\n", msg ? msg : "?");
  return 0;
}

/* Raises the value on top of the stack, adding "file:line:" to strings. */
static int raise_host_error(lua_State *L) {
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
  if (!lua_toboolean(L, -2)) return raise_host_error(L);
  return 1;
}

LB_EXPORT void lb_push_await_marker(lua_State *L) {
  static const char marker;
  lua_pushlightuserdata(L, (void *)&marker);
}

static int call_host(lua_State *L) {
  lb_host *h = host_of(L);
  int enforce = h->enforce;
  h->enforce = 0;
  int n = h->callback(L, (int)lua_tointeger(L, lua_upvalueindex(1)));
  h->enforce = enforce;
  if (n == HOST_AWAIT) {
    /* The marker tells the prelude that this yield is not the plugin's. */
    lb_push_await_marker(L);
    return lua_yieldk(L, 1, 0, finish_await);
  }
  if (n < 0) return raise_host_error(L);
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
  return 0;
}

LB_EXPORT lua_State *lb_new(int64_t memory_limit, lb_callback callback) {
  lb_host *h = calloc(1, sizeof *h);
  if (!h) return NULL;
  h->limit = (size_t)memory_limit;
  h->callback = callback;
  lua_State *L = lua_newstate(limited_alloc, h);
  if (!L) {
    free(h);
    return NULL;
  }
  *(lb_host **)lua_getextraspace(L) = h;
  lua_atpanic(L, on_panic);
  lua_sethook(L, budget_hook, LUA_MASKCOUNT, HOOK_STEP);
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
LB_EXPORT int lb_abi(void) { return 1; }

LB_EXPORT void lb_close(lua_State *L) {
  lb_host *h = host_of(L);
  lua_close(L);
  free(h);
}

LB_EXPORT int64_t lb_memory_used(lua_State *L) {
  return (int64_t)host_of(L)->used;
}

LB_EXPORT void lb_push_host_function(lua_State *L, int id) {
  lua_pushinteger(L, id);
  lua_pushcclosure(L, call_host, 1);
}

/*
 * Runs thread L until it finishes, fails or awaits. `from` is the thread that
 * called into Dart, or NULL; nested runs share the budget of the outer one.
 */
LB_EXPORT int lb_resume(lua_State *L, lua_State *from, int nargs,
                        int32_t *nresults, int64_t *budget) {
  lb_host *h = host_of(L);
  int enforce = h->enforce;
  int n = 0;
  if (!from) h->budget = *budget;
  h->enforce = 1;
  int status = lua_resume(L, from, nargs, &n);
  h->enforce = enforce;
  if (!from) *budget = h->budget;
  *nresults = n;
  return status;
}
