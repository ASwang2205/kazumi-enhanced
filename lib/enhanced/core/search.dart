import 'dart:async';

import 'models.dart';

enum SourceKind { rule, magnet, torrent, local }

class SearchFilters {
  const SearchFilters({this.episodeKey, this.seriesId});
  final EpisodeKey? episodeKey;
  final String? seriesId;
}

class SearchPage<T> {
  const SearchPage({required this.items, this.nextPageToken});
  final List<T> items;
  final String? nextPageToken;
}

abstract interface class SourceAdapter {
  String get sourceId;
  String get sourceName;
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  });
  Future<ReleaseDetails> getDetails(String candidateId);
  Future<ResolvedSource> resolve(String candidateId);
  Future<SourceStatus> refresh(String sourceId);
}

class ReleaseCandidate {
  const ReleaseCandidate({
    required this.sourceId,
    required this.sourceName,
    required this.candidateId,
    required this.title,
    this.normalizedTitle = "",
    this.episodeKey,
    this.releaseGroup,
    this.language,
    this.subtitleInfo,
    this.resolution,
    this.codec,
    this.container,
    this.sizeBytes,
    this.durationMs,
    this.seeders,
    this.leechers,
    this.resourceLocator,
    this.metadataConfidence = 0,
    this.retrievedAt,
  });
  final String sourceId, sourceName, candidateId, title, normalizedTitle;
  final EpisodeKey? episodeKey;
  final String? releaseGroup,
      language,
      subtitleInfo,
      resolution,
      codec,
      container;
  final int? sizeBytes, durationMs, seeders, leechers;

  /// Adapters should prefer retaining the locator internally and assigning only an opaque candidate ID.
  final String? resourceLocator;
  final double metadataConfidence;
  final DateTime? retrievedAt;
}

class ReleaseDetails {
  const ReleaseDetails({
    required this.candidate,
    this.fileNames = const [],
    this.episodeLabels = const [],
  });
  final ReleaseCandidate candidate;
  final List<String> fileNames, episodeLabels;
}

class ResolvedSource {
  const ResolvedSource({
    required this.locator,
    required this.kind,
    this.adapterId,
    this.rulePluginName,
  });
  final String locator;
  final SourceKind kind;
  final String? adapterId, rulePluginName;
}

class SourceStatus {
  const SourceStatus({
    required this.sourceId,
    required this.available,
    this.message,
  });
  final String sourceId;
  final bool available;
  final String? message;
}

/// A source should use a safe, user-facing message without URLs or errors from HTTP clients.
class SourceFailure implements Exception {
  const SourceFailure({required this.stage, required this.message});
  final String stage, message;
  @override
  String toString() => "$stage: $message";
}

class SourceSearchResult {
  const SourceSearchResult({
    required this.sourceId,
    required this.sourceName,
    this.page,
    this.failure,
  });
  final String sourceId, sourceName;
  final SearchPage<ReleaseCandidate>? page;
  final SourceFailure? failure;
}

class UnifiedSearch {
  UnifiedSearch(
    Iterable<SourceAdapter> sources, {
    this.timeout = const Duration(seconds: 20),
  }) : sources = List.unmodifiable(sources);
  final List<SourceAdapter> sources;
  final Duration timeout;

  Future<List<SourceSearchResult>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    Map<String, String>? pageTokens,
    Set<String>? sourceIds,
  }) => Future.wait([
    for (final source in sources)
      if (sourceIds == null || sourceIds.contains(source.sourceId))
        _searchOne(source, query, filters, pageTokens?[source.sourceId]),
  ]);

  Future<SourceSearchResult> _searchOne(
    SourceAdapter source,
    String query,
    SearchFilters filters,
    String? pageToken,
  ) async {
    final id = source.sourceId;
    final name = source.sourceName;
    try {
      final page = await source
          .search(query, filters: filters, pageToken: pageToken)
          .timeout(timeout);
      return SourceSearchResult(sourceId: id, sourceName: name, page: page);
    } on SourceFailure catch (failure) {
      return SourceSearchResult(
        sourceId: id,
        sourceName: name,
        failure: failure,
      );
    } on TimeoutException {
      return SourceSearchResult(
        sourceId: id,
        sourceName: name,
        failure: const SourceFailure(stage: 'search', message: '来源响应超时'),
      );
    } catch (_) {
      return SourceSearchResult(
        sourceId: id,
        sourceName: name,
        failure: const SourceFailure(stage: 'search', message: '搜索失败，请检查来源设置'),
      );
    }
  }
}
