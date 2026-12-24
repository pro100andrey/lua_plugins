/*
 * The program that runs one plugin, driven by the messages of the host.
 *
 * It is a process for each plugin, so it is small: C, Lua and nothing else. A
 * value goes from the message to the stack of Lua and back with no copy made
 * between.
 *
 * Each message is answered with exactly one: the result of an event, or a call
 * that its handler now waits for. A call to a function that is not async is
 * answered by the host before anything else runs here.
 *
 * The messages are those of lib/src/wire.dart in lua_plugins_core. The host is
 * trusted: a message that is broken ends the process.
 */
#define _GNU_SOURCE
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <fcntl.h>
#include <io.h>
#else
#include <errno.h>
#include <poll.h>
#include <unistd.h>
#endif
#if defined(__GLIBC__)
#include <malloc.h>
#elif defined(__APPLE__)
#include <malloc/malloc.h>
#endif

#define LUA_LIB

#include "lauxlib.h"
#include "lua.h"
#include "confine.h"
#include "lua_bridge.h"

/* As in wire.dart. The tags of values have a prefix, as Windows has an INT. */
#define WIRE_VERSION 1
enum { START, EMIT, REPLY, RESULT, CALL, FIRE };
enum { T_NIL, T_FALSE, T_TRUE, T_INT, T_DOUBLE, T_STRING, T_BYTES, T_LIST, T_MAP };
#define MAX_FRAME (16 * 1024 * 1024)
#define MAX_WIRE_DEPTH 80

/* How deep a value may be nested. */
#define MAX_DEPTH 64

/* A larger buffer is given back after use. */
#define KEEP (64 * 1024)

/* The text of an error may hold anything of any size; the frame must fit. */
#define MAX_ERROR (16 * 1024)

static void leave(int code) {
#if defined(_WIN32)
  TerminateProcess(GetCurrentProcess(), (UINT)code);
#else
  _exit(code);
#endif
}

static void broken(void) {
  fputs("the host sent a broken message\n", stderr);
  leave(65);
}

static void *more_memory(void *old, size_t size) {
  void *p = realloc(old, size);
  if (!p) {
    fputs("out of memory\n", stderr);
    leave(71);
  }
  return p;
}

/* Nanoseconds that only go up. */
static int64_t now(void) {
#if defined(_WIN32)
  static LARGE_INTEGER frequency;
  LARGE_INTEGER ticks;
  if (!frequency.QuadPart) QueryPerformanceFrequency(&frequency);
  QueryPerformanceCounter(&ticks);
  return ticks.QuadPart / frequency.QuadPart * 1000000000 +
         ticks.QuadPart % frequency.QuadPart * 1000000000 / frequency.QuadPart;
#elif defined(__APPLE__)
  /* CLOCK_MONOTONIC asks the system when it was started: not in the sandbox. */
  return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
#endif
}

/* Buffers that are written to. */

typedef struct {
  uint8_t *data;
  size_t size, room;
} buffer;

static uint8_t *extend(buffer *b, size_t n) {
  if (n > b->room - b->size) {
    b->room = b->room ? b->room * 2 : 256;
    if (b->room < b->size + n) b->room = b->size + n;
    b->data = more_memory(b->data, b->room);
  }
  uint8_t *at = b->data + b->size;
  b->size += n;
  return at;
}

static void empty(buffer *b) {
  b->size = 0;
  if (b->room > KEEP) {
    free(b->data);
    b->data = NULL;
    b->room = 0;
  }
}

static void store32(uint8_t *at, uint32_t v) {
  at[0] = (uint8_t)(v >> 24);
  at[1] = (uint8_t)(v >> 16);
  at[2] = (uint8_t)(v >> 8);
  at[3] = (uint8_t)v;
}

static void put_tag(buffer *b, int tag) { *extend(b, 1) = (uint8_t)tag; }

static void put_header(buffer *b, int tag, size_t count) {
  uint8_t *at = extend(b, 5);
  *at = (uint8_t)tag;
  store32(at + 1, (uint32_t)count);
}

static void put_number(buffer *b, int tag, uint64_t bits) {
  uint8_t *at = extend(b, 9);
  *at = (uint8_t)tag;
  store32(at + 1, (uint32_t)(bits >> 32));
  store32(at + 5, (uint32_t)bits);
}

static void put_int(buffer *b, int64_t v) { put_number(b, T_INT, (uint64_t)v); }

static void put_bytes(buffer *b, int tag, const void *data, size_t size) {
  put_header(b, tag, size);
  if (size) memcpy(extend(b, size), data, size);
}

/* The bytes of the character that begins here, 0 where none does. */
static int utf8_length(const uint8_t *s, const uint8_t *end) {
  ptrdiff_t left = end - s;
  uint8_t c = s[0];
  if (c < 0x80) return 1;
  if (c < 0xC2 || left < 2 || (s[1] & 0xC0) != 0x80) return 0;
  if (c < 0xE0) return 2;
  if (left < 3 || (s[2] & 0xC0) != 0x80) return 0;
  if (c < 0xF0) {
    if (c == 0xE0 && s[1] < 0xA0) return 0; /* longer than needed */
    if (c == 0xED && s[1] > 0x9F) return 0; /* a surrogate */
    return 3;
  }
  if (c > 0xF4 || left < 4 || (s[3] & 0xC0) != 0x80) return 0;
  if (c == 0xF0 && s[1] < 0x90) return 0;
  if (c == 0xF4 && s[1] > 0x8F) return 0; /* past the last character */
  return 4;
}

