import 'dart:convert';

import '../host_module.dart';

/// `host.json.encode(value)` and `host.json.decode(text)`.
HostModule jsonModule() => HostModule(
  'json',
  (_) => {
    'encode': (args) => jsonEncode(args.firstOrNull),
    'decode': (args) {
      final text = args.firstOrNull;
      if (text is! String) throw 'json.decode expects a UTF-8 string';
      try {
        return jsonDecode(text);
      } on FormatException catch (e) {
        throw 'invalid JSON: ${e.message}';
      }
    },
  },
);
