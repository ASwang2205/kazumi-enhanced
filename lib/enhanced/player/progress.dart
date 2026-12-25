import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:kazumi/enhanced/core.dart';

/// A stable local resume key. Never persist a path or a lease token here.
final class PlaybackProgressKey {
  const PlaybackProgressKey(this.mediaId, {this.episodeKey, this.watchId});

  final String mediaId;
  final EpisodeKey? episodeKey;
  final String? watchId;
  bool get isPersonal => watchId == null;

  String get id => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            watchId == null ? 'personal' : 'watch',
            watchId,
            mediaId,
            episodeKey?.id,
          ]),
        ),
      )
      .toString();

  int resumePosition(Map<String, dynamic>? row, {int defaultPositionMs = 0}) {
    if (!isPersonal || row?['completed'] == true) return 0;
    final value = row?['positionMs'];
    return value is int && value >= 0 ? value : defaultPositionMs;
  }
}

final class EnhancedPlaybackHistory {
  const EnhancedPlaybackHistory();
  static const _table = 'PlaybackHistory';

  Future<int> resume(
    PlaybackProgressKey key, {
    int defaultPositionMs = 0,
  }) async {
    if (!key.isPersonal) return 0;
    try {
      return key.resumePosition(
        await EnhancedStore.instance.get(_table, key.id),
        defaultPositionMs: defaultPositionMs,
      );
    } catch (_) {
      return defaultPositionMs;
    }
  }

  Future<void> save(
    PlaybackProgressKey key,
    Duration position,
    Duration duration, {
    bool completed = false,
  }) async {
    if (duration <= Duration.zero || position < Duration.zero) return;
    try {
      await EnhancedStore.instance.put(_table, key.id, {
        'positionMs': position.inMilliseconds.clamp(0, duration.inMilliseconds),
        'durationMs': duration.inMilliseconds,
        'completed': completed,
        'scope': key.isPersonal ? 'personal' : 'watch',
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (_) {
      // A history failure must never interrupt playback.
    }
  }
}
