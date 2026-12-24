import 'dart:async';
import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:test/test.dart';

import 'support.dart';

/// What a test sees of its host.
class Bench {
  Bench(this.worker);

  final PluginWorker? worker;
  final errors = <String>[];
  final printed = <String>[];
  final idle = <String>[];
  final failed = <String>[];
  final asked = <Object?>[];
  final contexts = <PluginContext>[];

  /// Calls of `host.form`, waiting for the test to answer them.
  final forms = <Completer<Object?>>[];
  late PluginHost host;

  PluginHost create({PluginLimits limits = const PluginLimits()}) =>
      host = PluginHost(
        worker: worker,
        limits: limits,
        values: {'api': 1},
        allowEvent: (plugin, pattern) =>
            !pattern.startsWith('secret.') || plugin.has('secret'),
        approve: (_, _) => true,
        onError: (plugin, event, e) =>
            errors.add('${plugin.manifest.id} $event: $e'),
        onPrint: (plugin, text) => printed.add(text),
        onIdle: (plugin) => idle.add(plugin.manifest.id),
        onFailed: (plugin, reason) =>
            failed.add('${plugin.manifest.id}: $reason'),
        modules: [
          HostModule('', (context) {
            contexts.add(context);
            return {
              'form': (args) async {
                final answer = Completer<Object?>();
                forms.add(answer);
                return answer.future;
              },
              'echo': (args) => args.firstOrNull,
              'drop': (args) {
                host.unload(args.first as String);
                return null;
              },
              'block': (args) {
                sleep(Duration(milliseconds: 700 * patience));
                return 'unblocked';
              },
              'later': (args) => Future<Object?>.value(1),
              'untyped': (args) =>
                  Future<Object?>.value(1) as FutureOr<Object?>,
            };
          }),
          HostModule.asking(
            'ui',
            (_) => {
              'who': (who, args) => who,
              'pick': (who, args) async {
                asked.add(who);
                await pause(args.firstOrNull as int? ?? 1);
                return who;
              },
            },
          ),
          HostModule(
            'slow',
            rateLimit: const RateLimit(2, perSecond: 0.001),
            (_) => {'call': (args) async => 'ok'},
          ),
        ],
      );
}

