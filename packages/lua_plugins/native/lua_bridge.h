/* What the parts of the native library share. */
#ifndef LUA_BRIDGE_H
#define LUA_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#include "lua.h"

#if defined(_WIN32)
#define LB_EXPORT __declspec(dllexport)
#else
#define LB_EXPORT __attribute__((visibility("default")))
#endif

typedef int (*lb_callback)(lua_State *L, int id);

/* One for a Lua state, reached from each of its threads. */
typedef struct {
  int64_t budget; /* steps left, see lvm_counted.c */
  size_t used;
  size_t limit;
  int enforce;  /* nonzero while Lua code is running */
  int barriers; /* resumes on the stack that cannot be yielded across */
  lua_State *root; /* the thread of the call that runs */
  lb_callback callback;
} lb_host;

/* The extra space is copied from the main thread to every new thread. */
#define lb_host_of(L) (*(lb_host **)lua_getextraspace(L))

/* Makes the thread fail with the next instruction, and go on failing for as
   long as the budget is spent. */
void lb_exhausted(lua_State *L);

/* Ends what runs, for another reason than its instructions. */
LB_EXPORT void lb_stop(lua_State *L);

/* Runs a thread with the limit of memory in force. */
int lb_run(lua_State *L, lua_State *from, int nargs, int *nresults);

LB_EXPORT lua_State *lb_new(int64_t memory_limit, lb_callback callback);

/* Whether the thread may be suspended for a call to the host. */
LB_EXPORT int lb_can_wait(lua_State *L);

/* Suspends the thread; it is resumed with (ok, value). */
int lb_wait(lua_State *L);

/* Raises the value on top of the stack, adding "file:line:" to strings. */
int lb_raise(lua_State *L);

/* The Lua code that gives a plugin `print` and `require`. */
LB_EXPORT const char *lb_plugin_prelude(void);

#endif
