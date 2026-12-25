import 'dart:async';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/player/rule_episode_match.dart';
import 'package:kazumi/enhanced/library/library.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/pages/history/history_controller.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/repositories/download_repository.dart';
import 'package:kazumi/services/download/download_manager.dart';
import 'package:kazumi/services/video_source/services.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:mobx/mobx.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/modules/bangumi/episode_item.dart';
import 'package:kazumi/modules/comments/comment_item.dart';
import 'package:kazumi/modules/comments/comment_response.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/episode_url.dart';
import 'package:kazumi/utils/http_headers.dart';
import 'package:kazumi/utils/media.dart';
import 'package:kazumi/utils/async_session.dart';
import 'package:kazumi/services/platform/display_mode_service.dart';
import 'package:kazumi/pages/video/video_fullscreen_controller.dart';

part 'video_controller.g.dart';

class VideoPageController = _VideoPageController with _$VideoPageController;

class VideoEpisodeSelection {
  const VideoEpisodeSelection({required this.episode, required this.road});

  final int episode;
  final int road;

  @override
  bool operator ==(Object other) {
    return other is VideoEpisodeSelection &&
        other.episode == episode &&
        other.road == road;
  }

  @override
  int get hashCode => Object.hash(episode, road);

  @override
  String toString() {
    return 'VideoEpisodeSelection(episode: $episode, road: $road)';
  }
}

abstract class _VideoPageController with Store implements Disposable {
  _VideoPageController(
    this.historyController,
    this.downloadRepository,
    this.downloadManager,
  );

  late BangumiItem bangumiItem;
  bool _hasBangumiMetadata = false;
  BangumiItem? get resourceBangumiItem =>
      _hasBangumiMetadata &&
          (!_enhancedMode || _activeSeries == '${bangumiItem.id}')
      ? bangumiItem
      : null;
  String? _activeSeries;
  int? get enhancedNextEpisode => uniqueNextAsset(
    _displayedSource?.episodeKey,
    _enhancedEntries.map((e) => e.key).toList(),
  );
  EpisodeInfo episodeInfo = EpisodeInfo.fromTemplate();

  @observable
  var episodeCommentsList = ObservableList<EpisodeCommentItem>();

  // Resolution state machine: [_beginEpisodeSwitch] enters the loading state;
  // [_finishLoading] and [_failLoading] are the only terminal transitions.
  // [_errorMessage] is non-null only in the failed state.
  @readonly
  bool _loading = true;

  @readonly
  String? _errorMessage;

  @observable
  VideoEpisodeSelection selectedEpisode = const VideoEpisodeSelection(
    episode: 1,
    road: 0,
  );

  @observable
  VideoEpisodeSelection? playingEpisode;

  @observable
  int commentsEpisode = 1;

  @action
  void resetEpisodeState({int episode = 1, int road = 0}) {
    final selection = VideoEpisodeSelection(episode: episode, road: road);
    selectedEpisode = selection;
    playingEpisode = null;
    commentsEpisode = commentEpisodeForSelection(selection);
  }

  VideoEpisodeSelection get playbackEpisode =>
      playingEpisode ?? selectedEpisode;

  final fullscreen = VideoFullscreenController(
    applyFullscreen: DisplayModeService.applyVideoFullscreen,
  );

  bool get isFullscreen => fullscreen.isFullscreen;

  @observable
  bool isCommentsAscending = false;

  // Playback, automatic danmaku loading, and comment loading have separate
  // owners. Manual danmaku selection can cancel auto danmaku without touching
  // playback; comment refreshes never cancel playback.
  final AsyncSessionOwner _playbackSessions = AsyncSessionOwner();
  final AsyncSessionOwner _danmakuSessions = AsyncSessionOwner();
  final AsyncSessionOwner _commentSessions = AsyncSessionOwner();

  @observable
  bool isPip = false;

  @observable
  int historyOffset = 0;

  @observable
  bool isOfflineMode = false;

  PlaybackHistoryIdentity? _playbackHistoryIdentity;
  bool _enhancedMode = false;
  bool get isEnhancedMode => _enhancedMode;
  PlaybackSource? _routeSource;
  PlaybackSource? _displayedSource;
  final _enhancedEntries = <_EnhancedEntry>[];
  _PersonalPlayback? _personalPlayback;
  List<Road>? _originalRoads;
  bool _originalOffline = false;
  String? _originalTitle;
  final Map<int, DownloadEpisode> _offlineEpisodesByNumber = {};
  final Map<int, int> _offlineDisplayRoadToOriginalRoad = {};
  final Map<int, int> _offlineOriginalRoadToDisplayRoad = {};

  /// Title reported by the video source; may differ from [bangumiItem]'s.
  String title = '';

  String src = '';

  @observable
  var roadList = ObservableList<Road>();

  late Plugin currentPlugin;

  String _offlinePluginName = '';

  final HistoryController historyController;
  final IDownloadRepository downloadRepository;
  final IDownloadManager downloadManager;

  WebViewVideoSourceService? _videoSourceService;

  final StreamController<String> _logStreamController =
      StreamController<String>.broadcast();

  Stream<String> get logStream => _logStreamController.stream;

  StreamSubscription<String>? _logSubscription;

