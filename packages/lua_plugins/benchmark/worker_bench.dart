// What a plugin in a worker costs: its start, messages both ways, memory.
//
//   dart run lua_plugins:build_worker build/plugin_worker
//   dart build cli --target benchmark/worker_bench.dart -o build/bench
//   build/bench/bundle/bin/worker_bench build/plugin_worker [event...]
//
// Memory and processor time are read from /proc, so on Linux alone.
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:lua_plugins_core/lua_plugins_core.dart';

const _source = '''
local rows = {}
for r = 1, 200 do
  rows[r] = {
    id = "r" .. r, title = "row " .. r, mark = "waits",
    detail = ("d"):rep(60), value = r, action = "open",
  }
end
local view = { sections = { { id = "s", title = "All", rows = rows } } }
host.on("nothing", function() end)
host.on("call", function() host.get(1) end)
host.on("later", function() host.later(1) end)
host.on("small", function(event) return event.kind end)
host.on("large", function(event) return #event.rows end)
host.on("panel", function() host.put(view) end)
local long = ("some text "):rep(6000)
host.on("text", function() host.put(long) end)
host.on("work", function()
  local t = {}
  for i = 1, 20000 do t[i] = { i, tostring(i) } end
  table.sort(t, function(a, b) return a[1] > b[1] end)
end)
''';

const _small = {
  'kind': 'pane.state_changed',
  'at': 1766600000000,
  'pane': '01mamkkwb2001bk4wb27qnj3mw',
  'session': '01mamkkwb2001bk4wb27qnj3mw',
  'from': 'working',
  'to': 'waits',
  'agent': {'app': 'claude', 'seen': false},
};

final _large = {
  'rows': [
    for (var i = 0; i < 200; i++)
      {
        'id': 'r$i',
        'title': 'row $i',
        'mark': 'waits',
        'detail': 'd' * 60,
        'value': i,
        'action': 'open',
      },
  ],
};

final class _Port implements PluginPort {
  const _Port();

  @override
  void print(String text) {}

  @override
  void subscribe(String pattern) {}

  @override
  void startTimer(int id, num seconds, {required bool repeats}) {}

  @override
  void stopTimer(int id) {}
}

/// A plugin with little of its own, to see what the worker holds.
const _little = 'host.on("small", function(event) return event.kind end)';

Future<WorkerPlugin> _start(String program, [String main = _source]) =>
    WorkerPlugin.start(
      PluginWorker(program),
      PluginSource(PluginManifest(id: 'bench', version: '1.0.0'), {
        'main': main,
      }),
      const _Port(),
      modules: {
        '': {
          'get': BoundFunction((_, args) => args.first, isAsync: false),
          'later': BoundFunction((_, args) async => args.first, isAsync: true),
          'put': BoundFunction((_, args) => null, isAsync: false),
        },
      },
    );

/// In kB; `Pss_Anon` is what the process holds itself.
int _memory(int pid, String what) {
  final line = File(
    '/proc/$pid/smaps_rollup',
  ).readAsLinesSync().firstWhere((l) => l.startsWith('$what:'));
  return int.parse(line.replaceAll(RegExp('[^0-9]'), ''));
}

/// The processor time of [pid] so far, in ticks of 10 ms.
int _ticks(int pid) {
  if (!Platform.isLinux) return 0;
  final fields = File(
    '/proc/$pid/stat',
  ).readAsStringSync().split(') ').last.split(' ');
  return int.parse(fields[11]) + int.parse(fields[12]);
}

Future<void> main(List<String> args) async {
  final [program, ...only] = args;

  final starts = <int>[];
  for (var i = 0; i < 60; i++) {
    final watch = Stopwatch()..start();
    final plugin = await _start(program, _little);
    starts.add(watch.elapsedMicroseconds);
    plugin.dispose();
  }
  starts.sort();
  print('start: median ${starts[30] / 1000} ms, p90 ${starts[54] / 1000} ms');

  for (final (event, payload, times) in [
    ('nothing', null, 20000),
    ('call', null, 20000),
    ('later', null, 20000),
    ('small', _small, 20000),
    ('large', _large, 1500),
    ('panel', null, 1500),
    ('text', null, 3000),
    ('work', null, 100),
  ]) {
    if (only.isNotEmpty && !only.contains(event)) continue;
    final plugin = await _start(program);
    for (var i = 0; i < times ~/ 5; i++) {
      await plugin.emit(event, payload);
    }
    final own = _ticks(pid);
    final its = _ticks(plugin.pid);
    final took = <int>[];
    final watch = Stopwatch()..start();
    for (var i = 0; i < times; i++) {
      final before = watch.elapsedMicroseconds;
      final result = await plugin.emit(event, payload);
      took.add(watch.elapsedMicroseconds - before);
      if (result.errors.isNotEmpty) throw result.errors.first;
    }
    took.sort();
    print(
      '${event.padRight(8)} median ${took[times ~/ 2]} us, '
      'p99 ${took[times * 99 ~/ 100]}',
    );
    if (Platform.isLinux) {
      String each(int ticks) => (ticks * 10000 / times).toStringAsFixed(1);
      print(
        '         processor: worker ${each(_ticks(plugin.pid) - its)} us, '
        'host ${each(_ticks(pid) - own)}; '
        'the worker then holds ${_memory(plugin.pid, 'Pss_Anon')} kB',
      );
    }
    plugin.dispose();
  }

  if (only.isNotEmpty || !Platform.isLinux) return;
  for (final count in [1, 5, 20]) {
    final plugins = [
      for (var i = 0; i < count; i++) await _start(program, _little),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 300));
    int each(String what) =>
        plugins.fold(0, (sum, p) => sum + _memory(p.pid, what)) ~/ count;
    final idle = (each('Pss'), each('Pss_Anon'));
    for (final plugin in plugins) {
      for (var i = 0; i < 1000; i++) {
        await plugin.emit('small', _small);
      }
    }
    print(
      '$count idle: ${idle.$1} kB each, ${idle.$2} its own; after 1000 events '
      '${each('Pss')}, ${each('Pss_Anon')}',
    );
    for (final plugin in plugins) {
      plugin.dispose();
    }
  }
}