static int is_utf8(const char *text, size_t size) {
  const uint8_t *s = (const uint8_t *)text, *end = s + size;
  while (s < end) {
    uint64_t eight;
    if (end - s >= 8 &&
        (memcpy(&eight, s, 8), (eight & 0x8080808080808080u) == 0)) {
      s += 8;
      continue;
    }
    int n = utf8_length(s, end);
    if (!n) return 0;
    s += n;
  }
  return 1;
}

/* Appends a text; a byte that is not UTF-8 is taken as Latin-1. */
static void put_clean(buffer *b, const char *text, size_t size) {
  const uint8_t *s = (const uint8_t *)text, *end = s + size;
  while (s < end) {
    int n = utf8_length(s, end);
    if (n) {
      memcpy(extend(b, (size_t)n), s, (size_t)n);
      s += n;
    } else {
      uint8_t *at = extend(b, 2);
      at[0] = (uint8_t)(0xC0 | (*s >> 6));
      at[1] = (uint8_t)(0x80 | (*s & 0x3F));
      s++;
    }
  }
}

/* Messages that are read. */

typedef struct {
  const uint8_t *at, *end;
} reader;

static const uint8_t *take(reader *in, size_t n) {
  if (n > (size_t)(in->end - in->at)) broken();
  const uint8_t *at = in->at;
  in->at += n;
  return at;
}

static uint32_t load32(const uint8_t *at) {
  return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 |
         at[3];
}

static uint64_t take64(reader *in) {
  const uint8_t *at = take(in, 8);
  return (uint64_t)load32(at) << 32 | load32(at + 4);
}

/* A number of items, each of so many bytes at least. */
static uint32_t take_count(reader *in, size_t each) {
  uint32_t count = load32(take(in, 4));
  if (count > (size_t)(in->end - in->at) / each) broken();
  return count;
}

static void expect(reader *in, int tag) {
  if (*take(in, 1) != tag) broken();
}

static int64_t take_int(reader *in) {
  expect(in, T_INT);
  return (int64_t)take64(in);
}

static int take_bool(reader *in) {
  int tag = *take(in, 1);
  if (tag != T_TRUE && tag != T_FALSE) broken();
  return tag == T_TRUE;
}

typedef struct {
  const char *data;
  size_t size;
} text;

static text take_text(reader *in) {
  text t;
  expect(in, T_STRING);
  t.size = take_count(in, 1);
  t.data = (const char *)take(in, t.size);
  return t;
}

static int same(text a, const char *b) {
  return a.size == strlen(b) && memcmp(a.data, b, a.size) == 0;
}

static void skip(reader *in, int depth) {
  if (depth > MAX_WIRE_DEPTH) broken();
  switch (*take(in, 1)) {
    case T_NIL:
    case T_FALSE:
    case T_TRUE:
      return;
    case T_INT:
    case T_DOUBLE:
      take(in, 8);
      return;
    case T_STRING:
    case T_BYTES:
      take(in, take_count(in, 1));
      return;
    case T_LIST:
      for (uint32_t n = take_count(in, 1); n > 0; n--) skip(in, depth + 1);
      return;
    case T_MAP:
      for (uint32_t n = take_count(in, 2); n > 0; n--) {
        skip(in, depth + 1);
        skip(in, depth + 1);
      }
      return;
    default:
      broken();
  }
}

/* Pushes the next value. Returns NULL, or why Lua cannot have it; then the
   stack may hold a part of it, and the rest of it is not read. */
static const char *push_value(lua_State *L, reader *in, int depth) {
  if (depth > MAX_DEPTH) return "value is nested too deeply or cyclic";
  if (!lua_checkstack(L, 3)) return "Lua stack is full";
  switch (*take(in, 1)) {
    case T_NIL:
      lua_pushnil(L);
      return NULL;
    case T_FALSE:
      lua_pushboolean(L, 0);
      return NULL;
    case T_TRUE:
      lua_pushboolean(L, 1);
      return NULL;
    case T_INT:
      lua_pushinteger(L, (lua_Integer)take64(in));
      return NULL;
    case T_DOUBLE: {
      uint64_t bits = take64(in);
      double v;
      memcpy(&v, &bits, 8);
      lua_pushnumber(L, v);
      return NULL;
    }
    case T_STRING:
    case T_BYTES: {
      size_t size = take_count(in, 1);
      lua_pushlstring(L, (const char *)take(in, size), size);
      return NULL;
    }
    case T_LIST: {
      uint32_t count = take_count(in, 1);
      lua_createtable(L, (int)count, 0);
      for (uint32_t i = 1; i <= count; i++) {
        const char *error = push_value(L, in, depth + 1);
        if (error) return error;
        lua_rawseti(L, -2, i);
      }
      return NULL;
    }
    case T_MAP: {
      uint32_t count = take_count(in, 2);
      lua_createtable(L, 0, (int)count);
      for (; count > 0; count--) {
        const char *error = push_value(L, in, depth + 1);
        if (error) return error;
        /* Lua refuses these with an error, which must not happen here. */
        if (lua_isnil(L, -1)) return "null cannot be a Lua table key";
        if (lua_type(L, -1) == LUA_TNUMBER &&
            lua_tonumber(L, -1) != lua_tonumber(L, -1))
          return "NaN cannot be a Lua table key";
        error = push_value(L, in, depth + 1);
        if (error) return error;
        lua_rawset(L, -3);
      }
      return NULL;
    }
    default:
      broken();
      return NULL;
  }
}

