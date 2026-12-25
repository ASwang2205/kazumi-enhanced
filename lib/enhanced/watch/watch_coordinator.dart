import 'dart:async';
import 'dart:convert';

import 'package:kazumi/enhanced/core/models.dart';

/// A safe logical filename inside Syncplay's existing Set.file.name field.
/// Never derive this from a path, URL, release title, or media fingerprint.
abstract final class WatchEpisodeName {
  static final _legacy = RegExp(r'^([1-9][0-9]{0,17})\[([0-9]{1,9})\]$');
  static final _extended = RegExp(
    r'^KZ1_([A-Za-z0-9-]{1,32})_(N|[0-9]{1,4})_([A-Za-z0-9-]{1,20})_([A-Za-z0-9.-]{1,20})$',
  );
  static final _series = RegExp(r'^[A-Za-z0-9-]{1,32}$');
  static final _type = RegExp(r'^[A-Za-z0-9-]{1,20}$');
  static final _episode = RegExp(r'^[A-Za-z0-9][A-Za-z0-9.-]{0,19}$');

  static String? encode(EpisodeKey key) {
    final season = key.seasonIndex;
    final episode = key.episodeIndex;
    if (!_fits(_series, key.seriesId) ||
        !_fits(_type, key.episodeType) ||
        !_fits(_episode, episode) ||
        (season != null && (season < 0 || season > 9999))) {
      return null;
    }
    final legacy = '${key.seriesId}[$episode]';
    if (key.episodeType == 'main' &&
        season == null &&
        _legacy.hasMatch(legacy)) {
      return legacy;
    }
    return 'KZ1_${key.seriesId}_${season ?? 'N'}_${key.episodeType}_$episode';
  }

  static bool _fits(RegExp format, String value) =>
      format.firstMatch(value)?.end == value.length;

  static EpisodeKey? decode(Object? name) {
    if (name is! String || name.length > 81) return null;
    final legacy = _legacy.firstMatch(name);
    if (legacy != null && legacy.end == name.length) {
      return EpisodeKey(seriesId: legacy[1]!, episodeIndex: legacy[2]!);
    }
    final match = _extended.firstMatch(name);
    if (match == null ||
        match.end != name.length ||
        !_episode.hasMatch(match[4]!))
      return null;
    final season = int.tryParse(match[2]!);
    return EpisodeKey(
      seriesId: match[1]!,
      seasonIndex: season,
      episodeType: match[3]!,
      episodeIndex: match[4]!,
    );
  }

  static bool same(EpisodeKey? a, EpisodeKey? b) {
    if (a == null || b == null) return false;
    final name = encode(a);
    return name != null && name == encode(b);
  }
}

enum WatchPhase {
  connecting,
  awaitingState,
  waitingForHost,
  lookingUp,
  matched,
  needsConfirmation,
  missing,
  preparing,
  ready,
  preparationFailed,
  interrupted,
}

class WatchClock {
  const WatchClock({
    required this.positionMs,
    required this.paused,
    required this.seek,
    required this.sequence,
    this.setBy,
  });
  final int positionMs;
  final bool paused;
  final bool seek;
  final int sequence;
  final String? setBy;
}

/// One watch visit. Reconnecting replaces the socket epoch but not the local
/// visit identity, offset or explicit pause, and does not reuse its snapshot.
/// This coordinator owns no playback timer; it only reacts to Syncplay state.
class WatchCoordinator {
  WatchCoordinator({
    required this.onChanged,
    required this.currentEpisode,
    required this.findAssets,
    required this.openAsset,
    required this.applyClock,
    required this.isPlayable,
    required this.setReady,
    required this.announce,
    this.mediaIdentity,
  });

