import 'package:lua_plugins_core/lua_plugins_core.dart';

/// Build the worker in packages/lua_plugins first:
/// dart build cli --target bin/plugin_worker.dart -o build/worker
Future<void> main() async {
  final plugin = await WorkerPlugin.start(
    const PluginWorker('../lua_plugins/build/worker/bundle/bin/plugin_worker'),
    PluginSource(PluginManifest(id: 'greeter', version: '1.0.0'), {
      'main': """
        host.on("hello", function(who)
          print("asked by " .. who)
          return host.app.greeting() .. ", " .. who
        end)
      """,
    }),
    _Port(),
    modules: {
      'app': {'greeting': BoundFunction((asked, args) => 'hi', isAsync: false)},
    },
  );
  final result = await plugin.emit('hello', 'world');
  print(result.value);
  plugin.dispose();
}

/// An application keeps the patterns, and runs the timers.
class _Port implements PluginPort {
  @override
  void print(String text) => _show('[greeter] $text');

  @override
  void subscribe(String pattern) => _show('listens for $pattern');

  @override
  void startTimer(int id, num seconds, {required bool repeats}) =>
      throw 'there are no timers here';

  @override
  void stopTimer(int id) {}
}

void _show(String text) => print(text);
