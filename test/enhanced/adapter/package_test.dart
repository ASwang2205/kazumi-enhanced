import 'dart:convert';
import 'dart:io';
import 'package:kazumi/enhanced/adapter/safe_http.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/adapter/package.dart';
import 'package:kazumi/enhanced/adapter/crawler.dart';

void main() {
  test('integrity, API versions and prohibited headers are rejected', () async {
    final text = await File(
      'examples/adapters/example-html.json',
    ).readAsString();
    final map = jsonDecode(text) as Map<String, dynamic>;
    final payload = map['payload'] as Map<String, dynamic>;
    Object? fails(AdapterFailureKind kind) =>
        throwsA(isA<AdapterFailure>().having((e) => e.kind, 'kind', kind));
    payload['name'] = 'Changed';
    expect(
      () => TorrentAdapterPackage.fromJson(map),
      fails(AdapterFailureKind.integrity),
    );
    payload['adapterApi'] = 999;
    map['sha256'] = TorrentAdapterPackage.digestOf(payload);
    expect(
      () => TorrentAdapterPackage.fromJson(map),
      fails(AdapterFailureKind.unsupported),
    );
    payload['adapterApi'] = 1;
    payload['settings'] = {
      'headers': {'Authorization': 'not-a-real-secret'},
    };
    map['sha256'] = TorrentAdapterPackage.digestOf(payload);
    expect(
      () => TorrentAdapterPackage.fromJson(map),
      fails(AdapterFailureKind.invalidPackage),
    );
  });

  test(
    'offline HTML fixtures cover fields, detail and the next page',
    () async {
      final file = File('examples/adapters/example-html.json');
      final package = TorrentAdapterPackage.parse(await file.readAsBytes());
      final report = TorrentAdapterTester().offline(package);
      expect(report.passed, isTrue, reason: report.message);
    },
  );

  test(
    'offline JSON fixtures cover POST parameters and cursor pagination',
    () async {
      final file = File('examples/adapters/example-json.json');
      final package = TorrentAdapterPackage.parse(await file.readAsBytes());
      final report = TorrentAdapterTester().offline(package);
      expect(report.passed, isTrue, reason: report.message);
    },
  );
}
