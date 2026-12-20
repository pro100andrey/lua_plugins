import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';

/// Build the worker first:
/// dart build cli --target bin/plugin_worker.dart -o build/worker
///
/// With --watch the program keeps running and reloads edited plugins.
Future<void> main(List<String> args) async {
  final host = PluginHost(
    worker: const PluginWorker('build/worker/bundle/bin/plugin_worker'),
    limits: const PluginLimits(timeout: Duration(seconds: 2)),
    modules: [
      HostModule('storage', permission: 'storage', (plugin) {
        final data = <Object?, Object?>{};
        return {
          'get': (args) => data[args[0]],
          'set': (args) {
            data[args[0]] = args[1];
            return null;
          },
        };
      }),
      HostModule(
        'http',
        permission: 'network',
        (plugin) => {
          'weather': (args) async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            if (args[0] == 'Atlantis') throw 'city not found';
            return {'temp': 21};
          },
        },
      ),
    ],
    approve: (plugin, permission) =>
        {'storage', 'network'}.contains(permission),
  );

  final watch = args.contains('--watch');
  final directory = Directory.fromUri(Platform.script.resolve('plugins/'));
  for (final entry in directory.listSync().whereType<Directory>()) {
    await host.loadDirectory(entry.path, watch: watch);
  }

  for (final text in ['hi', '!weather Berlin', '!weather Atlantis']) {
    print('> $text');
    print(await host.emit('message', {'user': 'ann', 'text': text}));
  }
  if (!watch) host.dispose();
}
