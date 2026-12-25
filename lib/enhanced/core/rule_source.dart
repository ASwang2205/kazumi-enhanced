import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/modules/search/plugin_search_module.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/plugin/rule_engine_models.dart'
    show RuleCancelToken;

import 'resolver.dart';
import 'search.dart';

List<RuleSourceAdapter> enabledRuleSources(PluginsController controller) => [
  for (final plugin in controller.enabledPluginList) RuleSourceAdapter(plugin),
];

/// The rule engine owns site compatibility (including legacy modes). Resolved
/// work links go back to the original episode/line picker, not to media_kit.
class RuleSourceAdapter implements SourceAdapter {
  RuleSourceAdapter(this.plugin);
  final Plugin plugin;
  final Map<String, ({ReleaseCandidate candidate, String locator})>
  _candidates = {};
  final Map<String, Future<List<Road>>> _roads = {};
  static const _limit = 512;
  static const _timeout = Duration(seconds: 18);

  @override
  String get sourceId => 'rule:${pluginNameKey(plugin.name)}';
  @override
  String get sourceName => plugin.name;

  @override
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  }) async {
    if (pageToken != null || query.trim().isEmpty)
      return const SearchPage(items: []);
    late final PluginSearchResponse result;
    final token = RuleCancelToken();
    try {
      result = await plugin
          .queryBangumi(query, shouldRethrow: true, cancelToken: token)
          .timeout(_timeout);
    } on NoResultException {
      return const SearchPage(items: []);
    } on CaptchaRequiredException {
      throw const SourceFailure(
        stage: 'verification',
        message: '来源需要验证，请在原规则搜索中处理',
      );
    } on TimeoutException {
      throw const SourceFailure(stage: 'search', message: '规则搜索超时');
    } catch (_) {
      throw const SourceFailure(
        stage: 'search',
        message: '规则请求或解析失败，可在规则管理中运行测试',
      );
    } finally {
      token.cancel();
    }
    final candidates = <String, ReleaseCandidate>{};
    final now = DateTime.now();
    for (final item in result.data.take(_limit)) {
      if (item.name.trim().isEmpty || item.src.trim().isEmpty) continue;
      final id = sha256.convert(utf8.encode(item.src)).toString();
      final candidate = ReleaseCandidate(
        sourceId: sourceId,
        sourceName: sourceName,
        candidateId: id,
        title: item.name.trim(),
        normalizedTitle: normalizeReleaseTitle(item.name),
        retrievedAt: now,
      );
      // Do not persist or expose the upstream locator in the candidate.
      _candidates.remove(id);
      _candidates[id] = (candidate: candidate, locator: item.src);
      candidates[id] = candidate;
    }
    while (_candidates.length > _limit) {
      final oldest = _candidates.keys.first;
      _candidates.remove(oldest);
      _roads.remove(oldest);
    }
    return SearchPage(items: List.unmodifiable(candidates.values));
  }

  ({ReleaseCandidate candidate, String locator}) _lookup(String candidateId) {
    final entry = _candidates[candidateId];
    if (entry == null)
      throw const SourceFailure(stage: 'candidate', message: '搜索结果已失效，请重新搜索');
    return entry;
  }

  @override
  Future<ReleaseDetails> getDetails(String candidateId) async {
    final entry = _lookup(candidateId);
    final roads = await loadRoads(candidateId);
    final labels = <String>{
      for (final road in roads)
        for (final label in road.identifier)
          if (label.trim().isNotEmpty && !label.contains('://')) label,
    };
    return ReleaseDetails(
      candidate: entry.candidate,
      episodeLabels: List.unmodifiable(labels),
    );
  }

  /// Reuse details fetched during inspection; the picker receives detached roads.
  Future<List<Road>> loadRoads(String candidateId) async {
    final entry = _lookup(candidateId);
    final request = _roads.putIfAbsent(
      candidateId,
      () => _queryRoads(entry.locator),
    );
    try {
      final roads = await request;
      return [
        for (final road in roads)
          Road(
            name: road.name,
            data: List.of(road.data),
            identifier: List.of(road.identifier),
          ),
      ];
    } catch (_) {
      if (identical(_roads[candidateId], request)) _roads.remove(candidateId);
      rethrow;
    }
  }

  Future<List<Road>> _queryRoads(String locator) async {
    final token = RuleCancelToken();
    try {
      final roads = await plugin
          .queryChapterRoads(locator, cancelToken: token)
          .timeout(_timeout);
      return List.unmodifiable(roads);
    } on CaptchaRequiredException {
      throw const SourceFailure(
        stage: 'verification',
        message: '来源需要验证，请使用原规则选集入口',
      );
    } on TimeoutException {
      throw const SourceFailure(stage: 'details', message: '规则线路解析超时');
    } catch (_) {
      throw const SourceFailure(
        stage: 'details',
        message: '无法解析规则线路，可从原规则入口重试',
      );
    } finally {
      token.cancel();
    }
  }

  @override
  Future<ResolvedSource> resolve(String candidateId) async {
    final entry = _lookup(candidateId);
    return ResolvedSource(
      kind: SourceKind.rule,
      locator: entry.locator,
      adapterId: sourceId,
      rulePluginName: plugin.name,
    );
  }

  @override
  Future<SourceStatus> refresh(String sourceId) async {
    if (sourceId != this.sourceId)
      return SourceStatus(
        sourceId: sourceId,
        available: false,
        message: '来源不存在',
      );
    try {
      if (plugin.requiresNewerClient)
        return SourceStatus(
          sourceId: sourceId,
          available: false,
          message: '规则需要更高版本客户端',
        );
      return SourceStatus(sourceId: sourceId, available: true);
    } catch (_) {
      return SourceStatus(
        sourceId: sourceId,
        available: false,
        message: '无效的规则版本',
      );
    }
  }
}