  /// Applies the route arguments exactly once, from [VideoPage.initState].
  @action
  void applyPlaybackArgs(VideoPlaybackArgs args) {
    switch (args) {
      case OnlineVideoPlaybackArgs():
        bangumiItem = args.bangumiItem;
        _hasBangumiMetadata = bangumiItem.id > 0;
        currentPlugin = args.plugin;
        title = args.title;
        src = args.src;
        roadList.clear();
        roadList.addAll(args.roads);
      case EnhancedVideoPlaybackArgs():
        bangumiItem = args.bangumiItem;
        _hasBangumiMetadata = args.hasBangumiMetadata;
        final source = args.claim();
        if (source == null) {
          _failLoading('本地播放会话已结束');
          return;
        }
        _routeSource = source;
        _setEnhancedEntries(source, const []);
      case OfflineVideoPlaybackArgs():
        _initForOfflinePlayback(
          bangumiItem: args.bangumiItem,
          pluginName: args.pluginName,
          episodeNumber: args.episodeNumber,
          road: args.road,
          downloadedEpisodes: args.downloadedEpisodes,
        );
        _hasBangumiMetadata = bangumiItem.id > 0;
    }
  }

  @action
  void _initForOfflinePlayback({
    required BangumiItem bangumiItem,
    required String pluginName,
    required int episodeNumber,
    required int road,
    required List<DownloadEpisode> downloadedEpisodes,
  }) {
    this.bangumiItem = bangumiItem;
    _offlinePluginName = pluginName;
    title = bangumiItem.nameCn.isNotEmpty
        ? bangumiItem.nameCn
        : bangumiItem.name;
    isOfflineMode = true;
    _loading = false;

    _buildOfflineRoadList(downloadedEpisodes);

    final target = _findOfflineEpisodeByNumber(
      episodeNumber,
      preferredOriginalRoad: road,
    );
    final selected = VideoEpisodeSelection(
      episode: target?.listIndex ?? 1,
      road: target?.roadIndex ?? 0,
    );
    selectedEpisode = selected;
    playingEpisode = null;
    commentsEpisode = commentEpisodeForSelection(selected);
    final resolvedEpisode = _resolveOfflineEpisode(
      selected.episode,
      road: selected.road,
    );
    if (resolvedEpisode != null) {
      _setOfflineHistoryIdentity(resolvedEpisode);
    } else {
      _playbackHistoryIdentity = null;
    }
    KazumiLogger().i(
      'VideoPageController: initialized for offline playback, episode $episodeNumber (position: ${selected.episode})',
    );
  }

  void _buildOfflineRoadList(List<DownloadEpisode> episodes) {
    final snapshot = buildOfflineRoadListSnapshot(episodes);
    roadList.clear();
    roadList.addAll(snapshot.roads);
    _offlineEpisodesByNumber.clear();
    _offlineEpisodesByNumber.addAll(snapshot.episodesByNumber);
    _offlineDisplayRoadToOriginalRoad.clear();
    _offlineDisplayRoadToOriginalRoad.addAll(
      snapshot.displayRoadToOriginalRoad,
    );
    _offlineOriginalRoadToDisplayRoad.clear();
    _offlineOriginalRoadToDisplayRoad.addAll(
      snapshot.originalRoadToDisplayRoad,
    );
  }

  String get offlinePluginName => _offlinePluginName;

  PlaybackHistoryIdentity? get currentHistoryIdentity =>
      _playbackHistoryIdentity;

  ({int listIndex, int roadIndex})? _findOfflineEpisodeByNumber(
    int episodeNumber, {
    required int preferredOriginalRoad,
  }) {
    if (episodeNumber <= 0 || roadList.isEmpty) {
      return null;
    }
    final preferredDisplayRoad =
        _offlineOriginalRoadToDisplayRoad[preferredOriginalRoad];
    final roadIndices = <int>[
      if (preferredDisplayRoad != null) preferredDisplayRoad,
      for (var i = 0; i < roadList.length; i++)
        if (i != preferredDisplayRoad) i,
    ];
    for (final roadIndex in roadIndices) {
      final match = _findOfflineEpisodeInDisplayRoad(episodeNumber, roadIndex);
      if (match != null) {
        return match;
      }
    }
    return null;
  }

  ({int listIndex, int roadIndex})? _findOfflineEpisodeInDisplayRoad(
    int episodeNumber,
    int roadIndex,
  ) {
    if (roadIndex < 0 || roadIndex >= roadList.length) {
      return null;
    }
    final index = roadList[roadIndex].data.indexOf(episodeNumber.toString());
    if (index < 0) {
      return null;
    }
    return (listIndex: index + 1, roadIndex: roadIndex);
  }

  int getHistoryOffsetFor(PlaybackHistoryIdentity identity) {
    final playResume = GStorage.getSetting(SettingsKeys.playResume);
    if (playResume != true) {
      return 0;
    }
    return historyController
            .findProgress(
              identity.bangumiItem,
              identity.pluginName,
              identity.episodeNumber,
              entryKind: identity.entryKind,
            )
            ?.progress
            .inSeconds ??
        0;
  }

  void _setOnlineHistoryIdentity(EpisodeRef episode) {
    _playbackHistoryIdentity = PlaybackHistoryIdentity.online(
      bangumiItem: bangumiItem,
      pluginName: currentPlugin.name,
      episodeNumber: episode.historyEpisodeNumber,
      episodeTitle: episode.displayTitle,
      road: episode.originalRoadIndex,
      onlineBangumiSrc: src,
      episodePageUrl: episode.pageUrl,
    );
  }

  void _setOfflineHistoryIdentity(EpisodeRef episode) {
    _playbackHistoryIdentity = PlaybackHistoryIdentity.offline(
      bangumiItem: bangumiItem,
      pluginName: _offlinePluginName,
      episodeNumber: episode.historyEpisodeNumber,
      episodeTitle: episode.displayTitle,
      road: episode.originalRoadIndex,
      episodePageUrl: episode.pageUrl,
    );
  }

