/// Tries what a hijacked worker would try and prints what worked.
///
/// Arguments: `free` or `sandboxed`, a directory with the file `secret`, a
/// listening TCP port, the id of a process that may be signalled.
library;

import 'dart:io';

import 'package:lua_plugins/src/bindings.dart';

Future<void> main(List<String> args) async {
  final [mode, directory, port, victim] = args;
  // The sandbox must come first, as in the worker. Pipes and sockets that Dart
  // opened earlier would make its event loop spin.
  if (mode == 'sandboxed' && lb_sandbox() == 0) {
    print('no sandbox');
    return;
  }

  final attempts = <String, Future<void> Function()>{
    'read': () async => File('$directory/secret').readAsStringSync(),
    'write': () async => File('$directory/new').writeAsStringSync('x'),
    'list': () async => Directory(directory).listSync(),
    'connect': () async => (await Socket.connect(
      InternetAddress.loopbackIPv4,
      int.parse(port),
      timeout: const Duration(seconds: 5),
    )).destroy(),
    'run': () async => Process.runSync(
      Platform.isWindows
          ? r'C:\Windows\System32\whoami.exe'
          : Platform.isMacOS
          ? '/usr/bin/true'
          : '/bin/true',
      const [],
    ),
    if (!Platform.isWindows)
      'signal': () async {
        if (!Process.killPid(int.parse(victim), ProcessSignal.sigcont)) {
          throw 'refused';
        }
      },
  };
  final worked = <String>[];
  for (final MapEntry(key: name, value: attempt) in attempts.entries) {
    try {
      await attempt();
      worked.add(name);
    } catch (_) {}
  }
  print('worked: ${worked.join(' ')}');
}
