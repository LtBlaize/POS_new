// lib/core/services/refill_outcome.dart
//
// Decides what a QR refill request becomes when sending it threw. Pure logic,
// so it can be tested without Supabase.
//
//   RefillUncountedException       -> sent (kitchen has it) + flag a manager
//   RefillOutcomeUnknownException  -> needs_reconciliation
//   other SamgyupException         -> rejected (checked before anything was written)
//   anything else                  -> needs_reconciliation (cannot prove nothing was sent)
//
// The reason is always a short code. Raw exception text never reaches the
// guest-facing website.

import 'samgyup_service.dart';

const kRefillStatusNeedsReconciliation = 'needs_reconciliation';

class RefillOutcome {
  final String status;
  final String? reason;

  /// Staff should look at this one (audit log entry is written).
  final bool flagManager;
  const RefillOutcome(this.status, this.reason, {this.flagManager = false});
}

RefillOutcome classifyRefillError(Object error) {
  if (error is RefillUncountedException) {
    return const RefillOutcome('sent', null, flagManager: true);
  }
  if (error is RefillOutcomeUnknownException) {
    return const RefillOutcome(
      kRefillStatusNeedsReconciliation,
      'unknown_outcome',
      flagManager: true,
    );
  }
  if (error is SamgyupException) {
    return const RefillOutcome('rejected', 'could_not_send');
  }
  return const RefillOutcome(
    kRefillStatusNeedsReconciliation,
    'unknown_outcome',
    flagManager: true,
  );
}