/* Whether the keys of a table are 1..length and no others. */
static int is_list(lua_State *L, int index, lua_Unsigned length) {
  lua_Unsigned count = 0;
  lua_pushnil(L);
  while (lua_next(L, index)) {
    lua_pop(L, 1);
    lua_Integer key = lua_isinteger(L, -1) ? lua_tointeger(L, -1) : 0;
    if (key < 1 || (lua_Unsigned)key > length) {
      lua_pop(L, 1);
      return 0;
    }
    count++;
  }
  return count == length;
}

static const char too_large[] = "value is too large";

/* Appends the value at an index. Returns NULL, or why it cannot leave; then a
   part of it is there. The Lua stack is as before. */
static const char *put_value(lua_State *L, int index, int depth, buffer *out) {
  if (depth > MAX_DEPTH) return "table is nested too deeply or cyclic";
  if (!lua_checkstack(L, 3)) return "Lua stack is full";
  if (out->size > MAX_FRAME) return too_large;
  switch (lua_type(L, index)) {
    case LUA_TNIL:
      put_tag(out, T_NIL);
      return NULL;
    case LUA_TBOOLEAN:
      put_tag(out, lua_toboolean(L, index) ? T_TRUE : T_FALSE);
      return NULL;
    case LUA_TNUMBER:
      if (lua_isinteger(L, index)) {
        put_int(out, lua_tointeger(L, index));
      } else {
        double v = lua_tonumber(L, index);
        uint64_t bits;
        memcpy(&bits, &v, 8);
        put_number(out, T_DOUBLE, bits);
      }
      return NULL;
    case LUA_TSTRING: {
      size_t size;
      const char *s = lua_tolstring(L, index, &size);
      if (size > MAX_FRAME) return too_large;
      put_bytes(out, is_utf8(s, size) ? T_STRING : T_BYTES, s, size);
      return NULL;
    }
    case LUA_TTABLE:
      break;
    case LUA_TFUNCTION:
      return "functions cannot leave the plugin process";
    default:
      return "unsupported Lua value (coroutine or userdata)";
  }

  index = lua_absindex(L, index);
  int top = lua_gettop(L);
  const char *error = NULL;
  lua_Unsigned length = lua_rawlen(L, index);
  /* Keys 1..n are a list; anything else, an empty table too, is a map. */
  if (length > 0 && length <= MAX_FRAME && is_list(L, index, length)) {
    put_header(out, T_LIST, (size_t)length);
    for (lua_Unsigned i = 1; i <= length && !error; i++) {
      lua_rawgeti(L, index, (lua_Integer)i);
      error = put_value(L, -1, depth + 1, out);
      lua_settop(L, top);
    }
    return error;
  }
  size_t at = out->size;
  uint32_t count = 0;
  put_header(out, T_MAP, 0);
  lua_pushnil(L);
  while (lua_next(L, index)) {
    error = put_value(L, -2, depth + 1, out);
    if (!error) error = put_value(L, -1, depth + 1, out);
    if (error) {
      lua_settop(L, top);
      return error;
    }
    lua_pop(L, 1);
    count++;
  }
  store32(out->data + at + 1, count);
  return NULL;
}

/* The plugin. */

/* Something the host asked for and has no result of yet. */
typedef struct request {
  struct request *next;
  int64_t id;
  int64_t call;   /* of the host, that it waits for; -1 for none */
  int64_t budget; /* steps left to the function that runs */
  int64_t spent;  /* nanoseconds it ran, without functions of the host */
  lua_State *thread;
  int thread_ref;
  int handler;      /* the next of its handlers, -1 for none */
  int handlers;     /* as many were there when the event came */
  buffer event;     /* kept for that next one: the name, then the payload */
  size_t name_size; /* of it */
  buffer value;     /* the last that was not nil */
  buffer errors;
  uint32_t error_count;
} request;

typedef struct message {
  struct message *next;
  size_t size;
  uint8_t data[];
} message;

static struct {
  lua_State *L;
  lb_host *host;
  int sandboxed;
  int alarm; /* seconds */
  int64_t steps, time;

  char *id; /* with a zero at its end */
  uint8_t *start; /* the message, in which are the sources */
  reader sources;

  struct {
    char *pattern;
    size_t size;
    int is_name;
    int ref;
  } *handlers;
  int handler_count;

  struct {
    int64_t id;
    int ref;
    int repeats;
  } *timers;
  int timer_count;
  int64_t next_timer;

  request *running;
  request *waiting;
  request *unused; /* each with a thread, or without */
  int unused_count;
  int64_t next_call;
  int64_t since; /* when the running function began or went on */
  int64_t away;  /* nanoseconds of it in the host */

  message *queue, *queue_end; /* came while a call waited */
  buffer in;                  /* `size` is where what was read ends */
  size_t in_start;
  buffer out;
  size_t live; /* Lua memory after the last full collection */
} w;

/* Input and output. */

static void send(void) {
  store32(w.out.data, (uint32_t)(w.out.size - 4));
  for (size_t sent = 0; sent < w.out.size;) {
#if defined(_WIN32)
    int n = _write(1, w.out.data + sent, (unsigned)(w.out.size - sent));
#else
    ssize_t n = write(1, w.out.data + sent, w.out.size - sent);
    if (n < 0 && errno == EINTR) continue;
#endif
    if (n <= 0) leave(0); /* The host closed the pipe. */
    sent += (size_t)n;
  }
  empty(&w.out);
}

