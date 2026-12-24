/// A program that runs a plugin in its own process.
library;

import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';

Future<void> main() async {
  final host = PluginHost(
    modules: [storageModule('.')],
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
