import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/services/network/system_proxy_service.dart';
import 'package:synchronized/synchronized.dart';
import 'crawler.dart';
import 'package.dart';
import 'safe_http.dart';

const _packages = 'TorrentAdapterPackage';
const _tests = 'TorrentAdapterTest';
const _settings = 'AppSetting';
const _repositoriesKey = 'torrent.adapter.repositories';
const _automaticKey = 'torrent.adapter.automatic';

final class AdapterInstallation {
  const AdapterInstallation({
    required this.package,
    required this.enabled,
    this.useSystemProxy = false,
    this.repository,
    this.previous,
    this.previousRepository,
    this.offline,
    this.online,
  });
  final TorrentAdapterPackage package;
  final TorrentAdapterPackage? previous;
  final bool enabled;
  final bool useSystemProxy;
  final AdapterRepository? repository, previousRepository;
  final AdapterTestReport? offline, online;
  bool get canRollback => previous != null;

  Map<String, dynamic> _json() => {
    'id': package.id,
    'package': package.document,
    'enabled': enabled,
    'useSystemProxy': useSystemProxy,
    'previous': previous?.document,
    'repository': repository?.uri.toString(),
    'previousRepository': previousRepository?.uri.toString(),
    'offline': offline?.toJson(),
  };
  static AdapterInstallation _read(Map<String, dynamic> value, Object? health) {
    final pkg = TorrentAdapterPackage.fromJson(
      value['package'] as Map<String, dynamic>,
    );
    TorrentAdapterPackage? previous;
    AdapterRepository? repository, previousRepository;
    try {
      final old = value['previous'];
      if (old is Map<String, dynamic>)
        previous = TorrentAdapterPackage.fromJson(old);
    } on AdapterFailure {
      /* Preserve the active package even if backup is bad. */
    }
    try {
      final url = value['repository'];
      if (url is String) repository = AdapterRepository.parse(url);
      final old = value['previousRepository'];
      if (old is String) previousRepository = AdapterRepository.parse(old);
    } on AdapterFailure {
      /* No remote update from a corrupt origin. */
    }
    final lastTest =
        health is Map<String, dynamic> && health['digest'] == pkg.digest
        ? AdapterTestReport.fromJson(health['report'])
        : null;
    return AdapterInstallation(
      package: pkg,
      enabled: value['enabled'] == true,
      useSystemProxy: value['useSystemProxy'] == true,
      previous: previous,
      repository: repository,
      previousRepository: previousRepository,
      offline: AdapterTestReport.fromJson(value['offline']),
      online: lastTest,
    );
  }
}

final class AdapterRepository {
  const AdapterRepository._(this.uri, this.network);
  final Uri uri;
  final AdapterNetworkPolicy network;
  String get displayName => uri.host;
  static AdapterRepository parse(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.hasQuery ||
        uri.hasFragment) {
      invalidAdapter('仓库须为 HTTPS JSON 清单地址，不接受查询参数或凭据');
    }
    final policy = AdapterNetworkPolicy([uri.origin]);
    return AdapterRepository._(policy.check(uri), policy);
  }
}

final class AdapterRepositoryVersion {
  const AdapterRepositoryVersion._(
    this.repository,
    this.id,
    this.name,
    this.version,
    this.sha256,
    this.changes,
    this._download,
  );
  final AdapterRepository repository;
  final String id, name, sha256, changes;
  final AdapterVersion version;
  final Uri _download;
}

final class AdapterInstallPreview {
  const AdapterInstallPreview._(
    this.package,
    this.repository,
    this.offline,
    this.previousDigest,
    this.addedOrigins,
    this.addedData,
    this.changes,
  );
  final TorrentAdapterPackage package;
  final AdapterRepository? repository;
  final AdapterTestReport offline;
  final String? previousDigest;
  final Set<String> addedOrigins;
  final Set<String> addedData;
  bool get expandsPermissions =>
      addedOrigins.isNotEmpty || addedData.isNotEmpty;
  final String changes;
  bool get isUpdate => previousDigest != null;
}

