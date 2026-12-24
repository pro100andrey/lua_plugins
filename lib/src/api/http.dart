import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../host_module.dart';
import '../rate_limit.dart';

/// What a request of [httpModule] may take.
class HttpLimits {
  /// The limits, each with its default.
  const HttpLimits({
    this.timeout = const Duration(seconds: 5),
    this.maxRequestBody = 256 * 1024,
    this.maxResponseBody = 1024 * 1024,
    this.allowInsecure = false,
    this.allowPrivateNetwork = false,
  });

  /// For the whole request. Keep it below `PluginLimits.timeout`: when that
  /// expires, the plugin is killed instead of getting an error.
  final Duration timeout;

  /// Bytes of the body of a request.
  final int maxRequestBody;

  /// Bytes of the body of a response, after decompression.
  final int maxResponseBody;

  /// Allows `http://`.
  final bool allowInsecure;

  /// Allows addresses of this computer and the local network.
  final bool allowPrivateNetwork;
}

/// HTTP requests to hosts the plugin was granted, as `http:<host>` or
/// `http:<host>:<port>`:
///
/// ```lua
/// local response = host.http.get("https://example.com/", { accept = "*/*" })
/// local response = host.http.request({
///   method = "POST", url = "https://example.com/", headers = {}, body = "",
/// })
/// -- response.status, response.headers["content-type"], response.body
/// ```
///
/// Redirects are returned, not followed: the plugin may request the new
/// address, which is then checked like any other.
HostModule httpModule({
  HttpLimits limits = const HttpLimits(),
  RateLimit rateLimit = const RateLimit(20, perSecond: 2),
}) {
  final client = HttpClient()
    ..userAgent = 'lua_plugins'
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, _, _) async =>
        ConnectionTask.fromSocket(_connect(uri, limits), () {});

  return HostModule(
    'http',
    permission: 'http',
    rateLimit: rateLimit,
    onDispose: () => client.close(force: true),
    (plugin) {
      final hosts = plugin.scopes('http');
      return {
        'get': (args) async => _send(client, hosts, limits, {
          'url': args.firstOrNull,
          'headers': args.elementAtOrNull(1),
        }),
        'request': (args) async => _send(client, hosts, limits, switch (args) {
          [final Map<Object?, Object?> options] => options,
          _ => throw 'usage: host.http.request({ url = ..., ... })',
        }),
      };
    },
  );
}

const _methods = {'GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'};

/// Headers that control the connection rather than describe the request.
const _reservedHeaders = {
  'connection', 'content-length', 'expect', 'host', 'keep-alive', //
  'proxy-authorization', 'proxy-connection', 'te', 'trailer',
  'transfer-encoding', 'upgrade',
};

Future<Map<String, Object?>> _send(
  HttpClient client,
  Set<String> hosts,
  HttpLimits limits,
  Map<Object?, Object?> options,
) async {
  final uri = _checkUrl(options['url'], hosts, limits);
  final method = options['method'] ?? 'GET';
  if (!_methods.contains(method)) throw 'unsupported HTTP method';
  final body = switch (options['body']) {
    null => null,
    final String text => utf8.encode(text),
    final Uint8List bytes => bytes,
    _ => throw 'request body must be a string',
  };
  if (body != null && body.length > limits.maxRequestBody) {
    throw 'request body is larger than ${limits.maxRequestBody} bytes';
  }
  final headers = _checkHeaders(options['headers']);

  HttpClientRequest? request;
  var expired = false;
  Future<Map<String, Object?>> exchange() async {
    final opened = request = await client.openUrl(method as String, uri);
    if (expired) {
      opened.abort();
      throw 'request timed out';
    }
    opened.followRedirects = false;
    try {
      headers.forEach(opened.headers.set);
    } on FormatException {
      opened.abort();
      throw 'invalid HTTP header';
    }
    if (body != null) {
      opened.contentLength = body.length;
      opened.add(body);
    }
    final response = await opened.close();
    final content = BytesBuilder(copy: false);
    await for (final chunk in response) {
      // Leaving the loop closes the connection.
      if (content.length + chunk.length > limits.maxResponseBody) {
        throw 'response is larger than ${limits.maxResponseBody} bytes';
      }
      content.add(chunk);
    }
    final responseHeaders = <String, Object?>{};
    response.headers.forEach((name, values) {
      responseHeaders[name] = values.join(', ');
    });
    return {
      'status': response.statusCode,
      'headers': responseHeaders,
      'body': content.takeBytes(),
    };
  }

  try {
    return await exchange().timeout(
      limits.timeout,
      onTimeout: () {
        expired = true;
        request?.abort();
        throw 'request timed out';
      },
    );
  } on IOException {
    // The original text has addresses and ports.
    throw 'connection to ${uri.host} failed';
  }
}

