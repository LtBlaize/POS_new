// lib/core/utils/refill_request_plan.dart
//
// Pure rules for turning a guest's QR refill request into refill lines.
// No Flutter or database imports, so it can be tested on its own.

/// A pending request older than this is not sent to the kitchen.
const kRefillRequestTtl = Duration(minutes: 15);

class RequestedRefill {
  final String productId;
  final int qty;
  const RequestedRefill(this.productId, this.qty);
}

class PlannedRefill {
  final String productId;
  final int requested;
  final int accepted;
  const PlannedRefill(this.productId, this.requested, this.accepted);

  int get rejected => requested - accepted;

  /// Stored in refill_requests.result. The website reads `rejected`.
  Map<String, dynamic> toResult() => {
    'product_id': productId,
    'qty': requested,
    'accepted': accepted,
    'rejected': rejected,
  };
}

/// Reads refill_requests.items. Bad entries are dropped and repeated
/// products are added together.
List<RequestedRefill> parseRefillItems(Object? raw) {
  if (raw is! List) return const [];
  final totals = <String, int>{};
  for (final e in raw) {
    if (e is! Map) continue;
    final id = e['product_id'];
    final qty = e['qty'];
    if (id is! String || id.isEmpty || qty is! int || qty <= 0) continue;
    totals[id] = (totals[id] ?? 0) + qty;
  }
  return [for (final t in totals.entries) RequestedRefill(t.key, t.value)];
}

/// [remaining]: null = unlimited, 0 = not included or limit reached.
PlannedRefill planRefill(RequestedRefill r, int? remaining) {
  final accepted =
      remaining == null ? r.qty : (remaining < r.qty ? remaining : r.qty);
  return PlannedRefill(r.productId, r.qty, accepted < 0 ? 0 : accepted);
}

bool isRefillRequestExpired(DateTime createdAt, DateTime now) =>
    now.toUtc().difference(createdAt.toUtc()) > kRefillRequestTtl;
