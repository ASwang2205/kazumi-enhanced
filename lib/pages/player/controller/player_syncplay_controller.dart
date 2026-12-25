// ignore_for_file: library_private_types_in_public_api

import 'dart:async';
import 'dart:math';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/library/library.dart';
import 'package:kazumi/enhanced/watch/native_room_clock.dart';
import 'package:kazumi/enhanced/watch/watch_coordinator.dart';
import 'package:kazumi/pages/player/controller/player_models.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/player/syncplay_client.dart';
import 'package:kazumi/services/player/syncplay_endpoint.dart';
import 'package:kazumi/utils/async_session.dart';
import 'package:media_kit/media_kit.dart';
import 'package:mobx/mobx.dart';

part 'player_syncplay_controller.g.dart';

typedef LegacyEpisodeChange =
    Future<void> Function(int episode, {int currentRoad, int offset});

class PlayerSyncPlayController = _PlayerSyncPlayController
    with _$PlayerSyncPlayController;

abstract class _PlayerSyncPlayController with Store {
  _PlayerSyncPlayController({
    required this.bangumiId,
    required this.currentEpisode,
    required this.currentRoad,
    required this.playing,
    required this.currentPosition,
    required this.playerPosition,
    required this.duration,
    required this.readRoomPlayer,
    required this.refreshRoomPlayback,
  });

  final int Function() bangumiId;
  final int Function() currentEpisode;
  final int Function() currentRoad;
  final bool Function() playing;
  final Duration Function() currentPosition;
  final Duration Function() playerPosition;
  final Duration Function() duration;
  final Player? Function() readRoomPlayer;
  final void Function({bool seeked}) refreshRoomPlayback;

  /// Set before the socket opens and cleared on teardown, so unlike
  /// [syncplayRoom] it also covers the window where the connection is still
  /// being established.
  @observable
  SyncplayClient? syncplayController;
  final AsyncSessionOwner _connectionSessions = AsyncSessionOwner();
  @observable
  String syncplayRoom = '';
  @observable
  int syncplayClientRtt = 0;

  bool get hasSession => syncplayController != null;
  EpisodeKey? Function()? enhancedEpisodeKey;
  bool Function()? enhancedSourceActive;
  Object? Function()? activeMediaIdentity;
  Future<bool> Function(PlaybackSource source, {bool Function()? isCurrent})?
  prepareEnhancedSource;
  Future<bool> Function(EpisodeKey key, {bool Function()? isCurrent})?
  prepareOnlineEpisode;
  void Function()? onEnterWatch;
  Future<void> Function()? onExitWatch;

  final Observable<int> watchRevision = Observable(0);
  WatchCoordinator? _watch;
  WatchCoordinator? get watch => _watch;
  String? _visitId;
  String? get watchProgressId => _visitId;
  Completer<void>? _leaving;
  bool get isLeaving => _leaving != null;
  bool _applyingRemoteEpisode = false;
  bool get isApplyingRemoteEpisode => _applyingRemoteEpisode;
  Future<void> Function()? _reconnect;

  void _notifyWatch() => runInAction(() => watchRevision.value++);

  final StreamController<SyncPlayChatMessage> _chatStreamController =
      StreamController<SyncPlayChatMessage>.broadcast();

  Stream<SyncPlayChatMessage> get chatStream => _chatStreamController.stream;

  void emitChatMessage({
    required String username,
    required String message,
    required bool fromRemote,
  }) {
    if (_chatStreamController.isClosed) {
      return;
    }
    _chatStreamController.add(
      SyncPlayChatMessage(
        username: username,
        message: message,
        fromRemote: fromRemote,
      ),
    );
  }

  EpisodeKey? _currentKey() {
    final readCanonical = enhancedEpisodeKey;
    if (readCanonical != null) return readCanonical();
    if (enhancedSourceActive?.call() == true) return null;
    if (bangumiId() <= 0 || currentEpisode() < 0) return null;
    return EpisodeKey(
      seriesId: '${bangumiId()}',
      episodeIndex: '${currentEpisode()}',
    );
  }

  bool _isPlayable() => duration().inMilliseconds > 0;

  Future<void> createRoom(
    String room,
    String username,
    LegacyEpisodeChange changeEpisode,
  ) async {
    // Never take a new personal snapshot from a room that is still draining.
    if (_connectionSessions.isClosed || isLeaving || _watch != null) return;
    if (_visitId == null) onEnterWatch?.call();
    final random = Random.secure();
    _visitId = newWatchVisitId(List.generate(16, (_) => random.nextInt(256)));
    _watch = WatchCoordinator(
      onChanged: _notifyWatch,
      mediaIdentity: () => activeMediaIdentity?.call(),
      currentEpisode: _currentKey,
      findAssets: (_) => LocalLibrary.instance.list(),
      openAsset: _openRoomAsset,
      applyClock: _applyRoomClock,
      isPlayable: _isPlayable,
      setReady: (ready, manual) async {
        final client = syncplayController;
        if (client != null) {
          await _runBestEffortSync(
            () => client.sendReady(ready, manuallyInitiated: manual),
          );
        }
      },
      announce: _announce,
    );
    _reconnect = () => _connect(room, username);
    _notifyWatch();
    await _connect(room, username);
  }