final class TorrentAdapterManager {
  TorrentAdapterManager({EnhancedStore? store, CrawlerEngine? crawler})
    : store = store ?? EnhancedStore.instance,
      crawler = crawler ?? CrawlerEngine() {
    tester = TorrentAdapterTester(crawler: this.crawler);
  }
  static final instance = TorrentAdapterManager();
  final EnhancedStore store;
  final CrawlerEngine crawler;
  late final CrawlerEngine proxyCrawler = CrawlerEngine(
    http: AdapterHttp(systemProxy: SystemProxyService.findProxy),
  );
  CrawlerEngine _route(bool proxy) => proxy ? proxyCrawler : crawler;
  TorrentAdapterTester _tester(bool proxy) =>
      proxy ? TorrentAdapterTester(crawler: proxyCrawler) : tester;
  late final TorrentAdapterTester tester;
  final _active = <String, TorrentAdapter>{};
  final _lock = Lock();
  DateTime? _autoCheckStarted;
  Future<void>? _autoCheck;
  AdapterCancel? _autoCancel;

  Future<List<AdapterInstallation>> installations() async {
    final reports = <String, Object?>{};
    for (final report in await store.all(_tests)) {
      if (report['id'] is String) reports[report['id'] as String] = report;
    }
    final rows = <AdapterInstallation>[];
    for (final row in await store.all(_packages)) {
      try {
        final installed = AdapterInstallation._read(row, reports[row['id']]);
        if (installed.package.id == row['id']) rows.add(installed);
      } catch (_) {
        /* Invalid records never activate or block another source. */
      }
    }
    return List.unmodifiable(rows);
  }

  Future<AdapterInstallation?> _installed(String id) async {
    final raw = await store.get(_packages, id);
    if (raw == null) return null;
    try {
      final install = AdapterInstallation._read(
        raw,
        await store.get(_tests, id),
      );
      if (install.package.id == id) return install;
    } catch (_) {
      /* Invalid records must never enable network activity. */
    }
    return null;
  }

  Future<List<SourceAdapter>> enabledSources() async {
    final sources = await _lock.synchronized(() async {
      final valid = <String>{};
      final sources = <SourceAdapter>[];
      for (final installation in await installations()) {
        if (!installation.enabled || installation.offline?.passed != true)
          continue;
        final pkg = installation.package;
        valid.add(pkg.id);
        var source = _active[pkg.id];
        final route = _route(installation.useSystemProxy);
        if (source == null ||
            source.package.digest != pkg.digest ||
            !identical(source.crawler, route)) {
          source?.close();
          _active[pkg.id] = source = TorrentAdapter(pkg, route);
        }
        sources.add(source);
      }
      for (final obsolete
          in _active.keys.where((id) => !valid.contains(id)).toList()) {
        _invalidate(obsolete);
      }
      return List<SourceAdapter>.unmodifiable(sources);
    });
    unawaited(checkAutomaticUpdates());
    return sources;
  }

  Future<Uint8List> fetchTorrent({
    required String sourceId,
    required String locator,
  }) async {
    final source = _active[sourceId];
    final uri = Uri.tryParse(locator);
    if (source == null ||
        uri == null ||
        uri.scheme != 'https' ||
        !source.authorizesTorrent(locator)) {
      throw const AdapterFailure(
        AdapterFailureKind.policy,
        '种子请求',
        '须从启用的适配器明确选择 HTTPS 种子结果',
      );
    }
    final response = await source.crawler.http.get(
      uri,
      source.package.network,
      stage: '种子请求',
      cancel: source.cancellation,
    );
    source.cancellation.check('种子请求');
    if (response.bytes.length < 3 ||
        response.bytes.first != 0x64 ||
        response.bytes.last != 0x65) {
      throw const AdapterFailure(
        AdapterFailureKind.invalidLink,
        '种子请求',
        '响应不是有效的种子文件',
      );
    }
    return response.bytes;
  }

  Future<AdapterInstallPreview> previewFile(List<int> bytes) =>
      _preview(TorrentAdapterPackage.parse(bytes));

  Future<AdapterInstallPreview> previewVersion(
    AdapterRepositoryVersion version, {
    AdapterCancel? cancel,
  }) async {
    final response = await crawler.http.request(
      version._download,
      version.repository.network,
      stage: '仓库包下载',
      retries: 2,
      maxBytes: TorrentAdapterPackage.maxPackageBytes,
      cancel: cancel,
    );
    if (sha256.convert(response.bytes).toString() != version.sha256) {
      throw const AdapterFailure(
        AdapterFailureKind.integrity,
        '仓库包下载',
        '仓库公布的文件 SHA-256 不匹配',
      );
    }
    final pkg = TorrentAdapterPackage.parse(response.bytes);
    if (pkg.id != version.id || pkg.version.compareTo(version.version) != 0) {
      throw const AdapterFailure(
        AdapterFailureKind.integrity,
        '仓库包下载',
        '包 ID 或版本与仓库声明不匹配',
      );
    }
    return _preview(
      pkg,
      repository: version.repository,
      changes: version.changes,
    );
  }

