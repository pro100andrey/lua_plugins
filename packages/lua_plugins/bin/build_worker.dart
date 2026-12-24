/// Builds the program that runs a plugin.
library;

import 'dart:io';

import 'package:lua_plugins/src/native_build.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1 || args.single.startsWith('-')) {
    stderr.writeln(
      'usage: dart run lua_plugins:build_worker <file>\n\n'
      'Compiles the program that runs a plugin, for this system, and writes it '
      'to the file. Needs a C compiler.',
    );
    exitCode = 64;
    return;
  }
  final file = args.single;
  await buildWorker(
    Platform.isWindows && !file.endsWith('.exe') ? '$file.exe' : file,
  );
}
