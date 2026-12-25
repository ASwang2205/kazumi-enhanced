import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:html/parser.dart' as html;

import 'safe_http.dart';

bool _isId(String input) =>
    RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(input);
bool isAdapterDigest(String input) => RegExp(r'^[a-f0-9]{64}$').hasMatch(input);
Never invalidAdapter(String message) =>
    throw AdapterFailure(AdapterFailureKind.invalidPackage, '包结构', message);

final class AdapterVersion implements Comparable<AdapterVersion> {
  AdapterVersion(String raw) : value = raw {
    if (!RegExp(
      r'^(0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})$',
    ).hasMatch(raw)) {
      invalidAdapter('版本须为 major.minor.patch');
    }
  }
  final String value;
  @override
  int compareTo(AdapterVersion other) {
    final a = value.split('.').map(int.parse).toList();
    final b = other.value.split('.').map(int.parse).toList();
    for (var i = 0; i < 3; i++) {
      final result = a[i].compareTo(b[i]);
      if (result != 0) return result;
    }
    return 0;
  }

  @override
  String toString() => value;
}

/// A single JSON document; sha256 covers the canonical UTF-8 payload.
final class TorrentAdapterPackage {
  TorrentAdapterPackage._({
    required this.document,
    required this.id,
    required this.name,
    required this.description,
    required this.author,
    required this.version,
    required this.digest,
    required this.baseUrl,
    required this.network,
    required this.queryData,
    required this.search,
    required this.detail,
    required this.pagination,
    required this.offlineTests,
    required this.smokeQuery,
    required this.changes,
    required this.headers,
    required this.charset,
    required this.timeout,
    required this.retries,
    required this.cacheTtl,
  });
  static const schemaVersion = 1;
  static const adapterApi = 1;
  static const maxPackageBytes = 1024 * 1024;
  final Map<String, dynamic> document;
  final String id,
      name,
      description,
      author,
      digest,
      smokeQuery,
      changes,
      charset;
  final AdapterVersion version;
  final Uri baseUrl;
  final AdapterNetworkPolicy network;
  final Set<String> queryData;
  final AdapterSearchConfig search;
  final AdapterDetailConfig? detail;
  final AdapterPagination pagination;
  final List<AdapterFixture> offlineTests;
  final Map<String, String> headers;
  final Duration timeout, cacheTtl;
  final int retries;

  static String digestOf(Map<String, dynamic> payload) {
    Object? canonical(Object? value) {
      if (value is List) return value.map(canonical).toList();
      if (value is Map<String, dynamic>) {
        return SplayTreeMap<String, dynamic>.from(
          value.map((k, v) => MapEntry(k, canonical(v))),
        );
      }
      return value;
    }

    _verifyTree(payload);
    return sha256
        .convert(utf8.encode(jsonEncode(canonical(payload))))
        .toString();
  }

  static TorrentAdapterPackage parse(List<int> bytes) {
    if (bytes.isEmpty || bytes.length > maxPackageBytes)
      invalidAdapter('包大小超出限制');
    try {
      final text = utf8.decode(bytes);
      return fromJson(
        _object(
          jsonDecode(text.startsWith('\ufeff') ? text.substring(1) : text),
          '包',
        ),
      );
    } on AdapterFailure {
      rethrow;
    } catch (_) {
      invalidAdapter('文件必须是合法的 UTF-8 JSON 数据包');
    }
  }

