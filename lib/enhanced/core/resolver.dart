import 'models.dart';
import 'search.dart';
import 'store.dart';

enum MatchLevel { identical, highConfidence, possible, different, unknown }

class EpisodeMatch {
  const EpisodeMatch(this.level, this.reason);
  final MatchLevel level;
  final String reason;
  bool canAutoPrepare({bool allowHighConfidence = false}) =>
      level == MatchLevel.identical ||
      (allowHighConfidence && level == MatchLevel.highConfidence);
}

class RankedCandidate {
  const RankedCandidate(this.candidate, this.score, this.reason);
  final ReleaseCandidate candidate;
  final double score;
  final String reason;
}

class EpisodeResolver {
  const EpisodeResolver();

  /// A work or a release name is never enough to infer a source episode.
  Future<EpisodeKey?> mappedEpisode(
    String sourceId,
    String sourceItemId,
    String sourceLabel, {
    EnhancedStore? store,
  }) async {
    final row = await (store ?? EnhancedStore.instance).get(
      'EpisodeMapping',
      EpisodeMapping.keyFor(sourceId, sourceItemId, sourceLabel),
    );
    if (row == null) return null;
    final mapping = EpisodeMapping.fromJson(row);
    return mapping.confirmed ? mapping.episodeKey : null;
  }

  Future<void> confirmMapping(
    EpisodeMapping mapping, {
    EnhancedStore? store,
  }) async {
    final db = store ?? EnhancedStore.instance;
    final confirmed = EpisodeMapping(
      sourceId: mapping.sourceId,
      sourceItemId: mapping.sourceItemId,
      sourceLabel: mapping.sourceLabel,
      episodeKey: mapping.episodeKey,
      confirmed: true,
    );
    await db.transaction((tx) async {
      await tx.put(
        'Episode',
        confirmed.episodeKey.id,
        confirmed.episodeKey.toJson(),
      );
      await tx.put('EpisodeMapping', confirmed.id, confirmed.toJson());
    });
  }

  EpisodeMatch match(Asset reference, Asset candidate) {
    final a = reference.episodeKey;
    final b = candidate.episodeKey;
    if (a != null && b != null && !a.sameEpisode(b)) {
      return const EpisodeMatch(MatchLevel.different, '规范作品、季度或集数不同');
    }
    final hashA = reference.sha256?.toLowerCase();
    final hashB = candidate.sha256?.toLowerCase();
    if (hashA != null &&
        hashA == hashB &&
        RegExp(r'^[a-f0-9]{64}$').hasMatch(hashA)) {
      return const EpisodeMatch(MatchLevel.identical, '完整文件 SHA-256 一致');
    }
    final aMs = reference.durationMs;
    final bMs = candidate.durationMs;
    final durationDelta = aMs != null && bMs != null && aMs > 0 && bMs > 0
        ? (aMs - bMs).abs()
        : null;
    if ((durationDelta != null && durationDelta > 3000) ||
        (a?.editionHint != null &&
            b?.editionHint != null &&
            a!.editionHint != b!.editionHint)) {
      return const EpisodeMatch(MatchLevel.different, '已知片长或版本标签不同，请确认版本或偏移');
    }
    final fingerprint = reference.mediaFingerprint;
    if (fingerprint != null &&
        fingerprint.isNotEmpty &&
        fingerprint == candidate.mediaFingerprint) {
      return const EpisodeMatch(MatchLevel.highConfidence, '独立媒体版本指纹一致');
    }
    final title = normalizeReleaseTitle(reference.title);
    if ((durationDelta != null && durationDelta <= 3000) ||
        (title.isNotEmpty && title == normalizeReleaseTitle(candidate.title))) {
      return const EpisodeMatch(MatchLevel.possible, '文件名或时长接近，不能证明为同版本');
    }
    return const EpisodeMatch(MatchLevel.unknown, '没有足够的文件或媒体版本证据');
  }

  List<RankedCandidate> rank(
    Iterable<ReleaseCandidate> candidates, {
    EpisodeKey? episodeKey,
  }) {
    final ranked = candidates.map((candidate) {
      final actual = candidate.episodeKey;
      final confidence = candidate.metadataConfidence.isFinite
          ? candidate.metadataConfidence.clamp(0.0, 1.0).toDouble()
          : 0.0;
      if (episodeKey != null && actual != null) {
        if (episodeKey == actual) {
          return RankedCandidate(
            candidate,
            300 + confidence,
            '规范集及已知版本标签匹配，仍需确认来源',
          );
        }
        if (episodeKey.sameEpisode(actual)) {
          return RankedCandidate(candidate, 200 + confidence, '规范集匹配，版本未验证');
        }
        return RankedCandidate(candidate, confidence, '已知规范集不同');
      }
      return RankedCandidate(candidate, 100 + confidence, '集号或版本未确认');
    }).toList();
    return ranked..sort((a, b) {
      final score = b.score.compareTo(a.score);
      if (score != 0) return score;
      final source = a.candidate.sourceId.compareTo(b.candidate.sourceId);
      if (source != 0) return source;
      return a.candidate.candidateId.compareTo(b.candidate.candidateId);
    });
  }
}

String normalizeReleaseTitle(String title) {
  final narrow = String.fromCharCodes(
    title.runes.map(
      (value) => value == 0x3000
          ? 0x20
          : value >= 0xff01 && value <= 0xff5e
          ? value - 0xfee0
          : value,
    ),
  );
  return narrow.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
}
