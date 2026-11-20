// lib/features/pos/dialogs/splits_notifier.dart
//
// Item-assignment logic for the split-bill dialog, kept free of UI so it can
// be unit tested (test/features/pos/split_bill_logic_test.dart).
//
// Guarantees:
//   * Line identity = product + variant + notes + round + kitchen status +
//     line kind + promo + guest package + discount type. Different lines are
//     never merged, and no CartItem field is dropped (copyWith keeps them).
//   * A FIXED discount belongs to the whole line (see CartItem.discountValue),
//     so it is shared out with the units that move: never duplicated, never
//     lost. The last unit takes whatever remainder is left.
//   * Moving units never changes the grand total.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/cart_item.dart';

class SplitsNotifier extends StateNotifier<List<List<CartItem>>> {
  final List<CartItem> _allItems;

  SplitsNotifier(this._allItems) : super([List.from(_allItems), <CartItem>[]]);

  /// The full, unsplit cart this notifier was created with.
  List<CartItem> get allItems => _allItems;

  void setSplitCount(int count) {
    final current = state.length;
    if (count == current || count < 2) return;

    final newSplits = List.generate(
      count,
      (i) => i < current ? List<CartItem>.from(state[i]) : <CartItem>[],
    );

    // Items from removed splits go back to split 0.
    if (count < current) {
      for (int i = count; i < current; i++) {
        for (final orphan in state[i]) {
          _mergeInto(newSplits[0], orphan);
        }
      }
    }

    state = newSplits;
  }

  /// Move one unit of [item] from split [from] to split [to].
  void moveItem(CartItem item, int from, int to) {
    if (from == to) return;
    if (from < 0 || to < 0 || from >= state.length || to >= state.length) {
      return;
    }
    final splits = List.generate(
      state.length,
      (i) => List<CartItem>.from(state[i]),
    );

    final srcIdx = splits[from].indexWhere((c) => _sameLine(c, item));
    if (srcIdx < 0) return;
    final src = splits[from][srcIdx];

    // One unit leaves, taking its share of a fixed line discount with it.
    final share = _fixedShare(src, 1);
    if (src.quantity <= 1) {
      splits[from].removeAt(srcIdx);
    } else {
      splits[from][srcIdx] = src.copyWith(
        quantity: src.quantity - 1,
        discountAmount:
            _isFixed(src) ? _round2(src.discountAmount - share) : null,
      );
    }

    _mergeInto(
      splits[to],
      src.copyWith(quantity: 1, discountAmount: _isFixed(src) ? share : null),
    );

    state = splits;
  }

  double totalForSplit(int index) {
    return state[index].fold<double>(0, (s, i) => s + i.total);
  }

  bool get isValid {
    final assigned = state.fold<int>(
      0,
      (s, split) => s + split.fold(0, (ss, i) => ss + i.quantity),
    );
    final total = _allItems.fold<int>(0, (s, i) => s + i.quantity);
    return assigned == total && state.every((split) => split.isNotEmpty);
  }

  /// Shares [amount] across [weights] in whole centavos so the parts add up
  /// to exactly [amount] (largest-remainder method). Used to hand each split
  /// its part of an order-level discount or tip. All-zero weights give
  /// everything to the first part.
  static List<double> allocate(double amount, List<double> weights) {
    if (weights.isEmpty) return const [];
    final totalCents = (amount * 100).round();
    if (totalCents == 0) return List.filled(weights.length, 0.0);

    final sum = weights.fold<double>(0, (a, b) => a + b);
    if (sum <= 0) {
      return [totalCents / 100, ...List.filled(weights.length - 1, 0.0)];
    }

    final raw = [for (final w in weights) totalCents * w / sum];
    final cents = [for (final r in raw) r.floor()];
    var left = totalCents - cents.fold<int>(0, (a, b) => a + b);

    // Leftover centavos go to the biggest fractional remainders.
    final order = List<int>.generate(weights.length, (i) => i)
      ..sort((a, b) => (raw[b] - cents[b]).compareTo(raw[a] - cents[a]));
    for (var k = 0; left > 0; k = (k + 1) % order.length, left--) {
      cents[order[k]]++;
    }
    return [for (final c in cents) c / 100];
  }

  // -- helpers ------------------------------------------------------------

  // DiscountType is an enum whose names match the DB values
  // ('fixed' / 'percentage'); comparing by name avoids importing it here.
  static bool _isFixed(CartItem c) => c.discountType.wire == 'fixed';

  static double _round2(double v) => (v * 100).round() / 100;

  static bool _sameLine(CartItem a, CartItem b) =>
      a.product.id == b.product.id &&
      a.selectedVariant?.id == b.selectedVariant?.id &&
      a.notes == b.notes &&
      a.round == b.round &&
      a.kitchenStatus == b.kitchenStatus &&
      a.lineKind == b.lineKind &&
      a.promoId == b.promoId &&
      a.guestPackageId == b.guestPackageId &&
      a.discountType == b.discountType &&
      (_isFixed(a) || a.discountAmount == b.discountAmount);

  /// Share of a fixed line discount that belongs to [units] of the line.
  static double _fixedShare(CartItem line, int units) =>
      _isFixed(line) && line.quantity > 0
          ? _round2(line.discountAmount * units / line.quantity)
          : 0;

  /// Add [add] to [lines], merging into the matching line when there is one
  /// (quantities and fixed discounts are summed).
  static void _mergeInto(List<CartItem> lines, CartItem add) {
    final i = lines.indexWhere((c) => _sameLine(c, add));
    if (i < 0) {
      lines.add(add);
      return;
    }
    final c = lines[i];
    lines[i] = c.copyWith(
      quantity: c.quantity + add.quantity,
      discountAmount:
          _isFixed(c) ? _round2(c.discountAmount + add.discountAmount) : null,
    );
  }
}