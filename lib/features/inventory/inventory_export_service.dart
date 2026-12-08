// lib/features/inventory/inventory_export_service.dart
import 'dart:io';
import 'dart:convert';
import 'package:file_saver/file_saver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'inventory_service.dart';
import 'stock_report.dart';

final exportServiceProvider = Provider<InventoryExportService>((ref) {
  return InventoryExportService(ref);
});

class InventoryExportService {
  final Ref _ref;
  InventoryExportService(this._ref);

  /// Returns a path when the file was saved on a phone, otherwise null.
  Future<String?> exportToCsv() async {
    final entries = _ref.read(inventoryProvider).entries;

    final buffer = StringBuffer();

    // Header row — matches import column names exactly
    buffer.writeln(
      'name,price,cost_price,stock_quantity,track_inventory,'
      'category,barcode,sku,description,send_to_kitchen',
    );

    for (final entry in entries) {
      final p = entry.product;
      buffer.writeln(
        [
          _escape(p.name),
          p.price.toStringAsFixed(2),
          p.costPrice.toStringAsFixed(2),
          p.effectiveStock,
          p.trackInventory ? 'true' : 'false',
          _escape(p.category),
          _escape(p.barcode ?? ''),
          _escape(p.sku ?? ''),
          _escape(p.description ?? ''),
          p.sendToKitchen ? 'true' : 'false',
        ].join(','),
      );
    }

    final bytes = Uint8List.fromList(utf8.encode(buffer.toString()));
    final fileName =
        'inventory_${DateTime.now().toIso8601String().substring(0, 10)}';

    if (kIsWeb) {
      await FileSaver.instance.saveFile(
        name: fileName,
        bytes: bytes,
        ext: 'csv',
        mimeType: MimeType.csv,
      );
      return null;
    } else if (Platform.isAndroid || Platform.isIOS) {
      return _saveAs(fileName, bytes);
    } else {
      // Desktop — save to downloads folder
      final dir =
          Platform.isWindows
              ? '${Platform.environment['USERPROFILE']}\\Downloads'
              : '${Platform.environment['HOME']}/Downloads';
      final file = File('$dir/$fileName.csv');
      await file.writeAsBytes(bytes);
      return file.path;
    }
  }

  /// Opens the phone's "Save" screen so the user can pick Downloads or any
  /// other folder. Returns null if they cancel.
  Future<String?> _saveAs(String fileName, Uint8List bytes) {
    return FileSaver.instance.saveAs(
      name: fileName,
      bytes: bytes,
      ext: 'csv',
      mimeType: MimeType.csv,
    );
  }

  /// Low stock or out of stock list. Phones open the "Save" screen; desktop
  /// saves to Downloads. savedTo is null if nothing was reported as saved.
  Future<({int count, String? savedTo})> exportStockReport({
    required bool outOfStock,
  }) async {
    final rows = stockReportRows(
      _ref.read(inventoryProvider).entries,
      outOfStock: outOfStock,
    );
    if (rows.isEmpty) return (count: 0, savedTo: null);

    final bytes = Uint8List.fromList(utf8.encode(stockReportCsv(rows)));
    final day = DateTime.now().toIso8601String().substring(0, 10);
    final fileName = '${outOfStock ? 'out_of_stock' : 'low_stock'}_$day';

    if (kIsWeb) {
      await FileSaver.instance.saveFile(
        name: fileName,
        bytes: bytes,
        ext: 'csv',
        mimeType: MimeType.csv,
      );
      return (count: rows.length, savedTo: null);
    }
    if (Platform.isAndroid || Platform.isIOS) {
      return (count: rows.length, savedTo: await _saveAs(fileName, bytes));
    }
    final dir =
        Platform.isWindows
            ? '${Platform.environment['USERPROFILE']}\\Downloads'
            : '${Platform.environment['HOME']}/Downloads';
    final file = File('$dir/$fileName.csv');
    await file.writeAsBytes(bytes, flush: true);
    return (count: rows.length, savedTo: file.path);
  }

  String _escape(String value) {
    if (value.contains(',') || value.contains('"') || value.contains('\n')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }
}
