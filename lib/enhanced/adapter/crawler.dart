import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:kazumi/enhanced/core.dart';
import 'package:crypto/crypto.dart';
import 'package:synchronized/synchronized.dart';
import 'package:kazumi/enhanced/adapter/package.dart';
import 'package:kazumi/enhanced/adapter/safe_http.dart';

final class AdapterResource {
  const AdapterResource(this.kind, this.locator);
  final SourceKind kind;
  final String locator;
}

final class AdapterEntry {
  AdapterEntry(this.fields, this.detail, this.resources);
  final Map<String, String> fields;
  final Uri? detail;
  final List<AdapterResource> resources;
  String get title => fields['title']!;
}

final class AdapterListPage {
  const AdapterListPage(this.entries, this.next);
  final List<AdapterEntry> entries;
  final String? next;
}

final class AdapterDetail {
  const AdapterDetail(this.resources, this.fileNames);
  final List<AdapterResource> resources;
  final List<String> fileNames;
}

final class AdapterRequest {
  const AdapterRequest(this.uri, this.method, this.form);
  final Uri uri;
  final String method;
  final Map<String, String> form;
}

final class CrawlerEngine {
  CrawlerEngine({AdapterHttp? http}) : http = http ?? AdapterHttp();
  final AdapterHttp http;
  static final _space = RegExp(r'[\s\u00a0]+');
  static final _pathPart = RegExp(r'[.]([A-Za-z0-9_-]+)|\[([0-9]{1,5})\]');

