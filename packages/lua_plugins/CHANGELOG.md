# Changelog

## 0.2.0

- **Breaking:** the worker is a program in C, built with
  `dart run lua_plugins:build_worker <file>`. `runPluginWorker` is gone, and so
  is the program of Dart that called it. Measured on Linux x64 before and after:
  memory of its own 1.8 MB idle and 4.5 MB after 1000 events, now 0.2 MB for
  both; start 3.4 ms, now 1.2 ms; a table of 200 rows 0.35 ms, now 0.13 ms; on
  disk 7.4 MB, now 0.4 MB.
- On Windows workers start in 0.06 s where they took 0.2 s and more, start also
  for a host with no desktop, as over ssh, and on a system that hides the path of
  a program from the sandbox.
- On Linux the sandbox allows 19 system calls, where it allowed 49 for the sake
  of Dart.
- Code runs faster, up to 2.7 times where it does little but count: the limit of
  instructions is held by the interpreter and no more by a hook. It is reckoned
  at jumps and calls, so the number is about what it was, not the same.
- Closed ways for a plugin to get round its limits or to harm the host, all of
  them open in 0.1.0:
  - The handler of `xpcall` ran with no limit of instructions after that limit
    was spent, and so did `__close` in a coroutine that it ended.
  - A loop of slow calls with a `print` between them was not held to
    `limits.timeout`.
  - `coroutine.resume` with the memory full could end the process: in a worker
    that of the plugin, else that of the application.
  - A table with keys chosen for it took the host seconds or hours to read.
- `os.time`, `os.date`, `os.clock`, and `os.difftime`.
- `memoryUsed` of a running plugin.
- `?` in the name of an event is one character also beyond the first 65536.
- The side of the host is a package of its own, `lua_plugins_core`, with no
  native code: a program that depends on it alone is built with
  `dart compile exe`, and a Flutter application carries no Lua. `lua_plugins`
  exports what it did.
- A worker that speaks another version of the protocol than its host says so and
  does not start.

## 0.1.0

First release.

- Lua 5.4.9, built from its source by a build hook.
- `PluginHost` loads plugins from a directory, delivers events to them, and
  reloads them as their files change. A failure in one plugin does not affect
  the others.
- With `PluginWorker` each plugin runs in a process of its own, confined with
  seccomp on Linux, an AppContainer on Windows, and Seatbelt on macOS. Tested on
  Linux x64 and arm64, Windows 11 x64, and macOS 26 on Apple silicon.
- Permissions that the application approves, limits of memory, instructions,
  time, timers, and handlers, and a limit of calls for each module.
- Timers, globs on event names, and sleep: a plugin with nothing to do has no
  process.
- The modules `http`, `storage`, and `json`, and `HostModule` for your own.
- `LuaRuntime` runs Lua without the rest.
