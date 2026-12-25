import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';

const zero = EpisodeKey(seriesId: "42", episodeIndex: "0");
const pilot = EpisodeKey(seriesId: "42", episodeIndex: "00");
const extra = EpisodeKey(
  seriesId: "42",
  episodeIndex: "12.5",
  episodeType: "sp",
  seasonIndex: 2,
);

void main() {
  test('release title normalization preserves s and collapses whitespace', () {
    expect(normalizeReleaseTitle('  ＳＳＳ　Series\t  00 '), 'sss series 00');
    expect(normalizeReleaseTitle('East'), isNot(normalizeReleaseTitle('Ea t')));
  });
  test('canonical episode IDs never flatten special labels or drop scope', () {
    expect(zero.sameEpisode(pilot), isFalse);
    expect(zero.id, isNot(pilot.id));
    expect(EpisodeKey.fromJson(extra.toJson()), extra);
    expect(EpisodeKey.fromJson(extra.toJson()).id, extra.id);
    const ova = EpisodeKey(
      seriesId: "42",
      episodeIndex: "12.5",
      episodeType: "ova",
      seasonIndex: 2,
    );
    expect(extra.sameEpisode(ova), isFalse);
  });
  test(
    'match grades require appropriate independence and cannot silently switch',
    () {
      const resolver = EpisodeResolver();
      final hash = List.filled(64, "a").join();
      final asset = Asset(
        id: "a",
        title: "Sample",
        uri: "opaque-a",
        episodeKey: extra,
        durationMs: 80000,
        sha256: hash,
        mediaFingerprint: "verified-frame-fingerprint",
      );
      final alternate = asset.copyWith(
        id: "b",
        uri: "opaque-b",
        title: "Other",
      );
      final identical = resolver.match(asset, alternate);
      expect(identical.level, MatchLevel.identical);
      expect(identical.canAutoPrepare(), isTrue);
      expect(
        resolver.match(asset, alternate.copyWith(episodeKey: pilot)).level,
        MatchLevel.different,
      );
      final high = resolver.match(asset, alternate.copyWith(sha256: null));
      expect(high.level, MatchLevel.highConfidence);
      expect(high.canAutoPrepare(), isFalse);
      expect(high.canAutoPrepare(allowHighConfidence: true), isTrue);
      final unverified = alternate.copyWith(
        sha256: null,
        mediaFingerprint: null,
      );
      expect(resolver.match(asset, unverified).level, MatchLevel.possible);
      expect(
        resolver.match(asset, unverified.copyWith(durationMs: 45000)).level,
        MatchLevel.different,
      );
      expect(
        resolver.match(asset, unverified.copyWith(durationMs: null)).level,
        MatchLevel.unknown,
      );
      expect(Asset.fromJson(asset.toJson()).episodeKey, extra);
    },
  );
  test('ranking never treats an unknown source episode as confirmed', () {
    const unmatched = ReleaseCandidate(
      sourceId: "b",
      sourceName: "B",
      candidateId: "2",
      title: "42 ep 00",
      metadataConfidence: 1,
    );
    const known = ReleaseCandidate(
      sourceId: "a",
      sourceName: "A",
      candidateId: "1",
      title: "42 ep 00",
      episodeKey: pilot,
    );
    final ranked = const EpisodeResolver().rank([
      unmatched,
      known,
    ], episodeKey: pilot);
    expect(ranked.first.candidate, known);
    expect(ranked.last.candidate.episodeKey, isNull);
  });
  test(
    'switch invalidates late events before awaiting release and close is reusable',
    () async {
      final owner = PlaybackSession();
      final drain = Completer<void>();
      var firstReleased = 0;
      var secondReleased = 0;
      final first = await owner.switchTo(
        PlaybackSource(
          uri: "a",
          title: "A",
          release: () async {
            firstReleased++;
            await drain.future;
          },
        ),
      );
      final cancelled = owner.cancelled;
      final future = owner.switchTo(
        PlaybackSource(
          uri: "b",
          title: "B",
          release: () async {
            secondReleased++;
          },
        ),
      );
      expect(owner.source?.title, "B");
      expect(owner.update(first, state: PlaybackState.playing), isFalse);
      await cancelled;
      await owner.close();
      expect(secondReleased, 1);
      drain.complete();
      expect(owner.isCurrent(await future), isFalse);
      expect(firstReleased, 1);
      expect(owner.state, PlaybackState.closed);
      final third = await owner.switchTo(
        const PlaybackSource(uri: "c", title: "C", positionMs: 1234),
      );
      expect(owner.isCurrent(third), isTrue);
      expect(owner.positionMs, 1234);
      await owner.close();
    },
  );
}
