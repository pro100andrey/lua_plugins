/*
 * The virtual machine of Lua as released, counting its steps.
 *
 * A count hook of Lua would hold a plugin to a number of instructions, but
 * while one is set the machine leaves its fast path at every instruction: code
 * runs up to 2.7 times slower. So steps are counted here, where the machine
 * jumps and where it enters a function: a loop has a jump and a recursion
 * enters functions, also by way of metamethods, so nothing goes on for ever
 * uncounted. What lies between two such places is taken as four instructions.
 *
 * lvm.c is not changed. Its headers come first, and then the macros by which it
 * jumps and enters take the step. A new version of Lua needs a look at whether
 * it still uses them; the tests of endless code fail if not.
 */
#define LUA_CORE

#include "lprefix.h"

#include "lauxlib.h"
#include "lua_bridge.h"

#include "ldebug.h"
#include "lobject.h"
#include "lopcodes.h"
#include "lstate.h"

#define STEP(L) \
  ((void)((lb_host_of(L)->budget -= 4) <= 0 ? (lb_exhausted(L), 0) : 0))

/* `for` loops; also constants with a large index and closures */
#undef GETARG_Bx
#define GETARG_Bx(i) (STEP(L), getarg(i, POS_Bx, SIZE_Bx))

/* `while`, `repeat`, `goto` and conditions */
#undef GETARG_sJ
#define GETARG_sJ(i) (STEP(L), getarg(i, POS_sJ, SIZE_sJ) - OFFSET_sJ)

/* the start of a function, and the return to one */
#undef ci_func
#define ci_func(ci) (STEP(L), clLvalue(s2v((ci)->func.p)))

/* Set when the budget is spent. It fires on every instruction, so that pcall in
   a loop cannot swallow the error and go on. */
static void budget_hook(lua_State *L, lua_Debug *ar) {
  (void)ar;
  if (lb_host_of(L)->budget <= 0) {
    /* No hook runs within a hook, and the code that an error from here comes to
       first would count as within it: the handler of `xpcall`, and `__close` in
       a coroutine that failed. Those could then go on for ever. */
    L->allowhook = 1;
    luaL_error(L, "instruction limit exceeded");
  }
  /* A coroutine that goes on in a later call, which has a budget of its own. */
  lua_sethook(L, NULL, 0, 0);
}

void lb_exhausted(lua_State *L) {
  lua_sethook(L, budget_hook, LUA_MASKCOUNT, 1);
}

#undef LUA_CORE
#include "lvm.c"
