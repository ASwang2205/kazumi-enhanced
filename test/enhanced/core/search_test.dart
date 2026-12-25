import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';

class _Source implements SourceAdapter {
  _Source(this.sourceId, this.run);
  @override
  final String sourceId;
  @override
  String get sourceName => sourceId;
  final Future<SearchPage<ReleaseCandidate>> Function(String?) run;
  @override
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  }) => run(pageToken);
  @override
  Future<ReleaseDetails> getDetails(String candidateId) =>
      throw UnimplementedError();
  @override
  Future<ResolvedSource> resolve(String candidateId) =>
      throw UnimplementedError();
  @override
  Future<SourceStatus> refresh(String sourceId) async =>
      SourceStatus(sourceId: sourceId, available: true);
}

void main() {
  test(
    'sources start concurrently, pass separate page tokens and isolate failures',
    () async {
      final entered = <String>[];
      final done = Completer<SearchPage<ReleaseCandidate>>();
      final search = UnifiedSearch([
        _Source("a", (token) async {
          entered.add("a:$token");
          return done.future;
        }),
        _Source("b", (token) async {
          entered.add("b:$token");
          throw StateError("secret-locator");
        }),
      ]);
      final run = search.search(
        "fixture",
        pageTokens: {"a": "first", "b": "second"},
      );
      expect(entered, ["a:first", "b:second"]);
      done.complete(const SearchPage(items: [], nextPageToken: "next"));
      final result = await run;
      expect(result.first.page?.nextPageToken, "next");
      expect(result.last.page, isNull);
      expect(result.last.failure?.stage, "search");
      expect(result.last.failure.toString(), isNot(contains("secret-locator")));
    },
  );
}
