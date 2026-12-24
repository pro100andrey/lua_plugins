import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:lua_plugins_core/wire.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  final errors = <String>[];
  final printed = <String>[];
  late PluginHost host;
  var count = 0;

  PluginHost createHost(
    PluginWorker? worker, {
    Duration timeout = const Duration(seconds: 10),
  }) => PluginHost(
    worker: worker,
    limits: PluginLimits(timeout: timeout),
    modules: [
      HostModule('secret', permission: 'secret', (_) => {'get': (_) => 42}),
      HostModule('util', (_) {
        return {
          'count': (_) => ++count,
          'echo': (args) => args.firstOrNull,
          'fail': (args) => throw 'boom ${args.firstOrNull}',
          'sleep': (args) async {
            await Future<void>.delayed(Duration(milliseconds: args[0] as int));
            return args[0];
          },
        };
      }),
    ],
    approve: (plugin, _) => plugin.id != 'untrusted',
    onError: (plugin, event, e) =>
        errors.add('${plugin.manifest.id} $event: $e'),
    onPrint: (plugin, text) => printed.add('${plugin.id}: $text'),
  );

  setUpAll(() async {
    // One at a time: builds of one package share intermediate files.
    await build('bin/plugin_worker.dart', 'build/worker');
    await build('test/sandbox_probe.dart', 'build/probe');
  });
  setUp(() {
    errors.clear();
    printed.clear();
    count = 0;
  });
  tearDown(() => host.dispose());

  for (final worker in [null, const PluginWorker(workerPath)]) {
    group(worker == null ? 'in-process' : 'worker', () {
      setUp(() => host = createHost(worker));

      test('checks permissions and isolates failures', () async {
        const main =
            'host.on("e", function(x) return host.secret.get() + x end)';
        await host.load(plugin(main, id: 'good', permissions: {'secret'}));
        await host.load(plugin(main, id: 'undeclared'));
        await host.load(plugin(main, id: 'untrusted', permissions: {'secret'}));

        expect(await host.emit('e', 1), {'good': 43});
        expect(errors, hasLength(2));
        expect(errors, everyElement(contains('"secret" is not granted')));
      });

      test('a plugin that fails to load is not registered', () async {
        await expectLater(host.load(plugin('error("x")')), luaError('x'));
        expect(host.plugins, isEmpty);
        await host.load(plugin(''));
        expect(host.plugins, hasLength(1));
      });

      test('passes values and errors through host functions', () async {
        await host.load(
          plugin('''
            host.on("echo", function(x) return host.util.echo(x) end)
            host.on("fail", function(x)
              local ok, e = pcall(host.util.fail, x)
              return e
            end)'''),
        );
        final value = {
          'list': [1, 2.5, 'ж', true],
          'map': {
            'a': {1: 'x', 5: 'y'},
          },
        };
        expect(await host.emit('echo', value), {'p': value});
        expect(await host.emit('fail', 7), {'p': endsWith('boom 7')});
        // The error echoes a megabyte, the host must cope.
        await host.emit('fail', 'x' * (1 << 20));
        expect(errors, isEmpty);
      });

      test('handlers interleave while awaiting', () async {
        await host.load(
          plugin('host.on("e", function(ms) return host.util.sleep(ms) end)'),
        );
        final done = <int>[];
        await Future.wait([
          for (final ms in [300, 10])
            host.emit('e', ms).then((result) => done.add(result['p'] as int)),
        ]);
        expect(done, [10, 300]);
      });

      test('sync host functions work in coroutines and callbacks', () async {
        await host.load(
          plugin('''
            host.on("e", function()
              local next = coroutine.wrap(function()
                coroutine.yield(host.util.echo("a"))
              end)
              return next() .. ("x"):gsub("x", function()
                return host.util.echo("b")
              end)
            end)'''),
        );
        expect(await host.emit('e'), {'p': 'ab'});
        expect(errors, isEmpty);
      });

      test('print goes to the host', () async {
        await host.load(plugin('print("a", 1, nil, true)'));
        expect(printed, ['p: a\t1\tnil\ttrue']);
      });

      test('require loads, caches and reports modules', () async {
        await host.load(
          plugin(
            '''
            local a = require("lib.a")
            assert(a == require("lib.a"))
            host.on("ok", function() return a.value end)
            host.on("missing", function() require("../secret") end)
            host.on("syntax", function() require("bad") end)
            host.on("circular", function() require("loop") end)''',
            modules: {
              'lib.a': 'return { value = require("lib.b") + 1 }',
              'lib.b': 'host.util.sleep(1) return 1',
              'bad': 'x =',
              'loop': 'require("loop")',
            },
          ),
        );
        expect(await host.emit('ok'), {'p': 2});
        for (final event in ['missing', 'syntax', 'circular']) {
          await host.emit(event);
        }
        expect(errors, [
          contains("p/main.lua:4: module '../secret' not found"),
          contains('p/bad.lua:1:'),
          contains("circular require of 'loop'"),
        ]);
      });

      test('reload swaps code, keeps host state, survives errors', () async {
        const main = 'host.on("e", function() return host.util.count() end)';
        final loaded = await host.load(plugin(main));
        expect(await host.emit('e'), {'p': 1});

        await host.reload('p', plugin('$main -- v2', version: '2'));
        expect(loaded.manifest.version, '2');
        expect(await host.emit('e'), {'p': 2});

        await expectLater(
          host.reload('p', plugin('x =', version: '3')),
          luaError('unexpected symbol'),
        );
        expect(loaded.manifest.version, '2');
        expect(await host.emit('e'), {'p': 3});
      });

      test('reload lets running handlers finish', () async {
        await host.load(
          plugin(
            'host.on("e", function() host.util.sleep(200) return "old" end)',
          ),
        );
        final running = host.emit('e');
        await host.reload(
          'p',
          plugin('host.on("e", function() return "new" end)'),
        );
        expect(await host.emit('e'), {'p': 'new'});
        expect(await running, {'p': 'old'});
        expect(errors, isEmpty);
      });

      test('watched directory is reloaded on change', () async {
        final dir = await Directory.systemTemp.createTemp('lua_plugin');
        addTearDown(() => dir.delete(recursive: true));
        final lib = File(p.join(dir.path, 'lib', 'v.lua'));
        await lib.create(recursive: true);
        await lib.writeAsString('return 1');
        await File(
          p.join(dir.path, 'plugin.json'),
        ).writeAsString('{"id": "p", "version": "1"}');
        await File(p.join(dir.path, 'main.lua')).writeAsString(
          'local v = require("lib.v") print(v) '
          'host.on("e", function() return v end)',
        );
        if (!Platform.isWindows) {
          await Link(p.join(dir.path, 'link.lua')).create('/etc/passwd');
        }
        expect((await PluginSource.read(dir.path)).modules.keys, {
          'main',
          'lib.v',
        });

        await host.loadDirectory(dir.path, watch: true);
        await lib.writeAsString('return');
        await lib.writeAsString('return 22');
        await until(() => printed.contains('p: 22'));
        // It prints while it loads, a moment before it takes over.
        var answer = await host.emit('e');
        for (var i = 0; i < 100 && answer['p'] != 22; i++) {
          await pause(20);
          answer = await host.emit('e');
        }
        expect(answer, {'p': 22});

        await lib.writeAsString('return = broken');
        await until(() => errors.isNotEmpty);
        expect(errors.first, contains('p reload: '));
        expect(await host.emit('e'), {'p': 22});
      });
    });
  }

  group('worker isolation', () {
    const hang = 'host.on("hang", function() string.rep("", 1e15) end)\n';
    const ok = 'host.on("e", function() return "ok" end)';

    test('kills a plugin stuck in C and restarts it', () async {
      host = createHost(
        const PluginWorker(workerPath),
        timeout: Duration(seconds: patience),
      );
      await host.load(plugin('$hang$ok', id: 'bad'));
      await host.load(plugin(ok, id: 'good'));
      for (var i = 0; i < 3; i++) {
        expect(await host.emit('e'), {'bad': 'ok', 'good': 'ok'});
        await host.emit('hang');
      }
      expect(errors, hasLength(3));
      expect(
        errors,
        everyElement(contains('did not finish in ${1000 * patience} ms')),
      );

      expect(await host.emit('e'), {'good': 'ok'});
      expect(errors.last, contains('disabled after 3 crashes'));
    });

    test('a stuck worker dies even without the host', () async {
      host = createHost(null);
      final process = await Process.start('$workerPath$exe', const []);
      process.stdin.add(
        encodeFrame([
          msgStart,
          {
            'wire': wireVersion,
            'requireSandbox': false,
            'id': 'p',
            'version': '1', //
            'sources': {'main': 'string.rep("", 1e15)'},
            'values': <String, Object?>{}, 'modules': <String, Object?>{},
            'memory': 1 << 24, 'instructions': 1000,
            'timeoutMilliseconds': 1000,
          },
        ]),
      );
      final code = await process.exitCode.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return 0;
        },
      );
      expect(code, Platform.isWindows ? 14 : -14); // SIGALRM
    });

    test('all threads are sandboxed, the environment is empty', () async {
      host = createHost(const PluginWorker(workerPath));
      await host.load(plugin(ok));
      final children = await Process.run('pgrep', [
        '-P', '$pid', '-f', 'plugin_worker', //
      ]);
      final worker = '${children.stdout}'.trim();
      expect(int.tryParse(worker), isNotNull, reason: worker);
      expect(File('/proc/$worker/environ').readAsStringSync(), isEmpty);
      final threads = Directory('/proc/$worker/task').listSync();
      expect(threads, isNotEmpty);
      for (final thread in threads) {
        final status = File('${thread.path}/status').readAsStringSync();
        expect(status, contains('Seccomp:\t2'));
        expect(status, contains('NoNewPrivs:\t1'));
      }
    }, testOn: 'linux');

    test('the sandbox blocks what a hijacked worker would try', () async {
      host = createHost(null);
      final dir = await Directory.systemTemp.createTemp('lua_probe');
      addTearDown(() => dir.delete(recursive: true));
      final secret = File(p.join(dir.path, 'secret'));
      await secret.writeAsString('x');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) => socket.destroy());

      Future<(String, int?)> probe(String mode) async {
        final doomed = Platform.isLinux
            ? await Process.start('sleep', ['60'])
            : null;
        addTearDown(() => doomed?.kill(ProcessSignal.sigkill));
        final arguments = [
          mode, dir.path, '${server.port}', '$pid', //
          if (doomed != null) '${doomed.pid}',
        ];
        // With a descriptor that the parent left open.
        final result = await (!Platform.isWindows
            ? Process.run('/bin/sh', [
                '-c', 'exec 7<"\$1"; shift; exec "\$0" "\$@"', //
                probePath, secret.path, ...arguments,
              ])
            : Process.run('$probePath$exe', arguments));
        final code = await doomed?.exitCode.timeout(
          const Duration(milliseconds: 500),
          onTimeout: () => 0,
        );
        return ('${result.stdout}${result.stderr}'.trim(), code);
      }

      // Without the sandbox everything works, so a failure proves something.
      final (free, killed) = await probe('free');
      final signal = Platform.isWindows ? '' : ' signal';
      expect(free, startsWith('worked: read write list connect run$signal'));
      if (Platform.isLinux) {
        final worked = free.split(' ').toSet();
        // A system may have io_uring turned off for everyone.
        expect(
          worked,
          containsAll([
            'inherited', 'proc', 'socket', 'ptrace', 'memfd', 'prctl', //
            'pidfd', 'unshare', 'namespace', 'exec-memory', 'fcntl-signal',
          ]),
        );
        expect(killed, -9);
      }
      if (Platform.isMacOS) expect(free, contains(' inherited service'));
      final (sandboxed, spared) = await probe('sandboxed');
      // After that line Dart on Windows complains that it got no pipe for the
      // program it was to run.
      expect(
        Platform.isWindows ? sandboxed.split('\n').first.trim() : sandboxed,
        'worked:',
      );
      if (Platform.isLinux) expect(spared, 0);
    });

    test('opens to the sandbox a file that its folder does not', () async {
      final dir = await Directory.systemTemp.createTemp('lua_access');
      addTearDown(() => dir.delete(recursive: true));
      final bundle = Directory(p.join(dir.path, 'bundle'))..createSync();
      // Folders below are open to AppContainers, the files in them are not.
      final granted = await Process.run('icacls', [
        bundle.path, '/grant', '*S-1-15-2-1:(CI)(RX)', //
      ]);
      expect(granted.exitCode, 0, reason: '${granted.stdout}');
      final built = Directory(p.dirname(p.dirname(probePath)));
      for (final entry in built.listSync(recursive: true)) {
        if (entry is! File) continue;
        final path = p.relative(entry.path, from: built.path);
        final copy = File(p.join(bundle.path, path));
        copy.parent.createSync(recursive: true);
        entry.copySync(copy.path);
      }
      final result = await Process.run(
        p.join(bundle.path, 'bin', '${p.basename(probePath)}$exe'),
        ['sandboxed', dir.path, '4', '4'],
      );
      expect('${result.stdout}${result.stderr}', startsWith('worked:'));
    }, testOn: 'windows');

    test('a worker keeps no descriptor of its parent', () async {
      host = createHost(
        PluginWorker(
          '/bin/sh',
          arguments: [
            '-c',
            'exec 7<test/sandbox_probe.dart 9<>/dev/zero; exec $workerPath',
          ],
        ),
      );
      await host.load(plugin(ok));
      final children = await Process.run('pgrep', [
        '-P', '$pid', '-f', 'plugin_worker', //
      ]);
      final worker = '${children.stdout}'.trim();
      final kept = {
        for (final entry in Directory('/proc/$worker/fd').listSync())
          int.parse(p.basename(entry.path)): Link(entry.path).targetSync(),
      };
      expect(kept.keys, containsAll([0, 1, 2]));
      for (final MapEntry(key: fd, value: target) in kept.entries) {
        if (fd <= 2) continue;
        expect(
          target,
          matches(r'^(pipe:|anon_inode:\[(eventpoll|eventfd|timerfd)\])'),
          reason: '$fd',
        );
      }
      expect(await host.emit('e'), {'p': 'ok'});
    }, testOn: 'linux');

    for (final (name, output) in [
      ('an oversized frame', r'\377\377\377\377'),
      ('an unknown tag', r'\000\000\000\001\077'),
      ('a truncated value', r'\000\000\000\005\005\377\377\377\377'),
      ('an unexpected message', r'\000\000\000\001\000'),
    ]) {
      test('survives a worker sending $name', () async {
        final dir = await Directory.systemTemp.createTemp('fake_worker');
        addTearDown(() => dir.delete(recursive: true));
        final fake = File(p.join(dir.path, 'worker'));
        await fake.writeAsString("#!/bin/sh\nprintf '$output'\nread x\n");
        await Process.run('chmod', ['+x', fake.path]);
        host = createHost(PluginWorker(fake.path));
        await expectLater(host.load(plugin(ok)), luaError('sent invalid data'));
      }, testOn: '!windows');
    }
  });
}
