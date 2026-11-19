// lib/core/utils/samgyup_clock.dart
//
// Pure functions: session clock state and overtime from the event log.
// No Flutter, Riverpod or clock access: callers pass `now`
// (use TrustedClock.now() in the app).
//
// Rules
//   * Events replay in (occurredAt, id) order, so arrival order from sync
//     doesn't matter.
//   * start begins running; pause/resume toggle; a pause while not running or
//     a resume while running is ignored (a replayed duplicate can't corrupt
//     the total); stop ends the clock and later events are ignored; extend
//     adds minutes at any point before stop.
//   * Overtime counts from the end of (time limit + extensions + grace), in
//     whole blocks rounded UP, per guest package:
//         blocks = ceil(secondsOver / (blockMinutes * 60))
//         charge = blocks * overtimeFeeCents * headCount
//   * Inactive guest packages never charge.

import '../models/samgyup.dart';

class ClockState {
  /// Time actually spent running (pauses excluded).
  final Duration active;

  /// Sum of 'extend' minutes.
  final int extensionMinutes;

  /// True while the clock is counting.
  final bool running;

  /// True when started, not stopped, and currently paused.
  final bool paused;

  /// True once a stop event exists.
  final bool stopped;

  final DateTime? startedAt;

  const ClockState({
    required this.active,
    required this.extensionMinutes,
    required this.running,
    required this.paused,
    required this.stopped,
    required this.startedAt,
  });

  static const empty = ClockState(
    active: Duration.zero,
    extensionMinutes: 0,
    running: false,
    paused: false,
    stopped: false,
    startedAt: null,
  );
}

ClockState computeClock(List<ClockEvent> events, DateTime now) {
  final sorted = [...events]..sort((a, b) {
    final c = a.occurredAt.compareTo(b.occurredAt);
    return c != 0 ? c : a.id.compareTo(b.id);
  });

  DateTime? startedAt;
  DateTime? runningSince;
  var active = Duration.zero;
  var extension = 0;
  var stopped = false;

  for (final e in sorted) {
    if (stopped) break;
    switch (e.type) {
      case ClockEventType.start:
        if (startedAt == null) {
          startedAt = e.occurredAt;
          runningSince = e.occurredAt;
        }
      case ClockEventType.pause:
        if (runningSince != null) {
          active += _nonNegative(e.occurredAt.difference(runningSince));
          runningSince = null;
        }
      case ClockEventType.resume:
        if (startedAt != null && runningSince == null) {
          runningSince = e.occurredAt;
        }
      case ClockEventType.extend:
        if (startedAt != null) extension += e.minutes ?? 0;
      case ClockEventType.stop:
        if (runningSince != null) {
          active += _nonNegative(e.occurredAt.difference(runningSince));
          runningSince = null;
        }
        if (startedAt != null) stopped = true;
    }
  }

  final running = runningSince != null && !stopped;
  if (running) active += _nonNegative(now.difference(runningSince));

  return ClockState(
    active: active,
    extensionMinutes: extension,
    running: running,
    paused: startedAt != null && !running && !stopped,
    stopped: stopped,
    startedAt: startedAt,
  );
}

Duration _nonNegative(Duration d) => d.isNegative ? Duration.zero : d;

/// Time left for [g] before overtime begins (zero once past it).
Duration remainingFor(GuestPackage g, ClockState c) {
  final allowed = Duration(
    minutes: g.timeLimitMinutes + c.extensionMinutes + g.graceMinutes,
  );
  final left = allowed - c.active;
  return left.isNegative ? Duration.zero : left;
}

int overtimeBlocks(GuestPackage g, ClockState c) {
  final allowed = Duration(
    minutes: g.timeLimitMinutes + c.extensionMinutes + g.graceMinutes,
  );
  final over = c.active - allowed;
  if (over <= Duration.zero) return 0;
  final blockSeconds = g.overtimeBlockMinutes * 60;
  return (over.inSeconds + blockSeconds - 1) ~/ blockSeconds;
}

int overtimeCentsFor(GuestPackage g, ClockState c) =>
    g.isActive ? overtimeBlocks(g, c) * g.overtimeFeeCents * g.headCount : 0;

int sessionOvertimeCents(List<GuestPackage> guests, ClockState c) =>
    guests.fold(0, (sum, g) => sum + overtimeCentsFor(g, c));