  static TorrentAdapterPackage fromJson(Map<String, dynamic> value) {
    _verifyTree(value);
    value = _freeze(value) as Map<String, dynamic>;
    _keys(value, {'payload', 'sha256'}, '包');
    final payload = _object(value['payload'], 'payload');
    final digest = _string(value['sha256'], 'sha256', 64);
    if (!isAdapterDigest(digest) || digestOf(payload) != digest) {
      throw const AdapterFailure(
        AdapterFailureKind.integrity,
        '包完整性',
        'SHA-256 校验失败',
      );
    }
    _keys(payload, {
      'id',
      'name',
      'version',
      'schemaVersion',
      'adapterApi',
      'description',
      'author',
      'baseUrl',
      'permissions',
      'search',
      'detail',
      'settings',
      'smokeQuery',
      'fixtures',
      'changes',
    }, 'payload');
    if (payload['schemaVersion'] != schemaVersion ||
        payload['adapterApi'] != adapterApi) {
      throw const AdapterFailure(
        AdapterFailureKind.unsupported,
        '包兼容性',
        '不支持该 schema 或 Adapter API 版本',
      );
    }
    final id = _string(payload['id'], 'id', 64);
    if (!_isId(id)) invalidAdapter('id 格式无效');
    final permissions = _object(payload['permissions'], 'permissions');
    _keys(permissions, {'origins'}, 'permissions');
    final policy = AdapterNetworkPolicy(
      _list(
        permissions['origins'],
        'permissions.origins',
        8,
      ).map((v) => _string(v, 'origin', 260)),
    );
    final base = Uri.tryParse(_string(payload['baseUrl'], 'baseUrl', 1000));
    if (base == null || base.hasQuery || base.hasFragment)
      invalidAdapter('baseUrl 格式无效');
    final baseUrl = policy.check(base);
    final settings = _object(
      payload['settings'] ?? <String, dynamic>{},
      'settings',
    );
    _keys(settings, {
      'headers',
      'charset',
      'timeoutMs',
      'retries',
      'cacheSeconds',
    }, 'settings');
    final charset = _string(
      settings['charset'] ?? 'auto',
      'charset',
      20,
    ).toLowerCase();
    if (!const {
      'auto',
      'utf-8',
      'utf8',
      'iso-8859-1',
      'latin1',
      'latin-1',
      'windows-1252',
      'cp1252',
      'us-ascii',
      'ascii',
    }.contains(charset))
      invalidAdapter('charset 暂不支持');
    final headers = _stringMap(
      settings['headers'] ?? <String, dynamic>{},
      'headers',
      4,
    );
    if (headers.entries.any(
      (item) => !AdapterHttp.validHeader(item.key, item.value),
    )) {
      invalidAdapter('请求头不在许可范围内');
    }
    final search = AdapterSearchConfig.parse(
      payload['search'],
      baseUrl,
      policy,
    );
    final queryData = search.params.values
        .expand(
          (template) => RegExp(
            r'[{]([a-zA-Z]+)[}]',
          ).allMatches(template).map((m) => m.group(1)!),
        )
        .where(
          (key) => const {
            'keyword',
            'seriesId',
            'episodeIndex',
            'seasonIndex',
            'episodeType',
          }.contains(key),
        )
        .toSet();
    final detail = payload['detail'] == null
        ? null
        : AdapterDetailConfig.parse(payload['detail']);
    if (!search.fields.containsKey('magnet') &&
        !search.fields.containsKey('torrent') &&
        !(detail != null && search.fields.containsKey('detailUrl'))) {
      invalidAdapter('须声明列表资源链接字段，或同时声明详情链接和详情规则');
    }
    final fixtures = _list(
      payload['fixtures'],
      'fixtures',
      12,
    ).map(AdapterFixture.parse).toList();
    if (!fixtures.any(
      (test) => test.results != null && test.titles.isNotEmpty,
    )) {
      invalidAdapter('须提供至少一个包含结果与预期标题的离线样本');
    }
    return TorrentAdapterPackage._(
      document: value,
      id: id,
      name: _string(payload['name'], 'name', 80),
      description: _string(payload['description'], 'description', 500),
      author: _string(payload['author'], 'author', 120),
      version: AdapterVersion(_string(payload['version'], 'version', 30)),
      digest: digest,
      baseUrl: baseUrl,
      network: policy,
      queryData: Set.unmodifiable(queryData),
      search: search,
      detail: detail,
      pagination: search.pagination,
      offlineTests: List.unmodifiable(fixtures),
      smokeQuery: _string(payload['smokeQuery'], 'smokeQuery', 140),
      changes: _string(payload['changes'] ?? '未提供变更说明', 'changes', 1500),
      headers: Map.unmodifiable(headers),
      charset: charset,
      timeout: Duration(
        milliseconds: _integer(
          settings['timeoutMs'] ?? 8000,
          'timeoutMs',
          500,
          15000,
        ),
      ),
      cacheTtl: Duration(
        seconds: _integer(
          settings['cacheSeconds'] ?? 30,
          'cacheSeconds',
          0,
          300,
        ),
      ),
      retries: _integer(settings['retries'] ?? 0, 'retries', 0, 2),
    );
  }
}