  AdapterRequest makeSearchRequest(
    TorrentAdapterPackage pkg,
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? next,
  }) {
    if (query.trim().isEmpty || query.length > 140)
      _fail(AdapterFailureKind.missingField, '搜索请求', '请输入 1–140 个字符');
    final config = pkg.search;
    if (next != null && config.pagination.mode == 'link') {
      final uri = _link(pkg, config.target, next, '分页');
      return AdapterRequest(uri, 'GET', const {});
    }
    final data = {
      'keyword': query.trim(),
      'seriesId': filters.seriesId ?? filters.episodeKey?.seriesId ?? '',
      'episodeIndex': filters.episodeKey?.episodeIndex ?? '',
      'seasonIndex': filters.episodeKey?.seasonIndex?.toString() ?? '',
      'episodeType': filters.episodeKey?.episodeType ?? '',
      'page': config.pagination.mode == 'number' && next != null
          ? next
          : config.pagination.start.toString(),
      'cursor': config.pagination.mode == 'cursor' ? next ?? '' : '',
    };
    final params = config.params.map(
      (key, template) => MapEntry(
        key,
        template.replaceAllMapped(
          RegExp(r'[{]([a-zA-Z]+)[}]'),
          (m) => data[m.group(1)] ?? '',
        ),
      ),
    );
    if (config.method == 'POST')
      return AdapterRequest(config.target, config.method, params);
    return AdapterRequest(
      config.target.replace(
        queryParameters: {...config.target.queryParametersAll, ...params},
      ),
      config.method,
      const {},
    );
  }

  Future<AdapterListPage> search(
    TorrentAdapterPackage pkg,
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? next,
    AdapterCancel? cancel,
    int? retries,
  }) async {
    final req = makeSearchRequest(pkg, query, filters: filters, next: next);
    final response = await _request(pkg, req, '搜索请求', cancel, retries: retries);
    return parseList(
      pkg,
      response.decode(charset: pkg.charset, json: pkg.search.format == 'json'),
      response.uri,
      current: next,
    );
  }

  Future<AdapterDetail> details(
    TorrentAdapterPackage pkg,
    Uri target, {
    AdapterCancel? cancel,
    int? retries,
  }) async {
    final config = pkg.detail;
    if (config == null)
      _fail(AdapterFailureKind.unsupported, '详情', '适配器未配置详情页');
    final response = await _request(
      pkg,
      AdapterRequest(target, 'GET', const {}),
      '详情请求',
      cancel,
      retries: retries,
    );
    return parseDetail(
      pkg,
      response.decode(charset: pkg.charset, json: config.format == 'json'),
      response.uri,
    );
  }

  Future<AdapterHttpResponse> _request(
    TorrentAdapterPackage pkg,
    AdapterRequest req,
    String stage,
    AdapterCancel? cancel, {
    int? retries,
  }) => http.request(
    req.uri,
    pkg.network,
    method: req.method,
    form: req.form,
    headers: pkg.headers,
    timeout: pkg.timeout,
    retries: retries ?? pkg.retries,
    stage: stage,
    cancel: cancel,
  );

  AdapterListPage parseList(
    TorrentAdapterPackage pkg,
    String body,
    Uri document, {
    String? current,
  }) {
    const stage = '搜索列表';
    final config = pkg.search;
    final root = _document(config.format, body, stage);
    final selected = _select(root, config.item, stage);
    final rows = root is dom.Node ? (selected as List) : selected;
    if (rows is! List) {
      if (config.empty != null && _present(_select(root, config.empty!, stage)))
        return const AdapterListPage([], null);
      _fail(AdapterFailureKind.structure, stage, '结果列表不是有效数组，网站结构可能已变化');
    }
    if (rows.isEmpty &&
        root is dom.Node &&
        (config.empty == null ||
            !_present(_select(root, config.empty!, stage)))) {
      _fail(AdapterFailureKind.structure, stage, '结果项选择器无匹配，网站结构可能已变化');
    }
    final entries = <AdapterEntry>[];
    var missingTitle = false;
    AdapterFailure? linkFailure;
    final seen = <String>{};
    for (final row in rows.take(100)) {
      final title = _value(row, config.fields['title'], stage);
      if (title == null || title.length > 300) {
        missingTitle = true;
        continue;
      }
      try {
        var resources = const <AdapterResource>[];
        AdapterFailure? resourceFailure;
        try {
          resources = _resources(pkg, row, config.fields, document, stage);
        } on AdapterFailure catch (error) {
          if (error.kind != AdapterFailureKind.invalidLink) rethrow;
          resourceFailure = error;
        }
        final rawDetail = _value(
          row,
          config.fields['detailUrl'],
          stage,
          defaultAttr: 'href',
        );
        Uri? detail;
        if (rawDetail != null && pkg.detail != null) {
          try {
            detail = _link(pkg, document, rawDetail, stage);
          } on AdapterFailure {
            if (resources.isEmpty) rethrow;
          }
        }
        if (resources.isEmpty && detail == null) {
          if (resourceFailure != null) throw resourceFailure;
          _fail(AdapterFailureKind.invalidLink, stage, '未找到可用详情或资源链接');
        }
        final identity =
            resources.map((r) => r.locator).firstOrNull ?? detail!.toString();
        if (!seen.add(identity)) continue;
        final values = <String, String>{};
        for (final key in config.fields.keys) {
          if (const {'detailUrl', 'magnet', 'torrent'}.contains(key)) continue;
          final value = _value(row, config.fields[key], stage);
          if (value != null && value.length <= 300) values[key] = value;
        }
        entries.add(AdapterEntry(Map.unmodifiable(values), detail, resources));
      } on AdapterFailure catch (error) {
        if (error.kind != AdapterFailureKind.invalidLink &&
            error.kind != AdapterFailureKind.policy)
          rethrow;
        linkFailure = error;
      }
    }
    if (entries.isEmpty && rows.isNotEmpty) {
      if (linkFailure != null) throw linkFailure;
      if (missingTitle)
        _fail(AdapterFailureKind.missingField, stage, '结果项标题字段缺失');
    }
    final next = entries.isEmpty ? null : _next(pkg, root, document, current);
    return AdapterListPage(List.unmodifiable(entries), next);
  }

  AdapterDetail parseDetail(
    TorrentAdapterPackage pkg,
    String body,
    Uri document,
  ) {
    const stage = '详情提取';
    final config = pkg.detail;
    if (config == null)
      _fail(AdapterFailureKind.unsupported, stage, '适配器未配置详情字段');
    final root = _document(config.format, body, stage);
    final resources = _resources(pkg, root, config.fields, document, stage);
    if (resources.isEmpty) {
      _fail(AdapterFailureKind.invalidLink, stage, '未找到有效 magnet 或 torrent 链接');
    }
    final names = _values(root, config.fields['fileNames'], stage)
        .take(20)
        .map((name) => name.split(RegExp(r'[\\/]')).last)
        .where((name) => name.isNotEmpty && name.length <= 240)
        .toList();
    return AdapterDetail(resources, List.unmodifiable(names));
  }

  static Never _fail(AdapterFailureKind kind, String stage, String message) =>
      throw AdapterFailure(kind, stage, message);

  Object? _document(String format, String content, String stage) {
    if (content.trim().isEmpty)
      _fail(AdapterFailureKind.structure, stage, '网站返回空页面');
    try {
      return format == 'json' ? jsonDecode(content) : html.parse(content);
    } catch (_) {
      _fail(AdapterFailureKind.structure, stage, '响应格式与适配器声明不符');
    }
  }

  Object? _select(Object? root, AdapterField field, String stage) {
    try {
      if (root is dom.Element) return root.querySelectorAll(field.select);
      if (root is dom.Document) return root.querySelectorAll(field.select);
      var result = root;
      for (final token in _pathPart.allMatches(field.select)) {
        final key = token.group(1);
        final i = int.tryParse(token.group(2) ?? '');
        result = key != null && result is Map<String, dynamic>
            ? result[key]
            : i != null && result is List && i < result.length
            ? result[i]
            : null;
      }
      return result;
    } catch (_) {
      _fail(AdapterFailureKind.structure, stage, '选择器不受支持或页面结构已变化');
    }
  }

  bool _present(Object? value) =>
      value != null &&
      value != false &&
      (value is! List || value.isNotEmpty) &&
      (value is! String || value.isNotEmpty);

  Iterable<String> _values(
    Object? root,
    AdapterField? field,
    String stage, {
    String? defaultAttr,
  }) sync* {
    if (field == null) return;
    final selection = _select(root, field, stage);
    final values = selection is List ? selection : [selection];
    for (final item in values.take(100)) {
      final attr = field.attr ?? defaultAttr;
      final raw = item is dom.Element
          ? (attr == null ? item.text : item.attributes[attr])
          : item is String || item is num
          ? item.toString()
          : null;
      if (raw == null) continue;
      var text = raw.trim();
      for (final op in field.cleanup) {
        text = switch (op) {
          'lowercase' => text.toLowerCase(),
          'collapseSpace' => text.replaceAll(_space, ' '),
          _ => text.trim(),
        };
      }
      if (text.isNotEmpty) yield text;
    }
  }

  String? _value(
    Object? root,
    AdapterField? field,
    String stage, {
    String? defaultAttr,
  }) => _values(root, field, stage, defaultAttr: defaultAttr).firstOrNull;

  String? _next(
    TorrentAdapterPackage pkg,
    Object? root,
    Uri document,
    String? current,
  ) {
    final config = pkg.pagination;
    if (config.mode == 'none') return null;
    final output = _value(
      root,
      config.next,
      '分页',
      defaultAttr: config.mode == 'link' ? 'href' : null,
    );
    if (config.mode == 'number') {
      final now = int.tryParse(current ?? '') ?? config.start;
      if (now - config.start + 1 >= config.limit ||
          config.next != null && output == null)
        return null;
      return (now + 1).toString();
    }
    if (output == null || output == current) return null;
    if (config.mode == 'link') {
      final target = _link(pkg, document, output, '分页');
      return target == document || target.toString() == current
          ? null
          : target.toString();
    }
    if (output.length > 512)
      _fail(AdapterFailureKind.invalidLink, '分页', '游标过长');
    return output;
  }

  Uri _link(TorrentAdapterPackage pkg, Uri document, String raw, String stage) {
    if (raw.length > 8192 || raw.codeUnits.any((i) => i < 32 || i == 92)) {
      _fail(AdapterFailureKind.invalidLink, stage, '链接格式无效');
    }
    try {
      final target = pkg.network.check(document.resolve(raw));
      if (document.scheme == 'https' && target.scheme != 'https') {
        _fail(AdapterFailureKind.policy, stage, '禁止 HTTPS 降级跳转');
      }
      return target;
    } on FormatException {
      _fail(AdapterFailureKind.invalidLink, stage, '链接格式无效');
    } on AdapterFailure catch (error) {
      _fail(error.kind, stage, error.message);
    }
  }

  List<AdapterResource> _resources(
    TorrentAdapterPackage pkg,
    Object? root,
    Map<String, AdapterField> fields,
    Uri document,
    String stage,
  ) {
    final results = <AdapterResource>[];
    final seen = <String>{};
    var invalid = false;
    for (final raw in _values(
      root,
      fields['magnet'],
      stage,
      defaultAttr: 'href',
    ).take(10)) {
      final magnet = sanitizeMagnet(raw);
      if (magnet == null) {
        invalid = true;
        continue;
      }
      if (seen.add(magnet))
        results.add(AdapterResource(SourceKind.magnet, magnet));
    }
    for (final raw in _values(
      root,
      fields['torrent'],
      stage,
      defaultAttr: 'href',
    ).take(10)) {
      try {
        final uri = _link(pkg, document, raw, stage);
        if (uri.scheme != 'https') {
          invalid = true;
          continue;
        }
        final value = uri.toString();
        if (seen.add(value))
          results.add(AdapterResource(SourceKind.torrent, value));
      } on AdapterFailure {
        invalid = true;
      }
    }
    if (invalid && results.isEmpty) {
      _fail(AdapterFailureKind.invalidLink, stage, '资源链接无效或不在网络权限内');
    }
    return List.unmodifiable(results.take(10));
  }

  static String? sanitizeMagnet(String raw) {
    if (raw.length > 8192) return null;
    try {
      final magnet = Uri.tryParse(raw);
      if (magnet == null ||
          magnet.scheme != 'magnet' ||
          magnet.hasAuthority ||
          magnet.path.isNotEmpty)
        return null;
      final hashes = (magnet.queryParametersAll['xt'] ?? const <String>[])
          .map((v) => v.toLowerCase())
          .where(
            (v) =>
                RegExp(r'^urn:btih:([a-f0-9]{40}|[a-z2-7]{32})$').hasMatch(v) ||
                RegExp(r'^urn:btmh:1220[a-f0-9]{64}$').hasMatch(v),
          )
          .toSet()
          .take(2)
          .toList();
      if (hashes.isEmpty) return null;
      final name = magnet.queryParameters['dn'];
      final sanitized = [
        for (final hash in hashes) 'xt=$hash',
        if (name != null &&
            name.length <= 240 &&
            name.codeUnits.every((c) => c >= 32))
          'dn=${Uri.encodeQueryComponent(name)}',
      ];
      return 'magnet:?${sanitized.join('&')}';
    } catch (_) {
      return null;
    }
  }
}

