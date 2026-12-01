import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';

void main() {
  group('parseCashInput', () {
    test('empty, blank and null are not a number (no default 0)', () {
      expect(parseCashInput(''), isNull);
      expect(parseCashInput('   '), isNull);
      expect(parseCashInput(null), isNull);
    });
    test('plain and thousands-separated numbers', () {
      expect(parseCashInput('120.50'), 120.5);
      expect(parseCashInput('1,234.50'), 1234.5);
      expect(parseCashInput(' 0 '), 0);
    });
    test('junk, negative and non-finite are rejected', () {
      expect(parseCashInput('abc'), isNull);
      expect(parseCashInput('.'), isNull);
      expect(parseCashInput('1.2.3'), isNull);
      expect(parseCashInput('-5'), isNull);
      expect(parseCashInput('NaN'), isNull);
      expect(parseCashInput('Infinity'), isNull);
    });
    test('an absurdly large amount is rejected as a typo', () {
      expect(parseCashInput('999999999.99'), 999999999.99);
      expect(parseCashInput('1000000000'), isNull);
    });
  });

  group('classifyCount', () {
    test('equal is ok', () {
      expect(classifyCount(1500, 1500), CountClass.ok);
    });
    test('compares whole cents, not floating point', () {
      expect(classifyCount(0.1 + 0.2, 0.3), CountClass.ok);
      expect(classifyCount(100.10, 100.10), CountClass.ok);
    });
    test('zero count is its own class', () {
      expect(classifyCount(1500, 0), CountClass.zero);
      expect(classifyCount(1500, 0.0), CountClass.zero);
    });
    test('zero is confirmed even when expected is also 0', () {
      expect(classifyCount(0, 0), CountClass.zero);
    });
    test('any difference is a variance, over or short', () {
      expect(classifyCount(1500, 1499.99), CountClass.variance);
      expect(classifyCount(1500, 1600), CountClass.variance);
    });
    test('negative expected and large values', () {
      expect(classifyCount(-150, 50), CountClass.variance);
      expect(classifyCount(-150, -150), CountClass.ok);
      expect(classifyCount(500000000, 500000000), CountClass.ok);
      expect(classifyCount(500000000, 500000001), CountClass.variance);
    });
  });

  group('countVariance', () {
    test('counted minus expected, negative is short', () {
      expect(countVariance(1500, 1495), -5);
      expect(countVariance(1500, 1510.25), 10.25);
      expect(countVariance(100.10, 105.10), 5);
    });
  });

  group('varianceNeedsReason (strictly greater than the threshold)', () {
    test('exactly at the threshold needs no reason', () {
      expect(varianceNeedsReason(100.10, 105.10, 5), isFalse);
      expect(varianceNeedsReason(100.10, 95.10, 5), isFalse);
    });
    test('one cent over needs a reason, over or short', () {
      expect(varianceNeedsReason(100, 105.01, 5), isTrue);
      expect(varianceNeedsReason(100, 94.99, 5), isTrue);
    });
    test('no variance needs no reason', () {
      expect(varianceNeedsReason(100, 100, 5), isFalse);
    });
    test('a zero count against real expected cash needs a reason too', () {
      expect(varianceNeedsReason(500, 0, 5), isTrue);
    });
    test('threshold is configurable and invalid falls back to 5.00', () {
      expect(varianceNeedsReason(100, 120, 25), isFalse);
      expect(varianceNeedsReason(100, 126, 25), isTrue);
      expect(varianceNeedsReason(100, 106, null), isTrue);
      expect(varianceNeedsReason(100, 105, -1), isFalse);
      expect(varianceNeedsReason(100, 105, double.nan), isFalse);
    });
    test('threshold 0 means any difference needs a reason', () {
      expect(varianceNeedsReason(100, 100.01, 0), isTrue);
      expect(varianceNeedsReason(100, 100, 0), isFalse);
    });
  });
}