  Future<AdapterInstallPreview> _preview(
    TorrentAdapterPackage pkg, {
    AdapterRepository? repository,
    String? changes,
  }) async {
    final current = await _installed(pkg.id);
    if (current != null &&
        pkg.version.compareTo(current.package.version) <= 0) {
      invalidAdapter('不能覆盖同版本或降级安装；需要时使用回滚');
    }
    final offline = tester.offline(pkg);
    if (!offline.passed)
      throw AdapterFailure(offline.kind!, offline.stage, offline.message);
    final added = pkg.network.origins.difference(
      current?.package.network.origins ?? const {},
    );
    final addedData = pkg.queryData.difference(
      current?.package.queryData ?? const {},
    );
    return AdapterInstallPreview._(
      pkg,
      repository,
      offline,
      current?.package.digest,
      Set.unmodifiable(added),
      Set.unmodifiable(addedData),
      changes ?? pkg.changes,
    );
  }

  Future<void> install(
    AdapterInstallPreview preview, {
    required bool allowNewOrigins,
    bool allowNewData = false,
    bool enable = false,
    AdapterCancel? cancel,
    bool automatic = false,
  }) async {
    if (preview.addedOrigins.isNotEmpty && !allowNewOrigins) {
      throw const AdapterFailure(AdapterFailureKind.policy, '安装', '未批准新增网络权限');
    }
    if (preview.addedData.isNotEmpty && !allowNewData) {
      throw const AdapterFailure(
        AdapterFailureKind.policy,
        '安装',
        '未批准新增查询数据权限',
      );
    }
    final pkg = preview.package;
    final old = await _installed(pkg.id);
    final useProxy = old?.useSystemProxy == true && !preview.expandsPermissions;
    if (old?.useSystemProxy == true && preview.expandsPermissions) {
      throw const AdapterFailure(
        AdapterFailureKind.policy,
        '更新',
        '更新扩大了权限，请先关闭本站代理并重新审核',
      );
    }
    final online = preview.isUpdate
        ? await _tester(useProxy).online(pkg, cancel: cancel)
        : null;
    if (online != null && !online.passed) {
      throw AdapterFailure(online.kind!, online.stage, online.message);
    }
    await _lock.synchronized(() async {
      cancel?.check('安装');
      if (automatic &&
          (!await automaticUpdates() ||
              !(await repositories()).any(
                (repo) => repo.uri == preview.repository?.uri,
              ))) {
        throw const AdapterFailure(
          AdapterFailureKind.cancelled,
          '安装',
          '已停止自动更新',
        );
      }
      final previous = await _installed(pkg.id);
      if (preview.previousDigest != previous?.package.digest ||
          old?.useSystemProxy != previous?.useSystemProxy) {
        invalidAdapter('当前安装在确认前发生变化，请重新预览');
      }
      final installation = AdapterInstallation(
        package: pkg,
        enabled: previous?.enabled ?? enable,
        useSystemProxy: useProxy,
        previous: previous?.package,
        repository: preview.repository,
        previousRepository: previous?.repository,
        offline: preview.offline,
        online: online,
      );
      await store.transaction((tx) async {
        await tx.put(_packages, pkg.id, installation._json());
        if (online != null) {
          await tx.put(_tests, pkg.id, {
            'id': pkg.id,
            'digest': pkg.digest,
            'report': online.toJson(),
          });
        } else {
          await tx.remove(_tests, pkg.id);
        }
      });
      _invalidate(pkg.id);
    });
  }

  Future<void> setSystemProxy(String id, bool enabled) =>
      _lock.synchronized(() async {
        final current = await _installed(id);
        if (current == null) invalidAdapter('适配器不存在或不能验证');
        if (current.useSystemProxy == enabled) return;
        if (enabled &&
            current.package.network.origins.any(
              (o) => !o.startsWith('https://'),
            )) {
          invalidAdapter('仅全 HTTPS 适配器可使用本机代理');
        }
        await store.transaction((tx) async {
          await tx.put(_packages, id, {
            ...current._json(),
            'useSystemProxy': enabled,
          });
          await tx.remove(_tests, id);
        });
        _invalidate(id);
      });

