import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/checkout_service.dart';
import 'package:fluxpoint/core/services/refill_outcome.dart';
import 'package:fluxpoint/core/services/samgyup_service.dart';

void main() {
  group('classifyRefillError', () {
    test('uncounted refill is SENT (kitchen has it), not rejected', () {
      final o = classifyRefillError(
        const RefillUncountedException('sent, but not counted'),
      );
      expect(o.status, 'sent');
      expect(o.reason, isNull);
      expect(o.flagManager, isTrue);
    });

    test('unknown outcome needs reconciliation, never rejected', () {
      final o = classifyRefillError(
        const RefillOutcomeUnknownException('could not confirm'),
      );
      expect(o.status, kRefillStatusNeedsReconciliation);
      expect(o.reason, 'unknown_outcome');
      expect(o.flagManager, isTrue);
    });

    test('a pre-send validation failure is rejected with a short code', () {
      final o = classifyRefillError(
        const SamgyupException('Only 2 more Pork allowed for this table.'),
      );
      expect(o.status, 'rejected');
      expect(o.reason, 'could_not_send');
      expect(o.flagManager, isFalse);
    });

    test('an unexpected error is not rejected and leaks no raw text', () {
      final o = classifyRefillError(
        StateError('PostgrestException(code: 42501, secret detail)'),
      );
      expect(o.status, kRefillStatusNeedsReconciliation);
      expect(o.reason, 'unknown_outcome');
      expect(o.reason, isNot(contains('Postgrest')));
    });

    test('no outcome ever carries exception text as its reason', () {
      const raw = 'relation "orders" does not exist';
      for (final e in <Object>[
        const SamgyupException(raw),
        const RefillUncountedException(raw),
        const RefillOutcomeUnknownException(raw),
        Exception(raw),
      ]) {
        expect(classifyRefillError(e).reason ?? '', isNot(contains(raw)));
      }
    });
  });

  group('CheckoutResult.error', () {
    test('outcomeUnknown defaults to false', () {
      expect(CheckoutResult.error('x').outcomeUnknown, isFalse);
    });
    test('outcomeUnknown can be set', () {
      expect(
        CheckoutResult.error('x', outcomeUnknown: true).outcomeUnknown,
        isTrue,
      );
    });
  });
}