/* Gives back what a heavy event left, once nothing came for a second. */
static void tidy(void) {
#if !defined(_WIN32)
  if (!w.L || w.running || w.host->used < w.live + 128 * 1024) return;
  struct pollfd input = {0, POLLIN, 0};
  if (poll(&input, 1, 1000) != 0) return;
  lua_gc(w.L, LUA_GCCOLLECT);
  w.live = w.host->used;
#if defined(__GLIBC__)
  malloc_trim(0);
#elif defined(__APPLE__)
  malloc_zone_pressure_relief(NULL, 0);
#endif
#endif
}

/* Waits for the next message. It is good until the next call. */
static reader receive(void) {
  for (;;) {
    size_t have = w.in.size - w.in_start, need = 4;
    if (have >= 4) {
      uint32_t size = load32(w.in.data + w.in_start);
      if (size == 0 || size > MAX_FRAME) broken();
      need = 4 + (size_t)size;
      if (have >= need) {
        reader in = {w.in.data + w.in_start + 4, w.in.data + w.in_start + need};
        w.in_start += need;
        return in;
      }
    }
    if (w.in_start > 0) {
      if (have) memmove(w.in.data, w.in.data + w.in_start, have);
      w.in_start = 0;
      w.in.size = have;
    }
    if (have == 0) {
      empty(&w.in);
      tidy();
    }
    if (need > w.in.room || w.in.room == 0) {
      w.in.room = need > 4096 ? need : 4096;
      w.in.data = more_memory(w.in.data, w.in.room);
    }
#if defined(_WIN32)
    int n = _read(0, w.in.data + w.in.size,
                  (unsigned)(w.in.room - w.in.size));
#else
    ssize_t n = read(0, w.in.data + w.in.size, w.in.room - w.in.size);
    if (n < 0 && errno == EINTR) continue;
#endif
    if (n <= 0) leave(0); /* The host closed the pipe. */
    w.in.size += (size_t)n;
  }
}

static void keep_for_later(reader in) {
  size_t size = (size_t)(in.end - in.at);
  message *m = more_memory(NULL, sizeof *m + size);
  m->next = NULL;
  m->size = size;
  memcpy(m->data, in.at, size);
  if (w.queue_end)
    w.queue_end->next = m;
  else
    w.queue = m;
  w.queue_end = m;
}

/* Results. */

static request *new_request(int64_t id) {
  request *r = w.unused;
  if (r) {
    w.unused = r->next;
    w.unused_count--;
  } else {
    r = more_memory(NULL, sizeof *r);
    memset(r, 0, sizeof *r);
  }
  r->next = NULL;
  r->id = id;
  r->call = -1;
  r->handler = -1;
  r->error_count = 0;
  return r;
}

static void put_error(request *r, const char *error, size_t size,
                      const char *trace) {
  buffer *b = &r->errors;
  if (size > MAX_ERROR) {
    /* Not in the middle of a character. */
    size = MAX_ERROR;
    while (size > MAX_ERROR - 4 && (error[size] & 0xC0) == 0x80) size--;
  }
  r->error_count++;
  put_header(b, T_LIST, 2);
  size_t at = b->size;
  put_header(b, T_STRING, 0);
  put_clean(b, error, size);
  store32(b->data + at + 1, (uint32_t)(b->size - at - 5));
  if (!trace) {
    put_tag(b, T_NIL);
    return;
  }
  at = b->size;
  put_header(b, T_STRING, 0);
  put_clean(b, error, size);
  put_clean(b, "\n", 1);
  put_clean(b, trace, strlen(trace));
  store32(b->data + at + 1, (uint32_t)(b->size - at - 5));
}

static void put_reason(request *r, const char *error) {
  put_error(r, error, strlen(error), NULL);
}

/* The error on top of a thread that failed. */
static void put_lua_error(request *r) {
  lua_State *L = r->thread;
  size_t size;
  const char *error;
  lua_checkstack(L, 4);
  switch (lua_type(L, -1)) {
    case LUA_TSTRING:
    case LUA_TNUMBER:
      lua_pushvalue(L, -1); /* A number is changed where it is. */
      error = lua_tolstring(L, -1, &size);
      break;
    case LUA_TNIL:
      error = "nil";
      size = 3;
      break;
    case LUA_TBOOLEAN:
      error = lua_toboolean(L, -1) ? "true" : "false";
      size = strlen(error);
      break;
    default:
      error = "error value is not a string";
      size = strlen(error);
  }
  luaL_traceback(L, L, NULL, 0);
  put_error(r, error, size, lua_tostring(L, -1));
}

/* Sends what became of a request, and forgets it. */
static void finish(request *r) {
  for (;;) {
    buffer *out = &w.out;
    extend(out, 4);
    put_header(out, T_LIST, 5);
    put_int(out, RESULT);
    put_int(out, r->id);
    if (r->value.size)
      memcpy(extend(out, r->value.size), r->value.data, r->value.size);
    else
      put_tag(out, T_NIL);
    put_header(out, T_LIST, r->error_count);
    if (r->errors.size)
      memcpy(extend(out, r->errors.size), r->errors.data, r->errors.size);
    put_int(out, w.host ? (int64_t)w.host->used : 0);
    if (out->size <= MAX_FRAME + 4) break;
    empty(out);
    empty(&r->value);
    empty(&r->errors);
    r->error_count = 0;
    put_reason(r, "cannot return the result: value is too large");
  }
  send();
  empty(&r->event);
  empty(&r->value);
  empty(&r->errors);
  if (w.unused_count < 16) {
    r->next = w.unused;
    w.unused = r;
    w.unused_count++;
  } else {
    if (r->thread) luaL_unref(w.L, LUA_REGISTRYINDEX, r->thread_ref);
    free(r->event.data);
    free(r->value.data);
    free(r->errors.data);
    free(r);
  }
}