final class AdapterTestReport {
  const AdapterTestReport({
    required this.passed,
    required this.stage,
    required this.message,
    required this.testedAt,
    this.kind,
    this.lastSuccessAt,
  });
  final bool passed;
  final String stage, message;
  final DateTime testedAt;
  final DateTime? lastSuccessAt;
  final AdapterFailureKind? kind;
  Map<String, dynamic> toJson() => {
    'passed': passed,
    'stage': stage,
    'message': message,
    'testedAt': testedAt.toIso8601String(),
    'lastSuccessAt': lastSuccessAt?.toIso8601String(),
    'kind': kind?.name,
  };
  static AdapterTestReport? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final testedAt = DateTime.tryParse(value['testedAt'] as String? ?? '');
    if (testedAt == null) return null;
    return AdapterTestReport(
      passed: value['passed'] == true,
      stage: value['stage'] as String? ?? '',
      message: value['message'] as String? ?? '',
      testedAt: testedAt,
      lastSuccessAt: DateTime.tryParse(value['lastSuccessAt'] as String? ?? ''),
      kind: AdapterFailureKind.values
          .where((k) => k.name == value['kind'])
          .firstOrNull,
    );
  }

  AdapterTestReport retainSuccess(AdapterTestReport? previous) =>
      AdapterTestReport(
        passed: passed,
        stage: stage,
        message: message,
        testedAt: testedAt,
        kind: kind,
        lastSuccessAt: lastSuccessAt ?? previous?.lastSuccessAt,
      );
}

