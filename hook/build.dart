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

    final sources = ['native/lua_bridge.c', 'native/worker.c', ...luaSources];
    final target = input.config.code;
    // native_toolchain_c looks for clang alone on Linux.
    if (target.targetOS == OS.linux &&
        target.cCompiler == null &&
        target.targetArchitecture == Architecture.current &&
        !_onPath('clang')) {
      await _buildWithGcc(input, output, sources);
      return;
    }

    await CBuilder.library(
      name: 'lua_bridge',
      assetName: 'src/bindings.dart',
      sources: sources,
      includes: ['third_party/lua'],
      defines: {
        if (windows) 'LUA_BUILD_AS_DLL': null else 'LUA_USE_POSIX': null,
      },
      libraries: windows ? ['advapi32', 'userenv'] : ['m'],
      std: windows ? null : 'c99', // MSVC has no such option.
    ).run(input: input, output: output);
  });
}

bool _onPath(String program) => (Platform.environment['PATH'] ?? '')
    .split(':')
    .any((directory) => File('$directory/$program').existsSync());

/// The same build as below, for a system that has gcc alone.
Future<void> _buildWithGcc(
  BuildInput input,
  BuildOutputBuilder output,
  List<String> sources,
) async {
  final library = input.outputDirectory.resolve('liblua_bridge.so');
  final result = await Process.run('gcc', [
    '-shared', '-fPIC', '-O3', '-std=c99', //
    '-DLUA_USE_POSIX', '-Ithird_party/lua',
    ...sources,
    '-o', library.toFilePath(),
    '-lm',
  ], workingDirectory: input.packageRoot.toFilePath());
  if (result.exitCode != 0) {
    throw StateError('gcc failed:\n${result.stderr}');
  }
  output.dependencies.addAll([
    for (final path in sources) input.packageRoot.resolve(path),
  ]);
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/bindings.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ),
  );
}
