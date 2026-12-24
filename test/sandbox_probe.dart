/// Tries what a hijacked worker would try and prints what worked.
///
/// Arguments: `free` or `sandboxed`, a directory with the file `secret`, a
/// listening TCP port, the id of a process that may be signalled, and on Linux
/// the id of one that may be killed. Descriptor 7 may be open on a file, but on
/// Windows.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:lua_plugins/src/bindings.dart';

typedef _Syscall = int Function(int, int, int, int, int, int, int);

Future<void> main(List<String> args) async {
  final [mode, directory, port, victim, ...rest] = args;
  // Looked up and allocated before the sandbox: the attempts alone are tried.
  final linux = Platform.isLinux ? _Linux() : null;
  final mac = Platform.isMacOS ? _Mac() : null;
  // The sandbox must come first, as in the worker. Pipes and sockets that Dart
  // opened earlier would make its event loop spin.
  if (mode == 'sandboxed' && lb_sandbox() == 0) {
    print('no sandbox: ${lb_sandbox_reason().cast<Utf8>().toDartString()}');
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
    ...?linux?.attempts(int.parse(victim), int.parse(rest.single)),
    ...?mac?.attempts(),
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

class _Mac {
  final Pointer<Uint8> _memory = calloc<Uint8>(128);
  final int Function(int, Pointer<Uint8>, int) _read = DynamicLibrary.process()
      .lookup<NativeFunction<Long Function(Int, Pointer<Uint8>, Size)>>('read')
      .asFunction();
  final int Function(int, int, int) _socket = DynamicLibrary.process()
      .lookup<NativeFunction<Int Function(Int, Int, Int)>>('socket')
      .asFunction();
  final int Function(int, Pointer<Uint8>, int) _connect =
      DynamicLibrary.process()
          .lookup<NativeFunction<Int Function(Int, Pointer<Uint8>, Uint32)>>(
            'connect',
          )
          .asFunction();

  static int _check(int result) => result == -1 ? throw 'refused' : result;

  Map<String, Future<void> Function()> attempts() => {
    'inherited': () async => _check(_read(7, _memory, 1)),
    // The resolver of names, a service that listens on every Mac.
    'service': () async {
      final address = [106, 1, ...'/var/run/mDNSResponder'.codeUnits];
      _memory.asTypedList(128).setAll(0, address);
      _check(_connect(_check(_socket(1, 1, 0)), _memory, 106));
    },
  };
}

/// Raw system calls, so that no libc wrapper stands in the way.
class _Linux {
  final _Syscall _syscall = DynamicLibrary.process()
      .lookup<
        NativeFunction<
          Long Function(Long, VarArgs<(Long, Long, Long, Long, Long, Long)>)
        >
      >('syscall')
      .asFunction();
  final Pointer<Uint8> _memory = calloc<Uint8>(4096);
  final Pointer<Int32> Function() _errno = DynamicLibrary.process()
      .lookup<NativeFunction<Pointer<Int32> Function()>>('__errno_location')
      .asFunction();

  static final bool _arm = Abi.current() == Abi.linuxArm64;

  int _call(int x64, int arm64, [List<int> a = const []]) {
    int at(int i) => i < a.length ? a[i] : 0;
    final result = _syscall(
      _arm ? arm64 : x64,
      at(0),
      at(1),
      at(2),
      at(3),
      at(4),
      at(5), //
    );
    if (result == -1) throw 'refused';
    return result;
  }

  Map<String, Future<void> Function()> attempts(int victim, int doomed) {
    final at = _memory.address;
    final pipe = _memory.cast<Int32>();
    int fcntl(int fd, int command, int value) =>
        _call(72, 25, [fd, command, value]);
    return {
      'inherited': () async => _call(0, 63, [7, at, 1]),
      'proc': () async => File('/proc/$victim/environ').readAsBytesSync(),
      'socket': () async => _call(41, 198, [1, 1, 0]), // AF_UNIX, stream.
      'io_uring': () async => _call(425, 425, [4, at + 512]),
      'ptrace': () async => _call(101, 117, [0]), // PTRACE_TRACEME.
      'memfd': () async => _call(319, 279, [at + 1024, 0]),
      // PR_SET_PTRACER, any process.
      'prctl': () async => _call(157, 167, [0x59616d61, -1]),
      'pidfd': () async => _call(434, 434, [victim, 0]),
      'unshare': () async => _call(272, 97, [0x400]), // CLONE_FILES.
      // A thread in a network namespace of its own. These flags alone make no
      // thread: the kernel refuses them as invalid, so nothing is started, and
      // any other refusal is the sandbox's.
      'namespace': () async {
        try {
          _call(56, 220, [0x40000000 | 0x10000]); // CLONE_NEWNET | THREAD.
        } on String {
          if (_errno().value != 22) rethrow; // EINVAL
        }
      },
      // PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS.
      'exec-memory': () async => _call(9, 222, [0, 4096, 5, 0x22, -1, 0]),
      // The kernel then sends SIGKILL to the owner when the pipe has data.
      'fcntl-signal': () async {
        _call(293, 59, [at, 0]);
        fcntl(pipe[0], 8, doomed); // F_SETOWN
        fcntl(pipe[0], 10, 9); // F_SETSIG, SIGKILL
        fcntl(pipe[0], 4, 0x2000); // F_SETFL, O_ASYNC
        _call(1, 64, [pipe[1], at + 1024, 1]);
      },
    };
  }
}
