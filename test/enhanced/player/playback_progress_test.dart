import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/player/privacy.dart';
import 'package:kazumi/enhanced/player/progress.dart';
import 'package:kazumi/enhanced/player/rule_episode_match.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';

void main() {
  const episode = EpisodeKey(seriesId: '530', episodeIndex: '4');
  test('only one unambiguous next main episode may autoplay', () {
    const next = EpisodeKey(seriesId: '530', episodeIndex: '5');
    const other = EpisodeKey(seriesId: '12', episodeIndex: '5');
    const sp = EpisodeKey(
      seriesId: '530',
      episodeType: 'SP',
      episodeIndex: '5',
    );
    const season = EpisodeKey(
      seriesId: '530',
      seasonIndex: 1,
      episodeIndex: '5',
    );
    const revised = EpisodeKey(
      seriesId: '530',
      editionHint: 'v2',
      episodeIndex: '5',
    );
    expect(
      uniqueNextAsset(episode, [episode, episode, other, sp, season, next]),
      6,
    );
    expect(uniqueNextAsset(episode, [episode, next, next]), isNull);
    expect(uniqueNextAsset(episode, [episode, revised]), isNull);
    expect(uniqueNextAsset(sp, [episode, next]), isNull);
    expect(uniqueNextAsset(null, [episode, next]), isNull);
  });
  const special = EpisodeKey(
    seriesId: '530',
    episodeIndex: '4',
    episodeType: 'special',
  );
  test(
    'source, episode version, and room visit are separate resume identities',
    () {
      const personal = PlaybackProgressKey('asset-1', episodeKey: episode);
      const shared = PlaybackProgressKey(
        'asset-1',
        episodeKey: episode,
        watchId: 'visit-1',
      );
      expect({
        personal.id,
        shared.id,
        const PlaybackProgressKey('asset-2', episodeKey: episode).id,
        const PlaybackProgressKey('asset-1', episodeKey: special).id,
        const PlaybackProgressKey(
          'asset-1',
          episodeKey: episode,
          watchId: 'visit-2',
        ).id,
      }, hasLength(5));
      expect(personal.resumePosition({'positionMs': 12901}), 12901);
      expect(
        personal.resumePosition({'positionMs': 12901, 'completed': true}),
        0,
      );
      expect(personal.resumePosition(null, defaultPositionMs: 555), 555);
      expect(
        shared.resumePosition({'positionMs': 12901}, defaultPositionMs: 555),
        0,
      );
    },
  );

  test(
    'route releases abandoned source exactly once, never releases claimed source',
    () async {
      final item = BangumiItem.fromJson({
        'id': 0,
        'name': 'Local media',
        'images': <String, String>{},
        'rating': <String, Object?>{},
      });
      var releases = 0;
      final source = PlaybackSource(
        uri: 'content://provider/opaque',
        title: 'Local media',
        release: () async {
          releases++;
        },
      );
      final abandoned = EnhancedVideoPlaybackArgs(
        bangumiItem: item,
        source: source,
      );
      await abandoned.releaseIfUnclaimed();
      await abandoned.releaseIfUnclaimed();
      expect(releases, 1);
      final ticket = EnhancedVideoPlaybackArgs(
        bangumiItem: item,
        source: source,
      );
      expect(ticket.claim(), same(source));
      expect(ticket.claim(), isNull);
      await ticket.releaseIfUnclaimed();
      expect(releases, 1);
    },
  );

  test(
    'only an exact, unique, seasonless main episode matches a rule road',
    () {
      const main = EpisodeKey(seriesId: '530', episodeIndex: '12');
      expect(exactRuleEpisodeIndex(main, ['第12.5集', '第 12 話', '第13集']), 1);
      expect(exactRuleEpisodeIndex(main, ['12.5', '第012集', '第十二集']), isNull);
      expect(exactRuleEpisodeIndex(main, ['12', '第12集']), isNull);
      for (final key in [
        const EpisodeKey(seriesId: '530', episodeIndex: '00'),
        const EpisodeKey(seriesId: '530', episodeIndex: '12.5'),
        const EpisodeKey(seriesId: '530', episodeIndex: '12', seasonIndex: 1),
        const EpisodeKey(
          seriesId: '530',
          episodeIndex: '12',
          episodeType: 'special',
        ),
      ]) {
        expect(exactRuleEpisodeIndex(key, ['00', '12.5', '第12集']), isNull);
      }
    },
  );

  test(
    'file and local streaming transports cannot be shared with external players',
    () {
      for (final private in <String>[
        'content://provider/item',
        'file:///tmp/episode',
        'C:/video.mp4',
        'http://127.0.0.1:49211/lease-token',
        'http://[::1]:49211/lease-token',
        'http://localhost.:49211/lease-token',
        'magnet:?xt=urn:btih:0',
      ]) {
        expect(isPrivateMediaUri(private), true);
      }
      expect(isPrivateMediaUri('https://example.com/episode.m3u8'), false);
    },
  );
}