final class TorrentAdapterTester {
  TorrentAdapterTester({CrawlerEngine? crawler})
    : crawler = crawler ?? CrawlerEngine();
  final CrawlerEngine crawler;
  AdapterTestReport offline(TorrentAdapterPackage pkg) {
    const stage = '离线结构测试';
    try {
      for (final fixture in pkg.offlineTests) {
        final request = crawler.makeSearchRequest(pkg, pkg.smokeQuery);
        AdapterListPage? page;
        if (fixture.results != null) {
          page = crawler.parseList(pkg, fixture.results!, request.uri);
          if (!_same(
            page.entries.map((entry) => entry.title),
            fixture.titles,
          )) {
            throw const AdapterFailure(
              AdapterFailureKind.structure,
              stage,
              '标题匹配结果与样本预期不同',
            );
          }
          if (page.next != fixture.next) {
            throw const AdapterFailure(
              AdapterFailureKind.structure,
              stage,
              '下一页与样本预期不同',
            );
          }
          if (page.next != null)
            crawler.makeSearchRequest(pkg, pkg.smokeQuery, next: page.next);
        }
        final details = fixture.detail == null
            ? null
            : crawler.parseDetail(
                pkg,
                fixture.detail!,
                page?.entries.firstOrNull?.detail ?? request.uri,
              );
        if (details != null && !_same(details.fileNames, fixture.fileNames)) {
          throw const AdapterFailure(
            AdapterFailureKind.structure,
            stage,
            '详情文件名与样本预期不同',
          );
        }
        final resources =
            details?.resources ??
            page?.entries.expand((entry) => entry.resources).toList() ??
            const <AdapterResource>[];
        if (fixture.linkKind != null &&
                !resources.any((r) => r.kind.name == fixture.linkKind) ||
            fixture.linkCount != null &&
                resources.length != fixture.linkCount) {
          throw const AdapterFailure(
            AdapterFailureKind.invalidLink,
            stage,
            '链接类型或数量与样本预期不同',
          );
        }
      }
      return _success(stage, '离线样本通过');
    } on AdapterFailure catch (error) {
      return _failure(error);
    }
  }