final class AdapterSearchConfig {
  AdapterSearchConfig(
    this.target,
    this.method,
    this.params,
    this.format,
    this.item,
    this.fields,
    this.empty,
    this.pagination,
  );
  final Uri target;
  final String method, format;
  final Map<String, String> params;
  final AdapterField item;
  final Map<String, AdapterField> fields;
  final AdapterField? empty;
  final AdapterPagination pagination;
  static AdapterSearchConfig parse(
    Object? raw,
    Uri base,
    AdapterNetworkPolicy policy,
  ) {
    final config = _object(raw, 'search');
    _keys(config, {
      'method',
      'path',
      'params',
      'format',
      'item',
      'fields',
      'empty',
      'pagination',
    }, 'search');
    final method = _string(config['method'] ?? 'GET', 'search.method', 4);
    if (method != 'GET' && method != 'POST')
      invalidAdapter('search.method 只支持 GET 或 POST');
    final path = _string(config['path'], 'search.path', 1024);
    if (path.contains('{') || path.contains('}'))
      invalidAdapter('动态参数须置于 search.params');
    final target = policy.check(base.resolve(path));
    final params = _stringMap(config['params'], 'search.params', 16);
    const variables = {
      'keyword',
      'seriesId',
      'episodeIndex',
      'seasonIndex',
      'episodeType',
      'page',
      'cursor',
    };
    if (!params.values.any((s) => s.contains('{keyword}')))
      invalidAdapter('search.params 须包含 {keyword}');
    for (final param in params.entries) {
      if (!RegExp(r'^[a-zA-Z0-9_.-]{1,80}$').hasMatch(param.key))
        invalidAdapter('请求参数名无效');
      final template = param.value.replaceAllMapped(
        RegExp(r'[{]([a-zA-Z]+)[}]'),
        (match) {
          if (!variables.contains(match.group(1))) invalidAdapter('未知参数变量');
          return '';
        },
      );
      if (template.contains('{') || template.contains('}'))
        invalidAdapter('请求参数模板无效');
    }
    final format = _format(config['format']);
    final fields = _fields(config['fields'], format, {
      'title',
      'detailUrl',
      'magnet',
      'torrent',
      'size',
      'seeders',
      'leechers',
      'releaseGroup',
      'language',
      'subtitleInfo',
      'resolution',
      'codec',
      'container',
      'durationMs',
    });
    if (!fields.containsKey('title')) invalidAdapter('search.fields.title 必填');
    final pagination = AdapterPagination.parse(
      config['pagination'],
      format,
      params,
    );
    return AdapterSearchConfig(
      target,
      method,
      Map.unmodifiable(params),
      format,
      AdapterField.parse(config['item'], format),
      fields,
      config['empty'] == null
          ? null
          : AdapterField.parse(config['empty'], format),
      pagination,
    );
  }
}

final class AdapterDetailConfig {
  const AdapterDetailConfig(this.format, this.fields);
  final String format;
  final Map<String, AdapterField> fields;
  static AdapterDetailConfig parse(Object? raw) {
    final config = _object(raw, 'detail');
    _keys(config, {'format', 'fields'}, 'detail');
    final format = _format(config['format']);
    final fields = _fields(config['fields'], format, {
      'magnet',
      'torrent',
      'fileNames',
    });
    if (!fields.containsKey('magnet') && !fields.containsKey('torrent')) {
      invalidAdapter('详情规则须包含 magnet 或 torrent 字段');
    }
    return AdapterDetailConfig(format, fields);
  }
}