  Future<void> reconnect() async {
    if (_watch?.phase == WatchPhase.interrupted) await _reconnect?.call();
  }

  void holdLocalPause() => _watch?.holdLocalPause();
  Future<void> resumeFollowing() async => _watch?.resumeFollowing();
  void clearLocalPause() => _watch?.clearLocalPause();

  Future<void> _connect(String room, String username) async {
    final watch = _watch;
    if (watch == null || _connectionSessions.isClosed) return;
    final session = _connectionSessions.begin();
    final epoch = watch.beginConnection();
    final previous = syncplayController;
    syncplayController = null;
    syncplayRoom = '';
    syncplayClientRtt = 0;
    await previous?.disconnect();
    if (session.isStale) return;
    final String endpoint = GStorage.getSetting(SettingsKeys.syncPlayEndPoint);
    final parsed = parseSyncPlayEndPoint(endpoint);
    if (parsed == null) {
      watch.interrupt(epoch);
      KazumiDialog.showToast(message: 'SyncPlay：服务器地址不合法');
      return;
    }
    final client = SyncplayClient(host: parsed.host, port: parsed.port);
    syncplayController = client;
    client.heartbeatPosition = ({required paused, required position}) {
      if (!watch.canDrive || _applyingRemoteEpisode || playing() == paused)
        return null;
      final roomPosition = max(
        0.0,
        (playerPosition().inMilliseconds - watch.offsetMs) / 1000,
      );
      return (roomPosition - position).abs() <= 0.8 ? roomPosition : null;
    };
    bool current() => session.isActive && identical(syncplayController, client);
    final members = <String, bool?>{};
    final files = <String, EpisodeKey>{};
    bool haveList = false;
    WatchClock? lastClock;
    Timer? handshakeDeadline;
    Timer? stateDeadline;
    var lastMediaSequence = -1;
    final pendingEpisodes = <String, (int, EpisodeKey)>{};
    void interrupted() {
      handshakeDeadline?.cancel();
      stateDeadline?.cancel();
      if (!current()) return;
      _connectionSessions.cancel();
      syncplayController = null;
      syncplayRoom = '';
      syncplayClientRtt = 0;
      watch.interrupt(epoch);
      unawaited(client.disconnect());
      KazumiDialog.showToast(
        message: 'SyncPlay：同步中断，本机播放不受影响',
        duration: const Duration(seconds: 5),
        showActionButton: true,
        actionLabel: '重新连接',
        onActionPressed: () {
          if (identical(_watch, watch)) unawaited(reconnect());
        },
      );
    }

    void startSnapshot() {
      final clock = lastClock;
      if (!current() ||
          watch.snapshot ||
          !haveList ||
          clock == null ||
          clock.sequence < lastMediaSequence)
        return;
      final others = members.keys.where((name) => name != client.username);
      final peerFiles = others
          .map((name) => files[name])
          .whereType<EpisodeKey>()
          .toList();
      final selected =
          files[clock.setBy] ??
          (peerFiles.isNotEmpty &&
                  peerFiles.every(
                    (key) => WatchEpisodeName.same(key, peerFiles.first),
                  )
              ? peerFiles.first
              : null);
      handshakeDeadline?.cancel();
      unawaited(
        watch.loadSnapshot(
          epoch,
          clock,
          episode: selected,
          members: members,
          roomHasOthers: others.isNotEmpty,
        ),
      );
    }

    // Register before connect so immediate Hello/error cannot escape observation.
    client.onGeneralMessage.listen(
      (message) {
        if (!current()) return;
        syncplayRoom = message['room'] as String;
        watch.awaitingState(epoch);
      },
      onError: (Object error) {
        if (error is SyncplayConnectionException) interrupted();
      },
      onDone: () {
        handshakeDeadline?.cancel();
        stateDeadline?.cancel();
      },
    );
    client.onRoomMessage.listen((message) {
      if (!current()) return;
      final kind = message['type'];
      final name = message['username'];
      if (kind == 'snapshot') {
        final list = message['members'] as Map<String, dynamic>;
        members.clear();
        files.clear();
        for (final entry in list.entries) {
          final fields = entry.value;
          if (fields is! Map) continue;
          final ready = fields['isReady'];
          members[entry.key] = ready is bool ? ready : null;
          final file = fields['file'];
          final key = file is Map
              ? WatchEpisodeName.decode(file['name'])
              : null;
          if (key != null) files[entry.key] = key;
        }
        haveList = true;
        startSnapshot();
      } else if (name is String) {
        if (kind == 'left') {
          members.remove(name);
          files.remove(name);
          pendingEpisodes.remove(name);
        } else if (kind == 'ready') {
          final ready = message['ready'];
          members[name] = ready is bool ? ready : null;
        } else if (kind == 'joined') {
          members.putIfAbsent(name, () => null);
        }
      }
      watch.membersChanged(epoch, members);
    });
    client.onFileChangedMessage.listen((message) {
      if (!current()) return;
      final sender = message['setBy'] as String;
      final key = WatchEpisodeName.decode(message['name']);
      if (key == null || sender == client.username) return;
      files[sender] = key;
      members.putIfAbsent(sender, () => null);
      final sequence = message['sequence'] as int;
      if (!watch.snapshot) {
        lastMediaSequence = sequence;
        return;
      }
      if (message['joined'] != true &&
          !WatchEpisodeName.same(watch.target, key)) {
        // A file advertisement alone is not a switch: a newly ready follower
        // also advertises its own logical file. Pair a change with that user's
        // next authoritative stock room State and never rewind on an echo.
        pendingEpisodes[sender] = (sequence, key);
      }
    });
    client.onChatMessage.listen((message) {
      if (!current()) return;
      final sender = message['username'] as String;
      emitChatMessage(
        username: sender,
        message: message['message'] as String,
        fromRemote: sender != client.username,
      );
    });
    client.onPositionChangedMessage.listen((message) {
      if (!current()) return;
      stateDeadline?.cancel();
      stateDeadline = Timer(const Duration(seconds: 20), interrupted);
      syncplayClientRtt = ((message['clientRtt'] as num) * 1000).round();
      final sender = message['setBy'];
      final clock = WatchClock(
        positionMs: ((message['calculatedPositon'] as num) * 1000).round(),
        paused: message['paused'] as bool,
        seek: message['doSeek'] as bool,
        sequence: message['sequence'] as int,
        setBy: sender is String ? sender : null,
      );
      lastClock = clock;
      if (watch.snapshot) {
        final pending = pendingEpisodes.remove(clock.setBy);
        if (pending != null && pending.$1 < clock.sequence) {
          unawaited(
            watch.receiveEpisode(
              epoch,
              clock.sequence,
              pending.$2,
              clock: clock,
            ),
          );
        } else {
          watch.receiveClock(epoch, clock);
        }
      } else {
        startSnapshot();
      }
    });
    handshakeDeadline = Timer(const Duration(seconds: 15), interrupted);
    try {
      await client.connect(enableTLS: isOfficialSyncPlayEndPoint(parsed));
      if (current()) await client.joinRoom(room, username);
    } on SyncplayException {
      interrupted();
    } on StateError {
      interrupted();
    }
  }

