// Pure helpers for item-level discount reporting. No Flutter / Supabase
// imports so they can be unit-tested directly.
//
// Data contract (verified against order_items schema + CartItem):
//   unit_price       numeric, price of ONE unit incl. variant delta
//   quantity         integer
//   discount_amount  percent (0-100) when discount_type = 'percentage',
//                    currency amount for the WHOLE line when 'fixed'
//   discount_type    'fixed' | 'percentage'  (null/unknown => 'fixed')
//   line_kind        'item' | 'package' | 'overtime' | 'refill'
//
// orders.discount_amount is the ORDER-level discount only (computed in
// cart_provider on itemsTotal, which is already net of item discounts), so
// item discounts and order discounts are separate layers and never overlap.

/// Free refills under a Samgyup package. Stored as a normal line with a 100%
/// discount and line_kind = 'refill' (see CartItem.refill).
const String kLineKindRefill = 'refill';

double roundMoney(double v) => (v * 100).roundToDouble() / 100;

class ItemDiscountSummary {
  const ItemDiscountSummary({
    this.discount = 0,
    this.complimentaryQty = 0,
    this.complimentaryValue = 0,
    this.dataGaps = 0,
  });

  /// Ordinary item discounts (refills excluded).
  final double discount;

  /// Total quantity of free refills.
  final int complimentaryQty;

  /// Estimated retail value of free refills (unit_price x quantity).
  final double complimentaryValue;

  /// Lines whose discount or value could not be computed (e.g. unit_price
  /// missing on a percentage discount). Surfaced, never silently dropped.
  final int dataGaps;
}

double _n(dynamic v) => (v as num?)?.toDouble() ?? 0.0;

/// Summarises discounts for the `order_items` rows of ONE order.
ItemDiscountSummary summarizeItemDiscounts(Iterable<dynamic> items) {
  var discount = 0.0;
  var compQty = 0;
  var compValue = 0.0;
  var gaps = 0;

  for (final raw in items) {
    if (raw is! Map) continue;
    final kind = raw['line_kind'] as String? ?? 'item';
    final qty = (raw['quantity'] as num?)?.toInt() ?? 0;
    final unitPrice = (raw['unit_price'] as num?)?.toDouble();
    final amount = _n(raw['discount_amount']);
    final isPercent = raw['discount_type'] == 'percentage';

    if (kind == kLineKindRefill) {
      compQty += qty;
      if (unitPrice == null) {
        gaps++;
      } else {
        compValue += unitPrice * qty;
      }
      continue; // never an ordinary / staff discount
    }

    if (amount <= 0) continue;

    if (isPercent) {
      if (unitPrice == null) {
        gaps++;
        continue;
      }
      final gross = unitPrice * qty;
      final pct = amount.clamp(0.0, 100.0).toDouble();
      discount += roundMoney(gross * (pct / 100));
    } else {
      if (unitPrice == null) {
        discount += amount; // cannot clamp without a price
      } else {
        final gross = unitPrice * qty;
        discount += amount.clamp(0.0, gross < 0 ? 0.0 : gross).toDouble();
      }
    }
  }

  return ItemDiscountSummary(
    discount: roundMoney(discount),
    complimentaryQty: compQty,
    complimentaryValue: roundMoney(compValue),
    dataGaps: gaps,
  );
}