final class AdapterPagination {
  const AdapterPagination(this.mode, this.next, this.start, this.limit);
  final String mode;
  final AdapterField? next;
  final int start, limit;
  static AdapterPagination parse(
    Object? raw,
    String format,
    Map<String, String> params,
  ) {
    if (raw == null) return const AdapterPagination('none', null, 1, 1);
    final config = _object(raw, 'pagination');
    _keys(config, {'mode', 'next', 'start', 'limit'}, 'pagination');
    final mode = _string(config['mode'], 'pagination.mode', 10);
    if (!const {'number', 'link', 'cursor'}.contains(mode))
      invalidAdapter('未知分页模式');
    if (mode == 'number' && !params.values.any((p) => p.contains('{page}')))
      invalidAdapter('数字分页须使用 {page}');
    if (mode == 'cursor' && !params.values.any((p) => p.contains('{cursor}')))
      invalidAdapter('游标分页须使用 {cursor}');
    if (mode != 'number' && config['next'] == null) invalidAdapter('须配置下一页字段');
    return AdapterPagination(
      mode,
      config['next'] == null
          ? null
          : AdapterField.parse(config['next'], format),
      _integer(config['start'] ?? 1, 'pagination.start', 0, 100),
      _integer(config['limit'] ?? 20, 'pagination.limit', 1, 100),
    );
  }
}

final class AdapterField {
  AdapterField(this.select, this.attr, this.cleanup);
  final String select;
  final String? attr;
  final List<String> cleanup;
  static AdapterField parse(Object? value, String format) {
    final config = value is String
        ? <String, dynamic>{'select': value}
        : _object(value, '字段');
    _keys(config, {'select', 'attr', 'cleanup'}, '字段');
    final selector = _string(config['select'], 'select', 220);
    final attr = config['attr'] == null
        ? null
        : _string(config['attr'], 'attr', 60);
    if (attr != null &&
        (format != 'html' || !RegExp(r'^[a-zA-Z0-9_:-]+$').hasMatch(attr))) {
      invalidAdapter('字段属性规则无效');
    }
    if (format == 'json') {
      if (!RegExp(
        r'^[$](?:[.][A-Za-z0-9_-]+|\[[0-9]{1,5}\])*$',
      ).hasMatch(selector)) {
        invalidAdapter('JSON 选择器仅支持根、字段和数字下标');
      }
    } else {
      try {
        html.parse('<main></main>').querySelectorAll(selector);
      } catch (_) {
        invalidAdapter('CSS 选择器格式无效或不受支持');
      }
    }
    final cleanup = _list(
      config['cleanup'] ?? [],
      'cleanup',
      3,
    ).map((v) => _string(v, 'cleanup', 30)).toList();
    if (cleanup.any(
      (c) => !const {'trim', 'collapseSpace', 'lowercase'}.contains(c),
    )) {
      invalidAdapter('不支持该字段清洗规则');
    }
    return AdapterField(selector, attr, List.unmodifiable(cleanup));
  }
}