  final void Function() onChanged;
  final EpisodeKey? Function() currentEpisode;
  final Future<List<Asset>> Function(EpisodeKey episode) findAssets;
  final Future<bool> Function(Asset asset, bool Function() isCurrent) openAsset;
  final Future<void> Function(
    WatchClock clock,
    int offsetMs,
    bool initial,
    bool Function() isCurrent,
  )
  applyClock;
  final bool Function() isPlayable;
  final Object? Function()? mediaIdentity;
  final Future<void> Function(bool ready, bool manual) setReady;
  final Future<void> Function(EpisodeKey key, {required bool moveClock})
  announce;

  WatchPhase phase = WatchPhase.connecting;
  EpisodeKey? target;
  List<Asset> candidates = const [];
  int offsetMs = 0;
  bool localPause = false;
  bool snapshot = false;
  bool ambiguousTarget = false;
  final Map<String, bool?> _members = {};
  Map<String, bool?> get members => Map.unmodifiable(_members);
  WatchClock? _clock;
  EpisodeKey? _approved;
  bool _approvedCurrent = false;
  Object? _approvedMedia;
  bool get _sameMedia =>
      mediaIdentity == null || identical(_approvedMedia, mediaIdentity!());
  int _epoch = 0;
  int _revision = 0;
  int _lastSequence = -1;
  bool _firstConnection = true;
  bool _roomHasOthers = false;
  bool _waitingForClock = false;
  bool _initial = false;
  Completer<void>? _clockSettled;
  int? _appliedSequence;
  Future<void> _pendingMedia = Future<void>.value();

  int beginConnection() {
    _epoch++;
    _revision++;
    _lastSequence = -1;
    _clock = null;
    target = null;
    candidates = const [];
    ambiguousTarget = false;
    snapshot = false;
    _roomHasOthers = false;
    _waitingForClock = false;
    _appliedSequence = null;
    _members.clear();
    _phase(WatchPhase.connecting);
    return _epoch;
  }

  void interrupt(int epoch) {
    if (epoch != _epoch) return;
    _epoch++;
    _revision++;
    snapshot = false;
    _clock = null;
    _firstConnection = false;
    _phase(WatchPhase.interrupted);
  }

  void awaitingState(int epoch) {
    if (epoch == _epoch) _phase(WatchPhase.awaitingState);
  }

  bool _accept(int epoch, int sequence) {
    if (epoch != _epoch || sequence <= _lastSequence) return false;
    _lastSequence = sequence;
    return true;
  }

  void membersChanged(int epoch, Map<String, bool?> members) {
    if (epoch != _epoch || !snapshot) return;
    if (_members.length == members.length &&
        members.entries.every(
          (entry) =>
              _members.containsKey(entry.key) &&
              _members[entry.key] == entry.value,
        ))
      return;
    _members
      ..clear()
      ..addAll(members);
    onChanged();
  }

  Future<void> loadSnapshot(
    int epoch,
    WatchClock clock, {
    required EpisodeKey? episode,
    required Map<String, bool?> members,
    required bool roomHasOthers,
  }) async {
    if (snapshot || !_accept(epoch, clock.sequence)) return;
    final first = _firstConnection;
    _firstConnection = false;
    _roomHasOthers = roomHasOthers;
    _members.addAll(members);
    snapshot = true;
    _clock = clock;
    if (episode != null) {
      await _match(episode);
    } else if (first && !roomHasOthers && isPlayable() && _canEncodeCurrent()) {
      _phase(WatchPhase.waitingForHost);
      await publishCurrent();
    } else {
      ambiguousTarget = roomHasOthers;
      _phase(WatchPhase.waitingForHost);
    }
  }

  Future<void> receiveEpisode(
    int epoch,
    int sequence,
    EpisodeKey episode, {
    WatchClock? clock,
  }) async {
    if (!snapshot ||
        !_accept(epoch, sequence) ||
        WatchEpisodeName.same(target, episode))
      return;
    // All earlier playback packets belong to the previous logical episode.
    _clock = clock;
    _waitingForClock = clock == null;
    await _match(episode);
  }