  Future<AdapterTestReport> online(
    TorrentAdapterPackage pkg, {
    AdapterCancel? cancel,
  }) async {
    const stage = '在线冒烟测试';
    try {
      final page = await crawler.search(
        pkg,
        pkg.smokeQuery,
        cancel: cancel,
        retries: 0,
      );
      if (page.entries.isEmpty) {
        throw const AdapterFailure(
          AdapterFailureKind.missingField,
          stage,
          '测试关键词没有候选结果',
        );
      }
      final entry = page.entries.first;
      final detail = entry.detail == null
          ? null
          : await crawler.details(
              pkg,
              entry.detail!,
              cancel: cancel,
              retries: 0,
            );
      if (entry.resources.isEmpty &&
          (detail == null || detail.resources.isEmpty)) {
        throw const AdapterFailure(
          AdapterFailureKind.invalidLink,
          stage,
          '未找到有效资源链接',
        );
      }
      return _success(stage, '网站、搜索及资源链接提取正常');
    } on AdapterFailure catch (error) {
      return _failure(error);
    }
  }

  bool _same(Iterable<String> a, List<String> b) {
    final actual = a.toList();
    return actual.length == b.length &&
        Iterable<int>.generate(b.length).every((i) => actual[i] == b[i]);
  }

  AdapterTestReport _success(String stage, String message) {
    final now = DateTime.now();
    return AdapterTestReport(
      passed: true,
      stage: stage,
      message: message,
      testedAt: now,
      lastSuccessAt: now,
    );
  }

