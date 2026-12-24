# Guide

## Handlers

- A handler that waits for a function of the host does not hold up others.
- The coroutines of a plugin may wait too (`coroutine.wrap`, `resume`): the call
  passes through them. While a coroutine waits, `status` answers `normal`, and
  `resume` and `close` from another handler are refused.
- Nothing can wait inside the callbacks of `gsub` and `sort`, or below
  `callSync`: C code cannot be suspended there. Functions that are not async
  work.
- The handlers of one event in one plugin run one after another.
- `timeout` counts the time a handler runs, not the time it waits: how long to
  wait for a person is for the application to say. A worker that stays busy
  longer than that without an answer, as inside a C function, is killed.

## Functions of the host

- They are made anew for each running copy of a plugin. State that has to
  outlive sleep and reload belongs outside, by `plugin.id`.
- A function that returns a `Future` has to be declared `async`, or have the
  type `Future<Object?>`: a worker has to know beforehand.
- `HostModule.asking` gives its functions `(asked, args)`, where `asked` is what
  the application sent the event with: `emitTo(..., asked: client)`. It is
  `null` for timers and `emit`. So a function that asks a person something knows
  whom.
- `plugin.scopes('run')` gives what was granted as `run:<...>`.

## What of Lua is there

`string`, `table`, `math`, `utf8`, `coroutine`, and the basic functions but
`load`, `loadfile`, `dofile`, and `collectgarbage`. Of `os` there are `time`,
`date`, `clock`, and `difftime`. There is no `io`, no `debug`, no `package`:
`require` finds the modules of the plugin alone. A metatable cannot have `__gc`.

## Values

- A table with the keys `1..n` becomes a `List`; any other a `Map`, the empty
  one too.
- A string that is not UTF-8 becomes a `Uint8List`.
- Tables are copied. A table within itself, or deeper than 64 levels, is an
  error.
- A Lua function cannot be passed from a worker to a function of the host, only
  to `host.on`, `host.after`, and `host.every`.

## Storage

`host.storage` keeps what JSON can hold; strings that are not UTF-8 and tables
with number keys other than `1..n` are refused. The file is
`plugin-<id>.json`, or what `file: (id) => ...` gives. It is written at most
each half a second, and always when a running copy ends. If the application
crashes, the changes of the last half a second are lost.

## Sleep

`onIdle` tells that a plugin has no handler under way and no timer. How long to
wait before `sleep(id)` is for the application, which knows what else is open.
An event that comes while the `sleep` handlers run calls the sleep off; there is
no gap in between for it to be lost in. The Lua variables of a plugin do not
outlive its sleep.

A plugin with a timer standing is not idle and is not put to sleep: one that
wants to sleep cancels its `every`. Timers are kept by the host: a worker with
no events never wakes, and a plugin asleep has neither a process nor a timer. A
tick that comes before the last one has ended is left out.

## Reload

- `host.reload(id, source)`, or `loadDirectory(..., watch: true)`.
- If the new version does not load, the old one goes on.
- Handlers under way end in the old version; its timers are taken off.
- Lua variables are lost. The storage and the counts of the rate limits stay.
- `approve` is asked anew: a new version may want more.
- A plugin that was disabled for its crashes is enabled.

`Plugin` has `state` (`awake`, `asleep`, `crashed`, `disabled`), `isIdle`,
`subscriptions`, and `handles(event)`.

## The worker

`dart run lua_plugins:build_worker <file>` compiles it for the system it runs
on. It is one file of 0.4 MB that needs nothing beside it: C, Lua, and the
sandbox, with no Dart. Ship it with your program, for example in the same
directory:

```dart
PluginWorker('${File(Platform.resolvedExecutable).parent.path}/plugin_worker')
```

Build it anew with each version of `lua_plugins`: a worker that speaks another
version of the protocol than its host says so and does not start.

What a plugin costs, measured on Linux x64 with `benchmark/worker_bench.dart`:

| | |
| --- | --- |
| from start to ready | 1.2 ms |
| an event there and back | 16 µs |
| the same with a call to a function of the host | 30 µs |
| a table of 200 rows with 6 fields, there or back | 0.13 to 0.16 ms |
| memory of its own, idle | 0.15 MB |
| memory with its part of what it shares, one worker | 0.6 MB |
| the same, each of twenty workers | 0.2 MB |

`PluginInstance.memoryUsed` says how much Lua memory a plugin held when it last
ran. A worker that has nothing to do for a second collects its garbage and gives
the memory back to the system (Linux, macOS).

## A host with no build hook

`lua_plugins_core` is the side of the host without the engine, a package of its
own. A program that depends on it alone is built with `dart compile exe`, and
`lua_plugins` is a dev dependency that builds the worker. It has no
`PluginHost`: its
[README](https://github.com/pro100andrey/lua_plugins/tree/main/packages/lua_plugins_core)
says what is left to you.

## Without the native library

The library is for plugins in the process of the application, and for
`LuaRuntime`. If it is not beside the program, `luaAvailable` is `false`, and
both throw a `LuaException` that says why. Manifests, permissions, modules, and
workers go on working.

## How it is made

| File | Role |
| --- | --- |
| `native/lua_bridge.c` | the state of Lua for both: its libraries, memory, coroutines, `require` |
| `native/lvm_counted.c` | the interpreter of Lua, counting its steps |
| `native/worker.c` | the program that runs one plugin: messages, handlers, timers, calls |
| `native/sandbox.c` | the sandboxes, and the alarm that ends a stuck worker |
| `lib/src/native_build.dart` | how the library and the worker are compiled |
| `lib/src/lua_runtime.dart` | Lua in this process: values, calls both ways, futures |
| `lib/src/local_plugin.dart` | a copy of a plugin in this process |
| `../lua_plugins_core/lib/src/worker_plugin.dart` | a copy in a worker, the side of the host |
| `../lua_plugins_core/lib/src/wire.dart` | the messages |
| `../lua_plugins_core/lib/src/plugin_instance.dart` | what every copy has, `PluginPort`, limits |
| `lib/src/plugin_host.dart` | permissions, events, timers, sleep, crashes, reload |
| `lib/src/glob.dart` | globs on event names |
| `lib/src/host_module.dart`, `rate_limit.dart` | what modules are made of |
| `lib/src/api/` | the modules `http`, `storage`, `json` |
| `third_party/lua/` | Lua 5.4.9 as released, without its programs and the libraries for files and native modules |

- The bridge is in C because `lua_error` is a `longjmp`, which must not pass
  through frames of Dart.
- Each call from Dart runs in a coroutine of its own. When a function of the
  host returns a `Future`, the coroutine is suspended and goes on when that
  completes.
- What runs in this process and what runs in a worker is two programs, in Dart
  and in C, that have to act the same. `test/parity_test.dart` runs the same Lua
  in both and compares; add to it with any change of either.
- A hook of Lua that counts instructions makes code up to 2.7 times slower, so
  steps are counted where the interpreter jumps and enters a function. `lvm.c`
  itself is not changed.

## Working on the package

In the root of the repository:

```sh
dart run tool/xtask.dart quick     # format and analysis, before a commit
dart run tool/xtask.dart check     # the same and all tests, as on GitHub
dart run tool/xtask.dart example   # one of the plugins breaks on purpose
dart run tool/xtask.dart --list    # the rest
```

`dart run example/main.dart --watch` in `packages/lua_plugins` reloads plugins as
their files are edited.

This takes Dart 3.12; programs that use the package need 3.10. Run one command
at a time: they share the files of the build. The test files go one after
another for the same reason (`dart_test.yaml`).