/* Running Lua. */

/* Goes on with the function of a request. True if it now waits for the host,
   which was told so; else it ended, and what came of it is in the request. */
static int resume(request *r, int arguments) {
  lua_State *L = r->thread;
  int results = 0, status = LUA_OK;
  if (r->spent <= w.time) {
    w.running = r;
    w.away = 0;
    w.host->budget = r->budget;
    w.since = now();
    status = lb_run(L, NULL, arguments, &results);
    r->spent += now() - w.since - w.away;
    r->budget = w.host->budget;
    w.running = NULL;
    /* Its call is on the way to the host, and one message has one answer. */
    if (status == LUA_YIELD && r->call >= 0) return 1;
  }
  if (r->spent > w.time) {
    put_reason(r, "time limit exceeded");
  } else if (status == LUA_YIELD) {
    put_reason(r, "coroutine.yield called outside a coroutine");
  } else if (status != LUA_OK) {
    put_lua_error(r);
  } else {
    if (results > 0 && !lua_isnil(L, -results)) {
      buffer *value = &r->value;
      size_t old = value->size;
      const char *error = put_value(L, -results, 0, value);
      if (error) {
        value->size = old;
        put_reason(r, error);
      } else if (old) {
        value->size -= old;
        memmove(value->data, value->data + old, value->size);
      }
    }
    lua_settop(L, 0);
    return 0;
  }
  /* A thread that did not end well is not used again. */
  luaL_unref(w.L, LUA_REGISTRYINDEX, r->thread_ref);
  r->thread = NULL;
  return 0;
}

/* Puts a function on the thread of a request, with limits of its own. */
static lua_State *prepare(request *r, int function) {
  if (!r->thread) {
    r->thread = lua_newthread(w.L);
    r->thread_ref = luaL_ref(w.L, LUA_REGISTRYINDEX);
  }
  r->budget = w.steps;
  r->spent = 0;
  lua_rawgeti(r->thread, LUA_REGISTRYINDEX, function);
  return r->thread;
}

static int run_handler(request *r, int handler, text name, reader payload) {
  lua_State *L = prepare(r, w.handlers[handler].ref);
  const char *error = push_value(L, &payload, 0);
  if (error) {
    lua_settop(L, 0);
    put_reason(r, error);
    return 0;
  }
  lua_pushlstring(L, name.data, name.size);
  return resume(r, 2);
}

/* As `Glob` in glob.dart: `*` is any run of characters, `?` one. */
static int matches(const char *p, size_t p_size, const char *s, size_t s_size) {
  const char *p_end = p + p_size, *s_end = s + s_size;
  const char *star = NULL, *from = NULL;
#define NEXT(s) \
  do s++; \
  while (s < s_end && (*s & 0xC0) == 0x80)
  while (s < s_end) {
    if (p < p_end && *p == '*') {
      star = ++p;
      from = s;
    } else if (p < p_end && *p == '?') {
      p++;
      NEXT(s);
    } else if (p < p_end && *p == *s) {
      p++;
      s++;
    } else if (star) {
      p = star;
      NEXT(from);
      s = from;
    } else {
      return 0;
    }
  }
#undef NEXT
  while (p < p_end && *p == '*') p++;
  return p == p_end;
}

static int next_handler(int from, int to, text event) {
  for (int i = from; i < to; i++) {
    const char *pattern = w.handlers[i].pattern;
    size_t size = w.handlers[i].size;
    if (w.handlers[i].is_name
            ? size == event.size && memcmp(pattern, event.data, size) == 0
            : matches(pattern, size, event.data, event.size))
      return i;
  }
  return -1;
}

/* Runs the handlers of a request that are left, one after another. */
static void go_on(request *r) {
  while (r->handler >= 0) {
    int handler = r->handler;
    text name = {(const char *)r->event.data, r->name_size};
    reader payload = {r->event.data + r->name_size,
                      r->event.data + r->event.size};
    r->handler = next_handler(handler + 1, r->handlers, name);
    if (run_handler(r, handler, name, payload)) return;
  }
  finish(r);
}

static void emit(int64_t id, text name, reader payload) {
  request *r = new_request(id);
  int count = w.handler_count;
  int first = next_handler(0, count, name);
  if (first >= 0) {
    int second = next_handler(first + 1, count, name);
    if (second >= 0) {
      size_t size = (size_t)(payload.end - payload.at);
      r->handler = second;
      r->handlers = count;
      r->name_size = name.size;
      memcpy(extend(&r->event, name.size), name.data, name.size);
      memcpy(extend(&r->event, size), payload.at, size);
    }
    if (run_handler(r, first, name, payload)) return;
  }
  go_on(r);
}

static void fire(int64_t id, int64_t timer) {
  request *r = new_request(id);
  for (int i = 0; i < w.timer_count; i++) {
    if (w.timers[i].id != timer) continue;
    int ref = w.timers[i].ref;
    prepare(r, ref);
    if (!w.timers[i].repeats) {
      luaL_unref(w.L, LUA_REGISTRYINDEX, ref);
      w.timers[i] = w.timers[--w.timer_count];
    }
    if (resume(r, 0)) return;
    break;
  }
  finish(r);
}

