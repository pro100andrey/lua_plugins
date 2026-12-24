import 'dart:math';

import 'package:lua_plugins/src/local_plugin.dart';
import 'package:lua_plugins_core/lua_plugins_core.dart';
import 'package:test/test.dart';

import '../../lua_plugins_core/test/random_values.dart';
import 'support.dart';

/// A plugin runs in this process by Dart code and in a worker by C code. What
/// it sees and what comes of it has to be the same.
void main() {
  setUpAll(buildForTests);

  final modules = <String, Map<String, BoundFunction>>{
    'util': {
      'echo': BoundFunction((_, args) => args.firstOrNull, isAsync: false),
      'count': BoundFunction((_, args) => args.length, isAsync: false),
      'fail': BoundFunction((_, args) => throw args.first!, isAsync: false),
      'later': BoundFunction((_, args) async => args.first, isAsync: true),
      'late': BoundFunction((_, args) async => throw 'too late', isAsync: true),
      'deep': BoundFunction((_, _) {
        Object? value = 1;
        for (var i = 0; i < 70; i++) {
          value = [value];
        }
        return value;
      }, isAsync: false),
      'nan': BoundFunction((_, _) => {double.nan: 1}, isAsync: false),
      'null': BoundFunction((_, _) => {null: 1}, isAsync: false),
    },
  };

  Future<List<PluginInstance>> start(
    String main, {
    Map<String, String> others = const {},
    PluginLimits limits = const PluginLimits(instructions: 200000),
    List<_Port>? ports,
  }) async {
    final [local, worker] = ports ?? [_Port(), _Port()];
    final source = plugin(main, modules: others);
    const values = {'api': 3, 'on': 'not this one'};
    final started = [
      await LocalPlugin.start(source, modules, limits, local, values: values),
      await WorkerPlugin.start(
        const PluginWorker(workerPath),
        source,
        worker,
        modules: modules,
        limits: limits,
        values: values,
      ),
    ];
    for (final plugin in started) {
      addTearDown(plugin.dispose);
    }
    return started;
  }

  Object? seen(EmitResult result) => (
    value: _plain(result.value),
    errors: [for (final e in result.errors) '${e.message}\n${e.traceback}'],
  ).toString();

  /// Runs the body in both, and gives what both answered.
  Future<EmitResult> both(
    String body, {
    Object? payload,
    Map<String, String> others = const {},
  }) async {
    final [local, worker] = await start(
      'host.on("e", function(x, name)\n$body\nend)',
      others: others,
    );
    final expected = await local.emit('e', payload);
    final result = await worker.emit('e', payload);
    local.dispose();
    worker.dispose();
    expect(seen(result), seen(expected), reason: body);
    expect(result.value.runtimeType, expected.value.runtimeType, reason: body);
    return result;
  }

  test('values', () async {
    for (final body in [
      'return x, 2',
      'return name',
      'return {}',
      'return {1, 2, 3}',
      'return {1, nil, 3}',
      'return {[1] = 1, [2] = 2, x = 3}',
      'return {[1.0] = 1, [2^53] = 2}',
      'return {[0] = 1}',
      'return {[-1] = {}, [true] = false, [1.5] = 0}',
      'local t = {} for i = 1, 100 do t[i] = i end t[50] = nil return t',
      'return math.maxinteger',
      'return math.mininteger',
      'return 1e308 * 10',
      'return -0.0',
      'return 0/0 ~= 0/0',
      'return 3 // 1.0',
      'return "\\0\\1"',
      'return "ж€😀"',
      r'return "\xff"',
      r'return "\xed\xa0\x80"',
      r'return "\xc0\x80"',
      r'return "\xf4\x90\x80\x80"',
      r'return "\xe0\x80\x80"',
      r'return "12345678\xc3"',
      r'return {["\xff"] = 1}',
      'return ("x"):rep(100000)',
      'return coroutine.create(print)',
      'local t = {} t[1] = t return t',
      'local t = {} for i = 1, 64 do t = {t} end return t',
      'local t = {} for i = 1, 65 do t = {t} end return t',
      'return host.id, host.version',
      'return {host.id, host.version, host.api, type(host.on)}',
      'local n = 0 for _ in pairs(host) do n = n + 1 end return n',
      'return host.util.count(nil, nil)',
      'return host.util.count()',
      'return host.util.count(1, nil, 3)',
    ]) {
      await both(body);
    }
  });

  test('functions stay in a worker', () async {
    for (final body in [
      'return print',
      'return {{{print}}}',
      'return {[print] = 1}',
      'host.util.echo(print)',
      'host.util.later({print})',
    ]) {
      final [_, worker] = await start(
        'host.on("e", function() $body end) '
        'host.on("next", function() return "goes on" end)',
      );
      final result = await worker.emit('e', null);
      expect(
        result.errors.single.message,
        endsWith('functions cannot leave the plugin process'),
      );
      expect((await worker.emit('next', null)).value, 'goes on');
      worker.dispose();
    }
  });

  test('random values go in and come out', () async {
    final random = Random(seed);
    final plugins = await start('''
      host.on("e", function(x) return x end)
      host.on("call", function(x) return host.util.echo(x) end)
      host.on("later", function(x) return host.util.later(x) end)
      host.on("keep", function(x) kept = x return host.util.echo({kept, x}) end)
    ''');
    for (var i = 0; i < 400; i++) {
      final value = randomValue(random);
      for (final event in ['e', 'call', 'later', 'keep']) {
        final [expected, result] = [
          for (final plugin in plugins) seen(await plugin.emit(event, value)),
        ];
        expect(result, expected, reason: '$event $value');
      }
    }
  });

  test('errors, with their tracebacks', () async {
    final failed = <String>{};
    for (final body in [
      'error("text")',
      'error("text", 0)',
      'error()',
      'error(false)',
      'error(12)',
      'error(1.0)',
      'error({})',
      r'error("\xff")',
      'local x = nil + 1',
      'local x = nil .. "a"',
      'local function f() error("deep") end f()',
      'local function f() return 1 + f() end f()',
      'local s = "" while true do s = s .. "0123456789" end',
      'while true do end',
      'repeat until false',
      'for i = 1, math.huge do end',
      'for _ in function() return 1 end do end',
      '::again:: goto again',
      'local function f() return f() end f()',
      'local function f() pcall(f) end while true do f() end',
      '''
local t = setmetatable({[0] = 1}, {__index = function(t, k)
  local a = t[k - 1]
  local b = t[k - 1]
  return a
end})
return t[60]''',
      'coroutine.yield(1)',
      'host.util.fail("by the host")',
      'host.util.fail({1})',
      'host.util.late()',
      'host.util.echo(coroutine.create(print))',
      'local t = {} t.t = t host.util.echo(t)',
      'host.util.deep()',
      'host.util.nan()',
      'host.util.null()',
      'host.util.echo(("x"):rep(1e8))',
      '("x"):gsub("x", function() host.util.later(1) end)',
      'table.sort({3, 2, 1}, function() return host.util.later(true) end)',
      'host.on()',
      'host.on("a")',
      'host.on(1, print)',
      'host.on("a", print, 1)',
      r'host.on("\xff", print)',
      'host.after(1)',
      'host.after("1", print)',
      'host.every(print, 1)',
      'host.cancel()',
      'host.cancel("1")',
      'host.nothing()',
      'require("nothing")',
      'require("broken")',
      'require("loop")',
      'require("fails")',
      'require(1)',
      'require()',
      'os.date("%Ez", 0)',
      'os.execute("true")',
      'setmetatable({}, {__gc = print})',
    ]) {
      final result = await both(
        body,
        others: {
          'broken': 'local = 1',
          'loop': 'require("loop")',
          'fails': 'error("as it loads")',
        },
      );
      expect(result.errors, hasLength(1), reason: body);
      failed.add(result.errors.single.message);
    }
    expect(failed.length, greaterThan(30));
  });

  test('what it catches itself', () async {
    for (final body in [
      'return {pcall(host.util.fail, "a")}',
      'return {pcall(host.util.late)}',
      'return {pcall(host.on, "a")}',
      'return {pcall(require, "nothing")}',
      'return {pcall(host.util.later, 5)}',
      'return {xpcall(host.util.late, function(e) return "!" .. e end)}',
      'local co = coroutine.wrap(function() return host.util.later(7) end) '
          'return co()',
      '''
local co = coroutine.create(function(a)
  local b = coroutine.yield(host.util.later(a))
  return b, host.util.echo(b)
end)
return {{coroutine.resume(co, 1)}, {coroutine.resume(co, 2)},
        {coroutine.resume(co)}, coroutine.status(co)}''',
      'return select("#", require("empty")), require("empty")',
      'return require("sub.name")',
      'return {os.time({year = 2026, month = 7, day = 1, hour = 12}), '
          'os.date("%Y-%m-%d %H:%M:%S %z", 1766600000), '
          'os.date("*t", 1766600000), os.difftime(5, 3)}',
      'return {type(os.clock()), math.abs(os.time() - ${_now()}) < 100}',
    ]) {
      final result = await both(
        body,
        others: {'empty': '', 'sub.name': 'return ...'},
      );
      expect(result.errors, isEmpty, reason: body);
    }
  });

  test('handlers, timers and what they ask of the host', () async {
    final ports = [_Port(), _Port()];
    final plugins = await start('''
      print("starts", nil, 1.0)
      host.on("a", function() return 1 end)
      host.on("a*", function(_, name) host.util.later(0) return name end)
      host.on("*", function() error("one of three") end)
      host.on("?", function() end)
      host.on("ж?", function() return "ж" end)
      local n = 0
      once = host.after(1.5, function() n = n + 1 return n end)
      tick = host.every(2, function() n = n + 10 host.util.later(0) return n end)
      host.on("cancel", function() host.cancel(tick) host.cancel(99) end)
      host.on("more", function() return host.after(3, print) end)
    ''', ports: ports);
    final all = <List<Object?>>[];
    for (final plugin in plugins) {
      all.add([
        for (final event in ['a', 'ab', 'b', 'bb', '', 'жы', 'ж', 'ж😀'])
          seen(await plugin.emit(event, null)),
        for (final timer in [1, 1, 2, 2, 5]) seen(await plugin.fire(timer)),
        seen(await plugin.emit('cancel', null)),
        seen(await plugin.fire(2)),
        seen(await plugin.emit('more', null)),
      ]);
    }
    expect(all[1], all[0]);
    expect(ports[1].said, ports[0].said);
    expect(ports[0].said, contains('print starts\tnil\t1.0'));
    expect(all[0].toString(), contains('one of three'));
  });

  test('a call that waits leaves the others their turn', () async {
    final plugins = await start('''
      host.on("wait", function(n)
        local sum = 0
        for i = 1, n do sum = sum + host.util.later(i) end
        return sum
      end)
    ''');
    for (final plugin in plugins) {
      final results = await Future.wait([
        for (var n = 0; n < 40; n++) plugin.emit('wait', n),
      ]);
      expect(
        [for (final result in results) result.value],
        [for (var n = 0; n < 40; n++) n * (n + 1) ~/ 2],
      );
    }
  });

  test('slow calls end with the time, though each is short', () async {
    const limits = PluginLimits(timeout: Duration(milliseconds: 300));
    for (final body in [
      'while true do slow() print(1) end',
      'while true do pcall(function() while true do slow() print(1) end end) '
          'end',
      'coroutine.wrap(function() while true do slow() print(1) end end)()',
    ]) {
      final plugins = await start(
        'local text = ("a"):rep(200) '
        'local function slow() text:find(".-.-b\$") end '
        'host.on("e", function() $body end) '
        'host.on("after", function() return "well" end)',
        limits: limits,
      );
      for (final plugin in plugins) {
        final watch = Stopwatch()..start();
        final result = await plugin.emit('e', null);
        expect(result.errors.single.message, 'time limit exceeded');
        expect(watch.elapsedMilliseconds, inInclusiveRange(300, 3000));
        expect((await plugin.emit('after', null)).value, 'well');
      }
    }
  });

  test('a full memory and a coroutine that has ended', () async {
    const limits = PluginLimits(memory: 1024 * 1024);
    final plugins = await start('''
      local dead = coroutine.create(function() end)
      coroutine.resume(dead)
      host.on("e", function()
        local full = {}
        pcall(function() while true do full = {full} end end)
        for i = 1, 50 do
          pcall(function() full = {full} end)
          pcall(coroutine.resume, dead)
          pcall(coroutine.resume, coroutine.running())
        end
      end)
      host.on("after", function() return "well" end)
    ''', limits: limits);
    for (final plugin in plugins) {
      await plugin.emit('e', null);
      expect((await plugin.emit('after', null)).value, 'well');
    }
  });

  test('an error below sort does not keep later calls from waiting', () async {
    final result = await both(
      'pcall(table.sort, {2, 1}, function() coroutine.resume(5) end) '
      'return host.util.later(1)',
    );
    expect(result.value, 1);
  });

  test('a table with many keys that fall together', () async {
    final watch = Stopwatch()..start();
    final result = await both(
      'local t = {} for i = 1, 40000 do t[i * 0x100000001] = i end return t',
    );
    final map = result.value! as Map;
    expect(map.length, 40000);
    expect(map[3 * 0x100000001], 3);
    expect(watch.elapsedMilliseconds, lessThan(5000));
  });

  test('the memory that is told', () async {
    for (final plugin in await start('''
      host.on("take", function() kept = ("x"):rep(3000000) end)
    ''')) {
      final before = plugin.memoryUsed;
      expect(before, inInclusiveRange(10000, 200000));
      await plugin.emit('take', null);
      expect(plugin.memoryUsed - before, inInclusiveRange(2900000, 3300000));
    }
  });
}

int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// With maps in the order of their keys, which Lua does not keep.
Object? _plain(Object? value) => switch (value) {
  Map() => [
    '{',
    ...[
      for (final MapEntry(:key, :value) in value.entries)
        '${_plain(key)}: ${_plain(value)}',
    ]..sort(),
    '}',
  ],
  List() when value is! List<int> => [for (final item in value) _plain(item)],
  _ => '${value.runtimeType} $value',
};

class _Port implements PluginPort {
  final said = <String>[];

  @override
  void print(String text) => said.add('print $text');

  @override
  void subscribe(String pattern) => said.add('on $pattern');

  @override
  void startTimer(int id, num seconds, {required bool repeats}) =>
      said.add('timer $id $seconds $repeats');

  @override
  void stopTimer(int id) => said.add('stop $id');
}
