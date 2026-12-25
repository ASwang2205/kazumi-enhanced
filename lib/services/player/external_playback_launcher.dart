import 'dart:io';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/player/external_player.dart';
import 'package:kazumi/enhanced/player/privacy.dart';

class ExternalPlaybackLauncher {
  final String Function() videoUrl;
  final String Function() referer;
  final bool Function()? isPrivateSource;

  ExternalPlaybackLauncher({
    required this.videoUrl,
    required this.referer,
    this.isPrivateSource,
  });

  Future<void> launch() async {
    final currentVideoUrl = videoUrl();
    if (isPrivateSource?.call() == true || isPrivateMediaUri(currentVideoUrl)) {
      KazumiDialog.showToast(message: '此媒体仅支持在应用内播放');
      return;
    }
    final currentReferer = referer();
    if ((Platform.isAndroid || Platform.isWindows) && currentReferer.isEmpty) {
      if (await ExternalPlayer.launchUrlWithMime(
        currentVideoUrl,
        'video/mp4',
      )) {
        KazumiDialog.showToast(message: '尝试唤起外部播放器');
      } else {
        KazumiDialog.showToast(message: '唤起外部播放器失败');
      }
    } else if (Platform.isMacOS || Platform.isIOS) {
      if (await ExternalPlayer.launchUrlWithReferer(
        currentVideoUrl,
        currentReferer,
      )) {
        KazumiDialog.showToast(message: '尝试唤起外部播放器');
      } else {
        KazumiDialog.showToast(message: '唤起外部播放器失败');
      }
    } else if (Platform.isLinux && currentReferer.isEmpty) {
      final result = await ExternalPlayer.launchLinuxDesktopPlayer(
        currentVideoUrl,
      );
      switch (result) {
        case LinuxExternalPlayerResult.launched:
          KazumiDialog.showToast(message: '尝试唤起外部播放器');
        case LinuxExternalPlayerResult.cancelled:
          break;
        case LinuxExternalPlayerResult.unavailable:
          KazumiDialog.showToast(message: '系统应用选择器不可用');
        case LinuxExternalPlayerResult.failed:
          KazumiDialog.showToast(message: '唤起外部播放器失败');
      }
    } else {
      if (currentReferer.isEmpty) {
        KazumiDialog.showToast(message: '暂不支持该设备');
      } else {
        KazumiDialog.showToast(message: '暂不支持该规则');
      }
    }
  }
}
