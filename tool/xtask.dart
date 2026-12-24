/// Task runner entry point: `dart run tool/xtask.dart <gate|task>`.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'ready': pubReady(packages: const ['.']),
      'publish': pubPublish(const PubPackage('.', tag: 'v{{version}}')),
    },
  );
}
