import 'dart:convert';
import 'dart:io';

import 'package:lua_plugins/lua_plugins.dart';
import 'package:lua_plugins/src/api/http.dart' show isPublicAddress;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A plugin whose handler returns its result or the error as text.
PluginSource plugin(
  String handler, {
  String id = 'p',
  Set<String> permissions = const {},
}) => PluginSource(
  PluginManifest(id: id, version: '1', permissions: permissions),
  {
    'main':
        '''
      host.on("e", function(x)
        local ok, result = pcall(function() $handler end)
        if ok then return result end
        return "error: " .. tostring(result)
      end)''',
  },
);

void main() {
  late PluginHost host;
  late Directory dir;

  PluginHost createHost(
    List<HostModule> modules, {
    bool Function(PluginManifest, String)? approve,
  }) => host = PluginHost(
    modules: modules,
    approve: approve ?? (_, _) => true,
    onError: (_, _, e) => fail('$e'),
  );

  Future<Object?> emit([Object? payload, String id = 'p']) async =>
      (await host.emit('e', payload))[id];

  setUp(() async => dir = await Directory.systemTemp.createTemp('lua_api'));
  tearDown(() async {
    host.dispose();
    await dir.delete(recursive: true);
  });

  group('storage', () {
    const setAndList = '''
      host.storage.set(x[1], x[2])
      return host.storage.keys()''';

    test('persists values and keeps plugins apart', () async {
      const roundTrip = '''
        local old = host.storage.get("k")
        host.storage.set("k", x)
        return old''';
      final value = {
        'list': [1, 2.5, 'ж'],
        'on': true,
      };
      createHost([storageModule(dir.path)]);
      await host.load(plugin(roundTrip, id: 'a', permissions: {'storage'}));
      await host.load(plugin(roundTrip, id: 'b', permissions: {'storage'}));
      expect(await host.emit('e', value), isEmpty);
      host.dispose();

      createHost([storageModule(dir.path)]);
      await host.load(plugin(roundTrip, id: 'a', permissions: {'storage'}));
      expect(await emit('new', 'a'), value);
      expect(await emit(null, 'a'), 'new');
    });

    test('enforces the quota and frees space', () async {
      createHost([storageModule(dir.path, quota: 1000)]);
      await host.load(plugin(setAndList, permissions: {'storage'}));
      expect(await emit(['a', 'x' * 600]), ['a']);
      expect(await emit(['b', 'x' * 600]), contains('quota of 1000 bytes'));
      expect(await emit(['a', 'x' * 900]), ['a']);
      expect(await emit(['a']), isEmpty);
      expect(await emit(['b', 'x' * 600]), ['b']);
    });

    test('rejects bad keys and values', () async {
      createHost([storageModule(dir.path)]);
      await host.load(plugin(setAndList, permissions: {'storage'}));
      expect(await emit([1, 1]), contains('key must be a string'));
      expect(await emit(['k' * 257, 1]), contains('key is too long'));
      await host.reload(
        'p',
        plugin('host.storage.set("f", print)', permissions: {'storage'}),
      );
      expect(await emit(), contains('cannot be stored'));
    });

    test('writes changes together, after a delay', () async {
      final file = File(p.join(dir.path, 'plugin-p.json'));
      createHost([
        storageModule(dir.path, saveDelay: const Duration(seconds: 1)),
      ]);
      await host.load(plugin(setAndList, permissions: {'storage'}));
      for (var i = 0; i < 50; i++) {
        await emit(['k', i]);
      }
      expect(file.existsSync(), isFalse);
      while (!file.existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final written = file.lastModifiedSync();
      expect(jsonDecode(file.readAsStringSync()), {'k': 49});

      // Nothing new to write.
      host.dispose();
      expect(file.lastModifiedSync(), written);
    });

    test('a failed write is reported and does not lose data', () async {
      final blocked = p.join(dir.path, 'blocked');
      File(blocked).writeAsStringSync('a file where a directory should be');
      createHost([
        storageModule(blocked, saveDelay: const Duration(milliseconds: 20)),
      ]);
      await host.load(plugin(setAndList, permissions: {'storage'}));
      expect(await emit(['a', 1]), ['a']);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await emit(['b', 2]), contains('cannot be written'));
      expect(host.dispose, throwsA(isA<FileSystemException>()));

      File(blocked).deleteSync();
      host.dispose();
      final file = File(p.join(blocked, 'plugin-p.json'));
      expect(jsonDecode(file.readAsStringSync()), {'a': 1});
    });

    test('is JSON where the host wants it, saved at sleep', () async {
      final file = File(p.join(dir.path, 'p', 'storage.json'));
      createHost([
        storageModule(
          dir.path,
          saveDelay: const Duration(hours: 1),
          file: (id) => File(p.join(dir.path, id, 'storage.json')),
        ),
      ]);
      await host.load(plugin(setAndList, permissions: {'storage'}));
      await emit([
        'k',
        {'a': true},
      ]);
      expect(file.existsSync(), isFalse);
      expect(await host.sleep('p'), isTrue);
      expect(jsonDecode(file.readAsStringSync()), {
        'k': {'a': true},
      });
    });

    test('takes what JSON holds and counts its bytes', () async {
      createHost([storageModule(dir.path, quota: 100)]);
      await host.load(
        plugin(
          '''
          local refused = {}
          local t = {}
          t[5] = 1
          for _, value in ipairs({"\\255", {s = "\\255"}, {"\\255"}, t, 0/0}) do
            local ok, e = pcall(host.storage.set, "k", value)
            refused[#refused + 1] = not ok and e:match("cannot be stored") ~= nil
          end
          host.storage.set("k", string.rep("ж", 10))
          refused[#refused + 1] = host.storage.usage().used
          return refused''',
          permissions: {'storage'},
        ),
      );
      // "k" and twenty bytes of text, each in quotes.
      expect(await emit(), [true, true, true, true, true, 25]);
    });

    test('reports a damaged file', () async {
      File(p.join(dir.path, 'plugin-p.json')).writeAsStringSync('garbage');
      createHost([storageModule(dir.path)]);
      await host.load(
        plugin('return host.storage.get("k")', permissions: {'storage'}),
      );
      expect(await emit(), contains('cannot be read'));
    });
  });

  group('http', () {
    late HttpServer server;
    late String origin;
    const local = HttpLimits(
      allowInsecure: true,
      allowPrivateNetwork: true,
      timeout: Duration(seconds: 1),
      maxResponseBody: 1000,
      maxRequestBody: 1000,
    );
    const request = 'return host.http.request(x)';

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origin = 'http://localhost:${server.port}';
      server.listen((request) async {
        final response = request.response;
        switch (request.uri.path) {
          case '/echo':
            response.headers.set('x-method', request.method);
            response.headers.set(
              'x-test',
              request.headers.value('x-test') ?? 'none',
            );
            await response.addStream(request);
          case '/redirect':
            response.statusCode = 302;
            response.headers.set('location', 'http://169.254.169.254/');
          case '/large':
            response.add(List.filled(5000, 0x78));
          case '/bomb':
            response.headers.set('content-encoding', 'gzip');
            response.add(gzip.encode(List.filled(1000000, 0)));
          case '/slow':
            return; // Never answers.
        }
        await response.close().catchError((_) {});
      });
    });
    tearDown(() => server.close(force: true));

    Future<void> load({HttpLimits limits = local, Set<String>? hosts}) async {
      createHost([httpModule(limits: limits)]);
      final granted = hosts ?? {'localhost:${server.port}'};
      await host.load(
        plugin(request, permissions: {for (final h in granted) 'http:$h'}),
      );
    }

    test('sends and receives', () async {
      await load();
      final response = await emit({
        'url': '$origin/echo',
        'method': 'POST',
        'headers': {'x-test': 'yes'},
        'body': 'привет',
      });
      expect(
        response,
        isA<Map<Object?, Object?>>()
            .having((r) => r['status'], 'status', 200)
            .having((r) => r['body'], 'body', 'привет')
            .having((r) => (r['headers'] as Map)['x-method'], 'method', 'POST')
            .having((r) => (r['headers'] as Map)['x-test'], 'header', 'yes'),
      );
    });

    test('allows only granted hosts and ports', () async {
      await load();
      for (final url in [
        'http://example.com/',
        'http://127.0.0.1:${server.port}/echo',
        'http://localhost:1/',
        'http://localhost:${server.port}.example.com/',
      ]) {
        expect(
          await emit({'url': url}),
          anyOf(contains('is not granted'), contains('invalid URL')),
          reason: url,
        );
      }
      expect(
        await emit({'url': 'http://x@localhost:${server.port}/'}),
        contains('password'),
      );
    });

    test('a bare "http" permission grants no host', () async {
      createHost([httpModule(limits: local)]);
      await host.load(plugin(request, permissions: {'http'}));
      expect(await emit({'url': '$origin/echo'}), contains('is not granted'));
    });

    test('reload applies the hosts of the new version', () async {
      await load(hosts: {'example.com'});
      expect(await emit({'url': '$origin/echo'}), contains('is not granted'));
      await host.reload(
        'p',
        plugin(request, permissions: {'http:localhost:${server.port}'}),
      );
      expect(await emit({'url': '$origin/echo'}), isA<Map<Object?, Object?>>());
    });

    test('defaults refuse http and the local network', () async {
      await load(limits: const HttpLimits());
      expect(await emit({'url': '$origin/echo'}), contains('only https'));
      host.dispose();
      await load(limits: const HttpLimits(allowInsecure: true));
      expect(
        await emit({'url': '$origin/echo'}),
        contains('connection to localhost failed'),
      );
    });

    test('does not follow redirects', () async {
      await load();
      expect(
        await emit({'url': '$origin/redirect'}),
        isA<Map<Object?, Object?>>().having((r) => r['status'], 'status', 302),
      );
    });

    test('limits sizes and time', () async {
      await load();
      const large = 'response is larger than 1000 bytes';
      expect(await emit({'url': '$origin/large'}), contains(large));
      expect(await emit({'url': '$origin/bomb'}), contains(large));
      expect(await emit({'url': '$origin/slow'}), contains('timed out'));
      expect(
        await emit({'url': origin, 'method': 'POST', 'body': 'x' * 1001}),
        contains('request body is larger'),
      );
    });

    test('rejects bad requests', () async {
      await load();
      final url = '$origin/echo';
      for (final (options, error) in [
        (<String, Object?>{}, 'invalid URL'),
        ({'url': 'file:///etc/passwd'}, 'invalid URL'),
        ({'url': url, 'method': 'CONNECT'}, 'unsupported HTTP method'),
        ({'url': url, 'body': 1}, 'must be a string'),
        (
          {
            'url': url,
            'headers': {'Host': 'a'},
          },
          'cannot be set',
        ),
        (
          {
            'url': url,
            'headers': {'a': 'b\r\nc: d'},
          },
          'invalid HTTP header',
        ),
      ]) {
        expect(await emit(options), contains(error), reason: '$options');
      }
      expect(await emit({'url': url}), isA<Map<Object?, Object?>>());
    });

    test('tells public addresses from others', () {
      bool isPublic(String text) => isPublicAddress(InternetAddress(text));
      for (final text in [
        '8.8.8.8', '172.15.0.1', '172.32.0.1', '100.128.0.1', //
        '2606:4700::1111',
      ]) {
        expect(isPublic(text), isTrue, reason: text);
      }
      for (final text in [
        '0.0.0.0', '10.1.2.3', '100.64.0.1', '127.0.0.1', '169.254.169.254', //
        '172.16.0.1', '172.31.255.255', '192.168.1.1', '224.0.0.1',
        '255.255.255.255', '::', '::1', '::ffff:127.0.0.1', '64:ff9b::7f00:1',
        'fe80::1', 'fd00::1', 'ff02::1', '2002:7f00:1::', '2001::1',
      ]) {
        expect(isPublic(text), isFalse, reason: text);
      }
    });
  });

  test('json converts both ways and reports errors', () async {
    createHost([jsonModule()]);
    await host.load(plugin('return host.json.encode(host.json.decode(x))'));
    const text = '{"a":[1,2.5,"ж"],"b":true}';
    expect(jsonDecode(await emit(text) as String), jsonDecode(text));
    expect(await emit('{'), contains('invalid JSON'));
  });

  group('rate limit', () {
    HostModule counter(RateLimit limit) => HostModule(
      'api',
      rateLimit: limit,
      (_) => {'call': (_) => 'ok', 'wait': (_) async => 'ok'},
    );

    test('stops a burst, then recovers; reload does not help', () async {
      createHost([counter(const RateLimit(3, perSecond: 5))]);
      const call = 'host.api.wait() return host.api.call()';
      await host.load(plugin(call));
      await host.load(plugin(call, id: 'other'));
      expect(await host.emit('e'), {'p': 'ok', 'other': 'ok'});
      expect(await emit(), contains('too many calls to host.api'));
      await host.reload('p', plugin(call));
      expect(await emit(), contains('too many calls to host.api'));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(await emit(), 'ok');
    });

    test('drops excessive output instead of failing', () async {
      final lines = <String>[];
      host = PluginHost(modules: [], onPrint: (_, text) => lines.add(text));
      await host.load(plugin('for i = 1, 5000 do print(i) end return "done"'));
      expect(await emit(), 'done');
      expect(lines.length, inInclusiveRange(201, 1000));
      expect(lines, contains(contains('too much output')));
    });
  });
}
