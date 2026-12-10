// lib/features/samgyup/table_timer_widgets.dart
//
// Floor-plan timers for Samgyup mode:
//   TableTimerPill     replaces the "Busy" label on a table tile
//   SamgyupAlertStrip  banner listing tables that are about to run out
//                      or are already in overtime
//
// Data is read from SQLite once per Samgyup revision (any local write or
// pull-merge); the countdown itself is recomputed every second from the
// clock events, so it never drifts and costs no queries.

import 'package:fluxpoint/shared/table_label.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/samgyup.dart';
import '../../core/providers/app_context_provider.dart';
import '../../core/services/samgyup_repository.dart';
import '../../core/utils/samgyup_clock.dart';
import '../../core/utils/trusted_clock.dart';
import '../../shared/widgets/app_colors.dart';
import '../tables/table_provider.dart';

/// The tile pill turns amber at or below this much time left.
const kTableWarnAt = Duration(minutes: 10);

/// Tables appear in the alert strip at or below this much time left.
const kTableAlertAt = Duration(minutes: 5);

enum TableTimerKind { notStarted, running, paused, overtime, stopped }

class TableTimerSnapshot {
  final TableTimerKind kind;

  /// Running / paused: time until the earliest guest package runs out.
  final Duration left;

  /// Overtime: how far past that point the table is.
  final Duration over;

  const TableTimerSnapshot(
    this.kind, {
    this.left = Duration.zero,
    this.over = Duration.zero,
  });
}

class TableTimerInfo {
  final List<ClockEvent> events;
  final List<GuestPackage> guests;
  const TableTimerInfo({required this.events, required this.guests});

  TableTimerSnapshot at(DateTime now) {
    final clock = computeClock(events, now);
    if (clock.startedAt == null || guests.isEmpty) {
      return const TableTimerSnapshot(TableTimerKind.notStarted);
    }
    if (clock.stopped) return const TableTimerSnapshot(TableTimerKind.stopped);

    // The guest package that runs out first decides the table's state.
    Duration? soonest;
    for (final g in guests) {
      final allowed = Duration(
        minutes:
            g.timeLimitMinutes + clock.extensionMinutes + g.graceMinutes,
      );
      final diff = allowed - clock.active;
      if (soonest == null || diff < soonest) soonest = diff;
    }
    final d = soonest ?? Duration.zero;

    if (clock.paused) {
      return TableTimerSnapshot(
        TableTimerKind.paused,
        left: d.isNegative ? Duration.zero : d,
      );
    }
    if (d.isNegative) {
      return TableTimerSnapshot(TableTimerKind.overtime, over: -d);
    }
    return TableTimerSnapshot(TableTimerKind.running, left: d);
  }
}

/// Open sessions keyed by table id.
final samgyupTableTimersProvider =
    FutureProvider.autoDispose<Map<String, TableTimerInfo>>((ref) async {
      ref.watch(samgyupRevisionProvider);
      final biz = ref.watch(activeBusinessIdProvider);
      if (biz == null) return <String, TableTimerInfo>{};

      final repo = ref.read(samgyupRepositoryProvider);
      final out = <String, TableTimerInfo>{};
      for (final s in await repo.openSessions(biz)) {
        final tableId = s.tableId;
        if (tableId == null) continue;
        final guests =
            (await repo.guestPackages(s.id)).where((g) => g.isActive).toList();
        out[tableId] = TableTimerInfo(
          events: await repo.clockEvents(s.id),
          guests: guests,
        );
      }
      return out;
    });

String _fmt(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Rebuilds every second while mounted.
mixin _SecondTicker<T extends StatefulWidget> on State<T> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}

// ── Tile pill ────────────────────────────────────────────────────────────────

class TableTimerPill extends ConsumerStatefulWidget {
  final String tableId;
  const TableTimerPill({super.key, required this.tableId});

  @override
  ConsumerState<TableTimerPill> createState() => _TableTimerPillState();
}

class _TableTimerPillState extends ConsumerState<TableTimerPill>
    with _SecondTicker<TableTimerPill> {
  @override
  Widget build(BuildContext context) {
    final info = ref.watch(samgyupTableTimersProvider).value?[widget.tableId];
    if (info == null) {
      // Busy with a normal tab, or the session has not loaded yet.
      return Text(
        'Busy',
        style: TextStyle(
          fontSize: 9,
          color: AppColors.danger.withValues(alpha: 0.7),
        ),
      );
    }

    final snap = info.at(TrustedClock.now().toUtc());
    final (label, bg, fg) = switch (snap.kind) {
      TableTimerKind.notStarted => ('Busy', AppColors.textSecondary, Colors.white),
      TableTimerKind.paused => ('Paused', AppColors.textSecondary, Colors.white),
      TableTimerKind.stopped => ('Pay', AppColors.info, Colors.white),
      TableTimerKind.overtime => (
        'OVER +${snap.over.inMinutes}m',
        AppColors.danger,
        Colors.white,
      ),
      TableTimerKind.running =>
        snap.left <= kTableWarnAt
            ? (_fmt(snap.left), AppColors.warning, Colors.black)
            : (_fmt(snap.left), AppColors.success, Colors.white),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        maxLines: 1,
        style: TextStyle(fontSize: 9, fontWeight: FontWeight.w800, color: fg),
      ),
    );
  }
}

// ── Alert strip ──────────────────────────────────────────────────────────────

class SamgyupAlertStrip extends ConsumerStatefulWidget {
  const SamgyupAlertStrip({super.key});

  @override
  ConsumerState<SamgyupAlertStrip> createState() => _SamgyupAlertStripState();
}

class _SamgyupAlertStripState extends ConsumerState<SamgyupAlertStrip>
    with _SecondTicker<SamgyupAlertStrip> {
  @override
  Widget build(BuildContext context) {
    final timers = ref.watch(samgyupTableTimersProvider).value;
    if (timers == null || timers.isEmpty) return const SizedBox.shrink();

    final tables = ref.watch(tableProvider);
    final now = TrustedClock.now().toUtc();

    final alerts = <({String name, TableTimerSnapshot snap})>[];
    for (final e in timers.entries) {
      final snap = e.value.at(now);
      final due =
          snap.kind == TableTimerKind.overtime ||
          (snap.kind == TableTimerKind.running && snap.left <= kTableAlertAt);
      if (!due) continue;
      alerts.add((name: tables.tableNameForUuid(e.key) ?? '?', snap: snap));
    }
    if (alerts.isEmpty) return const SizedBox.shrink();

    // Overtime first, then least time left.
    alerts.sort((a, b) {
      final ao = a.snap.kind == TableTimerKind.overtime;
      final bo = b.snap.kind == TableTimerKind.overtime;
      if (ao != bo) return ao ? -1 : 1;
      return ao
          ? b.snap.over.compareTo(a.snap.over)
          : a.snap.left.compareTo(b.snap.left);
    });

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final a in alerts)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color:
                    a.snap.kind == TableTimerKind.overtime
                        ? AppColors.danger
                        : AppColors.warning,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.alarm,
                    size: 14,
                    color:
                        a.snap.kind == TableTimerKind.overtime
                            ? Colors.white
                            : Colors.black,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    a.snap.kind == TableTimerKind.overtime
                        ? '${tableLabel(a.name)}  overtime +${a.snap.over.inMinutes}m'
                        : '${tableLabel(a.name)}  ${_fmt(a.snap.left)} left',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color:
                          a.snap.kind == TableTimerKind.overtime
                              ? Colors.white
                              : Colors.black,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}