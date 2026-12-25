import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';

/// Transfers the prepared source to the same route as Kazumi's rule player.
Future<void> playEnhanced(
  BuildContext context,
  PlaybackSource source, {
  BangumiItem? bangumiItem,
}) async {
  final ticket = EnhancedVideoPlaybackArgs(
    source: source,
    hasBangumiMetadata: bangumiItem != null && bangumiItem.id > 0,
    bangumiItem:
        bangumiItem ??
        BangumiItem.fromJson({
          'id': int.tryParse(source.episodeKey?.seriesId ?? '') ?? 0,
          'name': source.title,
          'images': <String, String>{},
          'rating': <String, dynamic>{},
        }),
  );
  try {
    if (context.mounted) {
      await context.pushNamed('/video/', arguments: ticket);
    }
  } catch (_) {
    if (context.mounted) KazumiDialog.showToast(message: '无法打开播放器');
  } finally {
    await ticket.releaseIfUnclaimed();
  }
}
