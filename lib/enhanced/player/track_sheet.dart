import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:kazumi/bean/dialog/adaptive_bottom_sheet.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';

Future<void> showMediaTracks(
  BuildContext context,
  Player player, {
  required bool Function() isCurrent,
  required bool privateMedia,
}) async {
  String label(
    String id,
    String? title,
    String? language,
    String kind,
    int index,
  ) {
    if (id == 'auto') return '$kind：自动';
    if (id == 'no') return '$kind：关闭';
    final name = privateMedia ? '' : title?.trim() ?? '';
    final lang = RegExp(r'^[A-Za-z-]{1,16}$').hasMatch(language ?? '')
        ? ' ($language)'
        : '';
    return '$kind ${index + 1}${name.isEmpty ? '' : ' · $name'}$lang';
  }

  Future<void> select(Future<void> Function() change) async {
    if (!isCurrent()) return;
    try {
      await change();
    } catch (_) {
      if (context.mounted) KazumiDialog.showToast(message: '切换轨道失败');
    }
  }

  await showAdaptiveBottomSheet<void>(
    context: context,
    builder: (context) => StreamBuilder<Tracks>(
      stream: player.stream.tracks,
      initialData: player.state.tracks,
      builder: (context, snapshot) {
        final tracks = snapshot.data;
        if (tracks == null) return const Center(child: Text('轨道尚未读取'));
        return StreamBuilder<Track>(
          stream: player.stream.track,
          initialData: player.state.track,
          builder: (context, selected) => ListView(
            shrinkWrap: true,
            children: [
              const ListTile(title: Text('音轨和字幕')),
              if (tracks.audio
                  .where((t) => t.id != 'auto' && t.id != 'no')
                  .isEmpty)
                const ListTile(title: Text('未检测到音轨')),
              for (final (i, track) in tracks.audio.indexed)
                ListTile(
                  leading: Icon(
                    selected.data?.audio.id == track.id
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                  ),
                  title: Text(
                    label(track.id, track.title, track.language, '音轨', i),
                  ),
                  onTap: () => select(() => player.setAudioTrack(track)),
                ),
              if (tracks.subtitle
                  .where((t) => t.id != 'auto' && t.id != 'no')
                  .isEmpty)
                const ListTile(title: Text('未检测到内嵌字幕')),
              for (final (i, track) in tracks.subtitle.indexed)
                ListTile(
                  leading: Icon(
                    selected.data?.subtitle.id == track.id
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                  ),
                  title: Text(
                    label(track.id, track.title, track.language, '字幕', i),
                  ),
                  onTap: () => select(() => player.setSubtitleTrack(track)),
                ),
            ],
          ),
        );
      },
    ),
  );
}