Uri _checkUrl(Object? url, Set<String> hosts, HttpLimits limits) {
  final uri = url is String ? Uri.tryParse(url) : null;
  if (uri == null || uri.host.isEmpty) throw 'invalid URL';
  if (uri.scheme != 'https' &&
      !(uri.scheme == 'http' && limits.allowInsecure)) {
    throw 'only https URLs are allowed';
  }
  if (uri.userInfo.isNotEmpty) throw 'URL must not contain a password';
  final isDefaultPort = uri.port == (uri.scheme == 'https' ? 443 : 80);
  final host = isDefaultPort ? uri.host : '${uri.host}:${uri.port}';
  if (!hosts.contains(host)) throw 'permission "http:$host" is not granted';
  return uri;
}

Map<String, String> _checkHeaders(Object? headers) {
  if (headers == null) return const {};
  if (headers is! Map) throw 'headers must be a table';
  final checked = <String, String>{};
  for (final MapEntry(:key, :value) in headers.entries) {
    if (key is! String || value is! String) {
      throw 'header names and values must be strings';
    }
    if (_reservedHeaders.contains(key.toLowerCase())) {
      throw 'header "$key" cannot be set';
    }
    checked[key] = value;
  }
  return checked;
}

/// Connects to an address that was checked here. Checking the host name and
/// letting the client resolve it again would allow DNS to answer differently
/// the second time.
Future<Socket> _connect(Uri uri, HttpLimits limits) async {
  final addresses = await InternetAddress.lookup(uri.host);
  final allowed = limits.allowPrivateNetwork
      ? addresses
      : addresses.where(isPublicAddress).toList();
  if (allowed.isEmpty) throw const SocketException('no public address');
  // Many networks announce IPv6 without having it.
  allowed.sort((a, b) => a.rawAddress.length - b.rawAddress.length);

  Object? failure;
  for (final address in allowed) {
    try {
      final socket = await Socket.connect(
        address,
        uri.port,
        timeout: limits.timeout ~/ 2,
      );
      if (uri.scheme != 'https') return socket;
      return await SecureSocket.secure(socket, host: uri.host);
    } on IOException catch (e) {
      failure = e;
    }
  }
  throw failure!;
}

/// Whether [address] belongs to the public internet.
bool isPublicAddress(InternetAddress address) {
  final raw = address.rawAddress;
  bool within(List<int> prefix, int bits) {
    for (var i = 0; i < bits; i++) {
      final mask = 0x80 >> (i % 8);
      if ((raw[i ~/ 8] & mask) != (prefix[i ~/ 8] & mask)) return false;
    }
    return true;
  }

  if (raw.length == 4) {
    return !within([0], 8) &&
        !within([10], 8) &&
        !within([100, 64], 10) &&
        !within([127], 8) &&
        !within([169, 254], 16) &&
        !within([172, 16], 12) &&
        !within([192, 0, 0], 24) &&
        !within([192, 0, 2], 24) &&
        !within([192, 168], 16) &&
        !within([198, 18], 15) &&
        !within([198, 51, 100], 24) &&
        !within([203, 0, 113], 24) &&
        !within([224], 3); // Multicast and reserved.
  }
  return within([0x20], 3) && // Global unicast, except what embeds IPv4:
      !within([0x20, 0x01, 0, 0], 32) && // Teredo
      !within([0x20, 0x02], 16) && // 6to4
      !within([0x20, 0x01, 0x0d, 0xb8], 32); // Documentation.
}