static void reply(int64_t call, int ok, reader value) {
  request **at = &w.waiting;
  while (*at && (*at)->call != call) at = &(*at)->next;
  request *r = *at;
  if (!r) {
    broken();
    return;
  }
  *at = r->next;
  r->call = -1;
  lua_State *L = r->thread;
  int top = lua_gettop(L);
  lua_checkstack(L, 3);
  lua_pushboolean(L, ok);
  const char *error = push_value(L, &value, 0);
  if (error) {
    lua_settop(L, top);
    lua_pushboolean(L, 0);
    lua_pushstring(L, error);
  }
  if (!resume(r, 2)) go_on(r);
}

/* Functions of `host`. */

/* Begins the message that calls a function of the host. */
static int64_t begin_call(text module, text name, int arguments) {
  int64_t id = w.next_call++;
  extend(&w.out, 4);
  put_header(&w.out, T_LIST, 6);
  put_int(&w.out, CALL);
  put_int(&w.out, id);
  put_int(&w.out, w.running->id);
  put_bytes(&w.out, T_STRING, module.data, module.size);
  put_bytes(&w.out, T_STRING, name.data, name.size);
  put_header(&w.out, T_LIST, (size_t)arguments);
  return id;
}

/* Sends the arguments from an index of the stack to its top. Returns the id of
   the call, or -1 with the reason pushed. */
static int64_t send_call(lua_State *L, text module, text name, int from) {
  int top = lua_gettop(L);
  int64_t id = begin_call(module, name, top - from + 1);
  const char *error = NULL;
  for (int i = from; i <= top && !error; i++)
    error = put_value(L, i, 0, &w.out);
  if (!error && w.out.size > MAX_FRAME + 4) error = too_large;
  if (!error) {
    send();
    return id;
  }
  empty(&w.out);
  lua_checkstack(L, 1);
  lua_pushstring(L, error);
  return -1;
}

/* Calls a function of the host that answers at once, with what is on the stack
   from an index on. Pushes the answer, or the error if it returns 0. */
static int ask(lua_State *L, text module, text name, int from) {
  int64_t id = send_call(L, module, name, from);
  if (id < 0) return 0;
  int64_t since = now();
  set_alarm(0);
  for (;;) {
    reader in = receive(), whole = in;
    expect(&in, T_LIST);
    uint32_t count = take_count(&in, 1);
    if (count == 4 && take_int(&in) == REPLY && take_int(&in) == id) {
      set_alarm(w.alarm);
      int64_t back = now();
      w.away += back - since;
      /* The alarm and the host's watchdog begin anew with each message, so a
         loop of slow calls and prints is ended here. */
      if (w.running->spent + back - w.since - w.away > w.time) lb_stop(L);
      int ok = take_bool(&in);
      int top = lua_gettop(L);
      const char *error = push_value(L, &in, 0);
      if (!error) return ok;
      lua_settop(L, top);
      lua_pushstring(L, error);
      return 0;
    }
    keep_for_later(whole);
  }
}

static const text port = {"@", 1};

/* The rest of these functions goes on after `enforce` is off: what is made for
   the plugin here would else fail where nothing catches it. */
#define ENTER() \
  int enforce = w.host->enforce; \
  w.host->enforce = 0
#define RETURN(n) \
  do { \
    w.host->enforce = enforce; \
    return n; \
  } while (0)
#define RAISE() RETURN(lb_raise(L))

static int raise_usage(lua_State *L, const char *usage) {
  lua_pushstring(L, usage);
  return lb_raise(L);
}

/* A function of a module: upvalues are its module, its name, and whether it is
   async. */
static int call_module(lua_State *L) {
  text module, name;
  int async = lua_toboolean(L, lua_upvalueindex(3));
  if (async && !lb_can_wait(L))
    return raise_usage(L, "async host function called across a C boundary");
  module.data = lua_tolstring(L, lua_upvalueindex(1), &module.size);
  name.data = lua_tolstring(L, lua_upvalueindex(2), &name.size);
  ENTER();
  if (async) {
    int64_t id = send_call(L, module, name, 1);
    if (id < 0) RAISE();
    w.running->call = id;
    w.running->next = w.waiting;
    w.waiting = w.running;
    RETURN(lb_wait(L));
  }
  if (!ask(L, module, name, 1)) RAISE();
  RETURN(1);
}

static int host_on(lua_State *L) {
  static const text name = {"on", 2};
  size_t size;
  if (lua_gettop(L) != 2 || lua_type(L, 1) != LUA_TSTRING ||
      lua_type(L, 2) != LUA_TFUNCTION ||
      !is_utf8(lua_tolstring(L, 1, NULL), lua_rawlen(L, 1)))
    return raise_usage(L, "usage: host.on(event, function)");
  ENTER();
  lua_pushvalue(L, 1);
  if (!ask(L, port, name, 3)) RAISE();
  const char *pattern = lua_tolstring(L, 1, &size);
  int at = w.handler_count;
  if ((at & 15) == 0)
    w.handlers =
        more_memory(w.handlers, sizeof *w.handlers * (size_t)(at + 16));
  w.handlers[at].pattern = more_memory(NULL, size + 1);
  memcpy(w.handlers[at].pattern, pattern, size);
  w.handlers[at].size = size;
  w.handlers[at].is_name =
      !memchr(pattern, '*', size) && !memchr(pattern, '?', size);
  lua_pushvalue(L, 2);
  w.handlers[at].ref = luaL_ref(L, LUA_REGISTRYINDEX);
  w.handler_count++;
  RETURN(0);
}

