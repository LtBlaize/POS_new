// lib/features/inventory/stock_report.dart
//
// Rows and CSV for the "low stock" and "out of stock" downloads. Products with
// variants are listed one line per variant that needs restocking.

import 'inventory_service.dart';

class StockReportRow {
  final String name;
  final String variant;
  final String category;
  final String barcode;
  final String sku;
  final int stock;
  final int lowStockLevel;

  const StockReportRow({
    required this.name,
    required this.variant,
    required this.category,
    required this.barcode,
    required this.sku,
    required this.stock,
    required this.lowStockLevel,
  });
}

/// Out of stock means 0 or less. Low means above 0 and at or below the low
/// stock level. Products that do not track inventory are never listed.
List<StockReportRow> stockReportRows(
  List<InventoryEntry> entries, {
  required bool outOfStock,
}) {
  final rows = <StockReportRow>[];

  for (final entry in entries) {
    final p = entry.product;
    if (!p.trackInventory) continue;
    final level = entry.lowStockThreshold;
    bool wanted(int stock) =>
        outOfStock ? stock <= 0 : stock > 0 && stock <= level;

    void add(String variant, String? barcode, String? sku, int stock) {
      if (!wanted(stock)) return;
      rows.add(
        StockReportRow(
          name: p.name,
          variant: variant,
          category: p.category,
          barcode: barcode ?? '',
          sku: sku ?? '',
          stock: stock,
          lowStockLevel: level,
        ),
      );
    }

    if (p.hasVariants) {
      for (final v in p.activeVariants) {
        add(v.name, v.barcode, v.sku, v.stockQuantity);
      }
    } else {
      add('', p.barcode, p.sku, p.stockQuantity);
    }
  }

  rows.sort((a, b) {
    final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return byName != 0 ? byName : a.variant.compareTo(b.variant);
  });
  return rows;
}

/// Starts with a byte order mark so Excel reads letters like n-tilde correctly.
String stockReportCsv(List<StockReportRow> rows) {
  String escape(String v) =>
      v.contains(RegExp('[,"\r\n]')) ? '"${v.replaceAll('"', '""')}"' : v;

  final buffer =
      StringBuffer('\uFEFF')
        ..writeln('name,variant,category,barcode,sku,stock,low_stock_level');
  for (final r in rows) {
    buffer.writeln(
      [
        escape(r.name),
        escape(r.variant),
        escape(r.category),
        escape(r.barcode),
        escape(r.sku),
        r.stock,
        r.lowStockLevel,
      ].join(','),
    );
  }
  return buffer.toString();
}