void main() {
  setUpAll(() => buildForTests());

  for (final worker in [null, const PluginWorker(workerPath)]) {
    group(worker == null ? 'in-process' : 'worker', () {
      late Bench bench;
      late PluginHost host;

      setUp(() {
        bench = Bench(worker);
        host = bench.create();
      });
      tearDown(() {
        for (final form in bench.forms) {
          if (!form.isCompleted) form.complete(null);
        }
        host.dispose();
      });

      Future<Object?> ask(String event, [Object? payload]) async =>
          (await host.emit(event, payload))['p'];

      group('handlers', () {
        test('are chosen by globs and given the name', () async {
          await host.load(
            plugin(
              '''
              local seen = {}
              local function note(tag)
                return function(x, event) seen[#seen + 1] = tag .. event end
              end
              host.on("pane.*", note("glob "))
              host.on("pane.closed", note("name "))
              host.on("action.?", note("one "))
              host.on("report", function() return table.concat(seen, ",") end)''',
            ),
          );
          for (final event in [
            'pane.closed', 'pane.a.b', 'panel.shown', 'action.x', //
            'action.xy',
          ]) {
            await host.emit(event);
          }
          expect(
            await ask('report'),
            'glob pane.closed,name pane.closed,glob pane.a.b,one action.x',
          );
          expect(host.plugins.single.subscriptions, [
            'pane.*', 'pane.closed', 'action.?', 'report', //
          ]);
          expect(host.plugins.single.handles('pane.x'), isTrue);
          expect(host.plugins.single.handles('pan'), isFalse);
        });

        test('need the grant of their event', () async {
          const main = '''
            local ok, e = pcall(host.on, "secret.word", function() end)
            print(ok, e)''';
          await host.load(plugin(main));
          expect(
            bench.printed.single,
            contains('"secret.word" is not granted'),
          );
          expect(host.plugins.single.subscriptions, isEmpty);
          await host.load(plugin(main, id: 'q', permissions: {'secret'}));
          expect(bench.printed.last, 'true\tnil');
        });

        test('one that waits holds up no other', () async {
          await host.load(
            plugin('''
              host.on("open", function() return host.form() end)
              host.on("e", function(x) return x end)'''),
          );
          final open = ask('open');
          await until(() => bench.forms.length == 1);
          expect(await ask('e', 'free'), 'free');
          bench.forms.single.complete('filled');
          expect(await open, 'filled');
        });

        test(
          'wait from a coroutine of the plugin like from a handler',
          () async {
            await host.load(
              plugin('''
              local shared
              host.on("iterate", function()
                local answers = {}
                for answer in coroutine.wrap(function()
                  coroutine.yield(host.form())
                  local co = coroutine.create(function(a)
                    local b = coroutine.yield(a .. host.form())
                    return b .. host.form()
                  end)
                  local _, first = coroutine.resume(co, "1")
                  local _, second = coroutine.resume(co, "2")
                  coroutine.yield(first)
                  coroutine.yield(second)
                  coroutine.yield(coroutine.status(co))
                end) do
                  answers[#answers + 1] = answer
                end
                return table.concat(answers, " ")
              end)
              host.on("e", function() return "free" end)'''),
            );
            final iterate = ask('iterate');
            for (final (i, answer) in ['a', 'b', 'c'].indexed) {
              await until(() => bench.forms.length == i + 1);
              expect(await ask('e'), 'free');
              bench.forms[i].complete(answer);
            }
            expect(await iterate, 'a 1b 2c dead');
            expect(bench.errors, isEmpty);
          },
        );

        test('cannot resume a coroutine that waits for the host', () async {
          await host.load(
            plugin('''
              local co
              host.on("start", function()
                co = coroutine.create(function() return host.form() end)
                return select(2, coroutine.resume(co))
              end)
              host.on("steal", function()
                local ok, e = coroutine.resume(co, true, "stolen")
                local closed = pcall(coroutine.close, co)
                return {ok, e, coroutine.status(co), closed}
              end)'''),
          );
          final start = ask('start');
          await until(() => bench.forms.length == 1);
          expect(await ask('steal'), [
            false,
            contains('waits for the host'),
            'normal',
            false,
          ]);
          bench.forms.single.complete('mine');
          expect(await start, 'mine');
        });

        test('cannot go on with a handler that waits for the host', () async {
          await host.load(
            plugin('''
              local other
              host.on("start", function()
                other = coroutine.running()
                assert(coroutine.status(other) == "running")
                return host.form()
              end)
              host.on("steal", function()
                local ok, e = coroutine.resume(other, true, "stolen")
                local closed = pcall(coroutine.close, other)
                return {ok, e, coroutine.status(other), closed}
              end)'''),
          );
          final start = ask('start');
          await until(() => bench.forms.length == 1);
          expect(await ask('steal'), [
            false,
            contains('waits for the host'),
            'normal',
            false,
          ]);
          bench.forms.single.complete('mine');
          expect(await start, 'mine');
        });

        test('report errors of coroutines as Lua does', () async {
          await host.load(
            plugin('''
              host.on("e", function()
                local next = coroutine.wrap(function() error("boom") end)
                local ok, e = pcall(next)
                local ok2 = pcall(next)
                return {ok, e, ok2, select("#",
                  coroutine.resume(coroutine.create(function() end)))}
              end)'''),
          );
          expect(await ask('e'), [false, contains('boom'), false, 1]);
        });

        test('cannot wait below gsub, even inside a coroutine', () async {
          await host.load(
            plugin('''
              host.on("e", function()
                local ok, e
                ("x"):gsub("x", function()
                  ok, e = coroutine.resume(coroutine.create(host.form))
                end)
                return {ok, e}
              end)
              host.on("after", function()
                local co = coroutine.create(host.form)
                return select(2, coroutine.resume(co))
              end)'''),
          );
          expect(await ask('e'), [false, contains('C boundary')]);
          expect(bench.forms, isEmpty);
          final after = ask('after');
          await until(() => bench.forms.length == 1);
          bench.forms.single.complete('waited');
          expect(await after, 'waited');
        });

        test('are told who asked, and the functions are too', () async {
          await host.load(
            plugin('''
              host.on("action.go", function(x)
                return {host.ui.pick(x), host.ui.who(), host.api}
              end)
              host.on("e", function() return {host.ui.who() == nil} end)'''),
          );
          final slow = host.emitTo('p', 'action.go', payload: 80, asked: 'ann');
          final fast = host.emitTo('p', 'action.go', payload: 5, asked: 'bob');
          expect((await slow).value, ['ann', 'ann', 1]);
          expect((await fast).value, ['bob', 'bob', 1]);
          expect(bench.asked, ['ann', 'bob']);
          expect(await ask('e'), [true]);
        });

        test('are refused over the number allowed at once', () async {
          host.dispose();
          host = bench.create(limits: const PluginLimits(handlers: 2));
          await host.load(
            plugin('host.on("e", function() return host.form() end)'),
          );
          final waiting = [ask('e'), ask('e')];
          await until(() => bench.forms.length == 2);
          final third = await host.emitTo('p', 'e');
          expect(third.errors.single.message, 'too many handlers at once');
          for (final form in bench.forms) {
            form.complete(1);
          }
          expect(await Future.wait(waiting), [1, 1]);
        });

        test('can be sent with nobody waiting', () async {
          await host.load(
            plugin('host.on("e", function(x) print(x) error("bad") end)'),
          );
          host.post('e', payload: 'one');
          host.post('e', payload: 'two', to: 'p');
          await until(() => bench.errors.length == 2);
          expect(bench.printed, ['one', 'two']);
        });

        test('that return a Future must say so', () async {
          if (worker == null) return;
          await host.load(
            plugin('''
              host.on("typed", function() return host.later() end)
              host.on("untyped", function() return host.untyped() end)'''),
          );
          expect(await ask('typed'), 1);
          await ask('untyped');
          expect(bench.errors.single, contains('must be declared async'));
        });

        test('share the rate of an async module', () async {
          await host.load(
            plugin('''
              host.on("e", function()
                local answers = {}
                for i = 1, 3 do
                  answers[i] = select(2, pcall(host.slow.call))
                end
                return answers
              end)'''),
          );
          expect(await ask('e'), [
            'ok',
            'ok',
            contains('too many calls to host.slow'),
          ]);
        });
      });

      group('running time', () {
        const busy = '''
          local function work(ms)
            for _ = 1, ms do host.echo(string.rep("x", 100)) end
          end''';

        test('does not count the wait for the host', () async {
          host.dispose();
          host = bench.create(
            limits: PluginLimits(
              timeout: Duration(milliseconds: 500 * patience),
            ),
          );
          await host.load(
            plugin('''
              host.on("e", function()
                return host.form() .. host.form()
              end)'''),
          );
          final running = ask('e');
          for (var i = 0; i < 2; i++) {
            await until(() => bench.forms.length == i + 1);
            await pause(700 * patience);
            bench.forms[i].complete('$i');
          }
          expect(await running, '01');
          expect(bench.errors, isEmpty);
        });

        test('does not count a slow synchronous function', () async {
          host.dispose();
          host = bench.create(
            limits: PluginLimits(
              timeout: Duration(milliseconds: 500 * patience),
            ),
          );
          await host.load(
            plugin('host.on("e", function() return host.block() end)'),
          );
          expect(await ask('e'), 'unblocked');
          expect(bench.errors, isEmpty);
        });

        test('counts all it runs between those waits', () async {
          host.dispose();
          host = bench.create(
            limits: PluginLimits(
              timeout: Duration(milliseconds: 400 * patience),
              instructions: 1 << 40,
              memory: 64 << 20,
            ),
          );
          // Few instructions, much work: about 2 ms each step.
          await host.load(
            plugin('''
              $busy
              local text = string.rep("a", 1 << 20)
              local function spin(seconds)
                for _ = 1, seconds do
                  for _ = 1, 40 do text:find("b", 1, true) text:upper() end
                end
              end
              host.on("e", function()
                for i = 1, 1000 do spin(1) host.form() end
                return "done"
              end)'''),
          );
          final running = host.emit('e');
          var answered = 0;
          while (bench.errors.isEmpty) {
            await until(
              () => bench.errors.isNotEmpty || bench.forms.length > answered,
            );
            if (bench.forms.length > answered) {
              bench.forms[answered++].complete(null);
            }
          }
          expect(await running, isEmpty);
          expect(bench.errors.single, contains('time limit exceeded'));
          expect(answered, greaterThan(0));
        });
      });

      group('timers', () {
        const main = '''
          local ticks, once = 0, 0
          local id
          host.on("start", function()
            id = host.every(1, function()
              ticks = ticks + 1
              print("tick")
              if ticks == 2 then host.cancel(id) end
            end)
            host.after(1, function() once = once + 1 print("once") end)
            host.cancel(host.after(1, function() print("cancelled") end))
          end)
          host.on("e", function() return {ticks, once} end)''';

        test('run once or again, until cancelled', () async {
          await host.load(plugin(main));
          final plug = host.plugins.single;
          bench.idle.clear();
          await host.emit('start');
          expect(plug.isIdle, isFalse);
          expect(bench.idle, isEmpty);
          expect(await host.sleep('p'), isFalse);
          await until(() => bench.printed.length == 3);
          await pause(1100);
          expect(bench.printed, unorderedEquals(['tick', 'once', 'tick']));
          expect(await ask('e'), [2, 1]);
          expect(plug.isIdle, isTrue);
          expect(bench.idle, contains('p'));
          expect(bench.errors, isEmpty);
        });

        test('take a second at least and are 16 at most', () async {
          await host.load(
            plugin('''
              host.on("e", function()
                local answers = {}
                for _, seconds in ipairs({0.5, 0, 0/0, 1e12}) do
                  local _, e = pcall(host.after, seconds, print)
                  answers[#answers + 1] = e
                end
                local ids = {}
                for i = 1, 16 do ids[i] = host.after(100, print) end
                local _, e = pcall(host.after, 100, print)
                answers[#answers + 1] = e
                host.cancel(ids[1])
                host.cancel(ids[1])
                host.after(100, print)
                answers[#answers + 1] = pcall(host.after, "1", print)
                return answers
              end)'''),
          );
          const range = 'from 1 second to 30 days';
          expect(await ask('e'), [
            for (var i = 0; i < 4; i++) contains(range),
            contains('too many timers'),
            false,
          ]);
        });

        test('report their errors and leave out a tick that is late', () async {
          await host.load(
            plugin('''
              host.on("e", function()
                host.every(1, function() print("tick") host.form() end)
                host.after(1, function() error("late") end)
              end)'''),
          );
          await host.emit('e');
          await until(() => bench.errors.isNotEmpty);
          expect(bench.errors.single, contains('p timer: '));
          expect(bench.errors.single, contains('late'));
          await pause(2200);
          expect(bench.printed, ['tick']);
        });

        test('end with the copy that set them', () async {
          const main = '''
            host.on("e", function() host.every(1, function() print("x") end) end)''';
          await host.load(plugin(main));
          await host.emit('e');
          await host.reload('p', plugin(main));
          expect(host.plugins.single.isIdle, isTrue);
          await host.emit('e');
          host.unload('p');
          await pause(1300);
          expect(bench.printed, isEmpty);
        });
      });

      group('sleep', () {
        const main = '''
          local count = 0
          host.on("e", function() count = count + 1 return count end)
          host.on("sleep", function() print("sleep " .. count) end)''';

        test('ends the copy after its handlers, emitTo wakes it', () async {
          await host.load(plugin(main));
          final plug = host.plugins.single;
          expect(bench.idle, ['p']);
          expect(await ask('e'), 1);
          expect(await host.sleep('p'), isTrue);
          expect(plug.state, PluginState.asleep);
          expect(plug.isIdle, isFalse);
          expect(bench.printed, ['sleep 1']);
          expect(bench.contexts.single.ended, isTrue);
          // A broadcast wakes nobody.
          expect(await host.emit('e'), isEmpty);
          expect(plug.state, PluginState.asleep);
          expect((await host.emitTo('p', 'e')).value, 1);
          expect(plug.state, PluginState.awake);
          expect(await host.sleep('nobody'), isFalse);
        });

        test('is called off by an event that arrives meanwhile', () async {
          await host.load(
            plugin('''
              local count = 0
              host.on("e", function() count = count + 1 return count end)
              host.on("sleep", function() host.form() end)'''),
          );
          await ask('e');
          final sleeping = host.sleep('p');
          await until(() => bench.forms.length == 1);
          expect(await host.sleep('p'), isFalse, reason: 'already going');
          final late = ask('e');
          bench.forms.single.complete(null);
          expect(await sleeping, isFalse);
          expect(await late, 2);
          expect(await ask('e'), 3);
          final again = host.sleep('p');
          await until(() => bench.forms.length == 2);
          bench.forms.last.complete(null);
          expect(await again, isTrue);
        });

        test('sets no timers and takes two seconds at most', () async {
          host.dispose();
          host = bench.create(
            limits: const PluginLimits(
              sleepTimeout: Duration(milliseconds: 300),
            ),
          );
          await host.load(
            plugin('''
              host.on("sleep", function()
                print(select(2, pcall(host.after, 5, print)))
                host.form()
              end)'''),
          );
          final watch = Stopwatch()..start();
          expect(await host.sleep('p'), isTrue);
          expect(watch.elapsedMilliseconds, inInclusiveRange(250, 3000));
          expect(bench.printed.single, contains('no timers while'));
          expect(bench.errors.single, contains('did not finish in time'));
        });

        test('is refused while something is under way', () async {
          await host.load(
            plugin('host.on("e", function() return host.form() end)'),
          );
          final running = ask('e');
          await until(() => bench.forms.length == 1);
          expect(host.plugins.single.isIdle, isFalse);
          expect(await host.sleep('p'), isFalse);
          bench.idle.clear();
          bench.forms.single.complete(1);
          await running;
          expect(bench.idle, ['p']);
        });

        test('a reload while it wakes is what is left', () async {
          await host.load(
            plugin('host.form() host.on("e", function() return 1 end)'),
            start: false,
          );
          final woken = host.emitTo('p', 'e');
          await until(() => bench.forms.length == 1);
          await host.reload(
            'p',
            plugin('host.on("e", function() return 2 end)'),
          );
          bench.forms.single.complete(null);
          expect((await woken).value, 2);
          expect(await ask('e'), 2);
          expect(bench.contexts.where((c) => !c.ended), hasLength(1));
        });

        test('a handler may unload a plugin during a broadcast', () async {
          await host.load(
            plugin('host.on("e", function() host.drop("q") return 1 end)'),
          );
          await host.load(plugin('host.on("e", function() end)', id: 'q'));
          expect(await host.emit('e'), {'p': 1});
          expect(host.plugins.map((p) => p.manifest.id), ['p']);
        });

        test('a plugin loaded asleep has no copy until asked', () async {
          await host.load(plugin('print("up") $main'), start: false);
          final plug = host.plugins.single;
          expect(plug.state, PluginState.asleep);
          expect(await host.emit('e'), isEmpty);
          expect(bench.printed, isEmpty);
          final both = await Future.wait([
            host.emitTo('p', 'e'),
            host.emitTo('p', 'e'),
          ]);
          expect(both.map((r) => r.value), [1, 2]);
          expect(bench.printed, ['up']);
        });

        test('unloading while it wakes leaves no copy', () async {
          await host.load(plugin(main), start: false);
          final woken = host.emitTo('p', 'e');
          host.unload('p');
          final result = await woken;
          expect(result.errors.single.message, contains('unloaded'));
          expect(bench.contexts.every((c) => c.ended), isTrue);
        });
      });
    });
  }

  group('crashes', () {
    late Bench bench;
    late PluginHost host;
    const hang = '''
      host.on("hang", function() string.rep("", 1e15) end)
      host.on("e", function() return "ok" end)''';

    setUp(() {
      bench = Bench(const PluginWorker(workerPath));
      host = bench.create(
        limits: PluginLimits(
          timeout: Duration(milliseconds: 500 * patience),
          crashWindow: Duration(seconds: 3 * patience),
        ),
      );
    });
    tearDown(() => host.dispose());

    test('disable a plugin when three come within the window', () async {
      await host.load(plugin(hang));
      final plug = host.plugins.single;
      await host.emit('hang');
      expect(plug.state, PluginState.crashed);
      await host.emit('hang');
      // The first two are forgotten by now.
      await pause(3000 * patience + 100);
      await host.emit('hang');
      expect(plug.state, PluginState.crashed);
      await host.emit('hang');
      await host.emit('hang');
      expect(plug.state, PluginState.disabled);
      expect(bench.failed, [startsWith('p: plugin process did not finish')]);
      expect(
        (await host.emitTo('p', 'e')).errors.single.message,
        contains('disabled after 3 crashes'),
      );

      await host.reload('p', plugin(hang));
      expect(plug.state, PluginState.awake);
      expect(await host.emit('e'), {'p': 'ok'});
    });

    test('are what a failing load counts as too', () async {
      await host.load(plugin('error("no")'), start: false);
      for (var i = 0; i < 3; i++) {
        await host.emitTo('p', 'e');
      }
      expect(host.plugins.single.state, PluginState.disabled);
      expect(bench.failed.single, 'p: p/main.lua:1: no');
    });

    test('are not sleeping or reloading', () async {
      await host.load(plugin(hang));
      for (var i = 0; i < 5; i++) {
        expect(await host.sleep('p'), isTrue);
        await host.emitTo('p', 'e');
        await host.reload('p', plugin(hang));
      }
      expect(host.plugins.single.state, PluginState.awake);
      expect(bench.failed, isEmpty);
    });

    test('a flood of events gives a hung worker no more time', () async {
      await host.load(plugin(hang));
      final watch = Stopwatch()..start();
      final hung = host.emit('hang');
      final flood = Timer.periodic(
        const Duration(milliseconds: 50),
        (_) => host.post('e'),
      );
      addTearDown(flood.cancel);
      await hung;
      expect(watch.elapsedMilliseconds, lessThan(2000 * patience));
      flood.cancel();
      expect(
        bench.errors.first,
        contains('did not finish in ${500 * patience} ms'),
      );
    });

    test('a missing worker program is an error of the load', () async {
      bench = Bench(const PluginWorker('build/nowhere'));
      host.dispose();
      host = bench.create();
      await expectLater(
        host.load(plugin(hang)),
        luaError('cannot start the plugin worker'),
      );
      expect(host.plugins, isEmpty);
    });
  });
}