  EpisodeRef? _resolveOnlineEpisode(int episode, {int? road}) {
    final targetRoad = road ?? selectedEpisode.road;
    if (roadList.isEmpty || targetRoad < 0 || targetRoad >= roadList.length) {
      return null;
    }
    final roadData = roadList[targetRoad];
    final index = episode - 1;
    if (index < 0 ||
        index >= roadData.data.length ||
        index >= roadData.identifier.length) {
      return null;
    }
    final displayTitle = roadData.identifier[index];
    return EpisodeRef.online(
      listIndex: episode,
      roadIndex: targetRoad,
      displayTitle: displayTitle,
      pageUrl: roadData.data[index],
    );
  }

  EpisodeRef? _resolveOfflineEpisode(int episode, {int? road}) {
    final targetRoad = road ?? selectedEpisode.road;
    if (roadList.isEmpty || targetRoad < 0 || targetRoad >= roadList.length) {
      return null;
    }
    final roadData = roadList[targetRoad];
    final index = episode - 1;
    if (index < 0 ||
        index >= roadData.data.length ||
        index >= roadData.identifier.length) {
      return null;
    }
    final episodeNumber = int.tryParse(roadData.data[index]);
    if (episodeNumber == null) {
      return null;
    }
    final downloadEpisode = _offlineEpisodesByNumber[episodeNumber];
    final titleFromRoad = roadData.identifier[index];
    final episodeTitle = downloadEpisode?.episodeName.isNotEmpty == true
        ? downloadEpisode!.episodeName
        : (titleFromRoad.isNotEmpty ? titleFromRoad : '第$episodeNumber集');
    return EpisodeRef.offline(
      listIndex: episode,
      roadIndex: targetRoad,
      displayTitle: episodeTitle,
      pageUrl: downloadEpisode?.episodePageUrl ?? '',
      episodeNumber: episodeNumber,
      originalRoadIndex:
          downloadEpisode?.road ??
          _offlineDisplayRoadToOriginalRoad[targetRoad] ??
          targetRoad,
    );
  }

  EpisodeRef? resolveEpisode(VideoEpisodeSelection selection) {
    if (_enhancedMode) {
      final index = selection.episode - 1;
      if (selection.road != 0 || index < 0 || index >= _enhancedEntries.length)
        return null;
      final entry = _enhancedEntries[index];
      final number = _displayEpisodeNumber(entry.key);
      return EpisodeRef(
        listIndex: selection.episode,
        roadIndex: 0,
        displayTitle: entry.title,
        pageUrl: '',
        sortNumber: number,
        historyEpisodeNumber: selection.episode,
        danmakuEpisodeNumber: number ?? 0,
        originalRoadIndex: 0,
      );
    }
    return isOfflineMode
        ? _resolveOfflineEpisode(selection.episode, road: selection.road)
        : _resolveOnlineEpisode(selection.episode, road: selection.road);
  }

  int commentEpisodeForSelection(VideoEpisodeSelection selection) {
    final resolvedEpisode = resolveEpisode(selection);
    return resolvedEpisode?.danmakuEpisodeNumber ?? selection.episode;
  }

  /// Resets pre-switch state as a single transaction so observers see one
  /// notification instead of one per field.
  @action
  void _beginEpisodeSwitch(VideoEpisodeSelection selection) {
    final targetCommentsEpisode = commentEpisodeForSelection(selection);
    selectedEpisode = selection;
    playingEpisode = null;
    // The comments sheet only re-queries when [commentsEpisode] changes, so
    // resetting comment state here without changing it would blank the sheet
    // permanently.
    if (targetCommentsEpisode != commentsEpisode) {
      commentsEpisode = targetCommentsEpisode;
      _resetEpisodeComments();
    }
    _loading = true;
    _errorMessage = null;
  }

  @action
  void _applyResolvedSelection(EpisodeRef resolvedEpisode) {
    selectedEpisode = VideoEpisodeSelection(
      episode: resolvedEpisode.listIndex,
      road: resolvedEpisode.roadIndex,
    );
    commentsEpisode = commentEpisodeForSelection(selectedEpisode);
  }

  @action
  void _finishLoading() {
    _loading = false;
  }

  @action
  void _failLoading(String message) {
    _loading = false;
    _errorMessage = message;
  }

  Future<void> changeEpisode(
    int episode, {
    int currentRoad = 0,
    int offset = 0,
    bool exactOffset = false,
    bool? restorePlaying,
    bool Function()? isCurrent,
    required PlayerController playerController,
  }) async {
    if (_enhancedMode) {
      await _changeEnhancedEpisode(episode, playerController: playerController);
      return;
    }
    if (_playbackSessions.isClosed || isCurrent?.call() == false) return;
    final session = _playbackSessions.begin();
    final selection = VideoEpisodeSelection(
      episode: episode,
      road: currentRoad,
    );
    _beginEpisodeSwitch(selection);
    _danmakuSessions.cancel();
    playerController.danmaku.finishDanmakuLoad();
    _videoSourceService?.cancel();

    await playerController.stop();
    if (session.isStale) {
      return;
    }

    if (isOfflineMode) {
      await _changeOfflineEpisode(
        selection,
        offset,
        exactOffset: exactOffset,
        restorePlaying: restorePlaying,
        isCurrent: isCurrent,
        session: session,
        playerController: playerController,
      );
      return;
    }

    final resolvedEpisode = _resolveOnlineEpisode(episode, road: currentRoad);
    if (resolvedEpisode == null) {
      KazumiLogger().e(
        'VideoPageController: failed to resolve online episode. road=$currentRoad, episode=$episode',
      );
      _failLoading('集数解析失败');
      return;
    }

    _applyResolvedSelection(resolvedEpisode);
    _setOnlineHistoryIdentity(resolvedEpisode);

    KazumiLogger().i(
      'VideoPageController: changed to ${resolvedEpisode.displayTitle}',
    );
    final urlItem = normalizeEpisodeUrl(
      currentPlugin.baseUrl,
      resolvedEpisode.pageUrl,
    );

    await _resolveWithVideoSourceService(
      urlItem,
      offset,
      resolvedEpisode: resolvedEpisode,
      restorePlaying: restorePlaying,
      session: session,
      playerController: playerController,
      isCurrent: isCurrent,
    );
  }