  void receiveClock(int epoch, WatchClock clock) {
    if (!snapshot || !_accept(epoch, clock.sequence)) return;
    _clock = clock;
    _waitingForClock = false;
    unawaited(_follow());
  }

  Future<void> mediaChanged() async {
    final episode = target;
    if (!snapshot || episode == null || !isReady || _sameMedia) return;
    _approvedCurrent = false;
    await _match(episode);
  }

  Future<void> retry() async {
    final episode = target;
    if (snapshot && episode != null) await _match(episode);
  }

  Future<void> _match(EpisodeKey episode) async {
    final unchanged = WatchEpisodeName.same(target, episode);
    final revision = ++_revision;
    target = episode;
    ambiguousTarget = false;
    candidates = const [];
    if (!WatchEpisodeName.same(_approved, episode)) {
      offsetMs = 0;
      _approvedCurrent = false;
    }
    if (unchanged && !isPlayable()) _approvedCurrent = false;
    _initial = true;
    _phase(WatchPhase.lookingUp);
    await setReady(false, false);
    if (!_owns(revision)) return;
    if (_approvedCurrent &&
        _sameMedia &&
        isPlayable() &&
        WatchEpisodeName.same(currentEpisode(), episode)) {
      _phase(WatchPhase.preparing);
      unawaited(_follow());
      return;
    }
    try {
      final assets = await findAssets(episode);
      if (!_owns(revision)) return;
      candidates = List.unmodifiable(
        assets
            .where(
              (asset) =>
                  asset.available &&
                  WatchEpisodeName.same(asset.episodeKey, episode),
            )
            .toList(),
      );
    } catch (_) {
      if (_owns(revision)) _phase(WatchPhase.preparationFailed);
      return;
    }
    if (!_owns(revision)) return;
    if (isPlayable() && WatchEpisodeName.same(currentEpisode(), episode)) {
      _phase(WatchPhase.needsConfirmation);
    } else if (candidates.isNotEmpty) {
      _phase(WatchPhase.matched);
    } else {
      _phase(WatchPhase.missing);
    }
  }

  bool get canConfirmCurrent =>
      snapshot &&
      isPlayable() &&
      (WatchEpisodeName.same(currentEpisode(), target) ||
          (target == null && ambiguousTarget));

  Future<void> confirm({
    Asset? asset,
    required int offsetMs,
    Future<bool> Function(bool Function() isCurrent)? openAlternative,
  }) async {
    if (!snapshot ||
        (asset == null && openAlternative == null && !canConfirmCurrent))
      return;
    if (asset != null &&
        (!candidates.contains(asset) ||
            !WatchEpisodeName.same(asset.episodeKey, target)))
      return;
    final revision = ++_revision;
    if (this.offsetMs != offsetMs && isReady) await setReady(false, true);
    if (!_owns(revision)) return;
    this.offsetMs = offsetMs.clamp(-3600000, 3600000);
    _phase(WatchPhase.preparing);
    if (asset != null || openAlternative != null) {
      final previous = _pendingMedia;
      final operation = () async {
        await previous;
        if (!_owns(revision)) return false;
        return asset != null
            ? openAsset(asset, () => _owns(revision))
            : openAlternative!(() => _owns(revision));
      }();
      _pendingMedia = operation.then<void>((_) {}, onError: (Object _) {});
      try {
        if (!await operation ||
            !isPlayable() ||
            (target != null &&
                !WatchEpisodeName.same(currentEpisode(), target))) {
          if (_owns(revision)) _phase(WatchPhase.preparationFailed);
          return;
        }
      } catch (_) {
        if (_owns(revision)) _phase(WatchPhase.preparationFailed);
        return;
      }
    }
    if (!_owns(revision)) return;
    _approved = target;
    _approvedMedia = mediaIdentity?.call();
    _approvedCurrent = true;
    _initial = true;
    await _follow();
  }

