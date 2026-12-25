import 'dart:async';

import 'models.dart';

enum PlaybackState { preparing, playing, buffering, paused, failed, closed }

/// Generation and resource owner; does not create a second playback clock.
class PlaybackSession {
  int _sessionId = 0;
  PlaybackSource? _source;
  Completer<void> _cancelled = Completer<void>()..complete();
  PlaybackState _state = PlaybackState.closed;
  int _positionMs = 0;
  double _speed = 1;
  String? _error;
  int get sessionId => _sessionId;
  PlaybackSource? get source => _source;
  PlaybackState get state => _state;
  int get positionMs => _positionMs;
  double get speed => _speed;
  String? get error => _error;
  Future<void> get cancelled => _cancelled.future;
  bool isCurrent(int id) => id == _sessionId && _source != null;

  Future<int> switchTo(PlaybackSource source) async {
    final previous = _source;
    _cancel();
    final id = ++_sessionId;
    _source = source;
    _cancelled = Completer<void>();
    _state = PlaybackState.preparing;
    _positionMs = source.positionMs;
    _speed = 1;
    _error = null;
    if (!identical(previous, source)) await _release(previous);
    return id;
  }

  bool update(
    int id, {
    PlaybackState? state,
    int? positionMs,
    double? speed,
    String? error,
  }) {
    if (!isCurrent(id)) return false;
    if (state != null) {
      _state = state;
      _error = null;
    }
    if (positionMs != null && positionMs >= 0) _positionMs = positionMs;
    if (speed != null && speed.isFinite && speed > 0) _speed = speed;
    if (error != null) _error = error;
    return true;
  }

  Future<void> close() async {
    final previous = _source;
    _cancel();
    ++_sessionId;
    _source = null;
    _state = PlaybackState.closed;
    _positionMs = 0;
    _speed = 1;
    _error = null;
    await _release(previous);
  }

  void _cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> _release(PlaybackSource? previous) async {
    try {
      await previous?.release?.call();
    } catch (_) {
      // The lease could already have expired. Never expose endpoint/URI errors.
    }
  }
}
