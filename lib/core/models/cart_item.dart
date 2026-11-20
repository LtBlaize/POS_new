import 'product.dart';
import 'product_variant.dart';
import 'promo.dart';

// REPLACE
enum DiscountType {
  percentage('percentage'),
  fixed('fixed');

  const DiscountType(this.wire);

  /// Real member (not an extension), so it works even on dynamic values.
  /// Matches the DB values ('fixed' / 'percentage').
  final String wire;
}

class CartItem {
  final Product product;
  final ProductVariant? selectedVariant;
  int quantity;
  double discountAmount;
  DiscountType discountType;
  final double costAtSale;
  final String? notes;
  // Non-null only for a promo/bundle line. Each entry is one underlying
  // product this promo expands into — used for inventory deduction and
  // receipt/kitchen reconstruction. Null for every ordinary cart item.
  final List<PromoComponent>? promoComponents;
  final String? promoId;

  /// Which ordering round this line belongs to (persisted lines only; 1 for old data).
  final int round;

  /// pending | preparing | ready | served (per round, set by the kitchen).
  final String kitchenStatus;

  /// item | package | overtime | refill. Package/overtime are bill-only lines.
  final String lineKind;
  final String? guestPackageId;

  CartItem({
    required this.product,
    this.selectedVariant,
    this.quantity = 1,
    this.discountAmount = 0,
    this.discountType = DiscountType.fixed,
    double? costAtSale,
    this.notes,
    this.promoComponents,
    this.promoId,
    this.round = 1,
    this.kitchenStatus = 'pending',
    this.lineKind = 'item',
    this.guestPackageId,
  }) : costAtSale =
           costAtSale ??
           (selectedVariant?.costPrice != null && selectedVariant!.costPrice > 0
               ? selectedVariant.costPrice
               : product.costPrice);

  bool get isPromo => promoComponents != null;

  /// True if the kitchen has anything to cook for this line.
  bool get isServiceLine => lineKind == 'package' || lineKind == 'overtime';

  bool get hasKitchenWork =>
      !isServiceLine &&
      (isPromo
          ? promoComponents!.any((c) => c.sendToKitchen)
          : product.sendToKitchen);

  /// Package or overtime charge. Not a real product: no stock, never cooked.
  factory CartItem.service({
    required String lineKind,
    required String guestPackageId,
    required String name,
    required double unitPrice,
    required int quantity,
    int round = 1,
    String kitchenStatus = 'served',
    double discountAmount = 0,
    DiscountType discountType = DiscountType.fixed,
  }) => CartItem(
    product: Product(
      id: 'svc_${lineKind}_$guestPackageId',
      businessId: '',
      name: name,
      price: unitPrice,
      sendToKitchen: false,
      trackInventory: false,
    ),
    quantity: quantity,
    costAtSale: 0,
    discountAmount: discountAmount,
    discountType: discountType,
    round: round,
    kitchenStatus: kitchenStatus,
    lineKind: lineKind,
    guestPackageId: guestPackageId,
  );

  /// Free refill under a package: normal line with a 100% discount, so
  /// totals, receipts and readback give 0 while cost_at_sale still counts.
  factory CartItem.refill({
    required Product product,
    ProductVariant? variant,
    required int quantity,
    String? guestPackageId,
  }) => CartItem(
    product: product,
    selectedVariant: variant,
    quantity: quantity,
    discountAmount: 100,
    discountType: DiscountType.percentage,
    lineKind: 'refill',
    guestPackageId: guestPackageId,
  );

  CartItem withKitchenStatus(String s) => CartItem(
    product: product,
    selectedVariant: selectedVariant,
    quantity: quantity,
    discountAmount: discountAmount,
    discountType: discountType,
    costAtSale: costAtSale,
    notes: notes,
    promoComponents: promoComponents,
    promoId: promoId,
    round: round,
    kitchenStatus: s,
    lineKind: lineKind,
    guestPackageId: guestPackageId,
  );