  Future<void> setEnabled(String id, bool enabled) => _lock.synchronized(
    () async {
      final current = await _installed(id);
      if (current == null) invalidAdapter('适配器不存在或不能验证');
      if (enabled && !tester.offline(current.package).passed) {
        invalidAdapter('离线样本未通过，不能启用');
      }
      await store.put(_packages, id, {...current._json(), 'enabled': enabled});
      if (!enabled) _invalidate(id);
    },
  );

  Future<void> rollback(String id) => _lock.synchronized(() async {
    final current = await _installed(id);
    final previous = current?.previous;
    if (current == null || previous == null) invalidAdapter('没有可回滚的版本');
    final offline = tester.offline(previous);
    if (!offline.passed)
      throw AdapterFailure(offline.kind!, offline.stage, offline.message);
    final updated = AdapterInstallation(
      package: previous,
      enabled: current.enabled,
      repository: current.previousRepository,
      offline: offline,
    );
    await store.transaction((tx) async {
      await tx.put(_packages, id, updated._json());
      await tx.remove(_tests, id);
    });
    _invalidate(id);
    _autoCancel?.cancel();
    _autoCheckStarted = DateTime.now();
  });

  Future<void> remove(String id) => _lock.synchronized(() async {
    await store.transaction((tx) async {
      await tx.remove(_packages, id);
      await tx.remove(_tests, id);
    });
    _invalidate(id);
  });

  Future<AdapterTestReport> test(
    String id, {
    required bool online,
    AdapterCancel? cancel,
  }) async {
    final installation = await _installed(id);
    if (installation == null) invalidAdapter('适配器不存在或不能验证');
    final pkg = installation.package;
    final report = online
        ? await _tester(installation.useSystemProxy).online(pkg, cancel: cancel)
        : tester.offline(pkg);
    return _lock.synchronized(() async {
      final current = await _installed(id);
      if (current?.package.digest != pkg.digest ||
          current?.useSystemProxy != installation.useSystemProxy)
        invalidAdapter('测试时安装或代理已变化，请重试');
      final result = report.retainSuccess(
        online ? current?.online : current?.offline,
      );
      if (online) {
        await store.put(_tests, id, {
          'id': id,
          'digest': pkg.digest,
          'report': result.toJson(),
        });
      } else {
        await store.put(_packages, id, {
          ...current!._json(),
          'offline': result.toJson(),
        });
        if (!result.passed) _invalidate(id);
      }
      return result;
    });
  }

  Future<List<AdapterRepository>> repositories() async {
    final prefs = await store.get(_settings, _repositoriesKey);
    final entries = prefs?['repositories'];
    final repos = <AdapterRepository>[];
    if (entries is List) {
      for (final item in entries.take(12)) {
        if (item is! String) continue;
        try {
          repos.add(AdapterRepository.parse(item));
        } on AdapterFailure {
          /* Ignore invalid entry. */
        }
      }
    }
    return List.unmodifiable(repos);
  }

  Future<void> setRepository(
    AdapterRepository repository, {
    required bool add,
  }) => _lock.synchronized(() async {
    final values = (await repositories()).map((r) => r.uri.toString()).toSet();
    final key = repository.uri.toString();
    if (add) {
      values.add(key);
    } else {
      values.remove(key);
    }
    if (values.length > 12) invalidAdapter('仓库数量超过限制');
    await store.put(_settings, _repositoriesKey, {
      'repositories': values.toList(),
    });
  });

