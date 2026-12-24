# Changelog

## 0.2.0

First release, with the number of the `lua_plugins` it was taken from.

- `WorkerPlugin` runs a plugin in a worker process: starts it, delivers events
  and timers, answers its calls, and ends it when it breaks the protocol or a
  limit.
- `PluginManifest` and `PluginSource` read the folder of a plugin.
