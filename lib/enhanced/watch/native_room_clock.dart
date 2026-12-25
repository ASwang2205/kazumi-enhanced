import 'watch_coordinator.dart';

/// Apply one authoritative Syncplay snapshot directly to its captured player.
/// A late native acknowledgment never schedules a second command on that player.
Future<void> applyNativeRoomClock({
  required WatchClock clock,
  required int offsetMs,
  required bool initial,
  required bool Function() isCurrent,
  required Duration Function() duration,
  required Duration Function() position,
  required bool Function() playing,
  required Future<void> Function() pause,
  required Future<void> Function() play,
  required Future<void> Function(Duration) seek,
  required void Function({bool seeked}) refresh,
  Duration timeout = const Duration(seconds: 4),
}) async {
  if (!isCurrent()) return;
  final durationMs = duration().inMilliseconds;
  if (durationMs <= 0) throw StateError('Room player is not ready');
  final targetMs = (clock.positionMs + offsetMs).clamp(0, durationMs);
  if (clock.paused && playing()) {
    await pause().timeout(timeout);
    if (!isCurrent()) return;
    refresh();
  }
  if (initial ||
      clock.seek ||
      (position().inMilliseconds - targetMs).abs() > 1000) {
    await seek(Duration(milliseconds: targetMs)).timeout(timeout);
    if (!isCurrent()) return;
    refresh(seeked: true);
  }
  if (!clock.paused && !playing()) {
    await play().timeout(timeout);
    if (!isCurrent()) return;
  }
  refresh();
}
