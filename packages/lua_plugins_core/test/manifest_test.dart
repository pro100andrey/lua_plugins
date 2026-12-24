import 'dart:io';

import 'package:lua_plugins_core/lua_plugins_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(
    () async => dir = await Directory.systemTemp.createTemp('lua_manifest'),
  );
  tearDown(() => dir.delete(recursive: true));

  group('manifest', () {
    test('hands on the fields it does not know', () {
      final manifest = PluginManifest.parse(
        '{"id": "tm", "version": "1.0.0", "api": 1, "panel": {"title": "t"},'
        ' "permissions": ["panes.list"]}',
      );
      expect(manifest.permissions, {'panes.list'});
      expect(manifest.fields, {
        'api': 1,
        'panel': {'title': 't'},
      });
    });

    test('takes ids that begin with a letter', () {
      PluginManifest named(String id) => PluginManifest(id: id, version: '1');
      for (final id in ['a', 'a-1_b', 'a' * 64]) {
        expect(named(id).id, id);
      }
      for (final id in ['', '1a', '-a', '_a', 'A', 'a.b', 'a' * 65]) {
        expect(() => named(id), throwsFormatException, reason: id);
      }
    });

    test('is 64 KiB at most', () async {
      await File(p.join(dir.path, 'main.lua')).writeAsString('');
      final manifest = File(p.join(dir.path, 'plugin.json'));
      String sized(int size) {
        const head = '{"id": "p", "version": "1", "x": "';
        return '$head${'y' * (size - head.length - 2)}"}';
      }

      await manifest.writeAsString(sized(64 * 1024));
      expect((await PluginSource.read(dir.path)).manifest.id, 'p');
      await manifest.writeAsString(sized(64 * 1024 + 1));
      await expectLater(PluginSource.read(dir.path), throwsFormatException);
    });
  });
}
