/// Lets AppContainers ask Windows which drive a file is on.
///
/// A Dart program asks that as it starts, and some installations, those of
/// GitHub among them, keep AppContainers from it: `doc/security.md` has more.
/// Needs the rights of an administrator and lasts until Windows restarts.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _Handle = Pointer<Void>;

final _kernel = DynamicLibrary.open('kernel32.dll');
final _security = DynamicLibrary.open('advapi32.dll');

final _createFile = _kernel
    .lookupFunction<
      _Handle Function(
        Pointer<Utf16>,
        Uint32,
        Uint32,
        Pointer<Void>,
        Uint32,
        Uint32,
        _Handle,
      ),
      _Handle Function(
        Pointer<Utf16>,
        int,
        int,
        Pointer<Void>,
        int,
        int,
        _Handle,
      )
    >('CreateFileW');
final _getSecurity = _security
    .lookupFunction<
      Int32 Function(_Handle, Uint32, Pointer<Void>, Uint32, Pointer<Uint32>),
      int Function(_Handle, int, Pointer<Void>, int, Pointer<Uint32>)
    >('GetKernelObjectSecurity');
final _setSecurity = _security
    .lookupFunction<
      Int32 Function(_Handle, Uint32, Pointer<Void>),
      int Function(_Handle, int, Pointer<Void>)
    >('SetKernelObjectSecurity');
final _toText = _security
    .lookupFunction<
      Int32 Function(
        Pointer<Void>,
        Uint32,
        Uint32,
        Pointer<Pointer<Utf16>>,
        Pointer<Uint32>,
      ),
      int Function(
        Pointer<Void>,
        int,
        int,
        Pointer<Pointer<Utf16>>,
        Pointer<Uint32>,
      )
    >('ConvertSecurityDescriptorToStringSecurityDescriptorW');
final _fromText = _security
    .lookupFunction<
      Int32 Function(
        Pointer<Utf16>,
        Uint32,
        Pointer<Pointer<Void>>,
        Pointer<Uint32>,
      ),
      int Function(Pointer<Utf16>, int, Pointer<Pointer<Void>>, Pointer<Uint32>)
    >('ConvertStringSecurityDescriptorToSecurityDescriptorW');

const _dacl = 4; // DACL_SECURITY_INFORMATION

void main(List<String> args) {
  if (!Platform.isWindows) return;
  // READ_CONTROL | WRITE_DAC, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING.
  final device = _createFile(
    r'\\.\MountPointManager'.toNativeUtf16(),
    0x60000,
    3,
    nullptr,
    3,
    0,
    nullptr,
  );
  if (device.address == -1) _fail('open the mount manager');
  final before = _rights(device);
  stdout.writeln('before: $before');
  if (args.contains('--show')) return;

  // All packages, and those with fewer rights: read and execute.
  const containers = ['AC', 'S-1-15-2-2'];
  final after = StringBuffer(before);
  for (final sid in containers) {
    if (!before.contains(';;;$sid)')) after.write('(A;;FX;;;$sid)');
  }
  final updated = calloc<Pointer<Void>>();
  if (_fromText('$after'.toNativeUtf16(), 1, updated, nullptr) == 0 ||
      _setSecurity(device, _dacl, updated.value) == 0) {
    _fail('change its rights');
  }
  stdout.writeln('after:  ${_rights(device)}');
}

String _rights(_Handle device) {
  final size = calloc<Uint32>();
  _getSecurity(device, _dacl, nullptr, 0, size);
  final descriptor = calloc<Uint8>(size.value).cast<Void>();
  final text = calloc<Pointer<Utf16>>();
  if (_getSecurity(device, _dacl, descriptor, size.value, size) == 0 ||
      _toText(descriptor, 1, _dacl, text, nullptr) == 0) {
    _fail('read its rights');
  }
  return text.value.toDartString();
}

Never _fail(String what) {
  stderr.writeln('could not $what: is this an administrator?');
  exit(1);
}