  EpisodeKey? _logicalKey(EpisodeRef ref) {
    if (bangumiItem.id <= 0) return null;
    final ruleNumber = isOfflineMode
        ? ref.sortNumber?.toString()
        : exactRuleEpisodeNumber(ref.displayTitle);
    if (ruleNumber == null || ruleNumber == '0') return null;
    final key = EpisodeKey(
      seriesId: '${bangumiItem.id}',
      episodeIndex: ruleNumber,
    );
    if (!isOfflineMode &&
        exactRuleEpisodeIndex(key, roadList[ref.roadIndex].identifier) !=
            ref.listIndex - 1)
      return null;
    return key;
  }

  static int? _displayEpisodeNumber(EpisodeKey? key) {
    if (key == null || key.episodeType != 'main' || (key.seasonIndex ?? 1) != 1)
      return null;
    final number = int.tryParse(key.episodeIndex);
    return number != null && number > 0 ? number : null;
  }

  List<Road> get _personalRoads => _originalRoads ?? roadList;

  void rememberPersonalPlayback(PlayerController playerController) {
    playerController.recordProgress(force: true);
    playerController.prepareForPersonalRestore();
    _personalPlayback = _PersonalPlayback(
      source: _displayedSource,
      selection: playbackEpisode,
      position: playerController.playback.playerPosition,
      wasPlaying: playerController.playback.playerPlaying,
    );
  }

  Future<void> restorePersonalPlayback(
    PlayerController playerController,
  ) async {
    final previous = _personalPlayback;
    _personalPlayback = null;
    playerController.prepareForPersonalRestore();
    if (previous == null || _playbackSessions.isClosed) return;
    final source = previous.source;
    if (identical(_displayedSource, source) &&
        playbackEpisode == previous.selection &&
        playerController.playback.mediaPlayer != null) {
      await playerController.restorePersonalPosition(
        previous.position,
        wasPlaying: previous.wasPlaying,
      );
      return;
    }
    if (source != null) {
      final reopen = source.reopen;
      if (reopen == null) return;
      final pending = _playbackSessions.begin();
      try {
        final fresh = await reopen();
        if (pending.isStale ||
            playerController.syncplay.watchProgressId != null) {
          await _releaseUninstalled(fresh);
          return;
        }
        await openEnhancedSource(
          fresh,
          playerController,
          prepareForRoom: false,
          exactStart: previous.position,
          restorePlaying: previous.wasPlaying,
          isCurrent: () => playerController.syncplay.watchProgressId == null,
        );
      } catch (_) {}
      return;
    }
    _restoreOriginalPlaylist();
    await changeEpisode(
      previous.selection.episode,
      currentRoad: previous.selection.road,
      offset: previous.position.inSeconds,
      playerController: playerController,
      exactOffset: true,
      restorePlaying: previous.wasPlaying,
      isCurrent: () => playerController.syncplay.watchProgressId == null,
    );
  }

  bool get hasOriginalRulePlaylist => _originalRoads == null
      ? !isOfflineMode && !_enhancedMode
      : !_originalOffline && _originalRoads!.isNotEmpty;

  Future<bool> prepareOriginalEpisode(
    EpisodeKey key,
    PlayerController playerController, {
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false ||
        !hasOriginalRulePlaylist ||
        key.seriesId != '${bangumiItem.id}' ||
        key.episodeType != 'main' ||
        key.seasonIndex != null) {
      return false;
    }
    final roads = _personalRoads;
    final preferredRoad = _enhancedMode
        ? (_personalPlayback?.selection.road ?? 0)
        : selectedEpisode.road;
    final indices = [
      if (preferredRoad < roads.length) preferredRoad,
      for (int i = 0; i < roads.length; i++)
        if (i != preferredRoad) i,
    ];
    for (final road in indices) {
      final rows = roads[road];
      final index = exactRuleEpisodeIndex(key, rows.identifier);
      if (index == null || index >= rows.data.length) continue;
      _restoreOriginalPlaylist();
      await changeEpisode(
        index + 1,
        currentRoad: road,
        playerController: playerController,
        isCurrent: isCurrent,
      );
      return isCurrent?.call() != false &&
          !_loading &&
          _errorMessage == null &&
          playingEpisode?.episode == index + 1 &&
          playerController.playback.playerDuration > Duration.zero;
    }
    return false;
  }

  void _restoreOriginalPlaylist() {
    if (!_enhancedMode || _originalRoads?.isNotEmpty != true) return;
    _enhancedMode = false;
    _displayedSource = null;
    runInAction(() {
      isOfflineMode = _originalOffline;
      title = _originalTitle ?? title;
      roadList
        ..clear()
        ..addAll(_originalRoads!);
    });
  }

