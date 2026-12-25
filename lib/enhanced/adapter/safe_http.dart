import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;

enum AdapterFailureKind {
  policy,
  network,
  timeout,
  http,
  cancelled,
  invalidPackage,
  integrity,
  unsupported,
  structure,
  missingField,
  invalidLink,
}

/// Contains only controlled messages and never includes a locator or response.
final class AdapterFailure implements Exception {
  const AdapterFailure(this.kind, this.stage, this.message, {this.status});
  final AdapterFailureKind kind;
  final String stage;
  final String message;
  final int? status;
  @override
  String toString() => '[$stage / ${kind.name}] $message';
}

final class AdapterCancel {
  bool _cancelled = false;
  final _listeners = <void Function()>{};
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  void check(String stage) {
    if (_cancelled) {
      throw AdapterFailure(AdapterFailureKind.cancelled, stage, '请求已取消');
    }
  }

  void Function() _watch(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }
}

/// An exact origin allowlist. DNS/IP and redirect checks also run per request.
final class AdapterNetworkPolicy {
  AdapterNetworkPolicy(Iterable<String> declarations)
    : origins = Set.unmodifiable(declarations.map(_declaredOrigin)) {
    if (origins.isEmpty || origins.length > 8) _reject();
  }
  final Set<String> origins;
  static final _domain = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  static Never _reject() => throw const AdapterFailure(
    AdapterFailureKind.policy,
    '网络权限',
    '地址不符合公共目标或未获授权',
  );
  static String _declaredOrigin(String input) {
    final uri = Uri.tryParse(input);
    if (uri == null ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      _reject();
    }
    return _origin(uri);
  }

  static String _origin(Uri uri) {
    final host = uri.host;
    final https = uri.scheme == 'https';
    if (uri.toString().length > 8192 ||
        !uri.hasAuthority ||
        (!https && uri.scheme != 'http') ||
        uri.authority.contains('@') ||
        uri.port != (https ? 443 : 80) ||
        host.length > 253 ||
        !_domain.hasMatch(host) ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal') ||
        host.endsWith('.home') ||
        host.endsWith('.lan') ||
        host.endsWith('.test') ||
        host.endsWith('.onion') ||
        host == 'home.arpa' ||
        host.endsWith('.home.arpa')) {
      _reject();
    }
    return '${uri.scheme}://$host';
  }

  Uri check(Uri target) {
    if (!origins.contains(_origin(target))) _reject();
    return target.removeFragment();
  }
}

final class AdapterHttpResponse {
  const AdapterHttpResponse(this.uri, this.bytes, this.contentType);
  final Uri uri;
  final Uint8List bytes;
  final String? contentType;
  String decode({String charset = 'auto', bool json = false}) {
    final name = charset == 'auto'
        ? (json ? 'utf-8' : _detectCharset())
        : charset;
    try {
      final text = switch (name.toLowerCase()) {
        'utf-8' || 'utf8' => utf8.decode(bytes),
        'iso-8859-1' || 'latin1' || 'latin-1' => latin1.decode(bytes),
        'windows-1252' || 'cp1252' => String.fromCharCodes(
          bytes.map(
            (value) => value >= 0x80 && value <= 0x9f
                ? _windows1252[value - 0x80]
                : value,
          ),
        ),
        'us-ascii' || 'ascii' => ascii.decode(bytes),
        _ => throw const FormatException(),
      };
      return text.startsWith('\ufeff') ? text.substring(1) : text;
    } on FormatException {
      throw const AdapterFailure(
        AdapterFailureKind.unsupported,
        '字符编码',
        '不支持或无法解码响应字符集',
      );
    }
  }

