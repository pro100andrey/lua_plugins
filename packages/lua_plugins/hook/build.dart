import 'package:hooks/hooks.dart';
import 'package:lua_plugins/src/native_build.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    await buildLibrary(input, output);
  });
}
