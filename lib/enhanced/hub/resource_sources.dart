import 'package:kazumi/enhanced/core.dart';

enum ResourceCategory {
  all('全部'),
  online('在线'),
  local('本地'),
  torrent('BT');

  const ResourceCategory(this.label);
  final String label;
}

class ResourcePreference {
  const ResourcePreference(this.category, this.sourceId);

  static const _table = 'AppSetting';
  static String _key(String? seriesId) => 'preferredResource:${seriesId ?? ''}';

  final ResourceCategory category;
  final String sourceId;

  static Future<ResourcePreference?> read(String? seriesId) async {
    final row = await EnhancedStore.instance.get(_table, _key(seriesId));
    final source = row?['sourceId'];
    if (source is! String) return null;
    for (final category in ResourceCategory.values.skip(1)) {
      if (category.name == row?['category']) {
        return ResourcePreference(category, source);
      }
    }
    return null;
  }

  Future<void> save(String? seriesId) => EnhancedStore.instance.put(
    _table,
    _key(seriesId),
    {'category': category.name, 'sourceId': sourceId},
  );
}

/// Source results contain asset identifiers, never Android URIs or file paths.
class LocalResourceAdapter implements SourceAdapter {
  LocalResourceAdapter(this._loadAssets);

  final Future<List<Asset>> Function() _loadAssets;
  final _visibleAssets = <String, Asset>{};

  @override
  String get sourceId => 'enhanced/local-assets';

  @override
  String get sourceName => '本地媒体库';

  @override
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  }) async {
    final assets = await _loadAssets();
    final seriesId = filters.seriesId ?? filters.episodeKey?.seriesId;
    final keyword = query.trim().toLowerCase();
    final visible = assets.where((asset) {
      final boundSeries = asset.episodeKey?.seriesId;
      if (seriesId != null && boundSeries != null) {
        return boundSeries == seriesId;
      }
      if (keyword.isEmpty) return seriesId == null;
      return safeResourceText(asset.title).toLowerCase().contains(keyword);
    }).toList();
    _visibleAssets.clear();
    _visibleAssets.addEntries(
      visible.map((asset) => MapEntry(asset.id, asset)),
    );
    const size = 40;
    final start = (int.tryParse(pageToken ?? '') ?? 0).clamp(0, visible.length);
    final end = (start + size).clamp(start, visible.length);
    return SearchPage<ReleaseCandidate>(
      items: visible.sublist(start, end).map(_candidate).toList(),
      nextPageToken: end < visible.length ? '$end' : null,
    );
  }

  ReleaseCandidate _candidate(Asset asset) => ReleaseCandidate(
    sourceId: sourceId,
    sourceName: sourceName,
    candidateId: asset.id,
    title: safeResourceText(asset.title, fallback: '本地媒体'),
    episodeKey: asset.episodeKey,
    sizeBytes: asset.sizeBytes,
    durationMs: asset.durationMs,
    resolution: asset.width != null && asset.height != null
        ? '${asset.width}×${asset.height}'
        : null,
  );

  Asset assetFor(String id) =>
      _visibleAssets[id] ?? (throw StateError('本地资源已变更，请重新搜索'));

  @override
  Future<ReleaseDetails> getDetails(String candidateId) async =>
      ReleaseDetails(candidate: _candidate(assetFor(candidateId)));

  @override
  Future<ResolvedSource> resolve(String candidateId) async {
    final asset = assetFor(candidateId);
    if (!asset.available) throw StateError('本地资源不可用');
    return ResolvedSource(locator: asset.id, kind: SourceKind.local);
  }

  @override
  Future<SourceStatus> refresh(String sourceId) async {
    await _loadAssets();
    return SourceStatus(sourceId: this.sourceId, available: true);
  }
}

// Keep locators, local paths, and credentials out of labels and diagnostics.
final _sensitiveText = RegExp(
  r'(?:[a-z][a-z0-9+.-]*://|(?:^|\W)(?:magnet|content|file):|[a-z]:[\\/]|[\\/]{2}|(?:^|[\s（(])/(?!\s)|(?:[?&\s]|^)(?:access[_-]?token|token|key|auth|api[_-]?key|passkey|signature)\s*[:=])',
  caseSensitive: false,
  unicode: true,
);

bool containsResourceLocator(String value) => _sensitiveText.hasMatch(value);

String safeResourceText(String? value, {String fallback = '未知'}) {
  final text = value?.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  if (text == null || text.isEmpty || containsResourceLocator(text)) {
    return fallback;
  }
  return String.fromCharCodes(text.runes.take(220));
}

String sourceFailureLabel(SourceFailure failure) {
  final stage = safeResourceText(failure.stage, fallback: 'search');
  final label = switch (stage.toLowerCase()) {
    'config' || 'configure' || 'configuration' => '配置',
    'network' || 'request' || 'http' || 'fetch' => '网络请求',
    'parse' || 'extract' => '内容解析',
    'captcha' || 'verification' => '需要人工验证，请使用原版在线播放来源',
    'timeout' => '请求超时',
    'detail' || 'details' => '资源详情',
    'resolve' => '资源定位',
    'pagination' || 'page' => '分页',
    'security' || 'policy' => '网络安全检查',
    _ => '检索',
  };
  return '$label · ${safeResourceText(failure.message, fallback: '来源未能完成请求')}';
}