  void _setEnhancedEntries(PlaybackSource source, List<Asset> assets) {
    _originalRoads ??= List<Road>.of(roadList);
    if (!_enhancedMode) {
      _originalOffline = isOfflineMode;
      _originalTitle = title;
    }
    final key = source.episodeKey;
    final sameSeries = key == null
        ? <Asset>[]
        : assets.where((asset) {
            final itemKey = asset.episodeKey;
            return asset.available &&
                itemKey != null &&
                itemKey.seriesId == key.seriesId &&
                itemKey.seasonIndex == key.seasonIndex &&
                asset.id != source.assetId;
          }).toList();
    final entries =
        <_EnhancedEntry>[
          _EnhancedEntry(source.title, key, source.assetId, null),
          for (final asset in sameSeries)
            _EnhancedEntry(asset.title, asset.episodeKey, asset.id, asset),
        ]..sort((a, b) {
          final aType = a.key?.episodeType ?? '';
          final bType = b.key?.episodeType ?? '';
          final byType = (aType == 'main' ? '' : aType).compareTo(
            bType == 'main' ? '' : bType,
          );
          if (byType != 0) return byType;
          final aIndex = a.key?.episodeIndex ?? '';
          final bIndex = b.key?.episodeIndex ?? '';
          final numericA = num.tryParse(aIndex);
          final numericB = num.tryParse(bIndex);
          return numericA != null && numericB != null
              ? numericA.compareTo(numericB)
              : aIndex.compareTo(bIndex);
        });
    final original = entries.indexWhere((entry) => entry.asset == null);
    _enhancedEntries
      ..clear()
      ..addAll(entries);
    _enhancedMode = true;
    if (_activeSeries != key?.seriesId) {
      _commentSessions.cancel();
      _resetEpisodeComments();
    }
    _activeSeries = key?.seriesId;
    runInAction(() {
      isOfflineMode = true;
      final item = resourceBangumiItem;
      title = item == null
          ? source.title
          : (item.nameCn.isEmpty ? item.name : item.nameCn);
      roadList
        ..clear()
        ..add(
          Road(
            name: '本机资源',
            data: List<String>.generate(
              entries.length,
              (index) => '${index + 1}',
            ),
            identifier: entries.map((entry) => entry.title).toList(),
          ),
        );
      final selection = VideoEpisodeSelection(episode: original + 1, road: 0);
      selectedEpisode = selection;
      playingEpisode = null;
    });
  }

  Future<void> startEnhanced(PlayerController playerController) async {
    final source = _routeSource;
    _routeSource = null;
    if (source != null) await openEnhancedSource(source, playerController);
  }

  Future<bool> openEnhancedSource(
    PlaybackSource source,
    PlayerController playerController, {
    bool? prepareForRoom,
    Duration? exactStart,
    bool? restorePlaying,
    bool Function()? isCurrent,
  }) async {
    if (_playbackSessions.isClosed || isCurrent?.call() == false) {
      await _releaseUninstalled(source);
      return false;
    }
    final session = _playbackSessions.begin();
    final roomPreparation =
        prepareForRoom ?? playerController.syncplay.isApplyingRemoteEpisode;
    final assets = await _availableAssets(source.episodeKey);
    if (session.isStale || isCurrent?.call() == false) {
      await _releaseUninstalled(source);
      return false;
    }
    _setEnhancedEntries(source, assets);
    return _installEnhanced(
      source,
      session,
      playerController,
      roomPreparation: roomPreparation,
      exactStart: exactStart,
      restorePlaying: restorePlaying,
      isCurrent: isCurrent,
    );
  }

