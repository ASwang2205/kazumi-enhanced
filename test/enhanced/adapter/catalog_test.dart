import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/adapter/crawler.dart';
import 'package:kazumi/enhanced/adapter/manager.dart';
import 'package:kazumi/enhanced/adapter/safe_http.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/services/network/system_proxy_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _LocalCatalog extends AdapterHttp {
  _LocalCatalog(this.dir);
  final String dir;
  @override
  Future<AdapterHttpResponse> request(
    Uri uri,
    AdapterNetworkPolicy policy, {
    String method = "GET",
    Map<String, String> headers = const {},
    Map<String, String> form = const {},
    Duration timeout = const Duration(seconds: 8),
    int retries = 0,
    String stage = "HTTP 请求",
    int maxBytes = AdapterHttp.maxPayload,
    AdapterCancel? cancel,
  }) async {
    policy.check(uri);
    expect(method, "GET");
    final name = uri.host == "example.org"
        ? uri.pathSegments.last
        : uri.path.startsWith("/view/")
        ? "fixtures/detail.html"
        : uri.queryParameters["p"] == "2"
        ? "fixtures/search-page-2.html"
        : "fixtures/search-page-1.html";
    if (!RegExp(
      r"^(?:[a-z0-9-]+[.]json|fixtures/[a-z0-9-]+[.]html)$",
    ).hasMatch(name))
      fail("Unexpected file");
    final Uint8List bytes = await File("$dir/$name").readAsBytes();
    return AdapterHttpResponse(uri, bytes, null);
  }
}

void main() {
  final dir = Platform.environment['KE_TEST_CATALOG'];
  final remote = Platform.environment['KE_TEST_REMOTE'];
  final local = Platform.environment['KE_TEST_PACKAGE'];
  test(
    'user catalog: verify, install disabled, enable, paginate, resolve, disable',
    () async {
      sqfliteFfiInit();
      final store = EnhancedStore(
        factory: databaseFactoryFfi,
        path: inMemoryDatabasePath,
      );
      addTearDown(store.close);
      final manager = TorrentAdapterManager(
        store: store,
        crawler: CrawlerEngine(http: _LocalCatalog(dir!)),
      );
      final repo = AdapterRepository.parse(
        'https://example.org/catalog/index.json',
      );
      await manager.setRepository(repo, add: true);
      final version = (await manager.readRepository(repo)).single;
      final preview = await manager.previewVersion(version);
      expect(preview.offline.passed, isTrue);
      expect(
        (await manager.previewFile(
          await File('$dir/${version.id}.json').readAsBytes(),
        )).package.digest,
        preview.package.digest,
      );
      await manager.install(preview, allowNewOrigins: true, allowNewData: true);
      expect(await manager.enabledSources(), isEmpty);
      await manager.setEnabled(version.id, true);
      final adapter = (await manager.enabledSources()).single;
      final q = preview.package.smokeQuery;
      final page = await adapter.search(q);
      final item = page.items.single;
      expect(item.seeders, 17);
      expect(item.leechers, 4);
      expect(item.sizeBytes, 67108864);
      expect(page.nextPageToken, isNotNull);
      final next = await adapter.search(q, pageToken: page.nextPageToken);
      expect(next.items.single.title, 'Synthetic Episode 02');
      expect(next.nextPageToken, isNull);
      expect(
        (await adapter.resolve(item.candidateId)).kind,
        SourceKind.torrent,
      );
      await manager.setEnabled(version.id, false);
      expect(await manager.enabledSources(), isEmpty);
      await manager.checkAutomaticUpdates();
    },
    skip: dir == null,
  );
  test(
    'optional live checks using a local package or HTTPS catalog without fetching media',
    () async {
      sqfliteFfiInit();
      final store = EnhancedStore(
        factory: databaseFactoryFfi,
        path: inMemoryDatabasePath,
      );
      addTearDown(store.close);
      final manager = TorrentAdapterManager(store: store);
      final preview = local != null
          ? await manager.previewFile(await File(local).readAsBytes())
          : await manager.previewVersion(
              (await manager.readRepository(
                AdapterRepository.parse(remote!),
              )).single,
            );
      final version = preview.package;
      expect(preview.offline.passed, isTrue);
      await manager.install(preview, allowNewOrigins: true, allowNewData: true);
      expect((await manager.installations()).single.enabled, isFalse);
      if (Platform.environment['KE_TEST_SITE'] == '1') {
        if (Platform.environment['KE_TEST_PROXY'] == '1') {
          SystemProxyService.refresh();
          await manager.setSystemProxy(version.id, true);
        }
        final check = await manager.test(version.id, online: true);
        expect(
          check.passed,
          isTrue,
          reason: '${check.stage}: ${check.message}',
        );
        await manager.setEnabled(version.id, true);
        final source = (await manager.enabledSources()).single;
        final page = await source.search(preview.package.smokeQuery);
        expect(page.items, isNotEmpty);
        expect(page.items.first.resourceLocator, isNull);
        await source.getDetails(page.items.first.candidateId);
        await manager.checkAutomaticUpdates();
      }
    },
    skip: remote == null && local == null,
  );
}