/* `after` and `every`: the upvalue is whether it repeats. */
static int host_timer(lua_State *L) {
  static const text name = {"timer", 5};
  int repeats = lua_toboolean(L, lua_upvalueindex(1));
  if (lua_gettop(L) != 2 || lua_type(L, 1) != LUA_TNUMBER ||
      lua_type(L, 2) != LUA_TFUNCTION)
    return raise_usage(L, repeats ? "usage: host.every(seconds, function)"
                                  : "usage: host.after(seconds, function)");
  ENTER();
  int64_t id = w.next_timer++;
  lua_pushinteger(L, id);
  lua_pushvalue(L, 1);
  lua_pushboolean(L, repeats);
  if (!ask(L, port, name, 3)) RAISE();
  int at = w.timer_count;
  if ((at & 15) == 0)
    w.timers = more_memory(w.timers, sizeof *w.timers * (size_t)(at + 16));
  w.timers[at].id = id;
  w.timers[at].repeats = repeats;
  lua_pushvalue(L, 2);
  w.timers[at].ref = luaL_ref(L, LUA_REGISTRYINDEX);
  w.timer_count++;
  lua_pushinteger(L, id);
  RETURN(1);
}

static int host_cancel(lua_State *L) {
  static const text name = {"cancel", 6};
  if (!lua_isinteger(L, 1)) return raise_usage(L, "usage: host.cancel(id)");
  int64_t id = lua_tointeger(L, 1);
  for (int i = 0; i < w.timer_count; i++) {
    if (w.timers[i].id != id) continue;
    ENTER();
    luaL_unref(L, LUA_REGISTRYINDEX, w.timers[i].ref);
    w.timers[i] = w.timers[--w.timer_count];
    lua_settop(L, 1);
    if (!ask(L, port, name, 1)) RAISE();
    RETURN(0);
  }
  return 0;
}

/* What the prelude writes with. */
static int write_text(lua_State *L) {
  static const text name = {"print", 5};
  ENTER();
  lua_settop(L, 1);
  if (!ask(L, port, name, 1)) RAISE();
  RETURN(0);
}

/* What the prelude compiles with: a chunk, or a text that says why not. */
static int compile(lua_State *L) {
  text name;
  name.data = lua_tolstring(L, 1, &name.size); /* The prelude looked at it. */
  ENTER();
  reader sources = w.sources;
  expect(&sources, T_MAP);
  for (uint32_t n = take_count(&sources, 2); n > 0; n--) {
    text module = take_text(&sources), code = take_text(&sources);
    if (module.size != name.size ||
        memcmp(module.data, name.data, name.size) != 0)
      continue;
    size_t id_size = strlen(w.id);
    char *chunk = more_memory(NULL, id_size + name.size + 7);
    chunk[0] = '@';
    memcpy(chunk + 1, w.id, id_size);
    chunk[id_size + 1] = '/';
    for (size_t i = 0; i < name.size; i++)
      chunk[id_size + 2 + i] = name.data[i] == '.' ? '/' : name.data[i];
    strcpy(chunk + id_size + 2 + name.size, ".lua");
    luaL_loadbufferx(L, code.data, code.size, chunk, "t");
    free(chunk);
    RETURN(1);
  }
  lua_pushliteral(L, "module '");
  lua_pushvalue(L, 1);
  lua_pushliteral(L, "' not found");
  lua_concat(L, 3);
  RETURN(1);
}

/* The start. */

/* Adds the functions of one module to the table on top. */
static void add_functions(lua_State *L, text module, reader functions) {
  expect(&functions, T_MAP);
  for (uint32_t n = take_count(&functions, 2); n > 0; n--) {
    text name = take_text(&functions);
    int async = take_bool(&functions);
    lua_pushlstring(L, name.data, name.size);
    lua_pushlstring(L, module.data, module.size);
    lua_pushvalue(L, -2);
    lua_pushboolean(L, async);
    lua_pushcclosure(L, call_module, 3);
    lua_rawset(L, -3);
  }
}

/* Leaves the table `host`. */
static const char *push_host(lua_State *L, reader values, text id, text version,
                             reader modules) {
  const char *error = push_value(L, &values, 0);
  if (error) return error;
  if (!lua_istable(L, -1)) broken();
  lua_pushlstring(L, id.data, id.size);
  lua_setfield(L, -2, "id");
  lua_pushlstring(L, version.data, version.size);
  lua_setfield(L, -2, "version");
  lua_pushcfunction(L, host_on);
  lua_setfield(L, -2, "on");
  for (int repeats = 0; repeats < 2; repeats++) {
    lua_pushboolean(L, repeats);
    lua_pushcclosure(L, host_timer, 1);
    lua_setfield(L, -2, repeats ? "every" : "after");
  }
  lua_pushcfunction(L, host_cancel);
  lua_setfield(L, -2, "cancel");

  reader own = {NULL, NULL};
  expect(&modules, T_MAP);
  for (uint32_t n = take_count(&modules, 2); n > 0; n--) {
    text module = take_text(&modules);
    reader functions = modules;
    skip(&modules, 0);
    if (module.size == 0) {
      own = functions;
      continue;
    }
    lua_pushlstring(L, module.data, module.size);
    lua_newtable(L);
    add_functions(L, module, functions);
    lua_rawset(L, -3);
  }
  /* The last, so that no module takes the place of a function of `host`. */
  if (own.at) add_functions(L, (text){"", 0}, own);
  return NULL;
}

