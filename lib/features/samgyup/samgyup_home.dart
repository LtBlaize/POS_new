// lib/features/samgyup/samgyup_home.dart
//
// Samgyup landing screen: floor plan of tables, plus a Quick sale toggle for
// walk-in items. Tapping a free table starts a session; tapping a busy table
// opens its live session sheet.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/services/samgyup_service.dart';
import '../../core/services/refill_request_service.dart';

import '../../core/services/samgyup_repository.dart';
import '../../core/services/samgyup_sync_service.dart';
import '../tables/floor_plan_view.dart';
import '../tables/table_provider.dart';
import 'table_session_sheet.dart';
import 'table_timer_widgets.dart';

class SamgyupHome extends ConsumerStatefulWidget {
  final Widget quickSale;
  const SamgyupHome({super.key, required this.quickSale});

  @override
  ConsumerState<SamgyupHome> createState() => _SamgyupHomeState();
}

class _SamgyupHomeState extends ConsumerState<SamgyupHome> {
  bool _quick = false;

  @override
  void initState() {
    super.initState();
    // Frees tables whose order was paid or cancelled but whose session never
    // closed (app killed mid-checkout). Never throws.
    unawaited(ref.read(samgyupServiceProvider).reconcilePaidSessions());
  }

  /// Called by the floor plan for every table tap. The return value tells the
  /// floor plan what to do next: 'pay' / 'add' run its existing flows,
  /// 'default' falls back to its standard behaviour, null does nothing.
  Future<String?> _onTableTap(TableEntry table) async {
    final id = table.uuid;
    if (id == null) return 'default';

    final open = await ref
        .read(samgyupRepositoryProvider)
        .openSessionForTable(id);
    if (!mounted) return null;

    if (open != null) {
      // Order was cancelled elsewhere (e.g. voided from Orders): the session
      // can never be paid, so offer to close it instead of a dead-end toast.
      final oid = open.orderId;
      if (oid != null &&
          await ref.read(samgyupServiceProvider).orderIsCancelled(oid)) {
        if (!mounted) return null;
        final close = await showDialog<bool>(
          context: context,
          builder:
              (ctx) => AlertDialog(
                title: Text('Table ${table.name}'),
                content: const Text(
                  'This session\u0027s order was cancelled, so it can\u0027t '
                  'be paid. Close the session and free the table?',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Keep'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Close session'),
                  ),
                ],
              ),
        );
        if (close == true) {
          await ref.read(samgyupServiceProvider).cancelForVoidedOrder(oid);
        }
        return null;
      }
      if (!mounted) return null;
      return showTableSessionSheet(
        context,
        session: open,
        tableName: table.name,
      );
    }

    // Busy with a normal (non-Samgyup) tab: keep the standard behaviour.
    if (table.status == TableStatus.occupied) return 'default';

    final started = await showStartSessionSheet(context, table.name);
    if (!mounted || started == null) return null;
    return showTableSessionSheet(
      context,
      session: started,
      tableName: table.name,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(samgyupSyncProvider); // starts pull + realtime
    ref.watch(refillRequestProvider); // starts QR refill requests
    ref.watch(samgyupSyncProvider); // starts pull + realtime
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              Text(
                _quick ? 'Quick sale' : 'Tables',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: () => setState(() => _quick = !_quick),
                icon: Icon(
                  _quick ? Icons.table_restaurant : Icons.shopping_bag_outlined,
                  size: 16,
                ),
                label: Text(_quick ? 'Back to tables' : 'Quick sale'),
              ),
            ],
          ),
        ),
        if (!_quick) const SamgyupAlertStrip(),
        Expanded(
          child:
              _quick
                  ? widget.quickSale
                  : FloorPlanView(
                    onTableTap: _onTableTap,
                    // Live countdown on busy tiles instead of "Busy".
                    statusBuilder:
                        (t) =>
                            t.status == TableStatus.occupied && t.uuid != null
                                ? TableTimerPill(tableId: t.uuid!)
                                : null,
                    // Fired after "Add items" sets the open tab: jump to the
                    // item screen so the cashier can add to that bill.
                    onSelectTable: (_) => setState(() => _quick = true),
                  ),
        ),
      ],
    );
  }
}