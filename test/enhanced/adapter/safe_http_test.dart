import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/adapter/safe_http.dart';

void main() {
  test(
    'VPN exception stays scoped to routed HTTPS benchmark addresses',
    () async {
      var routed = false;
      var probes = 0;
      var connects = 0;
      var answers = ['198.18.0.42'];
      final http = AdapterHttp(
        lookup: (_) async => answers.map((ip) => InternetAddress(ip)).toList(),
        vpnRoute: (_) async {
          probes++;
          return routed;
        },
        connect: (address, port) {
          connects++;
          throw const SocketException('test transport reached');
        },
      );
      Future<void> blocked([String scheme = 'https']) async {
        final origin = '$scheme://catalog.example.com';
        await expectLater(
          http.get(Uri.parse('$origin/search'), AdapterNetworkPolicy([origin])),
          throwsA(
            isA<AdapterFailure>().having(
              (e) => e.kind,
              'kind',
              AdapterFailureKind.policy,
            ),
          ),
        );
        expect(connects, 0);
      }

      await blocked();
      expect(probes, 1);
      routed = true;
      await blocked('http');
      for (final ip in [
        '192.168.1.2',
        '127.0.0.1',
        '10.0.0.7',
        '0.0.0.0',
        '169.254.169.254',
        '::1',
        'fd00::1',
        '100.64.1.1',
      ]) {
        answers = ['198.18.0.42', ip];
        await blocked();
      }
      expect(probes, 1);
    },
  );
  test('VPN fake DNS reaches the HTTPS transport', () async {
    final endpoints = <String>[];
    final http = AdapterHttp(
      lookup: (_) async => [InternetAddress('198.18.0.42')],
      vpnRoute: (ip) async => ip.address == '198.18.0.42',
      connect: (address, port) {
        endpoints.add('${address.address}:$port');
        throw const SocketException('test transport reached');
      },
    );
    try {
      await http.get(
        Uri.parse('https://nyaa.si/?q=test'),
        AdapterNetworkPolicy(['https://nyaa.si']),
      );
    } on AdapterFailure catch (e) {
      expect(e.kind, isNot(AdapterFailureKind.policy), reason: e.toString());
    }
    expect(endpoints, contains('198.18.0.42:443'));
  });
  test(
    'HTTPS system tunnel is opt-in, loopback only, and refuses private DNS',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      final seen = <String>[];
      server.listen((peer) async {
        final data = await peer.first;
        seen.add(String.fromCharCodes(data).split("\r\n").first);
        peer.write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
        await peer.close();
      });
      final policy = AdapterNetworkPolicy(['https://catalog.example.com']);
      final uri = Uri.parse('https://catalog.example.com/list?q=private');
      var ip = "192.168.1.5";
      var route = 'PROXY 127.0.0.1:${server.port}';
      final http = AdapterHttp(
        lookup: (_) async => [InternetAddress(ip)],
        systemProxy: (_) => route,
      );
      Future<void> reject() =>
          expectLater(http.get(uri, policy), throwsA(isA<AdapterFailure>()));
      await reject();
      expect(seen, isEmpty);
      for (ip in ['8.8.8.8', '198.18.0.42']) {
        await reject();
      }
      expect(seen, List.filled(2, 'CONNECT catalog.example.com:443 HTTP/1.1'));
      for (route in [
        "DIRECT",
        "PROXY 192.168.0.2:8888",
        "PROXY 127.0.0.1:0",
        "PROXY 127.0.0.1:8080; DIRECT",
      ]) {
        await reject();
      }
      expect(seen, hasLength(2));
    },
  );
  test(
    'redirects are revalidated before opening a pinned TCP socket',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seen = <String>[];
      server.listen((request) {
        seen.add(request.headers.value(HttpHeaders.hostHeader)!);
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://next.example.com/',
        );
        request.response.close();
      });
      final lookedUp = <String>[];
      final endpoints = <(String, int)>[];
      final http = AdapterHttp(
        lookup: (host) async {
          lookedUp.add(host);
          return [
            InternetAddress(host.startsWith('next.') ? '127.0.0.1' : '8.8.8.8'),
          ];
        },
        connect: (address, port) {
          endpoints.add((address.address, port));
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      await expectLater(
        http.get(
          Uri.parse('http://first.example.com/start'),
          AdapterNetworkPolicy([
            'http://first.example.com',
            'http://next.example.com',
          ]),
        ),
        throwsA(
          isA<AdapterFailure>().having(
            (e) => e.kind,
            'kind',
            AdapterFailureKind.policy,
          ),
        ),
      );
      expect(lookedUp, ['first.example.com', 'next.example.com']);
      expect(endpoints, [('8.8.8.8', 80)]);
      expect(seen, ['first.example.com']);
    },
  );

  test('settings permit only declared public HTTP origins', () {
    final policy = AdapterNetworkPolicy(['https://catalog.example.com']);
    expect(
      policy.check(Uri.parse('https://catalog.example.com/search')).host,
      'catalog.example.com',
    );
    for (final target in [
      'https://other.example.com/',
      'https://catalog.example.com:444/',
      'https://user@catalog.example.com/',
      'http://catalog.example.com/',
      'file:///catalog.json',
    ]) {
      expect(
        () => policy.check(Uri.parse(target)),
        throwsA(isA<AdapterFailure>()),
      );
    }
    expect(
      () => AdapterNetworkPolicy(['https://localhost']),
      throwsA(isA<AdapterFailure>()),
    );
  });

  test(
    'a DNS answer containing any nonpublic address never connects',
    () async {
      final http = AdapterHttp(
        lookup: (_) async => [
          InternetAddress('8.8.8.8'),
          InternetAddress('192.168.1.2'),
        ],
      );
      await expectLater(
        http.get(
          Uri.parse('https://catalog.example.com/search'),
          AdapterNetworkPolicy(['https://catalog.example.com']),
        ),
        throwsA(
          isA<AdapterFailure>().having(
            (e) => e.kind,
            'kind',
            AdapterFailureKind.policy,
          ),
        ),
      );
    },
  );

  test('global address policy excludes local and non-routable blocks', () {
    for (final address in [
      '127.0.0.1',
      '10.1.2.3',
      '169.254.169.254',
      '100.64.1.2',
      '198.18.0.1',
      '224.1.2.3',
      '192.0.2.1',
      '::1',
      'fd00::1',
      'fe80::1',
      '::ffff:127.0.0.1',
      '2001:db8::1',
      '2002:7f00:1::1',
    ]) {
      expect(AdapterHttp.isPublicAddress(InternetAddress(address)), isFalse);
    }
    expect(AdapterHttp.isPublicAddress(InternetAddress('8.8.8.8')), isTrue);
    expect(
      AdapterHttp.isPublicAddress(InternetAddress('2606:4700::1111')),
      isTrue,
    );
  });
}