  Future<List<AdapterRepositoryVersion>> readRepository(
    AdapterRepository repository, {
    AdapterCancel? cancel,
  }) async {
    final response = await crawler.http.request(
      repository.uri,
      repository.network,
      stage: '仓库清单',
      retries: 2,
      maxBytes: 256 * 1024,
      cancel: cancel,
    );
    try {
      final value = jsonDecode(response.decode(json: true));
      if (value is! Map<String, dynamic> ||
          value['schemaVersion'] != 1 ||
          value['packages'] is! List ||
          (value['packages'] as List).length > 256) {
        invalidAdapter('仓库清单格式或版本不兼容');
      }
      final packages = <AdapterRepositoryVersion>[];
      final seen = <String>{};
      for (final item in value['packages'] as List) {
        if (item is! Map<String, dynamic>) continue;
        if (item['withdrawn'] == true) continue;
        final id = _catalogText(item, 'id', 64);
        final hash = _catalogText(item, 'sha256', 64);
        if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(id) ||
            !isAdapterDigest(hash)) {
          invalidAdapter('仓库包 ID 或校验值无效');
        }
        final version = AdapterVersion(_catalogText(item, 'version', 30));
        if (!seen.add('$id/$version')) invalidAdapter('仓库包含重复包版本');
        final download = repository.network.check(
          response.uri.resolve(_catalogText(item, 'url', 2000)),
        );
        packages.add(
          AdapterRepositoryVersion._(
            repository,
            id,
            _catalogText(item, 'name', 80),
            version,
            hash,
            item['changes'] == null
                ? '未提供变更说明'
                : _catalogText(item, 'changes', 1500),
            download,
          ),
        );
      }
      packages.sort(
        (a, b) => a.id == b.id
            ? b.version.compareTo(a.version)
            : a.id.compareTo(b.id),
      );
      return List.unmodifiable(packages);
    } on AdapterFailure {
      rethrow;
    } catch (_) {
      throw const AdapterFailure(
        AdapterFailureKind.structure,
        '仓库清单',
        '仓库清单不能解析',
      );
    }
  }

  String _catalogText(Map<String, dynamic> map, String key, int max) {
    final value = map[key];
    if (value is! String || value.trim().isEmpty || value.length > max)
      invalidAdapter('仓库字段格式无效');
    return value.trim();
  }

  Future<AdapterRepositoryVersion?> checkUpdate(
    AdapterInstallation installed, {
    AdapterCancel? cancel,
  }) async {
    final repository = installed.repository;
    if (repository == null) return null;
    final list = await readRepository(repository, cancel: cancel);
    return list
        .where(
          (v) =>
              v.id == installed.package.id &&
              v.version.compareTo(installed.package.version) > 0,
        )
        .firstOrNull;
  }

  Future<bool> automaticUpdates() async =>
      (await store.get(_settings, _automaticKey))?['enabled'] == true;
  Future<void> setAutomaticUpdates(bool enabled) async {
    await store.put(_settings, _automaticKey, {'enabled': enabled});
    if (!enabled) _autoCancel?.cancel();
    _autoCheckStarted = null;
  }

  Future<void> checkAutomaticUpdates() async {
    final pending = _autoCheck;
    if (pending != null) return pending;
    final last = _autoCheckStarted;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(hours: 6))
      return;
    try {
      _autoCheckStarted = DateTime.now();
      final cancel = _autoCancel = AdapterCancel();
      await (_autoCheck = _updateOptedIn(cancel));
    } catch (_) {
      /* Never block BT or normal Kazumi use on repository errors. */
    } finally {
      _autoCheck = null;
      _autoCancel = null;
    }
  }

  Future<void> _updateOptedIn(AdapterCancel cancel) async {
    if (!await automaticUpdates()) return;
    final subscribed = (await repositories()).map((r) => r.uri).toSet();
    final catalogs = <Uri, List<AdapterRepositoryVersion>>{};
    for (final installed in await installations()) {
      if (cancel.isCancelled) return;
      final repository = installed.repository;
      if (!installed.enabled ||
          repository == null ||
          !subscribed.contains(repository.uri))
        continue;
      try {
        final list = catalogs[repository.uri] ??= await readRepository(
          repository,
          cancel: cancel,
        );
        final version = list
            .where(
              (v) =>
                  v.id == installed.package.id &&
                  v.version.compareTo(installed.package.version) > 0,
            )
            .firstOrNull;
        if (version == null) continue;
        final preview = await previewVersion(version, cancel: cancel);
        if (!preview.expandsPermissions && await automaticUpdates()) {
          await install(
            preview,
            allowNewOrigins: false,
            cancel: cancel,
            automatic: true,
          );
        }
      } catch (_) {
        /* Manual check exposes details; existing version stays usable. */
      }
    }
  }

  void _invalidate(String id) => _active.remove(id)?.close();
}
