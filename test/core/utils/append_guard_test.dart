import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/utils/append_guard.dart';

void main() {
  String? check({
    bool paid = false,
    bool cancelled = false,
    bool billedOut = false,
  }) => appendRefusal(paid: paid, cancelled: cancelled, billedOut: billedOut);

  test('an open order accepts more items', () {
    expect(check(), isNull);
  });

  test('paid, cancelled and billed-out orders refuse items', () {
    expect(check(paid: true), 'already paid');
    expect(check(cancelled: true), 'cancelled');
    expect(check(billedOut: true), 'sent to the cashier');
  });

  test('payment is reported first for a paid billed-out order', () {
    expect(check(paid: true, billedOut: true), 'already paid');
  });
}
