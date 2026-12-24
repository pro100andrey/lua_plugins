/// A program that is its own plugin worker, as `termi plugin-worker` would be.
///
/// `plugin-worker` runs as one; with nothing it starts itself as the worker of
/// one plugin and prints what the plugin answers.
library;

import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';

Future<void> main(List<String> args) async {
  // Before anything else: what the program opens stays within reach.
  if (args.firstOrNull == 'plugin-worker') return runPluginWorker();

  final host = PluginHost(
    modules: [storageModule(args.elementAtOrNull(1) ?? '.')],
    worker: args.firstOrNull == 'in-process'
        ? null
        : PluginWorker(
            Platform.resolvedExecutable,
            arguments: const ['plugin-worker'],
          ),
    onError: (_, _, e) => stdout.writeln(e),
  );
  try {
    await host.load(
      PluginSource(PluginManifest(id: 'p', version: '1'), {
        'main': 'host.on("e", function() return "answered" end)',
      }),
    );
    stdout.writeln((await host.emit('e'))['p']);
  } on LuaException catch (e) {
    stdout.writeln(e.message);
  }
  host.dispose();
}
