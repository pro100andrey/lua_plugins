import 'dart:typed_data';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:lua_plugins_core/wire.dart';
import 'package:test/test.dart';

Matcher luaError(String text) => throwsA(
  isA<LuaException>().having((e) => e.message, 'message', contains(text)),
);

void main() {
  late LuaRuntime lua;
  setUp(() => lua = LuaRuntime());
  tearDown(() => lua.dispose());

  group('values', () {
    test('survive a round trip', () async {
      lua.setGlobal('echo', (List<Object?> args) => args.single);
      final echo = lua.compile('return echo(...)');
      for (final value in <Object?>[
        null,
        true,
        42,
        -9223372036854775808,
        1.5,
        'привет \u0000 мир',
        '',
        Uint8List.fromList([0xff, 0x00, 0xfe]),
        [
          1,
          'two',
          [3.0],
        ],
        {
          'a': {
            'b': [1, 2],
          },
          7: 'x',
        },
      ]) {
        expect(await echo.call([value]), value);
      }
    });

    test('only a pure sequence becomes a List', () async {
      expect(await lua.run('return {1, 2, x = 3}'), {1: 1, 2: 2, 'x': 3});
      expect(await lua.run('return {x = 3}'), {'x': 3});
      expect(await lua.run('return {[2] = "b", [1] = "a"}'), ['a', 'b']);
      expect(await lua.run('return {}'), isEmpty);
    });

    test('strings of any size and alphabet survive', () async {
      final echo = lua.compile('return ...');
      for (final size in [1023, 1024, 1025, 100000]) {
        for (final text in ['x' * size, '${'x' * (size - 1)}ж']) {
          expect(await echo.call([text]), text);
          final frame = encodeFrame([text, 1]);
          expect(decodeBody(frame.sublist(4)), [text, 1]);
        }
      }
    });

    test('a reused Lua thread starts clean', () async {
      final count = lua.compile('return select("#", ...)');
      expect(count.callSync([1, 2, 3]), 3);
      expect(count.callSync(), 0);
      await expectLater(lua.run('error("x")'), luaError('x'));
      expect(count.callSync([1]), 1);
    });

    test('Lua functions are callable from Dart', () async {
      final add = await lua.run('return function(a, b) return a + b end');
      expect((add as LuaFunction).callSync([2, 3]), 5);
    });

    test('unsupported values are errors, not crashes', () async {
      await expectLater(
        lua.run('local t = {}; t.t = t; return t'),
        throwsArgumentError,
      );
      expect(() => lua.setGlobal('x', {null: 1}), throwsArgumentError);
      expect(() => lua.setGlobal('x', {double.nan: 1}), throwsArgumentError);
      expect(() => lua.setGlobal('x', [Object()]), throwsArgumentError);
      expect(await lua.run('return 1'), 1);
    });
  });

  group('errors', () {
    test('carry position and traceback', () async {
      await expectLater(
        lua.run('local x = nil\nreturn x.y', name: 'p.lua'),
        throwsA(
          isA<LuaException>()
              .having((e) => e.message, 'message', startsWith('p.lua:2:'))
              .having((e) => e.traceback, 'traceback', contains('stack')),
        ),
      );
      expect(() => lua.compile('x ='), luaError('unexpected symbol'));
    });

    test('Dart exceptions can be caught in Lua', () async {
      lua.setGlobal('fail', (List<Object?> _) => throw 'boom');
      expect(await lua.run('local ok, e = pcall(fail); return {ok, e}'), [
        false,
        contains('boom'),
      ]);
      await expectLater(
        lua.run('\nfail()', name: 'p.lua'),
        luaError('p.lua:2: boom'),
      );
    });

    test('a caught error does not poison later calls', () async {
      lua.setGlobal('fail', (List<Object?> _) => throw 'boom');
      for (var i = 0; i < 10000; i++) {
        await expectLater(lua.run('fail()'), throwsA(isA<LuaException>()));
      }
      expect(await lua.run('return 1'), 1);
    });
  });

  group('async host functions', () {
    setUp(() {
      lua.setGlobal('sleep', (List<Object?> args) async {
        await Future<void>.delayed(Duration(milliseconds: args[0] as int));
        if (args[1] == 'fail') throw 'late boom';
        return args[1];
      });
    });

    test('look synchronous to Lua', () async {
      expect(await lua.run('return sleep(1, "a") .. sleep(1, "b")'), 'ab');
    });

    test('report errors through pcall', () async {
      expect(
        await lua.run('local ok, e = pcall(sleep, 1, "fail"); return {ok, e}'),
        [false, contains('late boom')],
      );
    });

    test('let calls interleave', () async {
      final f = lua.compile('''
        local ms, name = ...
        order = (order or "") .. name
        sleep(ms, name)
        order = order .. name
        return order''');
      final results = await Future.wait([
        f.call([40, 'a']),
        f.call([5, 'b']),
      ]);
      expect(results, ['abba', 'abb']);
    });

    test('are refused where Lua cannot suspend', () async {
      expect(() => lua.compile('sleep(1)').callSync(), luaError('synchronous'));
      await expectLater(
        lua.run('("x"):gsub("x", function() sleep(1) end)'),
        luaError('C boundary'),
      );
    });

    test('dispose while awaiting fails the call', () async {
      final result = expectLater(lua.run('sleep(5)'), luaError('disposed'));
      lua.dispose();
      await result;
    });
  });

  group('sandbox', () {
    test('hides dangerous functions', () async {
      for (final name in [
        'io',
        'debug',
        'package',
        'require',
        'load',
        'loadfile',
        'dofile',
        'print',
        'collectgarbage',
        'string.dump',
      ]) {
        expect(await lua.run('return $name'), isNull, reason: name);
      }
    });

    test('gives the time, and nothing else of the system', () async {
      expect(
        await lua.run(
          'local names = {} for name in pairs(os) do names[#names + 1] = name '
          'end table.sort(names) return names',
        ),
        ['clock', 'date', 'difftime', 'time'],
      );
      final time = await lua.run('return os.time()') as int;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(time, closeTo(now, 5));
      expect(
        await lua.run('return os.date("%Y-%m-%d %H:%M", 1766600000)'),
        DateTime.fromMillisecondsSinceEpoch(
          1766600000000,
        ).toString().substring(0, 16),
      );
    });

    test('rejects bytecode', () {
      expect(() => lua.compile('\x1bLua'), luaError('attempt to load'));
    });

    test('rejects finalizers', () async {
      await expectLater(
        lua.run('setmetatable({}, {__gc = function() end})'),
        luaError('__gc'),
      );
    });

    test('stops infinite loops, even behind pcall and coroutines', () async {
      for (final code in [
        'while true do end',
        'while true do pcall(function() while true do end end) end',
        'while true do coroutine.wrap(function() while true do end end)() end',
        'local function f() return f() end f()',
        'repeat until false',
        '::again:: goto again',
        'for i = 1, math.huge do end',
        'for _ in function() return 1 end do end',
        // Run by an error while the hook that raised it is still there.
        'xpcall(function() while true do end end, '
            'function() while true do end end)',
        'local function f() xpcall(f, f) while true do end end f()',
        'local co = coroutine.create(function() '
            'local _ <close> = setmetatable({}, {__close = function() '
            'while true do end end}) while true do end end) '
            'coroutine.resume(co) coroutine.close(co) while true do end',
        // Enters functions without a call or a jump.
        'local t = setmetatable({[0] = 1}, {__index = function(t, k) '
            'local a = t[k - 1] local b = t[k - 1] return a end}) return t[60]',
        'local mt = {} mt.__add = function(a, b) if b == 0 then return a end '
            'local x = a + (b - 1) return a + (b - 1) end '
            'return setmetatable({}, mt) + 60',
      ]) {
        await expectLater(lua.run(code), luaError('instruction limit'));
      }
      expect(await lua.run('return 1'), 1);
    });

    test('limits memory', () async {
      await expectLater(
        lua.run(
          'local t = {} while true do t[#t + 1] = ("x"):rep(1e5) .. #t end',
        ),
        luaError('not enough memory'),
      );
      await expectLater(
        lua.run('("x"):rep(1e9)'),
        luaError('not enough memory'),
      );
      expect(await lua.run('return 1'), 1);
      expect(lua.memoryUsed, lessThan(16 * 1024 * 1024));
    });

    test('survives deep Lua and Lua/Dart recursion', () async {
      await expectLater(
        lua.run('local function f() return 1 + f() end f()'),
        // The memory limit is reached before the Lua stack limit.
        luaError('not enough memory'),
      );
      lua.setGlobal('callback', (List<Object?> args) {
        return (args[0] as LuaFunction).callSync();
      });
      await expectLater(
        lua.run('local function f() return callback(f) end f()'),
        luaError('stack overflow'),
      );
      expect(await lua.run('return 1'), 1);
    });
  });
}