  String _detectCharset() {
    final explicit = _charset.firstMatch(contentType ?? '')?.group(1);
    if (explicit != null) return explicit;
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      return 'utf-8';
    }
    final prefix = latin1.decode(bytes.take(2048).toList());
    for (final meta in _meta.allMatches(prefix)) {
      final found = _charset.firstMatch(meta.group(0) ?? '')?.group(1);
      if (found != null) return found;
    }
    return 'utf-8';
  }

  static final _charset = RegExp(
    r'''charset\s*=\s*["']?([\w-]+)''',
    caseSensitive: false,
  );
  static final _meta = RegExp(r'<meta\b[^>]*>', caseSensitive: false);
  static const _windows1252 = [
    0x20ac,
    0x81,
    0x201a,
    0x192,
    0x201e,
    0x2026,
    0x2020,
    0x2021,
    0x2c6,
    0x2030,
    0x160,
    0x2039,
    0x152,
    0x8d,
    0x17d,
    0x8f,
    0x90,
    0x2018,
    0x2019,
    0x201c,
    0x201d,
    0x2022,
    0x2013,
    0x2014,
    0x2dc,
    0x2122,
    0x161,
    0x203a,
    0x153,
    0x9d,
    0x17e,
    0x178,
  ];
}

typedef AdapterDnsLookup = Future<List<InternetAddress>> Function(String host);
typedef AdapterTcpConnect =
    Future<ConnectionTask<Socket>> Function(InternetAddress address, int port);

class AdapterHttp {
  AdapterHttp({
    AdapterDnsLookup? lookup,
    AdapterTcpConnect? connect,
    Future<bool> Function(InternetAddress)? vpnRoute,
    String Function(Uri)? systemProxy,
  }) : _lookup = lookup ?? InternetAddress.lookup,
       _vpnRoute = vpnRoute ?? _androidVpnRoute,
       _systemProxy = systemProxy,
       _connect = connect ?? Socket.startConnect;
  final AdapterDnsLookup _lookup;
  final Future<bool> Function(InternetAddress) _vpnRoute;
  final AdapterTcpConnect _connect;
  // Set only from application-owned configuration. Adapter JSON cannot
  // enable proxying, set a proxy endpoint, or override TLS verification.
  final String Function(Uri)? _systemProxy;

  int? _proxyPort(Uri target) {
    final route = _systemProxy;
    if (route == null) return null;
    if (target.scheme != 'https') {
      throw const AdapterFailure(
        AdapterFailureKind.policy,
        '系统代理',
        '仅支持 HTTPS 站点',
      );
    }
    final match = RegExp(
      r'^PROXY (?:127[.]0[.]0[.]1|localhost):([0-9]{1,5})$',
    ).firstMatch(route(target));
    final port = match == null ? null : int.tryParse(match[1]!);
    if (port == null || port < 1 || port > 65535) {
      throw const AdapterFailure(
        AdapterFailureKind.policy,
        '系统代理',
        '未检测到可用的本机 HTTP 代理或该域名已被排除，请检查 Windows 代理设置',
      );
    }
    return port;
  }

  // A VPN can synthesize DNS in the benchmark range. Never mark those IPs
  // public: approval is per HTTPS hop, per address, and never cached.
  static bool _isFakeDnsRange(InternetAddress address) {
    final b = address.rawAddress;
    return b.length == 4 && b[0] == 198 && (b[1] == 18 || b[1] == 19);
  }

  static Future<bool> _androidVpnRoute(InternetAddress address) async {
    if (!Platform.isAndroid) return false;
    try {
      return await const MethodChannel(
            'app.kazumi.enhanced/network',
          ).invokeMethod<bool>('vpnRoute', address.rawAddress) ==
          true;
    } catch (_) {
      return false;
    }
  }