  Future<List<Asset>> _availableAssets(EpisodeKey? key) async {
    if (key == null) return const [];
    try {
      return await LocalLibrary.instance.list();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _changeEnhancedEpisode(
    int episode, {
    required PlayerController playerController,
  }) async {
    if (_playbackSessions.isClosed) return;
    if (episode <= 0 || episode > _enhancedEntries.length) return;
    final entry = _enhancedEntries[episode - 1];
    final roomPreparation = playerController.syncplay.isApplyingRemoteEpisode;
    final session = _playbackSessions.begin();
    final priorSource = _displayedSource;
    _beginEpisodeSwitch(VideoEpisodeSelection(episode: episode, road: 0));
    final PlaybackSource source;
    try {
      final asset = entry.asset;
      final reopen = priorSource?.reopen;
      if (asset != null) {
        source = await LocalLibrary.instance.prepare(asset);
      } else if (reopen != null) {
        source = await reopen();
      } else if (priorSource != null &&
          priorSource.release == null &&
          entry.assetId == priorSource.assetId &&
          entry.key == priorSource.episodeKey) {
        source = priorSource;
      } else {
        if (session.isActive) _failLoading('请返回媒体库重新打开该资源');
        return;
      }
    } catch (_) {
      if (session.isActive) _failLoading('无法打开资源，请检查权限、下载或存储位置');
      return;
    }
    if (session.isStale) {
      await _releaseUninstalled(source);
      return;
    }
    final assets = await _availableAssets(source.episodeKey);
    if (session.isStale) {
      await _releaseUninstalled(source);
      return;
    }
    _setEnhancedEntries(source, assets);
    await _installEnhanced(
      source,
      session,
      playerController,
      roomPreparation: roomPreparation,
    );
  }

  Future<bool> _installEnhanced(
    PlaybackSource source,
    AsyncSession session,
    PlayerController playerController, {
    required bool roomPreparation,
    Duration? exactStart,
    bool? restorePlaying,
    bool Function()? isCurrent,
  }) async {
    final selection = selectedEpisode;
    _beginEpisodeSwitch(selection);
    _playbackHistoryIdentity = null;
    _danmakuSessions.cancel();
    _videoSourceService?.cancel();
    playerController.danmaku.finishDanmakuLoad(disableDanmaku: true);
    _displayedSource = source;
    final key = source.episodeKey;
    final series = int.tryParse(key?.seriesId ?? '') ?? 0;
    final number = _displayEpisodeNumber(key);
    final params = PlaybackInitParams(
      videoUrl: source.uri,
      offset: 0,
      isLocalPlayback: source.isLocal,
      bangumiId: series,
      pluginName: '',
      episode: number ?? selection.episode,
      danmakuEpisodeNumber: number ?? 0,
      httpHeaders: source.headers ?? const {},
      adBlockerEnabled: false,
      episodeTitle: source.title,
      referer: '',
      currentRoad: 0,
      bangumiName: title,
    );
    final bool ready;
    try {
      ready = await playerController.init(
        params,
        enhancedSource: source,
        roomPreparation: roomPreparation,
        exactStart: exactStart,
        restorePlaying: restorePlaying,
        isCurrent: isCurrent,
        resumeEnhanced: GStorage.getSetting(SettingsKeys.playResume) == true,
      );
    } catch (_) {
      if (session.isStale) return false;
      await playerController.stop();
      if (session.isActive) _failLoading('无法准备本机资源，请重试或换源');
      return false;
    }
    if (session.isStale) return false;
    if (isCurrent?.call() == false) {
      await playerController.stop();
      if (session.isActive) _failLoading('房间已切换，请重新确认播放资源');
      return false;
    }
    if (!ready) {
      _failLoading(
        source.taskId == null
            ? '视频无法读取或解码，请检查媒体和文件权限后重试'
            : '没有可用数据或视频无法解码，请检查下载状态后重试',
      );
      return false;
    }
    runInAction(() {
      playingEpisode = selection;
    });
    _finishLoading();
    if (number != null && series > 0) {
      unawaited(_loadPlaybackDanmaku(playerController, params, session));
    }
    return true;
  }

  static Future<void> _releaseUninstalled(PlaybackSource? source) async {
    try {
      await source?.release?.call();
    } catch (_) {}
  }

  Future<void> _changeOfflineEpisode(
    VideoEpisodeSelection selection,
    int offset, {
    required bool exactOffset,
    bool? restorePlaying,
    bool Function()? isCurrent,
    required AsyncSession session,
    required PlayerController playerController,
  }) async {
    final resolvedEpisode = _resolveOfflineEpisode(
      selection.episode,
      road: selection.road,
    );
    if (resolvedEpisode == null) {
      KazumiLogger().e(
        'VideoPageController: failed to resolve offline episode. road=${selection.road}, episode=${selection.episode}',
      );
      _failLoading('集数解析失败');
      return;
    }

    final localPath = _getLocalVideoPath(
      bangumiItem.id,
      _offlinePluginName,
      resolvedEpisode.historyEpisodeNumber,
    );
    if (localPath == null) {
      _failLoading('该集数未下载');
      return;
    }
    _applyResolvedSelection(resolvedEpisode);
    _setOfflineHistoryIdentity(resolvedEpisode);
    if (session.isStale) {
      return;
    }
    _finishLoading();
    final resolvedOffset =
        exactOffset || playerController.syncplay.isApplyingRemoteEpisode
        ? offset
        : offset > 0
        ? offset
        : getHistoryOffsetFor(_playbackHistoryIdentity!);

    KazumiLogger().i(
      'VideoPageController: offline episode changed to ${resolvedEpisode.historyEpisodeNumber} (index: ${selection.episode})',
    );

    final params = PlaybackInitParams(
      videoUrl: localPath,
      offset: resolvedOffset,
      isLocalPlayback: true,
      bangumiId: bangumiItem.id,
      pluginName: _offlinePluginName,
      episode: resolvedEpisode.listIndex,
      danmakuEpisodeNumber: resolvedEpisode.danmakuEpisodeNumber,
      pageUrl: resolvedEpisode.pageUrl,
      sortNumber: resolvedEpisode.sortNumber,
      httpHeaders: {},
      adBlockerEnabled: false,
      episodeTitle: resolvedEpisode.displayTitle,
      referer: '',
      currentRoad: resolvedEpisode.roadIndex,
      coverUrl: bangumiItem.images['large'],
      bangumiName: bangumiItem.nameCn.isNotEmpty
          ? bangumiItem.nameCn
          : bangumiItem.name,
    );

    final initialized = await playerController.init(
      params,
      episodeKey: _logicalKey(resolvedEpisode),
      restorePlaying: restorePlaying,
      isCurrent: isCurrent,
      roomPreparation: playerController.syncplay.isApplyingRemoteEpisode,
      progressMediaId:
          'offline:${bangumiItem.id}:$_offlinePluginName:${resolvedEpisode.originalRoadIndex}:${resolvedEpisode.historyEpisodeNumber}',
    );
    if (session.isActive && initialized) {
      playingEpisode = selection;
      unawaited(_loadPlaybackDanmaku(playerController, params, session));
    } else if (session.isActive) {
      _playbackSessions.cancel();
      _failLoading('已保存视频无法读取，请检查文件后重试');
    }
  }

  Future<void> _loadPlaybackDanmaku(
    PlayerController playerController,
    PlaybackInitParams params,
    AsyncSession session,
  ) async {
    final danmakuSession = _danmakuSessions.begin();
    playerController.danmaku.beginDanmakuLoad();
    try {
      final result = await playerController.danmaku.fetchDanmaku(
        params.bangumiId,
        params.pluginName,
        params.danmakuEpisodeNumber,
      );
      if (session.isActive && danmakuSession.isActive) {
        if (result.hasDanmakus) {
          final bool enableDanmaku = GStorage.getSetting(
            SettingsKeys.danmakuEnabledByDefault,
          );
          playerController.danmaku.applyDanmakuLoad(
            result,
            enableDanmaku: enableDanmaku,
          );
        } else {
          playerController.danmaku.applyUnavailableDanmakuLoad(result);
          if (result.isFailed) {
            KazumiDialog.showToast(message: '弹幕加载失败，可手动检索');
          }
        }
      }
    } catch (e) {
      if (session.isActive && danmakuSession.isActive) {
        playerController.danmaku.finishDanmakuLoad(disableDanmaku: true);
        KazumiDialog.showToast(message: '弹幕加载失败，可手动检索');
      }
      KazumiLogger().w('VideoPageController: failed to load danmaku', error: e);
    }
  }

  void cancelAutomaticDanmakuLoad() {
    _danmakuSessions.cancel();
  }

  String? _getLocalVideoPath(
    int bangumiId,
    String pluginName,
    int episodeNumber,
  ) {
    final episode = downloadRepository.getEpisode(
      bangumiId,
      pluginName,
      episodeNumber,
    );
    return downloadManager.getLocalVideoPath(episode);
  }

  Future<void> _resolveWithVideoSourceService(
    String url,
    int offset, {
    required EpisodeRef resolvedEpisode,
    bool? restorePlaying,
    required AsyncSession session,
    required PlayerController playerController,
    bool Function()? isCurrent,
  }) async {
    _videoSourceService ??= WebViewVideoSourceService();

    await _logSubscription?.cancel();
    _logSubscription = _videoSourceService!.onLog.listen((log) {
      if (!_logStreamController.isClosed) {
        _logStreamController.add(log);
      }
    });

    try {
      final source = await _videoSourceService!.resolve(
        url,
        useLegacyParser: currentPlugin.useLegacyParser,
        offset: offset,
      );

      if (session.isStale) {
        return;
      }
      if (isCurrent?.call() == false) {
        _failLoading('房间已切换，请重新确认播放资源');
        return;
      }
      _finishLoading();
      KazumiLogger().i('VideoPageController: resolved video source');

      final bool forceAdBlocker = GStorage.getSetting(
        SettingsKeys.forceAdBlocker,
      );

      final params = PlaybackInitParams(
        videoUrl: source.url,
        offset: source.offset,
        isLocalPlayback: false,
        videoSourceFormat: source.format,
        bangumiId: bangumiItem.id,
        pluginName: currentPlugin.name,
        episode: resolvedEpisode.listIndex,
        danmakuEpisodeNumber: resolvedEpisode.danmakuEpisodeNumber,
        pageUrl: resolvedEpisode.pageUrl,
        sortNumber: resolvedEpisode.sortNumber,
        httpHeaders: {
          'user-agent': currentPlugin.userAgent.isEmpty
              ? getRandomUA()
              : currentPlugin.userAgent,
          if (currentPlugin.referer.isNotEmpty)
            'referer': currentPlugin.referer,
        },
        adBlockerEnabled: forceAdBlocker || currentPlugin.adBlocker,
        episodeTitle: resolvedEpisode.displayTitle,
        referer: currentPlugin.referer,
        currentRoad: resolvedEpisode.roadIndex,
        coverUrl: bangumiItem.images['large'],
        bangumiName: bangumiItem.nameCn.isNotEmpty
            ? bangumiItem.nameCn
            : bangumiItem.name,
      );

      final initialized = await playerController.init(
        params,
        episodeKey: _logicalKey(resolvedEpisode),
        restorePlaying: restorePlaying,
        roomPreparation: playerController.syncplay.isApplyingRemoteEpisode,
        isCurrent: isCurrent,
        progressMediaId:
            'rule:${bangumiItem.id}:${currentPlugin.name}:${resolvedEpisode.originalRoadIndex}:${resolvedEpisode.historyEpisodeNumber}',
      );
      if (session.isActive && isCurrent?.call() == false) {
        await playerController.stop();
        if (session.isActive) _failLoading('房间已切换，请重新确认播放资源');
        return;
      }
      if (session.isActive && initialized) {
        playingEpisode = VideoEpisodeSelection(
          episode: resolvedEpisode.listIndex,
          road: resolvedEpisode.roadIndex,
        );
        unawaited(_loadPlaybackDanmaku(playerController, params, session));
      } else if (session.isActive) {
        _playbackSessions.cancel();
        _failLoading('视频无法读取或解码，请重试或换源');
      }
    } on VideoSourceTimeoutException {
      if (session.isStale) {
        return;
      }
      _failLoading('视频解析超时，请重试');
    } on VideoSourceCancelledException {
      KazumiLogger().i('VideoPageController: video URL resolution cancelled');
    } catch (e) {
      if (session.isStale) {
        return;
      }
      _failLoading('视频解析失败：${e.toString()}');
    }
  }

  void _resetEpisodeComments() {
    _commentSessions.cancel();
    episodeInfo.reset();
    episodeCommentsList.clear();
  }

  Future<bool> queryBangumiEpisodeCommentsByID(int id, int episode) async {
    if (resourceBangumiItem?.id != id || episode <= 0) return false;
    final session = _commentSessions.begin();
    final EpisodeInfo latestEpisodeInfo;
    try {
      latestEpisodeInfo = await BangumiApi.getBangumiEpisodeByID(id, episode);
    } catch (_) {
      if (session.isStale) {
        return false;
      }
      rethrow;
    }
    if (session.isStale) {
      return false;
    }
    final EpisodeCommentResponse value;
    try {
      value = await BangumiApi.getBangumiCommentsByEpisodeID(
        latestEpisodeInfo.id,
      );
    } catch (_) {
      if (session.isStale) {
        return false;
      }
      rethrow;
    }
    if (session.isStale) {
      return false;
    }
    final commentsList = value.commentList;
    if (!isCommentsAscending) {
      commentsList.sort(
        (a, b) => b.comment.createdAt.compareTo(a.comment.createdAt),
      );
    } else {
      commentsList.sort(
        (a, b) => a.comment.createdAt.compareTo(b.comment.createdAt),
      );
    }
    _applyEpisodeComments(episode, latestEpisodeInfo, commentsList);
    KazumiLogger().i(
      'VideoPageController: loaded comments list length ${episodeCommentsList.length}',
    );
    return true;
  }

  @action
  void _applyEpisodeComments(
    int episode,
    EpisodeInfo info,
    List<EpisodeCommentItem> comments,
  ) {
    commentsEpisode = episode;
    episodeInfo = info;
    episodeCommentsList = ObservableList.of(comments);
  }

  @action
  void toggleSortOrder() {
    isCommentsAscending = !isCommentsAscending;
    episodeCommentsList.sort(
      (a, b) => isCommentsAscending
          ? a.comment.createdAt.compareTo(b.comment.createdAt)
          : b.comment.createdAt.compareTo(a.comment.createdAt),
    );
  }

  /// Called by Modular when the '/video' route scope is disposed.
  @override
  void dispose() {
    unawaited(fullscreen.close());
    _playbackSessions.close();
    final pending = _routeSource;
    _routeSource = null;
    unawaited(_releaseUninstalled(pending));
    _danmakuSessions.cancel();
    _commentSessions.cancel();
    _logSubscription?.cancel();
    _logSubscription = null;
    if (!_logStreamController.isClosed) {
      _logStreamController.close();
    }
    final videoSourceService = _videoSourceService;
    _videoSourceService = null;
    if (videoSourceService != null) {
      unawaited(videoSourceService.dispose());
    }
  }
}

final class _EnhancedEntry {
  const _EnhancedEntry(this.title, this.key, this.assetId, this.asset);
  final String title;
  final EpisodeKey? key;
  final String? assetId;
  final Asset? asset;
}

final class _PersonalPlayback {
  const _PersonalPlayback({
    required this.source,
    required this.selection,
    required this.position,
    required this.wasPlaying,
  });
  final bool wasPlaying;
  final PlaybackSource? source;
  final VideoEpisodeSelection selection;
  final Duration position;
}

class OfflineRoadListSnapshot {
  const OfflineRoadListSnapshot({
    required this.roads,
    required this.episodesByNumber,
    required this.displayRoadToOriginalRoad,
    required this.originalRoadToDisplayRoad,
  });

  final List<Road> roads;
  final Map<int, DownloadEpisode> episodesByNumber;
  final Map<int, int> displayRoadToOriginalRoad;
  final Map<int, int> originalRoadToDisplayRoad;
}

OfflineRoadListSnapshot buildOfflineRoadListSnapshot(
  List<DownloadEpisode> episodes,
) {
  final groupedEpisodes = <int, List<DownloadEpisode>>{};
  final episodesByNumber = <int, DownloadEpisode>{};

  for (final episode in episodes) {
    episodesByNumber[episode.episodeNumber] = episode;
    groupedEpisodes.putIfAbsent(episode.road, () => []).add(episode);
  }

  final originalRoads = groupedEpisodes.keys.toList()..sort();
  final roads = <Road>[];
  final displayRoadToOriginalRoad = <int, int>{};
  final originalRoadToDisplayRoad = <int, int>{};

  for (final originalRoad in originalRoads) {
    final roadEpisodes = groupedEpisodes[originalRoad]!
      ..sort((a, b) => a.episodeNumber.compareTo(b.episodeNumber));
    final displayRoad = roads.length;
    displayRoadToOriginalRoad[displayRoad] = originalRoad;
    originalRoadToDisplayRoad[originalRoad] = displayRoad;
    roads.add(
      Road(
        name: originalRoad >= 0
            ? '播放列表${originalRoad + 1}'
            : '播放列表${displayRoad + 1}',
        data: roadEpisodes.map((e) => e.episodeNumber.toString()).toList(),
        identifier: roadEpisodes
            .map(
              (e) => e.episodeName.isNotEmpty
                  ? e.episodeName
                  : '第${e.episodeNumber}集',
            )
            .toList(),
      ),
    );
  }

  return OfflineRoadListSnapshot(
    roads: roads,
    episodesByNumber: episodesByNumber,
    displayRoadToOriginalRoad: displayRoadToOriginalRoad,
    originalRoadToDisplayRoad: originalRoadToDisplayRoad,
  );
}

class EpisodeRef {
  const EpisodeRef({
    required this.listIndex,
    required this.roadIndex,
    required this.displayTitle,
    required this.pageUrl,
    required this.sortNumber,
    required this.historyEpisodeNumber,
    required this.danmakuEpisodeNumber,
    required this.originalRoadIndex,
  });

  final int listIndex;
  final int roadIndex;
  final String displayTitle;
  final String pageUrl;

  /// Episode sort number.
  /// - Online: parsed from [displayTitle] via [extractEpisodeNumber];
  ///   null when unparsable.
  /// - Offline: always the download record's episodeNumber.
  final int? sortNumber;
  final int historyEpisodeNumber;
  final int danmakuEpisodeNumber;
  final int originalRoadIndex;

  factory EpisodeRef.online({
    required int listIndex,
    required int roadIndex,
    required String displayTitle,
    required String pageUrl,
  }) {
    final parsedEpisodeNumber = extractEpisodeNumber(displayTitle);
    return EpisodeRef(
      listIndex: listIndex,
      roadIndex: roadIndex,
      displayTitle: displayTitle,
      pageUrl: pageUrl,
      sortNumber: parsedEpisodeNumber > 0 ? parsedEpisodeNumber : null,
      historyEpisodeNumber: listIndex,
      danmakuEpisodeNumber: parsedEpisodeNumber > 0
          ? parsedEpisodeNumber
          : listIndex,
      originalRoadIndex: roadIndex,
    );
  }

  const factory EpisodeRef.offline({
    required int listIndex,
    required int roadIndex,
    required String displayTitle,
    required String pageUrl,
    required int episodeNumber,
    required int originalRoadIndex,
  }) = _OfflineEpisodeRef;
}

class _OfflineEpisodeRef extends EpisodeRef {
  const _OfflineEpisodeRef({
    required super.listIndex,
    required super.roadIndex,
    required super.displayTitle,
    required super.pageUrl,
    required int episodeNumber,
    required super.originalRoadIndex,
  }) : super(
         sortNumber: episodeNumber,
         historyEpisodeNumber: episodeNumber,
         danmakuEpisodeNumber: episodeNumber,
       );
}