  CartItem copyWith({
    int? quantity,
    double? discountAmount,
    DiscountType? discountType,
    String? notes,
    bool clearNotes = false,
  }) => CartItem(
    product: product,
    selectedVariant: selectedVariant,
    quantity: quantity ?? this.quantity,
    discountAmount: discountAmount ?? this.discountAmount,
    discountType: discountType ?? this.discountType,
    costAtSale: costAtSale,
    notes: clearNotes ? null : (notes ?? this.notes),
    promoComponents: promoComponents,
    promoId: promoId,
    round: round,
    kitchenStatus: kitchenStatus,
    lineKind: lineKind,
    guestPackageId: guestPackageId,
  );

  CartItem withRound(int r) => CartItem(
    product: product,
    selectedVariant: selectedVariant,
    quantity: quantity,
    discountAmount: discountAmount,
    discountType: discountType,
    costAtSale: costAtSale,
    notes: notes,
    promoComponents: promoComponents,
    promoId: promoId,
    round: r,
    kitchenStatus: kitchenStatus,
    lineKind: lineKind,
    guestPackageId: guestPackageId,
  );

  static DiscountType discountTypeFromString(String? s) => DiscountType.values
      .firstWhere((e) => e.name == s, orElse: () => DiscountType.fixed);

  /// Groups raw order_item-like rows [T] into CartItems. Rows sharing a
  /// non-null promo-group id become one promo CartItem (header + its
  /// components); rows with no group id are standalone items untouched.
  ///
  /// Callers supply how to read the group id off a row, how to recognize
  /// the header row within a group, and how to build a CartItem / a
  /// PromoComponent from a row — since row shape (Supabase join, local
  /// SQLite, kitchen's nested map) differs per caller.
  static List<CartItem> groupOrderItemRows<T>(
    List<T> rows, {
    required String? Function(T row) promoGroupId,
    required bool Function(T row) isHeaderRow,
    required CartItem Function(T headerOrStandaloneRow) buildItem,
    required PromoComponent Function(T componentRow) buildComponent,
  }) {
    final result = <CartItem>[];
    final groups = <String, List<T>>{};

    for (final row in rows) {
      final gid = promoGroupId(row);
      if (gid == null) {
        result.add(buildItem(row));
      } else {
        groups.putIfAbsent(gid, () => []).add(row);
      }
    }

    for (final rowsInGroup in groups.values) {
      final headerRow = rowsInGroup.firstWhere(
        isHeaderRow,
        orElse: () => rowsInGroup.first,
      );
      final componentRows = rowsInGroup.where((r) => !isHeaderRow(r)).toList();
      final header = buildItem(headerRow);
      final per = header.quantity > 0 ? header.quantity : 1;
      PromoComponent perUnit(T r) {
        final c = buildComponent(r);
        final q = c.quantity ~/ per;
        return PromoComponent(
          promoId: c.promoId,
          productId: c.productId,
          variantId: c.variantId,
          productName: c.productName,
          variantName: c.variantName,
          quantity: q < 1 ? 1 : q,
          trackInventory: c.trackInventory,
          sendToKitchen: c.sendToKitchen,
        );
      }

      result.add(
        CartItem(
          product: header.product,
          quantity: header.quantity,
          discountAmount: header.discountAmount,
          discountType: header.discountType,
          costAtSale: header.costAtSale,
          notes: header.notes,
          promoId: header.promoId,
          round: header.round,
          promoComponents: componentRows.map(perUnit).toList(),
          kitchenStatus: header.kitchenStatus,
        ),
      );
    }
    return result;
  }

  double get effectivePrice =>
      selectedVariant != null
          ? selectedVariant!.resolvedPrice(product.price)
          : product.price;

  double get rawTotal => effectivePrice * quantity;

  double get discountValue =>
      discountType == DiscountType.percentage
          ? rawTotal * (discountAmount / 100)
          : discountAmount;

