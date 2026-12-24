# lua_plugins

Plugins in Lua 5.4 for Dart programs, those of strangers included. Each plugin
runs in a sandboxed process of its own, does only what the application allows
it, and cannot take the application down with it.

- **Plain Lua.** A Dart function that returns a `Future` is an ordinary call in
  Lua: no callbacks, no promises.
- **Permissions and limits.** The application approves each permission; memory,
  instructions, time, timers, and calls are bounded.
- **Little cost.** An event there and back takes about 25 µs, a plugin starts in
  about 4 ms (Linux x64), and one that sleeps has no process at all.
- **Reload on edit.** A new version that does not load leaves the old one
  running.

> **State of the package.** Early: the API may change before 1.0. It is tested on
> Linux x64 and arm64, Windows 11 x64, and macOS 26 on Apple silicon. On other
> systems allow no plugins of strangers until `dart test` has passed there. On
> many installations of Windows [workers do not start yet][windows]. Flutter has
> not been tried.

[windows]: doc/security.md#windows-that-hides-the-path-of-a-program

## A plugin

A directory with `plugin.json`, `main.lua`, and any other modules:

```json
{
  "id": "greeter",
  "version": "1.0.0",
  "permissions": ["storage", "http:api.example.com"]
}
```

```lua
local format = require("lib.format") -- lib/format.lua of the plugin

host.on("message", function(msg)
  -- A Future in Dart, an ordinary call here.
  local response = host.http.get("https://api.example.com/weather")
  local weather = host.json.decode(response.body)
  host.storage.set("last", weather.temp)
  return { reply = format.temperature(weather.temp) }
end)

host.on("file.*", function(file, event) end) -- a name or a glob

local timer = host.every(60, function() end) -- no sleep while it stands
host.on("stop", function() host.cancel(timer) end)
host.on("sleep", function() end) -- the last words before the process ends
```

`id` has from 1 to 64 of `a-z 0-9 _ -` and begins with a letter. Fields that the
engine does not know are handed to the application in `manifest.fields`.

## The application

```sh
dart pub add lua_plugins
```

A plugin runs in a worker, a small program of your package,
`bin/plugin_worker.dart`:

```dart
import 'package:lua_plugins/lua_plugins.dart';

Future<void> main() => runPluginWorker();
```

```sh
dart build cli --target bin/plugin_worker.dart -o build/worker
```

Then the host:

```dart
final host = PluginHost(
  worker: const PluginWorker('build/worker/bundle/bin/plugin_worker'),
  modules: [jsonModule(), httpModule(), storageModule('data/plugins')],
  approve: (plugin, permission) => approved(plugin.id, permission),
  onFailed: (plugin, reason) => tellUser(plugin.manifest.id, reason),
);
await host.loadDirectory('plugins/greeter', watch: true);
final replies = await host.emit('message', {'text': 'Berlin'});
```

`approve` is asked for each permission of the manifest and answers at once, so
the decisions of the user are to be had beforehand. Without it nothing is
granted.

Without `worker` plugins run in the process of the application. That is faster
and fit only for code you trust: such a plugin can hang the application.

| Call | What it does |
| --- | --- |
| `load(source, start: false)` | registers a plugin asleep, with no process |
| `emit(event, payload)` | to all that are not asleep and listen; answers by `id` |
| `emitTo(id, event, payload:, asked:)` | to one, waking it; an `EmitResult` |
| `post(event, payload:, to:)` | the same with nobody waiting; errors go to `onError` |
| `sleep(id)` | runs the `sleep` handlers and ends the process; `false` if busy |
| `reload(id, source)`, `unload(id)`, `dispose()` | |

`LuaRuntime` runs Lua alone, without a `PluginHost`.

### Building

Lua is compiled from its source by a build hook, so a C compiler is needed:
clang or gcc on Linux, Xcode on macOS, Visual Studio on Windows. Programs with
build hooks are built with `dart build cli`; `dart compile exe` refuses them.
The result is `bundle/bin/<name>` and `bundle/lib/`, which go together. If your
own program cannot have a build hook, see
[lua_plugins_core](https://pub.dev/packages/lua_plugins_core).

## What a plugin finds

A refusal is an ordinary Lua error and may be caught with `pcall`.

| Function | Permission |
| --- | --- |
| `host.on(event, handler)` | as `allowEvent` of the application says |
| `host.after(seconds, fn)`, `host.every(seconds, fn)`, `host.cancel(id)` | none |
| `host.id`, `host.version`, `print`, `require`, what `PluginHost.values` has | none |
| `host.json.encode(value)`, `host.json.decode(text)` | none |
| `host.storage.get(key)`, `.set(key, value)`, `.keys(prefix)`, `.usage()` | `storage` |
| `host.http.get(url, headers)`, `.request{method, url, headers, body}` | `http:<host>` |

A module of your own:

```dart
HostModule(
  'chat', // host.chat.send; the name '' is for functions of host itself
  permission: 'chat',
  rateLimit: const RateLimit(5, perSecond: 0.5),
  (plugin) {
    plugin.onEnd(() => chat.forget(plugin.id)); // sleep, crash, unload
    return {
      'send': (args) async {
        final text = args.firstOrNull;
        if (text is! String || text.length > 1000) throw 'invalid message';
        await chat.send(text, from: plugin.id);
        return null;
      },
    };
  },
)
```

Check the types and the sizes of the arguments: the functions of the host are
the border of trust.

## Limits

All of them are set with `PluginLimits`, `HttpLimits`, and the arguments of
`storageModule`.

| `PluginLimits` | Default |
| --- | --- |
| `memory` | 16 MiB of Lua memory |
| `instructions` | 10 million for a call of a handler |
| `timeout` | 10 s that a handler runs, without the time of host functions |
| `sleepTimeout` | 2 s for `sleep`, host functions included |
| `handlers` | 64 events and timers at once; more get an error |
| `timers` | 16, from 1 second to 30 days each |
| `subscriptions` | 256 calls of `host.on` |
| `crashes`, `crashWindow` | 3 crashes in 10 minutes disable the plugin |

| | `http` | `storage` |
| --- | --- | --- |
| Calls | 20 at once, then 2 a second | 200 at once, then 50 a second |
| Size | request 256 KiB, response 1 MiB decompressed | 1 MiB for a plugin |
| Time | 5 seconds for a request | |

## More

- [Guide](doc/guide.md): handlers and coroutines, sleep, reload, values, the
  worker inside your own program, how the package is made.
- [Security](doc/security.md): what stops what, the sandboxes, and what is left
  to the application.
- `example/`: a host with a plugin that works and one that attacks it.

Issues and changes are welcome at
[github.com/pro100andrey/lua_plugins](https://github.com/pro100andrey/lua_plugins).
The package is under the MIT licence; so is Lua, whose source it carries.
