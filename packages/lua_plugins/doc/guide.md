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
no events never wakes, and a plugin asleep has neither a process nor a timer. A tick that comes before the last one
has ended is left out.

## Reload

- `host.reload(id, source)`, or `loadDirectory(..., watch: true)`.
- If the new version does not load, the old one goes on.
- Handlers under way end in the old version; its timers are taken off.
- Lua variables are lost. The storage and the counts of the rate limits stay.
- `approve` is asked anew: a new version may want more.
- A plugin that was disabled for its crashes is enabled.

`Plugin` has `state` (`awake`, `asleep`, `crashed`, `disabled`), `isIdle`,
`subscriptions`, and `handles(event)`.

## A worker inside your own program

The worker may be the application itself, started with an argument:

```dart
PluginWorker(Platform.resolvedExecutable, arguments: ['plugin-worker'])

Future<void> main(List<String> args) async {
  // Before all else: what is open by now stays within reach of the sandbox.
  if (args.firstOrNull == 'plugin-worker') return runPluginWorker();
  // ...
}
```

The sandbox is the same, the memory is not. Measured on Linux x64 with Dart
3.14.1, against an application with a snapshot of 9.1 MB; that of the worker
alone has 1.0 MB:

| Idle, proportional set size | A program apart | The application |
| --- | --- | --- |
| one worker | 5.9 MB | 13.5 MB |
| ten workers, each | 2.2 MB | 6.5 MB |
| private memory of one more | 1.7 MB | 5.7 MB |
| from start to ready | 4.2 ms | 6.5 ms |

Both starts were measured through the same `sh`; without it a worker apart is
ready in 3.4 to 3.9 ms. So a program apart is the better choice.

## A host with no build hook

`lua_plugins_core` is the side of the host without the engine, a package of its
own. A program that depends on it alone is built with `dart compile exe`; only
the worker takes `dart build cli`. It has no `PluginHost`: its
[README](https://github.com/pro100andrey/lua_plugins/tree/main/packages/lua_plugins_core)
says what is left to you.

## Without the native library

If the library is not beside the program, `luaAvailable` is `false`,
`LuaRuntime` and loading a plugin throw a `LuaException` that says why, and a
worker writes it to stderr. Manifests, permissions, and modules still work. A
host whose worker is a program apart needs no library of its own.

`DART_VM_FLAGS` has no effect on programs of `dart build cli`, so the heap of a
worker cannot be set from outside.

## How it is made

| File | Role |
| --- | --- |
| `native/lua_bridge.c` | errors, limits, suspended calls |
| `native/worker.c` | the sandboxes, input and output and the alarm of a worker |
| `lib/src/lua_runtime.dart` | values, calls both ways, futures, coroutines |
| `lib/src/local_plugin.dart` | a copy of a plugin in this process |
| `lib/src/worker_main.dart` | a copy in another process, the side of the worker |
| `../lua_plugins_core/lib/src/worker_plugin.dart` | the same, the side of the host |
| `../lua_plugins_core/lib/src/wire.dart` | the messages |
| `../lua_plugins_core/lib/src/plugin_instance.dart` | what every copy has, `PluginPort`, limits |
| `lib/src/plugin_host.dart` | permissions, events, timers, sleep, crashes, reload |
| `lib/src/glob.dart` | globs on event names |
| `lib/src/host_module.dart`, `rate_limit.dart` | what modules are made of |
| `lib/src/api/` | the modules `http`, `storage`, `json` |
| `third_party/lua/` | Lua 5.4.9 as released, without its programs and the libraries for files, programs, and native modules |

- The bridge is in C because `lua_error` is a `longjmp`, which must not pass
  through frames of Dart.
- Each call from Dart runs in a coroutine of its own. When a function of the
  host returns a `Future`, the coroutine is suspended and goes on when that
  completes.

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