  Future<void> publishCurrent({bool explicitlyRequested = false}) async {
    final key = currentEpisode();
    if (!canPublishCurrent && !(explicitlyRequested && canPublishManually))
      return;
    if (key == null || WatchEpisodeName.encode(key) == null || !isPlayable())
      return;
    _revision++;
    target = key;
    ambiguousTarget = false;
    _approved = key;
    _approvedMedia = mediaIdentity?.call();
    _approvedCurrent = true;
    candidates = const [];
    offsetMs = 0;
    _initial = false;
    _phase(WatchPhase.ready);
    await announce(key, moveClock: true);
    if (isReady && WatchEpisodeName.same(target, key))
      await setReady(true, true);
  }

  bool get canPublishCurrent =>
      snapshot &&
      isPlayable() &&
      _canEncodeCurrent() &&
      ((phase == WatchPhase.ready && target != null) ||
          (phase == WatchPhase.waitingForHost && !_roomHasOthers));
  bool get canPublishManually =>
      snapshot &&
      target == null &&
      phase == WatchPhase.waitingForHost &&
      isPlayable() &&
      _canEncodeCurrent();

  bool _canEncodeCurrent() {
    final key = currentEpisode();
    return key != null && WatchEpisodeName.encode(key) != null;
  }

  bool get isReady => phase == WatchPhase.ready && snapshot;
  bool get canDrive =>
      isReady &&
      _sameMedia &&
      isPlayable() &&
      !localPause &&
      (target == null || WatchEpisodeName.same(currentEpisode(), target));

  Future<void> close() async {
    _epoch++;
    _revision++;
    snapshot = false;
    await _pendingMedia;
    await _clockSettled?.future;
  }

  void holdLocalPause() {
    if (!isReady && !localPause) {
      localPause = true;
      onChanged();
    }
  }

  void clearLocalPause() {
    if (!localPause) return;
    localPause = false;
    onChanged();
  }

  Future<void> resumeFollowing() async {
    if (!localPause) return;
    clearLocalPause();
    _initial = true;
    await _follow();
  }

  bool _owns(int revision) => snapshot && _revision == revision;

  Future<void> _follow() async {
    if (_clockSettled != null) return;
    final settled = _clockSettled = Completer<void>();
    try {
      while (snapshot &&
          _approvedCurrent &&
          _sameMedia &&
          !_waitingForClock &&
          (target == null || WatchEpisodeName.same(currentEpisode(), target)) &&
          (phase == WatchPhase.preparing || phase == WatchPhase.ready)) {
        final clock = _clock;
        if (clock == null ||
            ((!_initial || localPause) && clock.sequence == _appliedSequence)) {
          break;
        }
        final revision = _revision;
        final initial = _initial;
        bool ownsClock() =>
            _owns(revision) && _sameMedia && identical(_clock, clock);
        if (!localPause) {
          try {
            await applyClock(
              clock,
              offsetMs,
              initial,
              () => ownsClock() && !localPause,
            );
          } catch (_) {
            if (!ownsClock() || localPause) continue;
            _phase(WatchPhase.preparationFailed);
            break;
          }
          // Keep the initial alignment pending when a newer clock supersedes
          // this one during a seek, or when the user pauses locally.
          if (!ownsClock() || localPause) continue;
          _initial = false;
        }
        _appliedSequence = clock.sequence;
        if (_owns(revision) && !isReady) {
          _phase(WatchPhase.ready);
          final key = target;
          if (key != null) await announce(key, moveClock: false);
          if (_owns(revision)) await setReady(true, true);
        }
      }
    } finally {
      _clockSettled = null;
      settled.complete();
    }
  }

  void _phase(WatchPhase phase) {
    this.phase = phase;
    onChanged();
  }
}

String newWatchVisitId(List<int> randomBytes) =>
    base64Url.encode(randomBytes).replaceAll('=', '');