  AdapterTestReport _failure(AdapterFailure error) => AdapterTestReport(
    passed: false,
    stage: error.stage,
    message: error.message,
    testedAt: DateTime.now(),
    kind: error.kind,
  );
}

final class TorrentAdapter implements SourceAdapter {
  TorrentAdapter(this.package, this.crawler);
  final TorrentAdapterPackage package;
  final CrawlerEngine crawler;
  final _entries = LinkedHashMap<String, AdapterEntry>();
  final _details = LinkedHashMap<String, AdapterDetail>();
  final _pages = LinkedHashMap<String, (String, String, int)>();
  final _cache = LinkedHashMap<String, (DateTime, AdapterListPage)>();
  final _lock = Lock();
  final _cancel = AdapterCancel();
  final _random = Random.secure();
  final _authorizedTorrents = LinkedHashMap<String, DateTime>();

  void close() {
    _cancel.cancel();
    _entries.clear();
    _details.clear();
    _pages.clear();
    _cache.clear();
    _authorizedTorrents.clear();
  }

  bool authorizesTorrent(String locator) {
    final expires = _authorizedTorrents[locator];
    return !_cancel.isCancelled &&
        expires != null &&
        expires.isAfter(DateTime.now());
  }

  AdapterCancel get cancellation => _cancel;
  @override
  String get sourceId => package.id;
  @override
  String get sourceName => package.name;

