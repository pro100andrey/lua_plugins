import 'package:lua_plugins/lua_plugins.dart';

Future<void> main() async {
  final lua = LuaRuntime(instructionLimit: 1 << 40);
  lua.setGlobal('add', (List<Object?> a) => (a[0] as int) + (a[1] as int));
  final noop = lua.compile('return 1');
  final table = {
    'user': 'ann',
    'text': 'hello',
    'tags': [1, 2, 3],
  };
  final echo = lua.compile('return ...');
  final hostCalls = lua.compile(
    'local s = 0 for i = 1, 100000 do s = add(s, i) end return s',
  );
  final loop = lua.compile('local s = 0 for i = 1, 1e7 do s = s + i end');

  void measure(String name, int operations, void Function() body) {
    body(); // warm-up
    final watch = Stopwatch()..start();
    body();
    final ns = watch.elapsedMicroseconds * 1000 / operations;
    print('${name.padRight(28)} ${ns.toStringAsFixed(1)} ns');
  }

  measure('Dart to Lua call', 100000, () {
    for (var i = 0; i < 100000; i++) {
      noop.callSync();
    }
  });
  measure('same, small table both ways', 100000, () {
    for (var i = 0; i < 100000; i++) {
      echo.callSync([table]);
    }
  });
  measure('Lua to Dart call', 100000, () => hostCalls.callSync());
  measure('Lua loop iteration', 10000000, () => loop.callSync());
  lua.dispose();

  final source = PluginSource(PluginManifest(id: 'bench', version: '1'), {
    'main': 'host.on("e", function(x) return host.util.get(x) end)',
  });
  for (final worker in [
    null,
    const PluginWorker('build/worker/bundle/bin/plugin_worker'),
  ]) {
    final host = PluginHost(
      worker: worker,
      modules: [
        HostModule('util', (_) => {'get': (args) => args[0]}),
      ],
    );
    final load = Stopwatch()..start();
    await host.load(source);
    load.stop();
    for (var i = 0; i < 2000; i++) {
      await host.emit('e', table);
    }
    final emit = Stopwatch()..start();
    for (var i = 0; i < 10000; i++) {
      await host.emit('e', table);
    }
    print(
      '${worker == null ? 'in-process' : 'worker'}: '
      'load ${load.elapsedMicroseconds / 1000} ms, '
      'event with a host call ${emit.elapsedMicroseconds / 10000} us',
    );
    host.dispose();
  }
}
