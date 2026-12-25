import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/plugins/plugins.dart';

/// Route arguments for '/video/'. Entry points hand playback context over
/// through the route instead of pre-filling a shared controller, which lets
/// its controllers live and die with the route.
sealed class VideoPlaybackArgs {
  const VideoPlaybackArgs({required this.bangumiItem});

  final BangumiItem bangumiItem;
}

class OnlineVideoPlaybackArgs extends VideoPlaybackArgs {
  const OnlineVideoPlaybackArgs({
    required super.bangumiItem,
    required this.plugin,
    required this.title,
    required this.src,
    required this.roads,
  });

  final Plugin plugin;
  final String title;
  final String src;
  final List<Road> roads;
}

class OfflineVideoPlaybackArgs extends VideoPlaybackArgs {
  const OfflineVideoPlaybackArgs({
    required super.bangumiItem,
    required this.pluginName,
    required this.episodeNumber,
    required this.road,
    required this.downloadedEpisodes,
  });

  final String pluginName;
  final int episodeNumber;
  final int road;
  final List<DownloadEpisode> downloadedEpisodes;
}

final class EnhancedVideoPlaybackArgs extends VideoPlaybackArgs {
  EnhancedVideoPlaybackArgs({
    required super.bangumiItem,
    required PlaybackSource source,
    this.hasBangumiMetadata = false,
  }) : _source = source;

  final bool hasBangumiMetadata;
  PlaybackSource? _source;

  PlaybackSource? claim() {
    final source = _source;
    _source = null;
    return source;
  }

  Future<void> releaseIfUnclaimed() async {
    try {
      await claim()?.release?.call();
    } catch (_) {}
  }
}