  static bool isPublicAddress(InternetAddress address) {
    final a = address.rawAddress;
    if (a.length == 4) {
      return !(a[0] == 0 ||
          a[0] == 10 ||
          a[0] == 127 ||
          a[0] >= 224 ||
          (a[0] == 100 && (a[1] & 0xc0) == 64) ||
          (a[0] == 169 && a[1] == 254) ||
          (a[0] == 172 && (a[1] & 0xf0) == 16) ||
          (a[0] == 192 &&
              (a[1] == 0 && (a[2] == 0 || a[2] == 2) ||
                  a[1] == 168 ||
                  a[1] == 88 && a[2] == 99)) ||
          (a[0] == 198 &&
              (a[1] == 18 || a[1] == 19 || a[1] == 51 && a[2] == 100)) ||
          (a[0] == 203 && a[1] == 0 && a[2] == 113));
    }
    // IPv6 global unicast, excluding special protocol assignments and tunnels.
    return a.length == 16 &&
        (a[0] & 0xe0) == 0x20 &&
        !(a[0] == 0x20 &&
            (a[1] == 0x02 ||
                a[1] == 0x01 &&
                    (a[2] < 0x02 || a[2] == 0x0d && a[3] == 0xb8))) &&
        !(a[0] == 0x3f && a[1] == 0xff);
  }

  static const maxPayload = 4 * 1024 * 1024;
  static const allowedHeaders = {'accept', 'accept-language', 'user-agent'};
  static bool validHeader(String name, String value) =>
      allowedHeaders.contains(name.toLowerCase()) &&
      value.length <= 256 &&
      value.isNotEmpty &&
      value.codeUnits.every((unit) => unit >= 32 && unit <= 126);

  Future<AdapterHttpResponse> get(
    Uri uri,
    AdapterNetworkPolicy policy, {
    String stage = 'HTTP 请求',
    int maxBytes = maxPayload,
    AdapterCancel? cancel,
  }) => request(uri, policy, stage: stage, maxBytes: maxBytes, cancel: cancel);

  Future<AdapterHttpResponse> request(
    Uri uri,
    AdapterNetworkPolicy policy, {
    String method = 'GET',
    Map<String, String> headers = const {},
    Map<String, String> form = const {},
    Duration timeout = const Duration(seconds: 8),
    int retries = 0,
    String stage = 'HTTP 请求',
    int maxBytes = maxPayload,
    AdapterCancel? cancel,
  }) async {
    if ((method != 'GET' && method != 'POST') ||
        retries < 0 ||
        retries > 2 ||
        maxBytes < 1 ||
        maxBytes > maxPayload ||
        timeout.inMilliseconds < 100 ||
        timeout.inSeconds > 15 ||
        headers.entries.any((e) => !validHeader(e.key, e.value))) {
      throw AdapterFailure(
        AdapterFailureKind.policy,
        stage,
        '请求方法、请求头或资源配额不受支持',
      );
    }
    final cancellation = cancel ?? AdapterCancel();
    for (var attempt = 0; ; attempt++) {
      cancellation.check(stage);
      try {
        return await _attempt(
          uri,
          policy,
          method,
          headers,
          form,
          timeout,
          stage,
          maxBytes,
          cancellation,
          attempt,
        );
      } on AdapterFailure catch (error) {
        cancellation.check(stage);
        final retryable =
            error.kind == AdapterFailureKind.network ||
            error.kind == AdapterFailureKind.timeout ||
            const [429, 500, 502, 503, 504].contains(error.status);
        if (method != 'GET' || !retryable || attempt >= retries) rethrow;
        final delay = Duration(
          milliseconds: (error.status == 429 ? 1000 : 250) << attempt,
        );
        await _controlled(
          Future<void>.delayed(delay),
          delay + const Duration(seconds: 1),
          cancellation,
          stage,
        );
      }
    }
  }

  Future<T> _controlled<T>(
    Future<T> action,
    Duration timeout,
    AdapterCancel cancel,
    String stage,
  ) async {
    final interruption = Completer<T>();
    final cleanup = cancel._watch(
      () => interruption.completeError(
        AdapterFailure(AdapterFailureKind.cancelled, stage, '请求已取消'),
      ),
    );
    try {
      return await Future.any([action, interruption.future]).timeout(timeout);
    } on TimeoutException {
      throw AdapterFailure(AdapterFailureKind.timeout, stage, '连接或响应超时');
    } finally {
      cleanup();
    }
  }

