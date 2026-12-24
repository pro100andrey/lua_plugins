# lua_plugins_core

The side of the host of [lua_plugins](https://pub.dev/packages/lua_plugins):
starts a plugin in a sandboxed worker process and speaks to it. It has no native
code, so a program that depends on it is built with `dart compile exe`, and a
Flutter application carries no Lua.

Most programs want `lua_plugins`, whose `PluginHost` also has permissions,
timers, sleep, restarts, and modules. Take this package if you drive workers
yourself, or if your program is not to have a build hook among its dependencies.

```sh
dart pub add lua_plugins_core dev:lua_plugins
```

The worker is a program apart, `tool/plugin_worker.dart`:

```dart
import 'package:lua_plugins/lua_plugins.dart';

Future<void> main() => runPluginWorker();
```

```sh
dart build cli --target tool/plugin_worker.dart --root-package lua_plugins \
  -o build/worker
```

A C compiler is needed for that, and for nothing else. Then:

```dart
final plugin = await WorkerPlugin.start(
  const PluginWorker('build/worker/bundle/bin/plugin_worker'),
  await PluginSource.read('plugins/greeter'),
  port, // told of print, host.on, host.after, host.every and host.cancel
  modules: {
    'app': {
      'name': BoundFunction((asked, args) => 'example', isAsync: false),
    },
  },
);
final result = await plugin.emit('message', {'text': 'hello'});
print('${result.value} ${result.errors}');
plugin.dispose();
```

The limits of memory, instructions, and time are held here and in the worker.
The timers, the number of handlers, and what happens after `crashed` are yours.

Keep both packages at the same version. A worker that speaks another version of
the protocol than its host says so and does not start.

What the sandbox gives and where it does not work is in
[security.md](https://github.com/pro100andrey/lua_plugins/blob/main/packages/lua_plugins/doc/security.md).
