import 'package:flutter_test/flutter_test.dart';
// Adjust 'pos_new' to the `name:` in pubspec.yaml if different.
import 'package:fluxpoint/features/reports/discount_report_math.dart';
import 'package:fluxpoint/features/reports/reports_providers.dart';

Map<String, dynamic> _item({
  double? unit = 100,
  int qty = 1,
  Object? disc,
  String? type,
  String kind = 'item',
}) => {
  'product_name': 'X',
  'quantity': qty,
  'subtotal': 0,
  'cost_at_sale': 0,
  'unit_price': unit,
  'discount_amount': disc,
  'discount_type': type,
  'line_kind': kind,
};

Map<String, dynamic> _order({
  String staff = 'Ana',
  double total = 0,
  double? orderDisc = 0,
  List<Map<String, dynamic>> items = const [],
}) => {
  'status': 'completed',
  'paid_at': '2026-11-19T04:00:00Z',
  'total_amount': total,
  'tax_amount': 0,
  'tip_amount': 0,
  'discount_amount': orderDisc,
  'payment_method': 'cash',
  'staff_members': {'name': staff},
  'order_payments': <Map<String, dynamic>>[],
  'order_items': items,
};

DailyReport _report(List<Map<String, dynamic>> orders) =>
    buildReportForTest(orders);

void main() {
  group('summarizeItemDiscounts', () {
    test('1. fixed-amount item discount uses stored amount', () {
      final s = summarizeItemDiscounts([
        _item(unit: 100, qty: 2, disc: 30, type: 'fixed'),
      ]);
      expect(s.discount, 30);
    });

    test('2. percentage discount uses unit_price x qty', () {
      final s = summarizeItemDiscounts([
        _item(unit: 200, qty: 3, disc: 10, type: 'percentage'),
      ]);
      expect(s.discount, 60); // 600 * 10%
    });

    test('3. multiple discounted items add up', () {
      final s = summarizeItemDiscounts([
        _item(unit: 200, qty: 3, disc: 10, type: 'percentage'), // 60
        _item(unit: 100, qty: 2, disc: 30, type: 'fixed'), // 30
        _item(unit: 50, qty: 1), // none
      ]);
      expect(s.discount, 90);
    });

    test('6. free refill is complimentary, not a discount', () {
      final s = summarizeItemDiscounts([
        _item(unit: 150, qty: 3, disc: 100, type: 'percentage', kind: 'refill'),
      ]);
      expect(s.discount, 0);
      expect(s.complimentaryQty, 3);
      expect(s.complimentaryValue, 450);
    });

    test('7. ordinary product at 100% is a normal discount', () {
      final s = summarizeItemDiscounts([
        _item(unit: 80, qty: 1, disc: 100, type: 'percentage'),
      ]);
      expect(s.discount, 80);
      expect(s.complimentaryQty, 0);
      expect(s.complimentaryValue, 0);
    });

    test('8. null / missing values do not crash or invent discounts', () {
      final s = summarizeItemDiscounts([
        _item(unit: 100, qty: 1, disc: null, type: null),
        {'quantity': 2}, // nearly empty row
        _item(unit: null, qty: 1, disc: 10, type: 'percentage'), // gap
      ]);
      expect(s.discount, 0);
      expect(s.dataGaps, 1);
    });

    test('fixed discount is clamped to the line gross', () {
      final s = summarizeItemDiscounts([
        _item(unit: 50, qty: 1, disc: 999, type: 'fixed'),
      ]);
      expect(s.discount, 50);
    });
  });

  group('report totals', () {
    test('4+9. order discount is added once; gross = net + discounts', () {
      // 2 x 500 with 10% item discount (100) -> items net 900,
      // order discount 50 -> customer pays 850.
      final r = _report([
        _order(
          total: 850,
          orderDisc: 50,
          items: [_item(unit: 500, qty: 2, disc: 10, type: 'percentage')],
        ),
      ]);
      expect(r.itemDiscountTotal, 100);
      expect(r.orderDiscountTotal, 50);
      expect(r.totalDiscount, 150);
      expect(r.netSales, 850);
      expect(r.grossSales, 1000);
    });

    test('5. discounts are attributed per cashier', () {
      final r = _report([
        _order(
          staff: 'Ana',
          total: 90,
          items: [_item(unit: 100, disc: 10, type: 'fixed')],
        ),
        _order(
          staff: 'Ben',
          total: 150,
          orderDisc: 20,
          items: [_item(unit: 100, qty: 2, disc: 10, type: 'fixed')],
        ),
      ]);
      expect(r.discountByStaff['Ana'], 10);
      expect(r.discountByStaff['Ben'], 30); // 20 order + 10 item
      expect(r.totalDiscount, 40);
    });

    test('6. refills stay out of totals and staff attribution', () {
      final r = _report([
        _order(
          total: 0,
          items: [
            _item(unit: 150, qty: 3, disc: 100, type: 'percentage', kind: 'refill'),
          ],
        ),
      ]);
      expect(r.totalDiscount, 0);
      expect(r.discountByStaff, isEmpty);
      expect(r.complimentaryQty, 3);
      expect(r.complimentaryValue, 450);
    });

    test('8. null order discount is treated as 0', () {
      final r = _report([_order(total: 100, orderDisc: null)]);
      expect(r.totalDiscount, 0);
    });
  });
}