  Future<AdapterHttpResponse> _attempt(
    Uri uri,
    AdapterNetworkPolicy policy,
    String method,
    Map<String, String> headers,
    Map<String, String> form,
    Duration timeout,
    String stage,
    int maxBytes,
    AdapterCancel cancel,
    int attempt,
  ) async {
    final client = HttpClient()
      ..autoUncompress = true
      ..connectionTimeout = timeout;
    // No ambient proxy selection. Re-evaluate an approved route on every hop.
    try {
      return await _controlled(
        () async {
          var target = _validate(policy, uri, stage);
          var requestMethod = method;
          for (var redirects = 0; ; redirects++) {
            cancel.check(stage);
            final addresses = await _lookup(target.host);
            cancel.check(stage);
            if (addresses.isEmpty || addresses.length > 32) {
              throw AdapterFailure(
                AdapterFailureKind.network,
                stage,
                '目标域名无可用地址',
              );
            }
            final localPort = _proxyPort(target);
            final special = addresses
                .where((a) => !isPublicAddress(a))
                .toList();
            if (special.isNotEmpty) {
              if (target.scheme != 'https' || !special.every(_isFakeDnsRange)) {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '目标域名返回非公共地址，请检查 DNS 或 VPN 分流设置',
                );
              }
              // CONNECT dials only the approved loopback proxy, never this IP.
              if (localPort == null) {
                for (final address in special) {
                  if (!await _vpnRoute(address)) {
                    throw AdapterFailure(
                      AdapterFailureKind.policy,
                      stage,
                      '未确认 VPN 接管虚拟地址，请将本应用加入 VPN 或改用真实 IP 解析',
                    );
                  }
                  cancel.check(stage);
                }
              }
            }
            final pinnedHost = target.host;
            final pinnedPort = target.port;
            final pinnedScheme = target.scheme;
            client.findProxy = (_) =>
                localPort == null ? 'DIRECT' : 'PROXY 127.0.0.1:$localPort';
            // Keep the original URI for Host, SNI and certificate verification.
            final ipv4 = addresses
                .where((a) => a.type == InternetAddressType.IPv4)
                .toList();
            final pool = ipv4.isEmpty ? addresses : ipv4;
            final pinned = pool[attempt % pool.length];
            client.connectionFactory = (url, proxyHost, proxyPort) {
              if (localPort != null) {
                // HttpClient performs CONNECT to the exact authorized host and
                // verifies the origin certificate. DNS at the tunnel exit is
                // controlled by the user-approved local proxy, not by this app.
                if (proxyHost != '127.0.0.1' ||
                    proxyPort != localPort ||
                    url.origin != target.origin) {
                  throw AdapterFailure(
                    AdapterFailureKind.policy,
                    stage,
                    '代理连接目标不匹配',
                  );
                }
                return _connect(InternetAddress.loopbackIPv4, localPort);
              }
              if (proxyHost != null ||
                  proxyPort != null ||
                  url.host != pinnedHost ||
                  url.port != pinnedPort ||
                  url.scheme != pinnedScheme) {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '连接目标不符合固定的 DNS 权限',
                );
              }
              return _connectPinned(
                pinned,
                pinnedPort,
                pinnedHost,
                pinnedScheme == 'https',
                timeout,
              );
            };
            final request = await client.openUrl(requestMethod, target);
            request.followRedirects = false;
            request.persistentConnection = false;
            headers.forEach((key, value) => request.headers.set(key, value));
            if (requestMethod == 'POST') {
              final encoded = Uri(queryParameters: form).query;
              if (encoded.length > 8192) {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '表单超过大小限制',
                );
              }
              request.headers.contentType = ContentType(
                'application',
                'x-www-form-urlencoded',
                charset: 'utf-8',
              );
              request.write(encoded);
            }
            final response = await request.close();
            final status = response.statusCode;
            if (const [301, 302, 303, 307, 308].contains(status)) {
              final locations = response.headers[HttpHeaders.locationHeader];
              // Discard the connection without draining any untrusted redirect body.
              await response.listen((_) {}).cancel();
              if (redirects >= 3 ||
                  locations == null ||
                  locations.length != 1 ||
                  locations.single.length > 8192) {
                throw AdapterFailure(
                  AdapterFailureKind.invalidLink,
                  stage,
                  '无效或过多的重定向',
                );
              }
              final next = _validate(
                policy,
                target.resolve(locations.single),
                stage,
              );
              if (target.scheme == 'https' && next.scheme != 'https') {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '禁止 HTTPS 降级重定向',
                );
              }
              if (requestMethod == 'POST' &&
                  (status == 307 || status == 308) &&
                  next.origin != target.origin) {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '禁止跨站转发表单',
                );
              }
              if (status == 303 ||
                  ((status == 301 || status == 302) &&
                      requestMethod == 'POST')) {
                requestMethod = 'GET';
              }
              target = next;
              continue;
            }
            if (status != 200) {
              throw AdapterFailure(
                AdapterFailureKind.http,
                stage,
                '服务器响应 HTTP $status',
                status: status,
              );
            }
            if (response.contentLength > maxBytes) {
              throw AdapterFailure(
                AdapterFailureKind.policy,
                stage,
                '响应超过大小限制',
              );
            }
            final body = BytesBuilder(copy: false);
            await for (final chunk in response) {
              if (body.length + chunk.length > maxBytes) {
                throw AdapterFailure(
                  AdapterFailureKind.policy,
                  stage,
                  '响应超过大小限制',
                );
              }
              body.add(chunk);
            }
            final contentTypes =
                response.headers[HttpHeaders.contentTypeHeader];
            return AdapterHttpResponse(
              target,
              body.takeBytes(),
              contentTypes?.first,
            );
          }
        }(),
        timeout,
        cancel,
        stage,
      );
    } on AdapterFailure {
      rethrow;
    } on FormatException {
      throw AdapterFailure(AdapterFailureKind.invalidLink, stage, '地址或响应格式无效');
    } catch (_) {
      throw AdapterFailure(AdapterFailureKind.network, stage, '无法连接网站或安全验证失败');
    } finally {
      client.close(force: true);
    }
  }

  Future<ConnectionTask<Socket>> _connectPinned(
    InternetAddress address,
    int port,
    String host,
    bool secure,
    Duration timeout,
  ) async {
    final task = await _connect(address, port);
    if (!secure) return task;
    Socket? connected;
    var stopped = false;
    void stop() {
      if (stopped) return;
      stopped = true;
      task.cancel();
      connected?.destroy();
    }

    final future = task.socket
        .then<Socket>((raw) async {
          connected = raw;
          if (stopped) {
            raw.destroy();
            throw const SocketException('Connection cancelled');
          }
          final tls = await SecureSocket.secure(
            raw,
            host: host,
            supportedProtocols: const ['http/1.1'],
          ).timeout(timeout);
          if (stopped) {
            tls.destroy();
            throw const SocketException('Connection cancelled');
          }
          connected = tls;
          return tls;
        })
        .whenComplete(() {
          // On success ownership passes to HttpClient; on failure release TCP.
          if (connected is! SecureSocket) stop();
        });
    return ConnectionTask.fromSocket(future, stop);
  }

  Uri _validate(AdapterNetworkPolicy policy, Uri uri, String stage) {
    try {
      return policy.check(uri);
    } on AdapterFailure catch (error) {
      throw AdapterFailure(error.kind, stage, error.message);
    }
  }
}
