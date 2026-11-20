// test/features/pos/split_bill_logic_test.dart
//
// Run: flutter test test/features/pos/split_bill_logic_test.dart
//
// Tests the UI-free item-assignment logic in
// lib/features/pos/dialogs/splits_notifier.dart.
//
// Invariants checked throughout:
//   1. Splitting a bill never changes the grand total.
//   2. Splitting never loses or invents a unit.
//   3. The bill is only payable when every split has at least one item.

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/cart_item.dart';
import 'package:fluxpoint/core/models/product.dart';
import 'package:fluxpoint/core/models/product_variant.dart';
import 'package:fluxpoint/features/pos/dialogs/splits_notifier.dart';

// -- Helpers ------------------------------------------------------------

Product _product(String id, {double price = 100.0}) => Product(
  id: id,
  businessId: 'biz-1',
  name: 'Product $id',
  price: price,
  category: 'Food',
  trackInventory: false,
  sendToKitchen: false,
  costPrice: 40.0,
);

ProductVariant _variant(String id, String productId, {double delta = 50.0}) =>
    ProductVariant(
      id: id,
      productId: productId,
      name: 'Variant $id',
      priceDelta: delta,
      costPrice: 60.0,
    );

CartItem _item(Product p, int qty, {ProductVariant? variant}) =>
    CartItem(product: p, selectedVariant: variant, quantity: qty);

double _grandTotal(SplitsNotifier n) {
  var total = 0.0;
  for (var i = 0; i < n.state.length; i++) {
    total += n.totalForSplit(i);
  }
  return total;
}

int _units(SplitsNotifier n) => n.state.fold<int>(
  0,
  (s, split) => s + split.fold<int>(0, (ss, i) => ss + i.quantity),
);

// -- Tests --------------------------------------------------------------

