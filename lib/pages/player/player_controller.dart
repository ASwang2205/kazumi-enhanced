import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:media_kit/media_kit.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/player/privacy.dart';
import 'package:kazumi/enhanced/player/progress.dart';
import 'package:kazumi/utils/async_serial_queue.dart';
import 'package:kazumi/services/player/external_playback_launcher.dart';
import 'package:kazumi/pages/player/controller/player_danmaku_controller.dart';
import 'package:kazumi/pages/player/controller/player_debug_controller.dart';
import 'package:kazumi/pages/player/controller/player_models.dart';
import 'package:kazumi/pages/player/controller/player_seek_controller.dart';
import 'package:kazumi/pages/player/controller/player_aspect_ratio.dart';
import 'package:kazumi/pages/player/controller/player_panel_controller.dart';
import 'package:kazumi/pages/player/controller/player_playback_controller.dart';
import 'package:kazumi/pages/player/controller/player_super_resolution.dart';
import 'package:kazumi/pages/player/controller/player_syncplay_controller.dart';
import 'package:kazumi/pages/player/controller/player_screenshot_controller.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/shaders/shader_asset_service.dart';
import 'package:kazumi/pages/download/download_controller.dart';
import 'package:kazumi/services/player/audio_controller.dart';
import 'package:kazumi/utils/async_session.dart';
import 'package:kazumi/utils/device.dart';

export 'package:kazumi/pages/player/controller/player_models.dart';

class PlayerController implements Disposable {
  PlayerController(
    this.shaderAssetService,
    DownloadController downloadController,
    this.audioController,
  ) {
    danmaku = PlayerDanmakuController(
      isLocalPlayback: () => isLocalPlayback,
      downloadController: downloadController,
    );
    syncplay.enhancedEpisodeKey = () => enhancedEpisodeKey;
    syncplay.activeMediaIdentity = () => _mediaSession;
    syncplay.enhancedSourceActive = () => enhancedSourceActive;
    syncplay.prepareEnhancedSource = switchEnhancedSource;
  }

  final ShaderAssetService shaderAssetService;
  final AudioController audioController;
  final AsyncSessionOwner _initializations = AsyncSessionOwner();
  Future<void>? _shutdownFuture;
  final PlayerPanelController panel = PlayerPanelController();
  final PlayerScreenshotController screenshots = PlayerScreenshotController();
  final PlayerDebugController debug = PlayerDebugController();

  late final PlayerDanmakuController danmaku;
  late final PlayerPlaybackController playback = PlayerPlaybackController(
    shaderAssetService: shaderAssetService,
    debug: debug,
    videoUrl: () => videoUrl,
    isLocalPlayback: () => isLocalPlayback,
  );
  late final PlayerSyncPlayController syncplay = PlayerSyncPlayController(
    bangumiId: () => bangumiId,
    currentEpisode: () => currentEpisode,
    currentRoad: () => currentRoad,
    playing: () => playback.playing,
    currentPosition: () => playback.currentPosition,
    playerPosition: () => playback.playerPosition,
    duration: () => playback.duration,
    readRoomPlayer: () => playback.mediaPlayer,
    refreshRoomPlayback: ({bool seeked = false}) {
      playback.syncPlaybackState();
      if (seeked) danmaku.canvasController.clear();
      if (playback.playing) {
        danmaku.canvasController.resume();
      } else {
        danmaku.canvasController.pause();
      }
    },
  );
  late final PlayerSeekController seeking = PlayerSeekController(
    playback: playback,
    danmaku: danmaku,
    pause: pause,
    play: play,
    onSeekCompleted: _onSeekCompleted,
  );
  late final ExternalPlaybackLauncher externalPlayback =
      ExternalPlaybackLauncher(
        videoUrl: () => videoUrl,
        referer: () => referer,
        isPrivateSource: () => isPrivateSource,
      );

