import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/hub/resource_browser.dart';
import 'package:kazumi/enhanced/hub/resource_sources.dart';

const _episode = EpisodeKey(seriesId: '42', episodeIndex: '12.5');

class _FakeSource implements SourceAdapter {
  _FakeSource(this.sourceId, {this.fail = false, this.hold});

  @override
  final String sourceId;
  final bool fail;
  final Completer<SearchPage<ReleaseCandidate>>? hold;
  final pages = <String?>[];
  int details = 0;
  int resolutions = 0;

  @override
  String get sourceName => '测试源 $sourceId';

  ReleaseCandidate entry(String id, {String? title}) => ReleaseCandidate(
    sourceId: sourceId,
    sourceName: sourceName,
    candidateId: id,
    title: title ?? '测试番 · $id',
    episodeKey: _episode,
  );

  @override
  Future<SearchPage<ReleaseCandidate>> search(
    String query, {
    SearchFilters filters = const SearchFilters(),
    String? pageToken,
  }) async {
    pages.add(pageToken);
    if (hold != null) return hold!.future;
    if (fail)
      throw const SourceFailure(
        stage: 'parse',
        message: 'locator https://private.example/?token=secret',
      );
    return SearchPage(
      items: [entry(pageToken ?? '第一条')],
      nextPageToken: pageToken ?? '第二条',
    );
  }

  @override
  Future<ReleaseDetails> getDetails(String candidateId) async {
    details++;
    return ReleaseDetails(
      candidate: entry(candidateId),
      fileNames: ['正常文件.mp4', r'C:\private\clip.mp4', 'magnet:?xt=secret'],
    );
  }

  @override
  Future<ResolvedSource> resolve(String candidateId) async {
    resolutions++;
    return const ResolvedSource(
      locator: 'magnet:?xt=secret',
      kind: SourceKind.magnet,
    );
  }

  @override
  Future<SourceStatus> refresh(String sourceId) async =>
      SourceStatus(sourceId: sourceId, available: true);
}

void main() {
  test(
    'local search distinguishes bound works and never exposes asset paths',
    () async {
      const other = EpisodeKey(seriesId: 'not-this', episodeIndex: '12.5');
      final local = LocalResourceAdapter(
        () async => [
          const Asset(
            id: 'yes',
            title: r'C:\private\movie.mp4',
            uri: 'content://private/files/1',
            episodeKey: _episode,
          ),
          const Asset(
            id: 'wrong',
            title: '测试番',
            uri: 'content://private/files/2',
            episodeKey: other,
          ),
          const Asset(
            id: 'off',
            title: '测试番 · 一集',
            uri: 'content://private/files/3',
            available: false,
          ),
        ],
      );
      final page = await local.search(
        '测试番',
        filters: const SearchFilters(episodeKey: _episode),
      );
      expect(page.items.map((e) => e.candidateId), ['yes', 'off']);
      expect(page.items.first.title, '本地媒体');
      expect(page.items.every((e) => e.resourceLocator == null), isTrue);
      expect((await local.resolve('yes')).locator, 'yes');
      await expectLater(local.resolve('off'), throwsStateError);
      expect(safeResourceText('see /private/clip.mp4'), '未知');
      expect(safeResourceText('magnet:?xt=secret'), '未知');
    },
  );

  testWidgets(
    'search is explicit, independent failures are safe and detail is not a download',
    (tester) async {
      final waiting = Completer<SearchPage<ReleaseCandidate>>();
      final good = _FakeSource('可用');
      final bad = _FakeSource('失效', fail: true);
      final slow = _FakeSource('慢', hold: waiting);
      var loads = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResourceBrowser(
              seriesId: '42',
              title: '测试番',
              episodeKey: _episode,
              bangumiItem: null,
              pluginsController: null,
              libraryRevision: 0,
              onOpenTab: (_) => fail('must not open a download task'),
              onLibraryChanged: () {},
              loadAssets: () async => [],
              readPreference: (_) async => null,
              loadTorrents: () async {
                loads++;
                return [good, bad, slow];
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loads, 0);
      await tester.tap(find.byTooltip('搜索资源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loads, 1);
      expect(good.pages, [null]);
      expect(bad.pages, [null]);
      expect(slow.pages, [null]);
      expect(find.text('测试番 · 第一条'), findsOneWidget);
      expect(find.textContaining('private.example'), findsNothing);
      waiting.complete(const SearchPage(items: []));
      await tester.pumpAndSettle();

      await tester.tap(find.text('测试番 · 第一条'));
      await tester.pumpAndSettle();
      expect(good.details, 1);
      expect(good.resolutions, 0);
      expect(find.text('资源详情'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(good.resolutions, 0);

      final next = find.text('下一页');
      await tester.ensureVisible(next);
      await tester.tap(next);
      await tester.pumpAndSettle();
      expect(good.pages, [null, '第二条']);
      expect(find.text('测试番 · 第二条'), findsOneWidget);
      expect(find.text('下一页'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
