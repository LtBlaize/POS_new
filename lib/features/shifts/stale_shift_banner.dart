// lib/features/shifts/stale_shift_banner.dart
//
// Stale shift warning on the POS screen and the manager force-close dialog
// (FP-058, FP-032, decision D10). A shift is never closed silently: the counted
// cash and a reason are required. A manager then confirms with a PIN; a signed-in
// owner already entered theirs at the lock screen and is not asked again.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'package:fluxpoint/core/models/shift.dart';
import 'package:fluxpoint/core/models/staff.dart';
import 'package:fluxpoint/core/providers/shift_provider.dart';
import 'package:fluxpoint/core/providers/staff_provider.dart';
import 'package:fluxpoint/core/providers/stale_shifts_provider.dart';
import 'package:fluxpoint/core/services/audit_service.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';
import 'package:fluxpoint/core/services/shift_service.dart';
import 'package:fluxpoint/features/auth/manager_override_dialog.dart';

String _num(double v) => NumberFormat('#,##0.00').format(v);

class StaleShiftBanner extends ConsumerWidget {
  const StaleShiftBanner({super.key});

  Future<void> _forceClose(
    BuildContext context,
    WidgetRef ref,
    CashierShift shift,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final done = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ForceCloseDialog(shift: shift),
    );
    if (done == true) {
      messenger.showSnackBar(
        SnackBar(content: Text('Shift of ${shift.staffName} was closed.')),
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stale =
        ref.watch(staleShiftsProvider).valueOrNull ?? const <CashierShift>[];
    if (stale.isEmpty) return const SizedBox.shrink();

    final role = ref.watch(activeStaffProvider)?.role;
    final canForce = role == StaffRole.owner || role == StaffRole.manager;
    final now = DateTime.now();
    final shown = stale.take(3).toList();
    const ink = Color(0xFF5A3A00);

    return Container(
      width: double.infinity,
      color: const Color(0xFFFFF1D6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final s in shown)
            Row(
              children: [
                const Icon(Icons.schedule_rounded, size: 18, color: ink),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Shift of ${s.staffName} has been open '
                    '${formatShiftAge(shiftAge(s.openedAt, now))}. '
                    'It needs to be counted and closed.',
                    style: const TextStyle(color: ink, fontSize: 13),
                  ),
                ),
                if (canForce)
                  TextButton(
                    onPressed: () => _forceClose(context, ref, s),
                    child: const Text('Force close'),
                  ),
              ],
            ),
          if (stale.length > shown.length)
            Padding(
              padding: const EdgeInsets.only(left: 26, bottom: 2),
              child: Text(
                '+${stale.length - shown.length} more stale shifts',
                style: const TextStyle(color: ink, fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }
}

class _ForceCloseDialog extends ConsumerStatefulWidget {
  final CashierShift shift;
  const _ForceCloseDialog({required this.shift});

  @override
  ConsumerState<_ForceCloseDialog> createState() => _ForceCloseDialogState();
}

class _ForceCloseDialogState extends ConsumerState<_ForceCloseDialog> {
  final _countCtrl = TextEditingController();
  final _reasonCtrl = TextEditingController();
  final _varianceCtrl = TextEditingController();
  bool _zeroConfirmed = false;
  CountNeedsConfirmation? _needs;
  StaffMember? _approver;
  late final Future<CashierShift> _live;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _live = ref.read(shiftServiceProvider).withLiveTotals(widget.shift);
  }

  @override
  void dispose() {
    _countCtrl.dispose();
    _reasonCtrl.dispose();
    _varianceCtrl.dispose();
    super.dispose();
  }

  /// Null until a valid, non-negative number is typed. Never defaults to 0.
  double? get _count => parseCashInput(_countCtrl.text);

  Future<void> _submit() async {
    final count = _count;
    final reason = _reasonCtrl.text.trim();
    if (count == null) {
      setState(() => _error = 'Enter the counted cash.');
      return;
    }
    if (reason.length < 3) {
      setState(() => _error = 'Enter a reason for the force close.');
      return;
    }
    final n = _needs;
    if (n != null && n.needsZeroConfirm && !_zeroConfirmed) {
      setState(() => _error = 'Confirm that the count is zero.');
      return;
    }
    if (n != null && n.needsReason && _varianceCtrl.text.trim().isEmpty) {
      setState(() => _error = 'Enter the reason for the difference.');
      return;
    }
    setState(() => _error = null);

    final audit = ref.read(auditServiceProvider);
    final service = ref.read(shiftServiceProvider);
    final shift = widget.shift;
    final threshold =
        ref.read(shiftSettingsProvider).valueOrNull?.varianceThreshold;

    final active = ref.read(activeStaffProvider);
    final approver =
        _approver ??
        (active?.role == StaffRole.owner
            ? active
            : await requireManagerOverride(
              context: context,
              ref: ref,
              action: 'Force close shift of ${shift.staffName}',
            ));
    if (approver == null || !mounted) return;
    _approver = approver;

    setState(() => _busy = true);
    try {
      final closed = await service.closeShift(
        shiftId: shift.id,
        actualCashCount: count,
        notes: 'Force closed: $reason',
        closedByStaffId: approver.id,
        closedByStaffName: approver.name,
        forced: true,
        forceReason: reason,
        varianceReason:
            _varianceCtrl.text.trim().isEmpty
                ? null
                : _varianceCtrl.text.trim(),
        zeroConfirmed: _zeroConfirmed,
        varianceThreshold: threshold,
      );
      final expected = closed.expectedCashAtClose ?? 0;
      await audit.log(
        actionType: AuditAction.shiftClose,
        entityType: 'shift',
        entityId: shift.id,
        description:
            'Shift of ${shift.staffName} force closed by ${approver.name}',
        authorisedBy: approver,
        metadata: {
          'forced': true,
          'reason': reason,
          'shift_id': shift.id,
          'opened_by_staff_id': shift.staffId,
          'opened_by_staff_name': shift.staffName,
          'closed_by_staff_id': approver.id,
          'closed_by_staff_name': approver.name,
          'opened_at': shift.openedAt.toUtc().toIso8601String(),
          'expected_cash': expected,
          'counted_cash': count,
          'variance': countVariance(expected, count),
          'variance_reason':
              _varianceCtrl.text.trim().isEmpty
                  ? null
                  : _varianceCtrl.text.trim(),
          'zero_confirmed': _zeroConfirmed,
        },
      );
      if (!mounted) return;
      ref.invalidate(staleShiftsProvider);
      if (ref.read(activeStaffProvider)?.id == shift.staffId) {
        ref.invalidate(currentShiftProvider);
      }
      Navigator.of(context).pop(true);
    } on CountNeedsConfirmation catch (e) {
      if (!mounted) return;
      setState(() {
        _needs = e;
        _busy = false;
        _error = null;
      });
    } catch (e) {
      debugPrint('[ShiftClose] force close failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Could not close the shift. Try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final shift = widget.shift;
    final isOwner = ref.watch(activeStaffProvider)?.role == StaffRole.owner;
    final age = formatShiftAge(shiftAge(shift.openedAt, DateTime.now()));
    return AlertDialog(
      title: Text('Force close shift of ${shift.staffName}'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Open for $age.'),
              const SizedBox(height: 10),
              FutureBuilder<CashierShift>(
                future: _live,
                builder: (context, snap) {
                  if (snap.hasError) {
                    return const Text(
                      'Could not load the expected cash. '
                      'You can still close the shift with the counted cash.',
                    );
                  }
                  final live = snap.data;
                  if (live == null) {
                    return const LinearProgressIndicator();
                  }
                  final expected = expectedCashFrom(
                    openingCash: live.openingCash,
                    cashSales: live.cashSales,
                    creditsPaid: live.creditsPaid,
                    expenses: live.expenses,
                  );
                  return Text(
                    'Expected in drawer: ${_num(expected)}',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  );
                },
              ),
              const SizedBox(height: 6),
              const Text(
                'Note: on a shift this old, expected cash includes credit '
                'payments of all cashiers in the period, so treat the '
                'difference with care.',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _countCtrl,
                enabled: !_busy,
                onChanged:
                    (_) => setState(() {
                      _needs = null;
                      _zeroConfirmed = false;
                    }),
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')),
                ],
                decoration: const InputDecoration(
                  labelText: 'Counted cash in drawer',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _reasonCtrl,
                enabled: !_busy,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Reason (required)',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_needs != null) ...[
                const SizedBox(height: 12),
                if (_needs!.needsZeroConfirm)
                  CheckboxListTile(
                    value: _zeroConfirmed,
                    onChanged:
                        _busy
                            ? null
                            : (v) =>
                                setState(() => _zeroConfirmed = v ?? false),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      'Nothing was counted. Expected in drawer: '
                      '${_num(_needs!.expected)}. I confirm the count is zero.',
                    ),
                  ),
                if (_needs!.needsReason)
                  TextField(
                    controller: _varianceCtrl,
                    enabled: !_busy,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'Reason for the difference (required)',
                      border: OutlineInputBorder(),
                    ),
                  ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: const TextStyle(color: Colors.red)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _busy ? null : _submit,
          child:
              _busy
                  ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : Text(isOwner ? 'Close shift' : 'Manager PIN and close'),
        ),
      ],
    );
  }
}