  PlaybackSession? _mediaSession;
  PlaybackSource? _enhancedSource;
  PlaybackProgressKey? _progressKey;
  bool _validProgress = false;
  bool _roomProgressOnly = false;
  final _progressWrites = AsyncSerialQueue();
  final _playbackHistory = const EnhancedPlaybackHistory();
  DateTime? _lastProgressWrite;
  Future<bool> Function(PlaybackSource source, {bool Function()? isCurrent})?
  onSwitchEnhancedSource;

  EpisodeKey? enhancedEpisodeKey;
  bool get enhancedSourceActive => _enhancedSource != null;
  bool get isPrivateSource => isLocalPlayback || isPrivateMediaUri(videoUrl);
  bool get canWritePersonalHistory =>
      !enhancedSourceActive &&
      !_roomProgressOnly &&
      syncplay.watchProgressId == null &&
      _validProgress;
  bool get canSaveEnhanced => _enhancedSource?.save != null;

  Future<bool> switchEnhancedSource(
    PlaybackSource source, {
    bool Function()? isCurrent,
  }) async {
    final switchSource = onSwitchEnhancedSource;
    if (switchSource != null && !_initializations.isClosed) {
      return switchSource(source, isCurrent: isCurrent);
    }
    try {
      await source.release?.call();
    } catch (_) {}
    return false;
  }

