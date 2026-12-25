// Pure table-visit rules for the floor plan.
//
// No Flutter, no Supabase, no local database: plain values in, a state out.
// The online loader and the offline overlay must both call deriveTableState
// so the two paths cannot drift apart. Every rule here has a unit test.

/// What a table is doing, from the point of view of the staff.
enum TableVisitState {
  /// Nobody is there. It can be seated.
  available,

  /// Seated but nothing ordered yet (warns after a few minutes).
  seatedNoOrder,

  /// An order is being served or is waiting for its bill.
  occupied,

  /// Everything is paid but the customers are still at the table.
  paidSeated,

  /// Customers gone or the bill sent out; waiting for Table Ready.
  cleaning,
}

/// The facts about one table that decide its [TableVisitState].
class TableFacts {
  const TableFacts({
    this.seatedAt,
    this.cleaningSince,
    this.hasOpenSamgyupSession = false,
    this.hasUnbilledOpenOrder = false,
    this.hasPaidOrderSinceSeated = false,
  });

  /// restaurant_tables.seated_at. Null for tables seated before this feature.
  final DateTime? seatedAt;

  /// restaurant_tables.cleaning_since.
  final DateTime? cleaningSince;

  /// A Samgyup dining session is still open on this table.
  final bool hasOpenSamgyupSession;

  /// An order that is unpaid, not cancelled and NOT billed out.
  final bool hasUnbilledOpenOrder;

  /// An order on this table was paid at or after [seatedAt].
  final bool hasPaidOrderSinceSeated;
}

/// Live work always wins: an open order or Samgyup session is never hidden
/// behind a label. Then cleaning, then the seated states, else available.
TableVisitState deriveTableState(TableFacts f) {
  if (f.hasOpenSamgyupSession || f.hasUnbilledOpenOrder) {
    return TableVisitState.occupied;
  }
  if (f.cleaningSince != null) return TableVisitState.cleaning;
  if (f.seatedAt != null) {
    return f.hasPaidOrderSinceSeated
        ? TableVisitState.paidSeated
        : TableVisitState.seatedNoOrder;
  }
  return TableVisitState.available;
}

/// The one definition of an open ticket at a table: unpaid, not cancelled and
/// not billed out. A billed-out bill waits for payment at the cashier and must
/// never block, join or be picked up by the next party at the table.
bool isOpenTicket({
  required DateTime? paidAt,
  required bool cancelled,
  required DateTime? billedOutAt,
}) => paidAt == null && !cancelled && billedOutAt == null;

/// How long a seated table may sit without an order before it turns red.
const Duration kSeatedNoOrderLimit = Duration(minutes: 3);

/// True once [limit] has passed since [seatedAt]. A device clock that is
/// behind the server (now earlier than seatedAt) never reports overdue.
bool isSeatedNoOrderOverdue({
  required DateTime now,
  required DateTime seatedAt,
  Duration limit = kSeatedNoOrderLimit,
}) => now.difference(seatedAt) >= limit;
