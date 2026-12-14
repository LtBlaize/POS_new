import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/utils/refill_request_plan.dart';

void main() {
  test('parsing merges repeated products and drops bad entries', () {
    final lines = parseRefillItems([
      {'product_id': 'a', 'qty': 2},
      {'product_id': 'a', 'qty': 1},
      {'product_id': 'b', 'qty': 0},
      {'qty': 1},
      'junk',
    ]);
    expect(lines.length, 1);
    expect(lines.single.qty, 3);
    expect(parseRefillItems(null), isEmpty);
  });

  test('quantities are limited by the remaining allowance', () {
    const r = RequestedRefill('a', 3);
    expect(planRefill(r, null).accepted, 3);
    expect(planRefill(r, 2).rejected, 1);
    expect(planRefill(r, 0).accepted, 0);
    expect(planRefill(r, 1).toResult()['rejected'], 2);
  });

  test('requests expire after 15 minutes', () {
    final now = DateTime.utc(2026, 12, 14, 12);
    DateTime ago(int m) => now.subtract(Duration(minutes: m));
    expect(isRefillRequestExpired(ago(15), now), isFalse);
    expect(isRefillRequestExpired(ago(16), now), isTrue);
  });
}