  Future<bool> saveEnhanced() async {
    final save = _enhancedSource?.save;
    if (save == null) return false;
    try {
      await save();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Quarantine a room playback position until the page restores personal media.
  void prepareForPersonalRestore() {
    _roomProgressOnly = true;
  }

  Future<void> restorePersonalPosition(
    Duration position, {
    required bool wasPlaying,
  }) async {
    final player = playback.mediaPlayer;
    if (player == null || syncplay.watchProgressId != null) return;
    _roomProgressOnly = true;
    try {
      await player.seek(position);
      if (!playback.isCurrentPlayer(player) || syncplay.watchProgressId != null)
        return;
      if (wasPlaying) {
        await play(enableSync: false);
      } else {
        await pause(enableSync: false);
      }
      if (playback.isCurrentPlayer(player) &&
          syncplay.watchProgressId == null) {
        _roomProgressOnly = false;
      }
    } catch (_) {}
  }

  void recordProgress({bool force = false}) {
    final session = _mediaSession;
    final key = _progressKey;
    if (session == null || key == null || !_validProgress) return;
    final roomId = syncplay.watchProgressId;
    final position = playback.playerPosition;
    final duration = playback.playerDuration;
    session.update(
      session.sessionId,
      positionMs: position.inMilliseconds,
      speed: playback.playerSpeed,
      state: playback.playerBuffering
          ? PlaybackState.buffering
          : playback.playerPlaying
          ? PlaybackState.playing
          : PlaybackState.paused,
    );
    if ((!enhancedSourceActive && roomId == null) ||
        (_roomProgressOnly && roomId == null) ||
        duration <= Duration.zero)
      return;
    final completed = playback.playerCompleted && !playback.resumedNearEnd;
    final now = DateTime.now();
    final previous = _lastProgressWrite;
    if (!force &&
        !completed &&
        previous != null &&
        now.difference(previous) < const Duration(seconds: 5))
      return;
    _lastProgressWrite = now;
    final target = PlaybackProgressKey(
      key.mediaId,
      episodeKey: key.episodeKey,
      watchId: roomId,
    );
    unawaited(
      _progressWrites.run(
        () => _playbackHistory.save(
          target,
          position,
          duration,
          completed: completed,
        ),
      ),
    );
  }

  late int bangumiId;
  late int currentEpisode;
  late int currentDanmakuEpisodeNumber;
  late int currentRoad;
  late String referer;
  String? coverUrl;
  String videoUrl = '';
  String _bangumiName = '';
  String _episodeTitle = '';
  bool isLocalPlayback = false;
  Timer? hideVolumeUITimer;
  Timer? _volumeGestureSyncTimer;
  double? _pendingGestureVolume;

  bool muted = false;
  double _preMuteVolume = 100;

  Future<void> toggleMute() async {
    if (!muted && playback.volume > 0) {
      _preMuteVolume = playback.volume;
      muted = true;
      _persistMuteState();
      await setVolume(0);
    } else {
      muted = false;
      _persistMuteState();
      await setVolume(_preMuteVolume > 0 ? _preMuteVolume : 100);
    }
  }

  void _persistMuteState() {
    if (!isDesktop()) {
      return;
    }
    unawaited(GStorage.putSetting<bool>(SettingsKeys.playerMuted, muted));
  }

  /// 在音量被主动调高（手势 / 按键 / 滚轮）时退出静音状态。
  void _clearMuteIfNeeded(double value) {
    if (muted && value > 0) {
      muted = false;
      _persistMuteState();
    }
  }

  void setVolumeDuringGesture(double value) {
    _pendingGestureVolume = value.clamp(0.0, 100.0);
    playback.updateVolume(_pendingGestureVolume!);
    _volumeGestureSyncTimer?.cancel();
    _volumeGestureSyncTimer = Timer(const Duration(milliseconds: 80), () {
      final vol = _pendingGestureVolume;
      if (vol == null) {
        return;
      }
      unawaited(playback.syncVolumeToDevice(vol));
    });
  }

  Future<void> finishVolumeGesture() async {
    _volumeGestureSyncTimer?.cancel();
    _volumeGestureSyncTimer = null;
    final vol = _pendingGestureVolume;
    _pendingGestureVolume = null;
    if (vol != null) {
      playback.volume = vol;
    }
    playback.invalidatePreciseVolume();
    await playback.syncVolumeToDevice(vol);
    final resolved = vol ?? playback.volume;
    _clearMuteIfNeeded(resolved);
    _persistDesktopVolume(resolved);
  }

  void _persistDesktopVolume(double value) {
    if (!isDesktop()) {
      return;
    }
    if (muted) {
      return;
    }
    final clamped = value.clamp(0.0, 100.0);
    final stored = GStorage.getSetting(SettingsKeys.defaultVolume);
    if (stored.round() == clamped.round()) {
      return;
    }
    unawaited(GStorage.putSetting<double>(SettingsKeys.defaultVolume, clamped));
  }

  /// Describes [videoUrl], not the episode the page may still be resolving.
  String get mediaTitle {
    final episode = _episodeTitle.isNotEmpty
        ? _episodeTitle
        : '第 $currentEpisode 集';
    return _bangumiName.isEmpty ? episode : '$_bangumiName · $episode';
  }

  Future<bool> init(
    PlaybackInitParams params, {
    PlaybackSource? enhancedSource,
    EpisodeKey? episodeKey,
    bool roomPreparation = false,
    bool resumeEnhanced = true,
    bool? restorePlaying,
    Duration? exactStart,
    bool Function()? isCurrent,
    String? progressMediaId,
  }) async {
    Future<void> releaseUninstalled() async {
      try {
        await enhancedSource?.release?.call();
      } catch (_) {}
    }

    if (_initializations.isClosed || isCurrent?.call() == false) {
      await releaseUninstalled();
      return false;
    }
    final initialization = _initializations.begin();
    recordProgress(force: true);
    try {
      await _releasePlaybackResources();
    } catch (_) {}
    if (initialization.isStale || isCurrent?.call() == false) {
      await releaseUninstalled();
      return false;
    }

    final mediaSession = PlaybackSession();
    _mediaSession = mediaSession;
    final source =
        enhancedSource ??
        PlaybackSource(
          uri: params.videoUrl,
          title: params.episodeTitle,
          episodeKey: episodeKey,
          headers: params.httpHeaders,
          isLocal: params.isLocalPlayback,
          positionMs: params.offset * 1000,
        );
    await mediaSession.switchTo(source);
    if (initialization.isStale) return false;
    enhancedEpisodeKey = source.episodeKey;
    _enhancedSource = enhancedSource;
    final mediaId =
        progressMediaId ?? source.assetId ?? source.taskId ?? source.uri;
    _progressKey = PlaybackProgressKey(mediaId, episodeKey: source.episodeKey);
    _roomProgressOnly = roomPreparation || syncplay.watchProgressId != null;
    _lastProgressWrite = null;
    final watchKey = PlaybackProgressKey(
      mediaId,
      episodeKey: source.episodeKey,
      watchId: syncplay.watchProgressId,
    );
    var start = Duration(seconds: roomPreparation ? 0 : params.offset);
    if (exactStart != null && !roomPreparation) {
      start = exactStart;
    } else if (enhancedSource != null) {
      start = Duration(
        milliseconds: roomPreparation
            ? 0
            : resumeEnhanced
            ? await _playbackHistory.resume(
                watchKey,
                defaultPositionMs: source.positionMs,
              )
            : 0,
      );
    }
    if (initialization.isStale) return false;
    if (isCurrent?.call() == false) {
      await _releasePlaybackResources();
      return false;
    }

    videoUrl = params.videoUrl;
    _bangumiName = params.bangumiName ?? '';
    _episodeTitle = params.episodeTitle.trim();
    isLocalPlayback = params.isLocalPlayback;
    bangumiId = params.bangumiId;
    currentEpisode = params.episode;
    currentDanmakuEpisodeNumber = params.danmakuEpisodeNumber;
    currentRoad = params.currentRoad;
    referer = params.referer;

    KazumiLogger().i('PlayerController: initializing media playback');

    playback.resetForInit();
    debug.playerLogLevel = GStorage.getSetting(SettingsKeys.playerLogLevel);
    playback.playerSpeed = GStorage.getSetting(SettingsKeys.defaultPlaySpeed);
    panel.aspectRatioMode = PlayerAspectRatio.fromStorageValue(
      GStorage.getSetting(SettingsKeys.defaultAspectRatioType),
    );

    playback.buttonSkipTime = GStorage.getSetting(SettingsKeys.buttonSkipTime);
    playback.arrowKeySkipTime = GStorage.getSetting(
      SettingsKeys.arrowKeySkipTime,
    );
    final Player? player;
    try {
      player = await playback.createVideoController(
        params.httpHeaders,
        params.adBlockerEnabled,
        canInstall: () => initialization.isActive,
        offset: start.inSeconds,
        startPosition: start,
        privateMedia: isPrivateSource,
        forceStartPaused: roomPreparation,
        restorePlaying: restorePlaying,
        videoSourceFormat: params.videoSourceFormat,
      );
    } catch (e) {
      if (initialization.isStale) {
        return false;
      }
      playback.loading = false;
      if (!isPrivateSource) {
        KazumiLogger().e(
          'PlayerController: failed to initialize video',
          error: e,
        );
      }
      mediaSession.update(
        mediaSession.sessionId,
        state: PlaybackState.failed,
        error: '无法初始化播放器',
      );
      await _releasePlaybackResources();
      return false;
    }
    if (player == null || !_ownsInitialization(initialization, player)) {
      return false;
    }

    if (isDesktop()) {
      final freshStart = playback.volume == -1;
      if (freshStart) {
        muted = GStorage.getSetting(SettingsKeys.playerMuted);
        final remembered = GStorage.getSetting(SettingsKeys.defaultVolume);
        _preMuteVolume = remembered > 0 ? remembered : 100;
        playback.volume = muted ? 0 : remembered;
      }
      await setVolume(playback.volume);
      if (!_ownsInitialization(initialization, player)) {
        return false;
      }
    } else {
      await FlutterVolumeController.getVolume().then((value) {
        playback.volume = (value ?? 0.0) * 100;
      });
      if (!_ownsInitialization(initialization, player)) {
        return false;
      }

      await FlutterVolumeController.updateShowSystemUI(false);
      if (!_ownsInitialization(initialization, player)) {
        await FlutterVolumeController.updateShowSystemUI(true);
        return false;
      }

      FlutterVolumeController.addListener(
        (volume) {
          if (player == null || !_ownsInitialization(initialization, player)) {
            return;
          }
          if (panel.volumeSeeking) {
            return;
          }
          playback.applyExternalVolume(volume * 100);
          if (!Platform.isAndroid && !panel.volumeSeeking) {
            panel.showVolume = true;
            hideVolumeUITimer?.cancel();
            hideVolumeUITimer = Timer(const Duration(seconds: 1), () {
              panel.showVolume = false;
              hideVolumeUITimer = null;
            });
          }
        },
        category: AudioSessionCategory.playback,
        emitOnStart: false,
      );
      if (!_ownsInitialization(initialization, player)) {
        return false;
      }
    }
    await setPlaybackSpeed(playback.playerSpeed);
    if (!_ownsInitialization(initialization, player)) {
      return false;
    }
    if (enhancedSource != null || roomPreparation) {
      final ready = await playback.waitForPlayableMedia(
        player,
        isCurrent: isCurrent,
      );
      if (!_ownsInitialization(initialization, player)) return false;
      if (!ready) {
        mediaSession.update(
          mediaSession.sessionId,
          state: PlaybackState.failed,
          error: '等待视频资源超时或无法解码',
        );
        await _releasePlaybackResources();
        return false;
      }
      playback.syncPlaybackState();
    }
    if (isCurrent?.call() == false) {
      await _releasePlaybackResources();
      return false;
    }
    _validProgress = true;
    KazumiLogger().i('PlayerController: video initialized');
    playback.loading = false;

    coverUrl = params.coverUrl;

    if (!roomPreparation && syncplay.hasSession) {
      unawaited(setSyncPlayPlayingBangumi());
    }
    return true;
  }

  bool _ownsInitialization(AsyncSession initialization, Player player) {
    return initialization.isActive && playback.isCurrentPlayer(player);
  }

  Future<void> setShader(SuperResolutionMode mode, {Player? player}) async {
    await playback.setShader(mode, player: player);
  }

  Future<void> setPlaybackSpeed(double playerSpeed) async {
    await playback.setPlaybackSpeed(playerSpeed);
    try {
      updateDanmakuSpeed();
    } catch (_) {}
  }

  void updateDanmakuSpeed() {
    danmaku.updateDanmakuSpeed(playback.playerSpeed);
  }

  Future<void> setVolume(double value) async {
    await playback.setVolume(value);
    _clearMuteIfNeeded(value);
    _persistDesktopVolume(value);
  }

  void syncPlaybackState() {
    playback.syncPlaybackState();
  }

  Future<void> playOrPause() async {
    await playback.playOrPause(pause: pause, play: play);
  }

  Future<void> seek(Duration duration, {bool enableSync = true}) =>
      seeking.seekTo(duration, enableSync: enableSync);

  Future<void> seekBy(Duration offset, {bool enableSync = true}) =>
      seeking.seekBy(offset, enableSync: enableSync);

  Future<void> _onSeekCompleted(bool enableSync) async {
    if (enableSync && syncplay.hasSession) {
      setSyncPlayCurrentPosition();
      await requestSyncPlaySync(doSeek: true);
    }
    if (enableSync) recordProgress(force: true);
  }

  Future<void> pause({bool enableSync = true}) async {
    final player = playback.mediaPlayer;
    if (player == null) return;
    danmaku.canvasController.pause();
    try {
      await player.pause();
    } catch (_) {
      return;
    }
    if (!playback.isCurrentPlayer(player)) return;
    playback.playing = false;
    if (enableSync) syncplay.holdLocalPause();
    if (enableSync && syncplay.hasSession) {
      setSyncPlayCurrentPosition();
      await requestSyncPlaySync();
    }
    if (enableSync) recordProgress(force: true);
  }

  Future<void> play({bool enableSync = true}) async {
    final player = playback.mediaPlayer;
    if (player == null) return;
    danmaku.canvasController.resume();
    try {
      await player.play();
    } catch (_) {
      return;
    }
    if (!playback.isCurrentPlayer(player)) return;
    playback.playing = true;
    if (enableSync) syncplay.clearLocalPause();
    if (enableSync && syncplay.hasSession) {
      setSyncPlayCurrentPosition();
      await requestSyncPlaySync();
    }
  }

  @override
  void dispose() {
    beginShutdown();
  }

  /// Starts the idempotent player shutdown without blocking route navigation.
  ///
  /// Native media and audio-session cleanup may finish after the route is
  /// removed. Immediate ownership detachment happens synchronously before this
  /// method returns.
  void beginShutdown() {
    _initializations.close();
    if (_shutdownFuture != null) {
      return;
    }
    recordProgress(force: true);
    screenshots.dispose();
    final shutdown = _shutdownResources();
    _shutdownFuture = shutdown;
    unawaited(
      shutdown.catchError((Object error, StackTrace stackTrace) {
        KazumiLogger().e(
          'PlayerController: failed to dispose asynchronously',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  Future<void> _shutdownResources() async {
    await Future.wait([_releasePlaybackResources(), syncplay.dispose()]);
  }

  Future<void> _releasePlaybackResources() async {
    hideVolumeUITimer?.cancel();
    _volumeGestureSyncTimer?.cancel();
    FlutterVolumeController.removeListener();
    final session = _mediaSession;
    _mediaSession = null;
    _progressKey = null;
    _validProgress = false;
    try {
      await Future.wait([
        audioController.deactivate(),
        playback.stop(),
        _restoreSystemVolumeUi(),
      ]);
    } finally {
      await session?.close();
    }
  }

  Future<void> _restoreSystemVolumeUi() async {
    try {
      await FlutterVolumeController.updateShowSystemUI(true);
    } catch (error, stackTrace) {
      KazumiLogger().w(
        'PlayerController: failed to restore the system volume UI',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> stop() async {
    recordProgress(force: true);
    _initializations.cancel();
    await _releasePlaybackResources();
  }

  Future<Uint8List?> screenshotPng() => playback.screenshotPng();

  void setButtonForwardTime(int time) {
    playback.buttonSkipTime = time;
    GStorage.putSetting(SettingsKeys.buttonSkipTime, time);
  }

  void setArrowKeyForwardTime(int time) {
    playback.arrowKeySkipTime = time;
    GStorage.putSetting(SettingsKeys.arrowKeySkipTime, time);
  }

  Future<void> launchExternalPlayer() async {
    await externalPlayback.launch();
  }

  Future<void> createSyncPlayRoom(
    String room,
    String username,
    Future<void> Function(int episode, {int currentRoad, int offset})
    changeEpisode,
  ) async {
    await syncplay.createRoom(room, username, changeEpisode);
  }

  void setSyncPlayCurrentPosition({
    bool? forceSyncPlaying,
    double? forceSyncPosition,
  }) {
    syncplay.setCurrentPosition(
      forceSyncPlaying: forceSyncPlaying,
      forceSyncPosition: forceSyncPosition,
    );
  }

  Future<void> setSyncPlayPlayingBangumi({
    bool? forceSyncPlaying,
    double? forceSyncPosition,
  }) async {
    await syncplay.setPlayingBangumi(
      forceSyncPlaying: forceSyncPlaying,
      forceSyncPosition: forceSyncPosition,
    );
  }

  Future<void> requestSyncPlaySync({bool? doSeek}) async {
    await syncplay.requestSync(doSeek: doSeek);
  }

  Future<void> sendSyncPlayChatMessage(String message) async {
    await syncplay.sendChatMessage(message);
  }

  Future<void> exitSyncPlayRoom() async {
    await syncplay.exitRoom();
  }
}