  Future<bool> _openRoomAsset(Asset asset, bool Function() isCurrent) async {
    final prepare = prepareEnhancedSource;
    if (prepare == null || !isCurrent()) return false;
    final source = await LocalLibrary.instance.prepare(asset);
    if (!isCurrent()) {
      await source.release?.call();
      return false;
    }
    _applyingRemoteEpisode = true;
    try {
      return await prepare(source, isCurrent: isCurrent);
    } finally {
      _applyingRemoteEpisode = false;
    }
  }

  bool get canPrepareOnline {
    final target = _watch?.target;
    return target != null &&
        (!WatchEpisodeName.same(target, _currentKey()) || !_isPlayable()) &&
        target.seriesId == '${bangumiId()}' &&
        target.episodeType == 'main' &&
        target.seasonIndex == null &&
        RegExp(r'^[1-9][0-9]{0,8}$').hasMatch(target.episodeIndex) &&
        prepareOnlineEpisode != null;
  }

  Future<void> confirmWatch({
    Asset? asset,
    bool online = false,
    required int offsetMs,
  }) async {
    final watch = _watch;
    if (watch == null || (online && !canPrepareOnline)) return;
    final expected = watch.target;
    await watch.confirm(
      asset: asset,
      offsetMs: offsetMs,
      openAlternative: !online
          ? null
          : (isCurrent) async {
              if (expected == null || !isCurrent() || !identical(_watch, watch))
                return false;
              _applyingRemoteEpisode = true;
              try {
                final prepare = prepareOnlineEpisode;
                return prepare != null &&
                    await prepare(expected, isCurrent: isCurrent);
              } finally {
                _applyingRemoteEpisode = false;
              }
            },
    );
  }

