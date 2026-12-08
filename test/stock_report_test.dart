import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/product.dart';
import 'package:fluxpoint/core/models/product_variant.dart';
import 'package:fluxpoint/features/inventory/inventory_service.dart';
import 'package:fluxpoint/features/inventory/stock_report.dart';

InventoryEntry entry(
  String name,
  int stock, {
  bool track = true,
  List<ProductVariant> variants = const [],
}) => InventoryEntry(
  product: Product(
    id: name,
    businessId: 'b',
    name: name,
    price: 1,
    stockQuantity: stock,
    trackInventory: track,
    variants: variants,
  ),
);

ProductVariant variant(String name, int stock) =>
    ProductVariant(id: name, productId: 'p', name: name, stockQuantity: stock);

void main() {
  final entries = [
    entry('Empty', 0),
    entry('Few', 5),
    entry('Plenty', 6),
    entry('Untracked', 0, track: false),
    entry('Shirt', 99, variants: [variant('S', 0), variant('M', 2)]),
  ];

  List<String> names(bool out) => [
    for (final r in stockReportRows(entries, outOfStock: out))
      '${r.name}|${r.variant}',
  ];

  test('out of stock lists only items and variants at zero', () {
    expect(names(true), ['Empty|', 'Shirt|S']);
  });

  test('low stock lists items above zero up to the level', () {
    expect(names(false), ['Few|', 'Shirt|M']);
  });

  test('CSV escapes commas and quotes', () {
    final csv = stockReportCsv(
      stockReportRows([entry('Rice, 5" bag', 0)], outOfStock: true),
    );
    expect(csv, contains('"Rice, 5"" bag",'));
  });
}
