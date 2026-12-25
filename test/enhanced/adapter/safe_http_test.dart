import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/adapter/safe_http.dart';

void main() {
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
