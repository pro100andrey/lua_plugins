# Changelog

## 0.2.0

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