  double get total => (rawTotal - discountValue).clamp(0, double.infinity);

  Map<String, dynamic> toParkedMap() => {
    'product_id': product.id,
    'product_business_id': product.businessId,
    'product_name': product.name,
    'product_price': product.price,
    'product_category': product.category,
    'product_track_inventory': product.trackInventory,
    'product_send_to_kitchen': product.sendToKitchen,
    'quantity': quantity,
    'discount_amount': discountAmount,
    'discount_type': discountType.wire,
    'variant_id': selectedVariant?.id,
    'variant_name': selectedVariant?.name,
    'variant_price_delta': selectedVariant?.priceDelta,
    'variant_cost_price': selectedVariant?.costPrice,
    'cost_at_sale': costAtSale,
    'notes': notes,
    'promo_id': promoId,
    'promo_components': promoComponents?.map((c) => c.toParkedMap()).toList(),
    'line_kind': lineKind,
    'guest_package_id': guestPackageId,
  };

  factory CartItem.fromParkedMap(Map<String, dynamic> m) {
    final variantId = m['variant_id'] as String?;
    final selectedVariant =
        variantId != null
            ? ProductVariant(
              id: variantId,
              productId: m['product_id'] as String,
              name: m['variant_name'] as String? ?? '',
              priceDelta: (m['variant_price_delta'] as num?)?.toDouble() ?? 0,
              costPrice: (m['variant_cost_price'] as num?)?.toDouble() ?? 0,
            )
            : null;

    return CartItem(
      product: Product(
        id: m['product_id'] as String,
        businessId: m['product_business_id'] as String? ?? '',
        name: m['product_name'] as String,
        price: (m['product_price'] as num).toDouble(),
        category: m['product_category'] as String? ?? '',
        trackInventory: m['product_track_inventory'] as bool? ?? false,
        sendToKitchen: m['product_send_to_kitchen'] as bool? ?? false,
      ),
      selectedVariant: selectedVariant,
      quantity: m['quantity'] as int,
      discountAmount: (m['discount_amount'] as num?)?.toDouble() ?? 0,
      discountType: DiscountType.values.firstWhere(
        (e) => e.name == m['discount_type'],
        orElse: () => DiscountType.fixed,
      ),
      costAtSale: (m['cost_at_sale'] as num?)?.toDouble() ?? 0,
      notes: m['notes'] as String?,
      promoId: m['promo_id'] as String?,
      lineKind: m['line_kind'] as String? ?? 'item',
      guestPackageId: m['guest_package_id'] as String?,
      promoComponents:
          (m['promo_components'] as List?)
              ?.cast<Map<String, dynamic>>()
              .map(PromoComponent.fromParkedMap)
              .toList(),
    );
  }
}

/// Orders lines by round and merges identical plain lines (same product,
/// variant and note) so a receipt shows "Coke x3" instead of one line per round.
/// Promos and discounted lines are left as separate lines.
List<CartItem> mergeForReceipt(List<CartItem> items) {
  final sorted =
      items.asMap().entries.toList()..sort((a, b) {
        final c = a.value.round.compareTo(b.value.round);
        return c != 0 ? c : a.key.compareTo(b.key);
      });
  final out = <CartItem>[];
  final seen = <String, int>{};
  for (final e in sorted) {
    final i = e.value;
    if (i.isPromo || i.discountAmount != 0 || i.lineKind != 'item') {
      out.add(i);
      continue;
    }
    final key = '${i.product.id}|${i.selectedVariant?.id}|${i.notes}';
    final idx = seen[key];
    if (idx == null) {
      seen[key] = out.length;
      out.add(i);
    } else {
      final o = out[idx];
      out[idx] = CartItem(
        product: o.product,
        selectedVariant: o.selectedVariant,
        quantity: o.quantity + i.quantity,
        costAtSale: o.costAtSale,
        notes: o.notes,
        round: o.round,
      );
    }
  }
  return out;
}