  @override
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  }) => _run(() async {
    final scope = jsonEncode([query, filters.seriesId, filters.episodeKey?.id]);
    final paging = _pages[pageToken];
    if (pageToken != null && (paging == null || paging.$1 != scope)) {
      throw const AdapterFailure(
        AdapterFailureKind.invalidLink,
        '分页',
        '分页状态失效，请重新搜索',
      );
    }
    final pageNumber = (paging?.$3 ?? 0) + 1;
    final cacheKey = jsonEncode([scope, paging?.$2]);
    final cached = _cache[cacheKey];
    final AdapterListPage data;
    if (cached != null &&
        DateTime.now().difference(cached.$1) < package.cacheTtl) {
      data = cached.$2;
    } else {
      data = await crawler.search(
        package,
        query,
        filters: filters,
        next: paging?.$2,
        cancel: _cancel,
      );
      _cancel.check('搜索请求');
      if (package.cacheTtl > Duration.zero)
        _remember(_cache, cacheKey, (DateTime.now(), data), 16);
    }
    final token = data.next == null || pageNumber >= package.pagination.limit
        ? null
        : _opaque();
    if (token != null)
      _remember(_pages, token, (scope, data.next!, pageNumber), 50);
    final hits = <ReleaseCandidate>[];
    for (final entry in data.entries) {
      final identity = jsonEncode([
        entry.title,
        entry.detail?.toString(),
        ...entry.resources.map((value) => value.locator),
      ]);
      final id = sha256.convert(utf8.encode(identity)).toString();
      _remember(_entries, id, entry, 300);
      hits.add(_candidate(id, entry));
    }
    return SearchPage(items: List.unmodifiable(hits), nextPageToken: token);
  });

  @override
  Future<ReleaseDetails> getDetails(String candidateId) => _run(() async {
    final entry = _entry(candidateId);
    final detail = await _detail(candidateId, entry);
    return ReleaseDetails(
      candidate: _candidate(candidateId, entry),
      fileNames: detail.fileNames,
    );
  });

  @override
  Future<ResolvedSource> resolve(String candidateId) => _run(() async {
    final detail = await _detail(candidateId, _entry(candidateId));
    final source = detail.resources.first;
    if (source.kind == SourceKind.torrent) {
      _remember(
        _authorizedTorrents,
        source.locator,
        DateTime.now().add(const Duration(minutes: 5)),
        40,
      );
    }
    return ResolvedSource(
      locator: source.locator,
      kind: source.kind,
      adapterId: sourceId,
    );
  });

  @override
  Future<SourceStatus> refresh(String sourceId) async {
    if (sourceId != this.sourceId)
      return SourceStatus(
        sourceId: sourceId,
        available: false,
        message: '未知 BT 来源',
      );
    final report = await TorrentAdapterTester(
      crawler: crawler,
    ).online(package, cancel: _cancel);
    return SourceStatus(
      sourceId: sourceId,
      available: report.passed,
      message: report.message,
    );
  }

  Future<T> _run<T>(Future<T> Function() action) async {
    try {
      return await _lock.synchronized(() {
        _cancel.check('来源');
        return action();
      });
    } on AdapterFailure catch (error) {
      throw SourceFailure(
        stage: error.stage,
        message: '${error.message} (${error.kind.name})',
      );
    }
  }

  AdapterEntry _entry(String id) =>
      _entries[id] ??
      (throw const AdapterFailure(
        AdapterFailureKind.invalidLink,
        '资源解析',
        '结果已失效，请重新搜索',
      ));

  Future<AdapterDetail> _detail(String id, AdapterEntry entry) async {
    final existing = _details[id];
    if (existing != null) return existing;
    var extracted = AdapterDetail(entry.resources, const []);
    if (entry.detail != null) {
      try {
        final response = await crawler.details(
          package,
          entry.detail!,
          cancel: _cancel,
        );
        final eligible = {
          for (final r in [...entry.resources, ...response.resources])
            r.locator: r,
        };
        extracted = AdapterDetail(
          List.unmodifiable(eligible.values.take(10)),
          response.fileNames,
        );
      } on AdapterFailure {
        if (entry.resources.isEmpty) rethrow;
      }
    }
    _cancel.check('详情请求');
    _remember(_details, id, extracted, 100);
    return extracted;
  }

  static void _remember<V>(Map<String, V> map, String key, V value, int limit) {
    map.remove(key);
    map[key] = value;
    if (map.length > limit) map.remove(map.keys.first);
  }

  String _opaque() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  ReleaseCandidate _candidate(String id, AdapterEntry entry) {
    final fields = entry.fields;
    return ReleaseCandidate(
      sourceId: sourceId,
      sourceName: sourceName,
      candidateId: id,
      title: entry.title,
      normalizedTitle: entry.title.toLowerCase().replaceAll(
        CrawlerEngine._space,
        ' ',
      ),
      releaseGroup: fields['releaseGroup'],
      language: fields['language'],
      subtitleInfo: fields['subtitleInfo'],
      resolution: fields['resolution'],
      codec: fields['codec'],
      container: fields['container'],
      sizeBytes: _size(fields['size']),
      seeders: _count(fields['seeders']),
      leechers: _count(fields['leechers']),
      durationMs: _count(fields['durationMs']),
      metadataConfidence: 0.3,
      retrievedAt: DateTime.now(),
    );
  }

  int? _count(String? value) {
    final count = int.tryParse(value?.replaceAll(',', '') ?? '');
    return count != null && count >= 0 ? count : null;
  }

  int? _size(String? value) {
    if (value == null) return null;
    final integer = _count(value);
    if (integer != null) return integer;
    final match = RegExp(
      r'^([0-9]+(?:[.][0-9]+)?)[ ]*([kmgt]i?b|b)$',
      caseSensitive: false,
    ).firstMatch(value);
    if (match == null) return null;
    final unit = match.group(2)!.toLowerCase();
    final exponent = const {'b': 0, 'k': 1, 'm': 2, 'g': 3, 't': 4}[unit[0]]!;
    final bytes =
        double.parse(match.group(1)!) *
        pow(unit.contains('i') ? 1024 : 1000, exponent);
    return bytes.isFinite && bytes <= 9007199254740991 ? bytes.round() : null;
  }
}