final class AdapterFixture {
  const AdapterFixture({
    this.results,
    this.detail,
    required this.titles,
    this.next,
    this.linkKind,
    this.linkCount,
    required this.fileNames,
  });
  final String? results, detail, next, linkKind;
  final int? linkCount;
  final List<String> titles, fileNames;
  static AdapterFixture parse(Object? raw) {
    final value = _object(raw, 'fixtures');
    _keys(value, {
      'results',
      'detail',
      'titles',
      'next',
      'linkKind',
      'linkCount',
      'fileNames',
    }, 'fixtures');
    final results = value['results'] == null
        ? null
        : _string(value['results'], 'fixture.results', 150000, trim: false);
    final detail = value['detail'] == null
        ? null
        : _string(value['detail'], 'fixture.detail', 150000, trim: false);
    if (results == null && detail == null) invalidAdapter('离线样本须含结果或详情');
    final kind = value['linkKind'] == null
        ? null
        : _string(value['linkKind'], 'fixture.linkKind', 7);
    if (kind != null && kind != 'magnet' && kind != 'torrent')
      invalidAdapter('样本链接类型无效');
    return AdapterFixture(
      results: results,
      detail: detail,
      titles: List.unmodifiable(
        _list(
          value['titles'] ?? [],
          'fixture.titles',
          80,
        ).map((v) => _string(v, 'fixture.title', 300)),
      ),
      next: value['next'] == null
          ? null
          : _string(value['next'], 'fixture.next', 8192),
      fileNames: List.unmodifiable(
        _list(
          value['fileNames'] ?? [],
          'fixture.fileNames',
          20,
        ).map((v) => _string(v, 'fixture.fileName', 240)),
      ),
      linkCount: value['linkCount'] == null
          ? null
          : _integer(value['linkCount'], 'fixture.linkCount', 0, 10),
      linkKind: kind,
    );
  }
}

String _format(Object? value) {
  final format = _string(value ?? 'html', 'format', 4);
  if (format != 'html' && format != 'json') invalidAdapter('仅支持静态 HTML 或 JSON');
  return format;
}

Map<String, AdapterField> _fields(
  Object? raw,
  String format,
  Set<String> allowed,
) {
  final fields = _object(raw, 'fields');
  _keys(fields, allowed, 'fields');
  return Map.unmodifiable(
    fields.map(
      (name, selector) => MapEntry(name, AdapterField.parse(selector, format)),
    ),
  );
}

Map<String, String> _stringMap(Object? raw, String label, int max) {
  final value = _object(raw, label);
  if (value.length > max) invalidAdapter('$label 超出条目限制');
  return value.map((key, value) => MapEntry(key, _string(value, label, 256)));
}

void _keys(Map<String, dynamic> value, Set<String> allowed, String label) {
  if (value.keys.any((key) => !allowed.contains(key)))
    invalidAdapter('$label 含不受支持的配置字段');
}

Map<String, dynamic> _object(Object? value, String label) {
  if (value is! Map<String, dynamic>) invalidAdapter('$label 必须是对象');
  return value;
}

List<dynamic> _list(Object? value, String label, int max) {
  if (value is! List || value.length > max) invalidAdapter('$label 必须是限长数组');
  return value;
}

String _string(Object? value, String label, int max, {bool trim = true}) {
  if (value is! String || value.trim().isEmpty || value.length > max)
    invalidAdapter('$label 必须是限长文本');
  return trim ? value.trim() : value;
}

int _integer(Object? value, String label, int min, int max) {
  if (value is! int || value < min || value > max)
    invalidAdapter('$label 数值越界');
  return value;
}

void _verifyTree(Object? root) {
  var remaining = 16000;
  void walk(Object? value, int depth) {
    if (--remaining < 0 || depth > 24) invalidAdapter('JSON 结构过于复杂');
    if (value is Map<String, dynamic>) {
      for (final e in value.entries) {
        if (e.key.length > 120) invalidAdapter('JSON 字段名过长');
        walk(e.value, depth + 1);
      }
    } else if (value is List) {
      for (final e in value) {
        walk(e, depth + 1);
      }
    } else if (value is String) {
      if (value.length > 150000) invalidAdapter('JSON 文本过长');
    } else if (value != null && value is! int && value is! bool) {
      invalidAdapter('JSON 仅支持对象、数组、文本、整数、布尔值及空值');
    }
  }

  walk(root, 0);
}

Object? _freeze(Object? value) {
  if (value is Map<String, dynamic>) {
    return Map<String, dynamic>.unmodifiable(
      value.map((k, v) => MapEntry(k, _freeze(v))),
    );
  }
  return value is List ? List<dynamic>.unmodifiable(value.map(_freeze)) : value;
}
