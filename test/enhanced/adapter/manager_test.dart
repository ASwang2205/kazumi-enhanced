import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/adapter/crawler.dart';
import 'package:kazumi/enhanced/adapter/manager.dart';
import 'package:kazumi/enhanced/adapter/package.dart';
import 'package:kazumi/enhanced/adapter/safe_http.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FixtureHttp extends AdapterHttp {
  int calls = 0;
  bool failed = false;

  @override
  Future<AdapterHttpResponse> request(
    Uri uri,
    AdapterNetworkPolicy policy, {
    String method = 'GET',
    Map<String, String> headers = const {},
    Map<String, String> form = const {},
    Duration timeout = const Duration(seconds: 8),
    int retries = 0,
    String stage = 'HTTP 请求',
    int maxBytes = AdapterHttp.maxPayload,
    AdapterCancel? cancel,
  }) async {
    calls++;
    policy.check(uri);
    if (failed) {
      throw AdapterFailure(AdapterFailureKind.network, stage, '测试网络不可达');
    }
    final body = switch (uri.path) {
      '/api/search' =>
        '{"data":{"items":[{"label":"Fixture","torrent":"/asset.torrent"}]}}',
      '/asset.torrent' => 'd4:info0:e',
      _ => '',
    };
    return AdapterHttpResponse(
      uri,
      Uint8List.fromList(utf8.encode(body)),
      null,
    );
  }
}

void main() {
  late Map<String, dynamic> payload;
  late EnhancedStore store;
  late FixtureHttp transport;
  late TorrentAdapterManager manager;

  setUp(() async {
    sqfliteFfiInit();
    store = EnhancedStore(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    transport = FixtureHttp();
    manager = TorrentAdapterManager(
      store: store,
      crawler: CrawlerEngine(http: transport),
    );
    final raw =
        jsonDecode(
              await File('examples/adapters/example-json.json').readAsString(),
            )
            as Map<String, dynamic>;
    payload = raw['payload'] as Map<String, dynamic>;
  });
  tearDown(() async {
    await manager.checkAutomaticUpdates();
    await store.close();
  });

  List<int> package(String version, {bool extraData = false}) {
    final next = {...payload, 'version': version};
    if (extraData) {
      final search = next['search'] as Map<String, dynamic>;
      next['search'] = {
        ...search,
        'params': {
          ...search['params'] as Map<String, dynamic>,
          's': '{seriesId}',
        },
      };
    }
    return utf8.encode(
      jsonEncode({
        'payload': next,
        'sha256': TorrentAdapterPackage.digestOf(next),
      }),
    );
  }

  test(
    'disabled packages never appear; a torrent requires a fresh resolved result',
    () async {
      final pending = await manager.previewFile(package('1.0.0'));
      await manager.install(pending, allowNewOrigins: true, allowNewData: true);
      expect(await manager.enabledSources(), isEmpty);
      await manager.setEnabled('fixture-json', true);
      final source = (await manager.enabledSources()).single;
      final page = await source.search('Fixture');
      expect(page.items.single.resourceLocator, isNull);
      await expectLater(
        manager.fetchTorrent(
          sourceId: source.sourceId,
          locator: 'https://api.example.invalid/asset.torrent',
        ),
        throwsA(isA<AdapterFailure>()),
      );
      final resolved = await source.resolve(page.items.single.candidateId);
      expect(resolved.kind, SourceKind.torrent);
      expect(
        await manager.fetchTorrent(
          sourceId: source.sourceId,
          locator: resolved.locator,
        ),
        isNotEmpty,
      );
      await manager.setEnabled(source.sourceId, false);
      await expectLater(
        manager.fetchTorrent(
          sourceId: source.sourceId,
          locator: resolved.locator,
        ),
        throwsA(isA<AdapterFailure>()),
      );
    },
  );

  test(
    'proxy consent persists per installation, invalidates old sources and is removed on uninstall',
    () async {
      final preview = await manager.previewFile(package('1.0.0'));
      await manager.install(
        preview,
        allowNewOrigins: true,
        allowNewData: true,
        enable: true,
      );
      final first = (await manager.enabledSources()).single as TorrentAdapter;
      expect((await manager.installations()).single.useSystemProxy, isFalse);
      await manager.setSystemProxy(first.sourceId, true);
      expect(first.cancellation.isCancelled, isTrue);
      final changed = (await manager.enabledSources()).single as TorrentAdapter;
      expect(changed.crawler, same(manager.proxyCrawler));
      expect((await manager.installations()).single.useSystemProxy, isTrue);
      await manager.setEnabled(first.sourceId, false);
      expect((await manager.installations()).single.useSystemProxy, isTrue);
      await manager.remove(first.sourceId);
      await manager.install(preview, allowNewOrigins: true, allowNewData: true);
      expect((await manager.installations()).single.useSystemProxy, isFalse);
    },
  );
  test(
    'an update must pass online checks; success retains the previous version',
    () async {
      final pending = await manager.previewFile(package('1.0.0'));
      await manager.install(
        pending,
        allowNewOrigins: true,
        allowNewData: true,
        enable: true,
      );
      final expanded = await manager.previewFile(
        package('1.1.0', extraData: true),
      );
      expect(expanded.addedData, {'seriesId'});
      await expectLater(
        manager.install(expanded, allowNewOrigins: false),
        throwsA(isA<AdapterFailure>()),
      );
      expect(transport.calls, 0);
      final update = await manager.previewFile(package('1.1.0'));
      transport.failed = true;
      await expectLater(
        manager.install(update, allowNewOrigins: false),
        throwsA(isA<AdapterFailure>()),
      );
      expect(
        (await manager.installations()).single.package.version.value,
        '1.0.0',
      );
      transport.failed = false;
      await manager.install(update, allowNewOrigins: false);
      final current = (await manager.installations()).single;
      expect(current.package.version.value, '1.1.0');
      expect(current.canRollback, isTrue);
      expect(current.online?.passed, isTrue);
      await manager.rollback(current.package.id);
      expect(
        (await manager.installations()).single.package.version.value,
        '1.0.0',
      );
      expect(await manager.enabledSources(), hasLength(1));
    },
  );
}