static void start(reader in) {
  request *r = new_request(0);
  if (w.start) broken();
  /* The sources in it are compiled as they are required. */
  size_t size = (size_t)(in.end - in.at);
  w.start = more_memory(NULL, size);
  memcpy(w.start, in.at, size);
  in.at = w.start;
  in.end = w.start + size;

  text id = {NULL, 0}, version = {NULL, 0};
  reader none = {NULL, NULL}, values = none, modules = none;
  int64_t wire = -1, memory = 0, milliseconds = 0;
  int confined = 0;
  expect(&in, T_MAP);
  for (uint32_t n = take_count(&in, 2); n > 0; n--) {
    text key = take_text(&in);
    reader value = in;
    skip(&in, 0);
    if (same(key, "wire"))
      wire = take_int(&value);
    else if (same(key, "requireSandbox"))
      confined = take_bool(&value);
    else if (same(key, "id"))
      id = take_text(&value);
    else if (same(key, "version"))
      version = take_text(&value);
    else if (same(key, "sources"))
      w.sources = value;
    else if (same(key, "values"))
      values = value;
    else if (same(key, "modules"))
      modules = value;
    else if (same(key, "memory"))
      memory = take_int(&value);
    else if (same(key, "instructions"))
      w.steps = take_int(&value);
    else if (same(key, "timeoutMilliseconds"))
      milliseconds = take_int(&value);
  }
  if (wire != WIRE_VERSION) {
    put_reason(r,
               "this worker was built with another version of lua_plugins_core "
               "than its host");
    finish(r);
    return;
  }
  if (!id.data || !version.data || !w.sources.at || !values.at || !modules.at)
    broken();
  if (confined && !w.sandboxed) {
    static const char error[] =
        "the OS sandbox is not available on this system";
    const char *reason = why_not_confined();
    char all[sizeof error + 1100];
    snprintf(all, sizeof all, "%s%s%s", error, *reason ? ": " : "", reason);
    put_reason(r, all);
    finish(r);
    return;
  }
  if (milliseconds < 0 || milliseconds > INT64_C(1000000000000)) broken();
  w.time = milliseconds * 1000000;
  /* The host kills a stuck worker first; this is for when the host is gone. */
  int64_t seconds = (milliseconds + 999) / 1000 + 1;
  w.alarm = seconds > 1000000 ? 1000000 : (int)seconds;
  set_alarm(w.alarm);

  w.id = more_memory(NULL, id.size + 1);
  memcpy(w.id, id.data, id.size);
  w.id[id.size] = 0;
  lua_State *L = w.L = lb_new(memory, NULL);
  if (!L) {
    put_reason(r, "cannot create a Lua state");
    finish(r);
    return;
  }
  w.host = lb_host_of(L);
  w.next_timer = 1;

  luaL_loadbufferx(L, lb_plugin_prelude(), strlen(lb_plugin_prelude()),
                   "@prelude", "t");
  lua_pushcfunction(L, compile);
  lua_pushcfunction(L, write_text);
  lua_call(L, 2, 0);

  const char *error = push_host(L, values, id, version, modules);
  if (error) {
    lua_settop(L, 0);
    put_reason(r, error);
    finish(r);
    return;
  }
  lua_setglobal(L, "host");
  static const char code[] = "require('main')";
  char *chunk = more_memory(NULL, id.size + 2);
  chunk[0] = '@';
  strcpy(chunk + 1, w.id);
  luaL_loadbufferx(L, code, sizeof code - 1, chunk, "t");
  free(chunk);
  int main = luaL_ref(L, LUA_REGISTRYINDEX);
  prepare(r, main);
  luaL_unref(L, LUA_REGISTRYINDEX, main);
  w.live = w.host->used;
  if (!resume(r, 0)) finish(r);
}

static void handle(reader in) {
  expect(&in, T_LIST);
  uint32_t count = take_count(&in, 1);
  int64_t kind = take_int(&in);
  if (kind == START && count == 2) {
    start(in);
  } else if (!w.L) {
    broken();
  } else if (kind == EMIT && count == 4) {
    int64_t id = take_int(&in);
    text name = take_text(&in);
    emit(id, name, in);
  } else if (kind == REPLY && count == 4) {
    int64_t call = take_int(&in);
    int ok = take_bool(&in);
    reply(call, ok, in);
  } else if (kind == FIRE && count == 3) {
    int64_t id = take_int(&in);
    fire(id, take_int(&in));
  } else {
    broken();
  }
}

/* Reads the rules of the time zone, which the sandbox does not let. */
static void open_zone(void) {
#if defined(_WIN32)
  _tzset();
#else
  /* With a name for them the library does not look again for a newer file. */
  setenv("TZ", ":/etc/localtime", 0);
  tzset();
#endif
}

int main(void) {
  open_zone();
  w.sandboxed = confine();
#if defined(_WIN32)
  _setmode(0, _O_BINARY);
  _setmode(1, _O_BINARY);
#endif
  for (;;) {
    message *queued = w.queue;
    reader in;
    if (queued) {
      w.queue = queued->next;
      if (!w.queue) w.queue_end = NULL;
      in.at = queued->data;
      in.end = queued->data + queued->size;
    } else {
      in = receive();
    }
    set_alarm(w.alarm);
    handle(in);
    set_alarm(0);
    free(queued);
  }
}
