/// Compiles what is in `native/`: the library, in the build hook, and the
/// program that runs a plugin, in `bin/build_worker.dart`.
library;

import 'dart:io';
import 'dart:isolate';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

const _package = 'lua_plugins';
const _includes = ['native/', 'third_party/lua/'];

/// For a program that runs the code of strangers: a hole in it is to be hard to
/// use, also before the sandbox holds what comes through.
final _hardening = [
  if (!Platform.isWindows) ...[
    '-fstack-protector-strong', '-U_FORTIFY_SOURCE', '-D_FORTIFY_SOURCE=2', //
  ],
  if (Platform.isLinux) '-Wl,-z,relro,-z,now',
];
final _libraries = Platform.isWindows ? ['advapi32', 'userenv'] : ['m'];
final _std = Platform.isWindows ? null : 'c99'; // MSVC has no such option.

/// Lua and the bridge, for a package at [root].
List<String> _engine(Uri root) => [
  'native/lua_bridge.c',
  'native/lvm_counted.c', // It includes lvm.c.
  for (final path in _filesIn(root, 'third_party/lua/'))
    if (path.endsWith('.c') && !path.endsWith('/lvm.c')) path,
];

List<String> _filesIn(Uri root, String directory) => [
  for (final entry in Directory.fromUri(root.resolve(directory)).listSync())
    '$directory${entry.uri.pathSegments.last}',
]..sort();

/// The library that `bindings.dart` calls.
Future<void> buildLibrary(BuildInput input, BuildOutputBuilder output) async {
  if (!input.config.buildCodeAssets) return;
  final sources = _engine(input.packageRoot);
  final target = input.config.code;
  // native_toolchain_c looks for clang alone on Linux.
  if (target.targetOS == OS.linux &&
      target.cCompiler == null &&
      target.targetArchitecture == Architecture.current &&
      !_onPath('clang')) {
    final library = input.outputDirectory.resolve('liblua_bridge.so');
    await _gcc(input.packageRoot, ['-shared', '-fPIC', ...sources], library);
    output.dependencies.addAll([
      for (final directory in _includes)
        for (final path in _filesIn(input.packageRoot, directory))
          input.packageRoot.resolve(path),
    ]);
    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'src/bindings.dart',
        linkMode: DynamicLoadingBundled(),
        file: library,
      ),
    );
    return;
  }
  await CBuilder.library(
    name: 'lua_bridge',
    assetName: 'src/bindings.dart',
    sources: sources,
    includes: _includes,
    defines: _defines(library: true),
    libraries: _libraries,
    std: _std,
  ).run(input: input, output: output);
}

/// The program that runs a plugin, as the file [output].
Future<void> buildWorker(String output) async => buildProgram([
  'native/sandbox.c',
  'native/worker.c',
  ..._engine(await _root()),
], output);

/// A program from [sources], which are in this package.
Future<void> buildProgram(List<String> sources, String output) async {
  final root = await _root();
  final directory = await Directory.systemTemp.createTemp(_package);
  try {
    final Uri program;
    if (Platform.isLinux && !_onPath('clang')) {
      program = directory.uri.resolve('program');
      await _gcc(root, ['-fPIE', '-pie', ..._hardening, ...sources], program);
    } else {
      final builder = BuildInputBuilder()
        ..setupShared(
          packageRoot: root,
          packageName: _package,
          outputDirectoryShared: directory.uri,
          outputFile: directory.uri.resolve('output.json'),
        )
        ..config.setupBuild(linkingEnabled: false)
        ..setupBuildInput()
        ..addExtension(
          CodeAssetExtension(
            targetArchitecture: Architecture.current,
            targetOS: OS.current,
            linkModePreference: LinkModePreference.dynamic,
            macOS: Platform.isMacOS
                ? MacOSCodeConfig(deploymentVersion: AppleVersion(13))
                : null,
          ),
        );
      final input = builder.build();
      await CBuilder.executable(
        name: 'program',
        sources: sources,
        includes: _includes,
        defines: _defines(library: false),
        libraries: _libraries,
        flags: _hardening,
        pie: true,
        std: _std,
      ).run(input: input, output: BuildOutputBuilder());
      program = input.outputDirectory.resolve(
        OS.current.executableFileName('program'),
      );
    }
    // A worker may run from the old file; a new one takes its name.
    await File(output).parent.create(recursive: true);
    final copy = await File.fromUri(program).copy('$output.new');
    await copy.rename(output);
  } finally {
    await directory.delete(recursive: true);
  }
}

Map<String, String?> _defines({required bool library}) => {
  if (!Platform.isWindows)
    'LUA_USE_POSIX': null
  else if (library)
    'LUA_BUILD_AS_DLL': null,
};

Future<Uri> _root() async {
  final library = Uri.parse('package:$_package/$_package.dart');
  return (await Isolate.resolvePackageUri(library))!.resolve('../');
}

bool _onPath(String program) => (Platform.environment['PATH'] ?? '')
    .split(':')
    .any((directory) => File('$directory/$program').existsSync());

/// The same as the builder does, for a system that has gcc alone.
Future<void> _gcc(Uri root, List<String> what, Uri output) async {
  final result = await Process.run('gcc', [
    '-O3', '-std=c99', '-DLUA_USE_POSIX', '-DNDEBUG', //
    for (final directory in _includes) '-I$directory',
    ...what,
    '-o', output.toFilePath(),
    '-lm',
  ], workingDirectory: root.toFilePath());
  if (result.exitCode != 0) {
    throw StateError('gcc failed:\n${result.stderr}');
  }
}
