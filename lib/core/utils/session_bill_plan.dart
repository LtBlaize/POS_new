// lib/core/utils/session_bill_plan.dart
//
// Pure rules for prepaid Samgyup dining. No Flutter, no database: the service
// loads the session's bills and these functions decide what to do with them.
//
// A session can have several bills (orders):
//   * the first bill (samgyup_sessions.order_id), made at "Start session";
//   * follow-up bills, linked by orders.samgyup_session_id, made when something
//     is added after an earlier bill was paid.
// A paid bill is never edited. At most one bill is unpaid at a time (the
// database allows one open order per table).

/// One bill of a session, as stored locally.
class SessionBill {
  final String id;
  final bool paid;
  final bool cancelled;
  final int totalCents;
  final DateTime createdAt;

  const SessionBill({
    required this.id,
    required this.paid,
    required this.cancelled,
    required this.totalCents,
    required this.createdAt,
  });

  bool get isOpen => !paid && !cancelled;
}

/// Where new bill lines should go.
class AppendTarget {
  /// The unpaid bill to add to, or null when a new bill must be made.
  final String? existingOrderId;
  const AppendTarget._(this.existingOrderId);
  const AppendTarget.existing(String orderId) : this._(orderId);
  const AppendTarget.newBill() : this._(null);

  bool get needsNewBill => existingOrderId == null;
}

/// The newest unpaid, non-cancelled bill, or null if there is none.
SessionBill? openBill(Iterable<SessionBill> bills) {
  SessionBill? best;
  for (final b in bills) {
    if (!b.isOpen) continue;
    if (best == null || b.createdAt.isAfter(best.createdAt)) best = b;
  }
  return best;
}

/// Add to the open bill if there is one, otherwise start a new bill.
AppendTarget planAppendTarget(Iterable<SessionBill> bills) {
  final open = openBill(bills);
  return open == null
      ? const AppendTarget.newBill()
      : AppendTarget.existing(open.id);
}

/// Total still owed across unpaid, non-cancelled bills.
int amountDueCents(Iterable<SessionBill> bills) =>
    bills.where((b) => b.isOpen).fold<int>(0, (s, b) => s + b.totalCents);

/// Total already collected on paid bills.
int paidSoFarCents(Iterable<SessionBill> bills) =>
    bills.where((b) => b.paid && !b.cancelled).fold<int>(
      0,
      (s, b) => s + b.totalCents,
    );

enum EndDiningBlock {
  /// The timer is still running or paused: stop it first so overtime is added.
  timerNotStopped,

  /// An unpaid bill still has money on it.
  amountDue,
}

class EndDiningPlan {
  final EndDiningBlock? block;

  /// Unpaid bills whose total is zero (refill-only bills). They are settled at
  /// no charge so the session can close with nothing left open.
  final List<String> zeroBillsToSettle;

  const EndDiningPlan({this.block, this.zeroBillsToSettle = const []});

  bool get canEnd => block == null;
}

EndDiningPlan planEndDining({
  required bool timerStopped,
  required Iterable<SessionBill> bills,
}) {
  if (!timerStopped) {
    return const EndDiningPlan(block: EndDiningBlock.timerNotStopped);
  }
  final open = bills.where((b) => b.isOpen).toList();
  if (open.any((b) => b.totalCents > 0)) {
    return const EndDiningPlan(block: EndDiningBlock.amountDue);
  }
  return EndDiningPlan(zeroBillsToSettle: [for (final b in open) b.id]);
}