  Future<void> _applyRoomClock(
    WatchClock clock,
    int offsetMs,
    bool initial,
    bool Function() isCurrent,
  ) async {
    if (!isCurrent()) return;
    final player = readRoomPlayer();
    if (player == null) throw StateError('Room player is not ready');
    await applyNativeRoomClock(
      clock: clock,
      offsetMs: offsetMs,
      initial: initial,
      isCurrent: () => isCurrent() && identical(readRoomPlayer(), player),
      duration: () => player.state.duration,
      position: () => player.state.position,
      playing: () => player.state.playing,
      pause: player.pause,
      play: player.play,
      seek: player.seek,
      refresh: refreshRoomPlayback,
    );
  }

  Future<void> _announce(EpisodeKey key, {required bool moveClock}) async {
    final client = syncplayController;
    final name = WatchEpisodeName.encode(key);
    if (client == null || name == null || !_isPlayable()) return;
    await _runBestEffortSync(() async {
      if (client.currentFileName != name) {
        // Fixed placeholders used by upstream for logical (not physical) files.
        await client.setSyncPlayPlaying(name, 10800, 220514438);
      }
      if (identical(syncplayController, client) &&
          moveClock &&
          _watch?.canDrive == true) {
        setCurrentPosition();
        await client.sendSyncPlaySyncRequest(doSeek: true);
      }
    });
  }

  void setCurrentPosition({bool? forceSyncPlaying, double? forceSyncPosition}) {
    final client = syncplayController;
    final watch = _watch;
    if (client == null || watch?.canDrive != true) return;
    final localMs =
        (currentPosition().inMilliseconds - playerPosition().inMilliseconds)
                .abs() >
            2000
        ? currentPosition().inMilliseconds
        : playerPosition().inMilliseconds;
    final roomSeconds =
        (forceSyncPosition ?? localMs / 1000) - watch!.offsetMs / 1000;
    client.setPaused(!(forceSyncPlaying ?? playing()));
    client.setPosition(max(0.0, roomSeconds));
  }

  Future<void> setPlayingBangumi({
    bool? forceSyncPlaying,
    double? forceSyncPosition,
  }) async {
    final watch = _watch;
    if (watch == null || isApplyingRemoteEpisode) return;
    // Source initialization while joining, preparing, or reconnecting must never
    // take ownership of the room's logical episode or position.
    if (watch.canPublishCurrent &&
        !WatchEpisodeName.same(watch.target, _currentKey())) {
      await watch.publishCurrent();
    } else if (watch.isReady) {
      await watch.mediaChanged();
    } else if (watch.snapshot &&
        !watch.isReady &&
        watch.target != null &&
        (watch.phase == WatchPhase.missing ||
            watch.phase == WatchPhase.matched ||
            watch.phase == WatchPhase.needsConfirmation ||
            watch.phase == WatchPhase.preparationFailed)) {
      await watch.retry();
    }
  }

  Future<void> requestSync({bool? doSeek}) async {
    final client = syncplayController;
    final watch = _watch;
    if (client == null || watch == null || !watch.canDrive) return;
    await _runBestEffortSync(
      () => client.sendSyncPlaySyncRequest(doSeek: doSeek),
    );
  }

  Future<void> sendChatMessage(String message) async {
    final client = syncplayController;
    if (client != null && syncplayRoom.isNotEmpty)
      await _runBestEffortSync(() => client.sendChatMessage(message));
  }

  Future<void> _runBestEffortSync(Future<void> Function() operation) async {
    try {
      await operation();
    } on SyncplayConnectionException {
      // Socket handlers report active connection failures.
    }
  }

  @action
  Future<void> exitRoom() => _exit(restorePersonal: true);

  Future<void> _exit({required bool restorePersonal}) async {
    final pendingExit = _leaving;
    if (pendingExit != null) return pendingExit.future;
    final finished = _leaving = Completer<void>();
    try {
      await _drain(restorePersonal: restorePersonal);
    } finally {
      _leaving = null;
      finished.complete();
      _notifyWatch();
    }
  }

  Future<void> _drain({required bool restorePersonal}) async {
    _connectionSessions.cancel();
    final client = syncplayController;
    final hadVisit = _visitId != null;
    final watch = _watch;
    _watch = null;
    final pending = watch?.close();
    _reconnect = null;
    _visitId = null;
    syncplayController = null;
    syncplayRoom = '';
    syncplayClientRtt = 0;
    _notifyWatch();
    try {
      await client?.disconnect().timeout(const Duration(seconds: 5));
    } catch (_) {
      // The socket epoch is dead. A transport failure cannot skip restoration.
    }
    await pending;
    if (restorePersonal && hadVisit && !_connectionSessions.isClosed) {
      await onExitWatch?.call();
    }
  }

  Future<void> dispose() async {
    _connectionSessions.close();
    await _exit(restorePersonal: false);
    await _chatStreamController.close();
  }
}
