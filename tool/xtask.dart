/// Task runner entry point: `dart run tool/xtask.dart <gate|task>`.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

const _core = 'packages/lua_plugins_core';
const _engine = 'packages/lua_plugins';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'ready': pubReady(packages: const [_core, _engine]),
      // The release that GitHub shows as the latest is the engine's.
      'publish-core': pubPublish(
        const PubPackage(_core, tag: 'core-v{{version}}', latest: false),
      ),
      'publish': pubPublish(const PubPackage(_engine, tag: 'v{{version}}')),
    },
  );
}
