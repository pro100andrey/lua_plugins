import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';

/// Build the worker first:
/// dart build cli --target bin/plugin_worker.dart -o build/worker
///
/// With --watch the program keeps running and reloads edited plugins.
Future<void> main(List<String> args) async {
  // An application would ask the user here.
  const approved = {'storage', 'http:api.open-meteo.com'};

  final host = PluginHost(
    worker: const PluginWorker('build/worker/bundle/bin/plugin_worker'),
    modules: [
      jsonModule(),
      httpModule(),
      storageModule('build/example_storage'),
    ],
    approve: (plugin, permission) {
      final isApproved = approved.contains(permission);
      if (!isApproved) print('denied "$permission" to ${plugin.id}');
      return isApproved;
    },
    onError: (plugin, event, error) => print(
      '  [${plugin.manifest.id}] '
      '${error is LuaException ? error.message : error}',
    ),
  );

  final watch = args.contains('--watch');
  final directory = Directory.fromUri(Platform.script.resolve('plugins/'));
  for (final entry in directory.listSync().whereType<Directory>()) {
    await host.loadDirectory(entry.path, watch: watch);
  }

  for (final text in ['hi', '!weather Berlin', '!weather Atlantis']) {
    print('> $text');
    print('  ${await host.emit('message', {'user': 'ann', 'text': text})}');
  }
  for (final name in [
    'endless loop',
    'stuck in C',
    'steal cloud keys',
    'fill the disk',
    'flood',
  ]) {
    print('attack: $name');
    await host.emit('attack', name);
  }
  if (!watch) host.dispose();
}
