import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final windows = input.config.code.targetOS == OS.windows;
    final luaSources =
        Directory.fromUri(input.packageRoot.resolve('third_party/lua/'))
            .listSync()
            .map((e) => e.uri.pathSegments.last)
            .where((name) => name.endsWith('.c'))
            .map((name) => 'third_party/lua/$name')
            .toList()
          ..sort();

    await CBuilder.library(
      name: 'lua_bridge',
      assetName: 'src/bindings.dart',
      sources: ['native/lua_bridge.c', 'native/worker.c', ...luaSources],
      includes: ['third_party/lua'],
      defines: {
        if (windows) 'LUA_BUILD_AS_DLL': null else 'LUA_USE_POSIX': null,
      },
      libraries: windows ? ['advapi32', 'userenv'] : ['m'],
      std: windows ? null : 'c99', // MSVC has no such option.
    ).run(input: input, output: output);
  });
}
