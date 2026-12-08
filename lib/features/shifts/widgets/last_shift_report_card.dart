// lib/features/shifts/widgets/last_shift_report_card.dart
//
// Lets the signed-in cashier print their last closed shift report again.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/models/shift.dart';
import '../../../core/models/shift_report.dart';
import '../../../core/providers/app_context_provider.dart';
import '../../../core/providers/staff_provider.dart';
import '../../../core/services/shift_service.dart';
import '../../auth/auth_provider.dart';
import 'shift_report_actions.dart';

final _lastClosedShiftProvider = FutureProvider.autoDispose<CashierShift?>((
  ref,
) async {
  final businessId = ref.watch(activeBusinessIdProvider);
  final staff = ref.watch(activeStaffProvider);
  if (businessId == null || staff == null) return null;
  return ref
      .read(shiftServiceProvider)
      .lastClosedShift(businessId: businessId, staffId: staff.id);
});

class LastShiftReportCard extends ConsumerWidget {
  const LastShiftReportCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shift = ref.watch(_lastClosedShiftProvider).valueOrNull;
    if (shift == null) return const SizedBox.shrink();
    final business = ref.watch(businessProvider);

    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        children: [
          Text(
            'Last shift report · '
            '${DateFormat('MMM d, h:mm a').format(shift.closedAt!)}',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.5),
              fontSize: 12,
            ),
          ),
          const SizedBox(height: 10),
          ShiftReportActions(
            key: ValueKey(shift.id),
            dark: true,
            color: const Color(0xFFE94560),
            data: ShiftReportData(
              shift: shift,
              businessName: business?.name,
              businessAddress: business?.address,
            ),
          ),
        ],
      ),
    );
  }
}