void main() {
  group('initial state', () {
    test('everything starts in split 0, split 1 is empty, not payable', () {
      final cart = [_item(_product('a'), 3), _item(_product('b'), 1)];
      final n = SplitsNotifier(cart);

      expect(n.state.length, 2);
      expect(n.state[0].length, 2);
      expect(n.state[1], isEmpty);
      expect(n.isValid, isFalse);
    });
  });

  group('moveItem', () {
    test('moving one unit of a multi-quantity line splits it 2 + 1', () {
      final cart = [_item(_product('a'), 3), _item(_product('b'), 1)];
      final n = SplitsNotifier(cart);
      final before = _grandTotal(n);

      n.moveItem(cart[0], 0, 1);

      expect(n.state[0].firstWhere((c) => c.product.id == 'a').quantity, 2);
      expect(n.state[1].single.product.id, 'a');
      expect(n.state[1].single.quantity, 1);
      expect(n.isValid, isTrue);
      expect(_units(n), 4);
      expect(_grandTotal(n), closeTo(before, 0.001));
    });

    test('moving the last unit removes the line from the source split', () {
      final cart = [_item(_product('a'), 3), _item(_product('b'), 1)];
      final n = SplitsNotifier(cart);

      n.moveItem(cart[1], 0, 1);

      expect(n.state[0].map((c) => c.product.id), ['a']);
      expect(n.state[1].map((c) => c.product.id), ['b']);
    });

    test('moving two units one at a time merges into one line', () {
      final cart = [_item(_product('a'), 3)];
      final n = SplitsNotifier(cart);

      n.moveItem(cart[0], 0, 1);
      n.moveItem(cart[0], 0, 1);

      expect(n.state[0].single.quantity, 1);
      expect(n.state[1].single.quantity, 2);
    });

    test('from == to is a no-op', () {
      final cart = [_item(_product('a'), 2)];
      final n = SplitsNotifier(cart);
      final before = n.state;

      n.moveItem(cart[0], 0, 0);

      expect(n.state, same(before));
    });

    test('moving an item that is not in the source split is ignored', () {
      final cart = [_item(_product('a'), 2)];
      final n = SplitsNotifier(cart);
      final before = _grandTotal(n);

      n.moveItem(cart[0], 1, 0); // split 1 is empty

      expect(n.state[0].single.quantity, 2);
      expect(_grandTotal(n), closeTo(before, 0.001));
    });

    test('moving everything out leaves split 0 empty and not payable', () {
      final cart = [_item(_product('a'), 2)];
      final n = SplitsNotifier(cart);

      n.moveItem(cart[0], 0, 1);
      n.moveItem(cart[0], 0, 1);

      expect(n.state[0], isEmpty);
      expect(n.isValid, isFalse);
      expect(_units(n), 2);
    });
  });

  group('setSplitCount', () {
    test('count below 2 is ignored', () {
      final n = SplitsNotifier([_item(_product('a'), 2)]);
      n.setSplitCount(1);
      expect(n.state.length, 2);
    });

    test('growing adds empty splits and the bill is not payable yet', () {
      final n = SplitsNotifier([_item(_product('a'), 2)]);
      n.setSplitCount(3);

      expect(n.state.length, 3);
      expect(n.state[2], isEmpty);
      expect(n.isValid, isFalse);
    });

    test('shrinking returns orphaned items to split 0 without loss', () {
      final cart = [_item(_product('a'), 3)];
      final n = SplitsNotifier(cart);
      final before = _grandTotal(n);

      n.setSplitCount(3);
      n.moveItem(cart[0], 0, 2);
      n.setSplitCount(2);

      expect(n.state.length, 2);
      expect(n.state[0].single.quantity, 3);
      expect(_units(n), 3);
      expect(_grandTotal(n), closeTo(before, 0.001));
    });

    test('three-way split is payable only when all three have items', () {
      final cart = [
        _item(_product('a'), 2),
        _item(_product('b'), 1),
        _item(_product('c'), 1),
      ];
      final n = SplitsNotifier(cart);
      n.setSplitCount(3);

      n.moveItem(cart[1], 0, 1);
      expect(n.isValid, isFalse); // split 2 still empty

      n.moveItem(cart[2], 0, 2);
      expect(n.isValid, isTrue);
    });
  });

  group('variants', () {
    // EXPECTED TO FAIL until moveItem / setSplitCount match lines on
    // product id AND variant id (and notes), not product id alone.
    test('moving a Large unit does not touch the Regular line', () {
      final p = _product('a');
      final regular = _item(p, 2);
      final large = _item(p, 2, variant: _variant('v-large', 'a'));
      final n = SplitsNotifier([regular, large]);
      final before = _grandTotal(n);

      n.moveItem(large, 0, 1);

      // Split 1 holds exactly one Large unit.
      expect(n.state[1].single.selectedVariant?.id, 'v-large');
      expect(n.state[1].single.quantity, 1);
      // The Regular line is untouched.
      final regularLine = n.state[0].where((c) => c.selectedVariant == null);
      expect(regularLine.single.quantity, 2);
      // Nothing lost, nothing invented.
      expect(_units(n), 4);
      expect(_grandTotal(n), closeTo(before, 0.001));
    });
  });

  group('line fields survive a move', () {
    // EXPECTED TO FAIL until moveItem rebuilds lines with EVERY CartItem
    // field (round, kitchenStatus, promoId, lineKind, guestPackageId).
    test('round and kitchen status are kept on both halves of a line', () {
      final line = CartItem(
        product: _product('a'),
        quantity: 3,
        round: 2,
        kitchenStatus: 'served',
      );
      final n = SplitsNotifier([line]);

      n.moveItem(line, 0, 1);

      for (final half in [n.state[0].single, n.state[1].single]) {
        expect(half.round, 2);
        expect(half.kitchenStatus, 'served');
      }
    });

    test('service lines keep their lineKind', () {
      final pkg = CartItem(
        product: _product('pkg'),
        quantity: 4,
        lineKind: 'package',
      );
      final n = SplitsNotifier([pkg]);

      n.moveItem(pkg, 0, 1);

      expect(n.state[0].single.lineKind, 'package');
      expect(n.state[1].single.lineKind, 'package');
    });
  });

  group('fixed discounts belong to the line, so they are shared out', () {
    test('moving one unit takes its share of the discount, not a copy', () {
      // 3 x 100 with a flat 30 off = 270.
      final line = CartItem(
        product: _product('a'),
        quantity: 3,
        discountAmount: 30,
      );
      expect(line.discountValue, 30); // guard: default type is fixed
      final n = SplitsNotifier([line]);

      n.moveItem(line, 0, 1);

      expect(n.totalForSplit(0), closeTo(180, 0.001)); // 2 x 100 - 20
      expect(n.totalForSplit(1), closeTo(90, 0.001)); //  1 x 100 - 10
      expect(_grandTotal(n), closeTo(270, 0.001));
    });

    test('moving every unit one by one never changes the total', () {
      // 100 / 3 does not divide evenly: the last unit takes the remainder.
      final line = CartItem(
        product: _product('a'),
        quantity: 3,
        discountAmount: 100,
      );
      final n = SplitsNotifier([line]);

      for (var i = 0; i < 3; i++) {
        n.moveItem(line, 0, 1);
        expect(_grandTotal(n), closeTo(200, 0.001));
      }

      expect(n.state[1].single.discountAmount, closeTo(100, 0.001));
      expect(n.state[1].single.total, closeTo(200, 0.001));
    });

    test('orphans keep their discount share when splits are reduced', () {
      final line = CartItem(
        product: _product('a'),
        quantity: 3,
        discountAmount: 30,
      );
      final n = SplitsNotifier([line]);

      n.setSplitCount(3);
      n.moveItem(line, 0, 2);
      n.setSplitCount(2);

      expect(n.state[0].single.quantity, 3);
      expect(n.state[0].single.total, closeTo(270, 0.001));
    });
  });

  group('lines that differ stay separate', () {
    test('same product in different rounds is not merged', () {
      final p = _product('a');
      final r1 = CartItem(product: p, quantity: 2, round: 1);
      final r2 = CartItem(product: p, quantity: 2, round: 2);
      final n = SplitsNotifier([r1, r2]);

      n.moveItem(r2, 0, 1);

      expect(n.state[1].single.round, 2);
      expect(n.state[0].firstWhere((c) => c.round == 1).quantity, 2);
      expect(n.state[0].firstWhere((c) => c.round == 2).quantity, 1);
    });
  });

  group('allocate: order discount / tip shared across splits', () {
    int cents(List<double> xs) =>
        (xs.fold<double>(0, (a, b) => a + b) * 100).round();

    test('three equal splits of 100 add up to exactly 100.00', () {
      final shares = SplitsNotifier.allocate(100, [100, 100, 100]);

      expect(cents(shares), 10000);
      for (final s in shares) {
        expect(s, anyOf(closeTo(33.33, 1e-9), closeTo(33.34, 1e-9)));
      }
    });

    test('shares follow the weights', () {
      final shares = SplitsNotifier.allocate(90, [100, 200]);

      expect(shares[0], closeTo(30, 1e-9));
      expect(shares[1], closeTo(60, 1e-9));
    });

    test('always adds up to the amount, whatever the weights', () {
      for (final amount in [0.01, 1.0, 99.99, 250.5, 1234.56]) {
        for (final weights in [
          [1.0, 1.0, 1.0],
          [10.0, 20.0, 30.0, 40.0],
          [7.0, 13.0],
          [0.5, 99.5, 3.0],
        ]) {
          final shares = SplitsNotifier.allocate(amount, weights);
          expect(
            cents(shares),
            (amount * 100).round(),
            reason: '$amount over $weights',
          );
          expect(shares.every((s) => s >= 0), isTrue);
        }
      }
    });

    test('zero amount gives zero shares', () {
      expect(SplitsNotifier.allocate(0, [50, 50]), [0.0, 0.0]);
    });

    test('all-zero weights give everything to the first split', () {
      expect(SplitsNotifier.allocate(10, [0, 0]), [10.0, 0.0]);
    });
  });
}