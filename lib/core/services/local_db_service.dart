// lib/core/services/local_db_service.dart
//
// SCHEMA VERSIONS
// v1  — base tables: products, orders, order_items, staff_members,
//        sync_queue, reports_cache
// v2  — credit_customers + credit_transactions
// v3  — cashier_shifts
// v4  — reference_number column on orders
// v5  — device_id column on cashier_shifts
// v6  — void_order_items table
// v7  — business_id column on credit_transactions; credits_paid on shifts
// v8  — barcode index on products
// v9  — parked_orders table
// v10 — product_variants table
// v11 — low_stock_alerts table
// v12 — cost_at_sale column on order_items
// v13 — notes column on order_items; cost_price on product_variants
// v14 — pin_salt column on staff_members
// v15 — variant_id column on order_items
// v16 — tip_amount column on orders
// v17 — local_image_path column on products (local-first product photos)
// v18 — status column on sync_queue
// v19 — promo_id/promo_group_id on order_items; promos + promo_items tables
// v20 — void_order_items: product_id nullable, promo_id/promo_group_id
//        added (mirrors order_items so a promo void can carry a header
//        row + component rows, same as a promo sale)
// v21 — is_split_payment on orders; order_payments table
// v22 — send_to_kitchen column on order_items
// v23 — order_items rebuilt with nullable product_id
// v24 - Samgyup tables (superseded by v25)
// v25 - Samgyup tables rebuilt: centavo money, version, clock events, refills

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import '../models/cart_item.dart';
import '../models/order.dart';
import '../models/product.dart';
import '../models/product_variant.dart';
import '../models/order_payment.dart';
import '../models/promo.dart';
import '../models/staff.dart';
import 'samgyup_local_schema.dart';

// ── Provider ──────────────────────────────────────────────────────────────────

final localDbServiceProvider = Provider<LocalDbService>((ref) {
  return LocalDbService();
});

const _kDbVersion = 27;
const _kDbName = 'pos_offline.db';

// ── Service ───────────────────────────────────────────────────────────────────

class LocalDbService {
  static Database? _db;
  static Future<void> _current = Future.value();

  Future<Set<String>> getOrderIdsWithPendingQueue() async {
    final d = await db;
    final rows = await d.rawQuery(
      "SELECT DISTINCT record_id FROM sync_queue WHERE status = 'pending'",
    );
    return rows.map((r) => r['record_id'] as String).toSet();
  }

  Future<T> _write<T>(Future<T> Function(Database db) action) async {
    final prev = _current;
    final next = Completer<void>();
    _current = next.future;
    try {
      await prev;
      final d = await db;
      return await action(d);
    } finally {
      next.complete();
    }
  }

  /// Advances one round's lines (never touches already-served lines), then
  /// recomputes the order's status from all its lines. Returns the new status.
  Future<String> setRoundStatus(String orderId, int round, String status) =>
      _write((d) async {
        late String derived;
        await d.transaction((txn) async {
          await txn.update(
            'order_items',
            {'kitchen_status': status},
            where: "order_id = ? AND round = ? AND kitchen_status != 'served'",
            whereArgs: [orderId, round],
          );
          final rows = await txn.query(
            'order_items',
            columns: ['kitchen_status'],
            where: 'order_id = ?',
            whereArgs: [orderId],
          );
          derived = deriveOrderStatus(
            rows.map((r) => r['kitchen_status'] as String),
          );
          await txn.update(
            'orders',
            {'status': derived},
            where: "id = ? AND status != 'cancelled'",
            whereArgs: [orderId],
          );
        });
        return derived;
      });

  Future<void> markOrderStatus(String orderId, OrderStatus status) =>
      _write((d) async {
        await d.update(
          'orders',
          {'status': status.value},
          where:
              status == OrderStatus.cancelled
                  ? 'id = ?'
                  : "id = ? AND status != 'cancelled'",
          whereArgs: [orderId],
        );
      });

  // ── Boot cache (profile, config, permissions, tables) ──────────────────────
  Future<void> setKv(String key, Object value) => _write((d) async {
    await d.insert('kv_cache', {
      'key': key,
      'json': jsonEncode(value),
      'saved_at': DateTime.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  });

  Future<dynamic> getKv(String key) async {
    final d = await db;
    final rows = await d.query(
      'kv_cache',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return jsonDecode(rows.first['json'] as String);
  }

  /// Offline-opened shift lost to an existing server shift: drop the local
  /// duplicate (if still open) and keep the server's row instead.
  Future<void> adoptServerShift({
    required String localId,
    required Map<String, dynamic> server,
  }) => _write((d) async {
    await d.transaction((txn) async {
      // 2.C3: everything stamped with the local shift id moves to the server
      // shift, so no sale keeps the id of a shift that is deleted below.
      final serverId = server['id'] as String?;
      if (serverId != null && serverId != localId) {
        await txn.update(
          'orders',
          {'shift_id': serverId},
          where: 'shift_id = ?',
          whereArgs: [localId],
        );
        await txn.update(
          'samgyup_sessions',
          {'shift_id': serverId},
          where: 'shift_id = ?',
          whereArgs: [localId],
        );
        final queued = await txn.query(
          'sync_queue',
          columns: ['id', 'payload'],
          where:
              "status IN ('pending','failed') AND operation != 'upsert_shift'",
        );
        for (final q in queued) {
          try {
            final payload = jsonDecode(q['payload'] as String);
            if (payload is Map && payload['shift_id'] == localId) {
              payload['shift_id'] = serverId;
              await txn.update(
                'sync_queue',
                {'payload': jsonEncode(payload)},
                where: 'id = ?',
                whereArgs: [q['id']],
              );
            }
          } on FormatException catch (e) {
            debugPrint('[Shift] queue ${q['id']} payload not JSON, kept: $e');
          }
        }
      }
      final local = await txn.query(
        'cashier_shifts',
        columns: ['status'],
        where: 'id = ?',
        whereArgs: [localId],
        limit: 1,
      );
      if (local.isNotEmpty && local.first['status'] == 'open') {
        await txn.delete(
          'cashier_shifts',
          where: 'id = ?',
          whereArgs: [localId],
        );
      }
      final cols =
          (await txn.rawQuery(
            'PRAGMA table_info(cashier_shifts)',
          )).map((r) => r['name'] as String).toSet();
      final row = {
        for (final e in server.entries)
          if (cols.contains(e.key))
            e.key: (e.value is bool ? ((e.value as bool) ? 1 : 0) : e.value),
      };
      await txn.insert(
        'cashier_shifts',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  });

  /// Serialised write access for repositories outside this file.
  Future<T> writeGuarded<T>(Future<T> Function(Database db) action) =>
      _write(action);

  /// Enqueue inside the caller's transaction, so the data row and its sync
  /// entry commit or roll back together.
  Future<void> enqueueTxn(
    DatabaseExecutor ex, {
    required String operation,
    required String tableName,
    required String recordId,
    required Map<String, dynamic> payload,
    required String idempotencyKey,
  }) async {
    await ex.insert('sync_queue', {
      'operation': operation,
      'table_name': tableName,
      'record_id': recordId,
      'payload': jsonEncode({...payload, '_idempotency_key': idempotencyKey}),
      'created_at': DateTime.now().toIso8601String(),
      'retries': 0,
      'status': 'pending',
    });
  }

  Future<Database> get db async {
    _db ??= await _open();
    return _db!;
  }

  // ── Open / migrate ──────────────────────────────────────────────────────────

  Future<Database> _open() async {
    final path = join(await getDatabasesPath(), _kDbName);
    return openDatabase(
      path,
      version: _kDbVersion,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
      onOpen: (db) async {
        await _ensureOrderItemColumns(db);
        await _ensureOrderColumns(db);
        await _ensureProductColumns(db);
        await _ensureCreditColumns(db);
        await _ensurePromoItemColumns(db);
        await db.execute(
          'CREATE TABLE IF NOT EXISTS kv_cache (key TEXT PRIMARY KEY, json TEXT NOT NULL, saved_at TEXT NOT NULL)',
        );
        if (!kIsWeb &&
            (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
          await db.execute('PRAGMA journal_mode=WAL;');
          await db.execute('PRAGMA busy_timeout=5000;');
        }
      },
    );
  }

  Future<void> _ensureOrderItemColumns(Database db) async {
    final cols =
        (await db.rawQuery(
          'PRAGMA table_info(order_items)',
        )).map((r) => r['name'] as String).toSet();
    if (!cols.contains('round')) {
      await db.execute(
        'ALTER TABLE order_items ADD COLUMN round INTEGER NOT NULL DEFAULT 1',
      );
    }
    if (!cols.contains('discount_amount')) {
      await db.execute(
        'ALTER TABLE order_items ADD COLUMN discount_amount REAL NOT NULL DEFAULT 0',
      );
    }
    if (!cols.contains('kitchen_status')) {
      await db.execute(
        "ALTER TABLE order_items ADD COLUMN kitchen_status TEXT NOT NULL DEFAULT 'pending'",
      );
    }
    if (!cols.contains('discount_type')) {
      await db.execute(
        "ALTER TABLE order_items ADD COLUMN discount_type TEXT NOT NULL DEFAULT 'fixed'",
      );
    }
    if (!cols.contains('line_kind')) {
      await db.execute(
        "ALTER TABLE order_items ADD COLUMN line_kind TEXT NOT NULL DEFAULT 'item'",
      );
    }
    if (!cols.contains('guest_package_id')) {
      await db.execute(
        'ALTER TABLE order_items ADD COLUMN guest_package_id TEXT',
      );
    }
  }

  Future<void> _ensureCreditColumns(Database db) async {
    final cols =
        (await db.rawQuery(
          'PRAGMA table_info(credit_transactions)',
        )).map((r) => r['name'] as String).toSet();
    if (cols.isEmpty) return;
    if (!cols.contains('amount_remaining')) {
      await db.execute(
        'ALTER TABLE credit_transactions ADD COLUMN amount_remaining REAL',
      );
    }
    if (!cols.contains('is_settled')) {
      await db.execute(
        'ALTER TABLE credit_transactions ADD COLUMN is_settled INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!cols.contains('settled_at')) {
      await db.execute(
        'ALTER TABLE credit_transactions ADD COLUMN settled_at TEXT',
      );
    }
  }

  Future<void> _ensurePromoItemColumns(Database db) async {
    final cols =
        (await db.rawQuery(
          'PRAGMA table_info(promo_items)',
        )).map((r) => r['name'] as String).toSet();
    if (cols.isEmpty) return;
    if (!cols.contains('choice_group')) {
      await db.execute('ALTER TABLE promo_items ADD COLUMN choice_group TEXT');
    }
    if (!cols.contains('pick_count')) {
      await db.execute('ALTER TABLE promo_items ADD COLUMN pick_count INTEGER');
    }
  }

  Future<void> _ensureProductColumns(Database db) async {
    final cols =
        (await db.rawQuery(
          'PRAGMA table_info(products)',
        )).map((r) => r['name'] as String).toSet();
    if (!cols.contains('send_to_kitchen')) {
      await db.execute(
        'ALTER TABLE products ADD COLUMN send_to_kitchen INTEGER NOT NULL DEFAULT 1',
      );
    }
  }

  Future<void> _ensureOrderColumns(Database db) async {
    final cols =
        (await db.rawQuery(
          'PRAGMA table_info(orders)',
        )).map((r) => r['name'] as String).toSet();
    if (!cols.contains('customer_name')) {
      await db.execute('ALTER TABLE orders ADD COLUMN customer_name TEXT');
    }
    if (!cols.contains('shift_id')) {
      await db.execute('ALTER TABLE orders ADD COLUMN shift_id TEXT');
    }
    if (!cols.contains('samgyup_session_id')) {
      await db.execute('ALTER TABLE orders ADD COLUMN samgyup_session_id TEXT');
    }
    if (!cols.contains('billed_out_at')) {
      await db.execute('ALTER TABLE orders ADD COLUMN billed_out_at TEXT');
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_orders_shift ON orders(shift_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_orders_samgyup_session '
      'ON orders(samgyup_session_id)',
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    final batch = db.batch();

    // ── v1 tables ─────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE products (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        category_id TEXT,
        name TEXT NOT NULL,
        description TEXT,
        price REAL NOT NULL,
        image_url TEXT,
        local_image_path TEXT,
        barcode TEXT,
        sku TEXT,
        track_inventory INTEGER NOT NULL DEFAULT 1,
        stock_quantity INTEGER NOT NULL DEFAULT 0,
        is_available INTEGER NOT NULL DEFAULT 1,
        is_active INTEGER NOT NULL DEFAULT 1,
        category_name TEXT NOT NULL DEFAULT '',
        synced_at TEXT NOT NULL
      )
    ''');

    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_products_barcode ON products(barcode)',
    );

    batch.execute('''
      CREATE TABLE orders (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        table_id TEXT,
        cashier_id TEXT,
        order_number INTEGER NOT NULL,
        order_type TEXT NOT NULL DEFAULT 'walk_in',
        status TEXT NOT NULL DEFAULT 'pending',
        subtotal REAL NOT NULL,
        tax_amount REAL NOT NULL DEFAULT 0,
        discount_amount REAL NOT NULL DEFAULT 0,
        total_amount REAL NOT NULL,
        payment_method TEXT,
        amount_tendered REAL,
        change_amount REAL,
        reference_number TEXT,
        notes TEXT,
        tip_amount REAL NOT NULL DEFAULT 0,
        is_split_payment INTEGER NOT NULL DEFAULT 0,
        paid_at TEXT,
        created_at TEXT NOT NULL,
        is_offline INTEGER NOT NULL DEFAULT 0,
        synced_at TEXT
      )
    ''');

    batch.execute('''
      CREATE TABLE order_items (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL,
        product_id TEXT,
        product_name TEXT NOT NULL,
        unit_price REAL NOT NULL,
        cost_at_sale REAL NOT NULL DEFAULT 0,
        quantity INTEGER NOT NULL,
        subtotal REAL NOT NULL,
        notes TEXT,
        variant_id TEXT,
        promo_id TEXT,
        promo_group_id TEXT,
        send_to_kitchen INTEGER NOT NULL DEFAULT 1,
        FOREIGN KEY (order_id) REFERENCES orders(id)
      )
    ''');

    batch.execute('''
      CREATE TABLE staff_members (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        name TEXT NOT NULL,
        role TEXT NOT NULL,
        pin_hash TEXT NOT NULL,
        pin_salt TEXT,
        is_active INTEGER NOT NULL DEFAULT 1,
        auto_lock INTEGER NOT NULL DEFAULT 1,
        synced_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE sync_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        operation TEXT NOT NULL,
        table_name TEXT NOT NULL,
        record_id TEXT NOT NULL,
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL,
        retries INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        status TEXT NOT NULL DEFAULT 'pending'
      )
    ''');

    batch.execute('''
      CREATE TABLE reports_cache (
        date TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        total_sales REAL NOT NULL DEFAULT 0,
        order_count INTEGER NOT NULL DEFAULT 0,
        avg_order_value REAL NOT NULL DEFAULT 0,
        top_products TEXT NOT NULL DEFAULT '[]',
        synced_at TEXT NOT NULL
      )
    ''');

    // ── v2 tables ─────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE credit_customers (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        name TEXT NOT NULL,
        phone TEXT NOT NULL,
        total_owed REAL NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE credit_transactions (
        id TEXT PRIMARY KEY,
        customer_id TEXT NOT NULL,
        business_id TEXT NOT NULL DEFAULT '',
        type TEXT NOT NULL,
        amount REAL NOT NULL,
        note TEXT,
        order_id TEXT,
        created_at TEXT NOT NULL,
        FOREIGN KEY (customer_id) REFERENCES credit_customers(id)
      )
    ''');

    // ── v3 tables ─────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE cashier_shifts (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        staff_id TEXT NOT NULL,
        staff_name TEXT NOT NULL,
        device_id TEXT,
        opening_cash REAL NOT NULL DEFAULT 0,
        opened_at TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'open',
        closed_at TEXT,
        actual_cash_count REAL,
        notes TEXT,
        total_sales REAL NOT NULL DEFAULT 0,
        cash_sales REAL NOT NULL DEFAULT 0,
        gcash_sales REAL NOT NULL DEFAULT 0,
        other_sales REAL NOT NULL DEFAULT 0,
        credit_given REAL NOT NULL DEFAULT 0,
        credits_paid REAL NOT NULL DEFAULT 0,
        expenses REAL NOT NULL DEFAULT 0,
        closed_by_staff_id TEXT,
        closed_by_staff_name TEXT,
        force_closed INTEGER NOT NULL DEFAULT 0,
        force_close_reason TEXT,
        expected_cash REAL,
        variance_reason TEXT
      )
    ''');

    // ── v6 tables ─────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE void_order_items (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL,
        product_id TEXT,
        product_name TEXT NOT NULL,
        unit_price REAL NOT NULL,
        quantity INTEGER NOT NULL,
        subtotal REAL NOT NULL,
        reason TEXT NOT NULL,
        voided_by_staff_id TEXT NOT NULL,
        voided_by_staff_name TEXT NOT NULL,
        voided_at TEXT NOT NULL,
        synced INTEGER NOT NULL DEFAULT 0,
        promo_id TEXT,
        promo_group_id TEXT,
        FOREIGN KEY (order_id) REFERENCES orders(id)
      )
    ''');

    // ── v9 tables ─────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE parked_orders (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        label TEXT NOT NULL,
        items TEXT NOT NULL,
        order_discount_amount REAL NOT NULL DEFAULT 0,
        order_discount_type TEXT NOT NULL DEFAULT 'fixed',
        tip_amount REAL NOT NULL DEFAULT 0,
        parked_at TEXT NOT NULL
      )
    ''');

    // ── v10 tables ────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE product_variants (
        id TEXT PRIMARY KEY,
        product_id TEXT NOT NULL,
        name TEXT NOT NULL,
        option_type TEXT,
        price_delta REAL NOT NULL DEFAULT 0,
        sku TEXT,
        barcode TEXT,
        stock_quantity INTEGER NOT NULL DEFAULT 0,
        cost_price REAL NOT NULL DEFAULT 0,
        is_active INTEGER NOT NULL DEFAULT 1,
        synced_at TEXT NOT NULL,
        FOREIGN KEY (product_id) REFERENCES products(id)
      )
    ''');

    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_variants_product ON product_variants(product_id)',
    );

    // ── v19 tables ────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE promos (
        id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        name TEXT NOT NULL,
        description TEXT,
        image_url TEXT,
        promo_type TEXT NOT NULL,
        bundle_price REAL,
        buy_quantity INTEGER,
        get_quantity INTEGER,
        get_discount_percent REAL,
        is_active INTEGER NOT NULL DEFAULT 1,
        start_date TEXT,
        end_date TEXT,
        synced_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE promo_items (
        id TEXT PRIMARY KEY,
        promo_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        variant_id TEXT,
        quantity INTEGER NOT NULL,
        role TEXT NOT NULL DEFAULT 'bundle',
        product_name TEXT,
        variant_name TEXT,
        product_price REAL,
        product_track_inventory INTEGER,
        product_send_to_kitchen INTEGER,
        FOREIGN KEY (promo_id) REFERENCES promos(id)
      )
    ''');

    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_promo_items_promo ON promo_items(promo_id)',
    );

    // ── v11 tables ────────────────────────────────────────────────────────────

    batch.execute('''
      CREATE TABLE order_payments (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL,
        business_id TEXT NOT NULL,
        method TEXT NOT NULL,
        amount REAL NOT NULL,
        reference_number TEXT,
        created_at TEXT NOT NULL,
        FOREIGN KEY (order_id) REFERENCES orders(id)
      )
    ''');

    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_order_payments_order ON order_payments(order_id)',
    );

    batch.execute('''
      CREATE TABLE low_stock_alerts (
        product_id TEXT PRIMARY KEY,
        business_id TEXT NOT NULL,
        product_name TEXT NOT NULL,
        stock_quantity INTEGER NOT NULL,
        alerted_at TEXT NOT NULL
      )
    ''');

    await batch.commit(noResult: true);
    await createSamgyupTables(db);
    await verifySamgyupSchema(db);
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS credit_customers (
          id TEXT PRIMARY KEY,
          business_id TEXT NOT NULL,
          name TEXT NOT NULL,
          phone TEXT NOT NULL,
          total_owed REAL NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS credit_transactions (
          id TEXT PRIMARY KEY,
          customer_id TEXT NOT NULL,
          business_id TEXT NOT NULL DEFAULT '',
          type TEXT NOT NULL,
          amount REAL NOT NULL,
          note TEXT,
          order_id TEXT,
          created_at TEXT NOT NULL,
          FOREIGN KEY (customer_id) REFERENCES credit_customers(id)
        )
      ''');
    }

    if (oldVersion < 3) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS cashier_shifts (
          id TEXT PRIMARY KEY,
          business_id TEXT NOT NULL,
          staff_id TEXT NOT NULL,
          staff_name TEXT NOT NULL,
          opening_cash REAL NOT NULL DEFAULT 0,
          opened_at TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'open',
          closed_at TEXT,
          actual_cash_count REAL,
          notes TEXT,
          total_sales REAL NOT NULL DEFAULT 0,
          cash_sales REAL NOT NULL DEFAULT 0,
          gcash_sales REAL NOT NULL DEFAULT 0,
          other_sales REAL NOT NULL DEFAULT 0,
          credit_given REAL NOT NULL DEFAULT 0,
          credits_paid REAL NOT NULL DEFAULT 0,
          expenses REAL NOT NULL DEFAULT 0
        )
      ''');
    }

    if (oldVersion < 4) {
      await db.execute('ALTER TABLE orders ADD COLUMN reference_number TEXT');
    }

    if (oldVersion < 5) {
      await db.execute('ALTER TABLE cashier_shifts ADD COLUMN device_id TEXT');
    }

    if (oldVersion < 6) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS void_order_items (
          id TEXT PRIMARY KEY,
          order_id TEXT NOT NULL,
          product_id TEXT NOT NULL,
          product_name TEXT NOT NULL,
          unit_price REAL NOT NULL,
          quantity INTEGER NOT NULL,
          subtotal REAL NOT NULL,
          reason TEXT NOT NULL,
          voided_by_staff_id TEXT NOT NULL,
          voided_by_staff_name TEXT NOT NULL,
          voided_at TEXT NOT NULL,
          synced INTEGER NOT NULL DEFAULT 0,
          FOREIGN KEY (order_id) REFERENCES orders(id)
        )
      ''');
    }

    if (oldVersion < 7) {
      try {
        await db.execute(
          'ALTER TABLE credit_transactions ADD COLUMN business_id TEXT NOT NULL DEFAULT ""',
        );
      } catch (e) {
        debugPrint('[LocalDb] v7: business_id already exists ($e)');
      }
      try {
        await db.execute(
          'ALTER TABLE cashier_shifts ADD COLUMN credits_paid REAL NOT NULL DEFAULT 0',
        );
      } catch (e) {
        debugPrint('[LocalDb] v7: credits_paid already exists ($e)');
      }
    }

    if (oldVersion < 8) {
      try {
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_products_barcode ON products(barcode)',
        );
      } catch (e) {
        debugPrint('[LocalDb] v8: barcode index error ($e)');
      }
    }

    if (oldVersion < 9) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS parked_orders (
          id TEXT PRIMARY KEY,
          business_id TEXT NOT NULL,
          label TEXT NOT NULL,
          items TEXT NOT NULL,
          order_discount_amount REAL NOT NULL DEFAULT 0,
          order_discount_type TEXT NOT NULL DEFAULT 'fixed',
          tip_amount REAL NOT NULL DEFAULT 0,
          parked_at TEXT NOT NULL
        )
      ''');
    }

    if (oldVersion < 10) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS product_variants (
          id TEXT PRIMARY KEY,
          product_id TEXT NOT NULL,
          name TEXT NOT NULL,
          option_type TEXT,
          price_delta REAL NOT NULL DEFAULT 0,
          sku TEXT,
          barcode TEXT,
          stock_quantity INTEGER NOT NULL DEFAULT 0,
          is_active INTEGER NOT NULL DEFAULT 1,
          synced_at TEXT NOT NULL,
          FOREIGN KEY (product_id) REFERENCES products(id)
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_variants_product ON product_variants(product_id)',
      );
      debugPrint('[LocalDb] v10: product_variants table created');
    }

    if (oldVersion < 11) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS low_stock_alerts (
          product_id TEXT PRIMARY KEY,
          business_id TEXT NOT NULL,
          product_name TEXT NOT NULL,
          stock_quantity INTEGER NOT NULL,
          alerted_at TEXT NOT NULL
        )
      ''');
      debugPrint('[LocalDb] v11: low_stock_alerts table created');
    }

    if (oldVersion < 12) {
      try {
        await db.execute(
          'ALTER TABLE order_items ADD COLUMN cost_at_sale REAL NOT NULL DEFAULT 0',
        );
        debugPrint('[LocalDb] v12: cost_at_sale added to order_items');
      } catch (e) {
        debugPrint('[LocalDb] v12: cost_at_sale already exists ($e)');
      }
    }

    if (oldVersion < 13) {
      try {
        await db.execute('ALTER TABLE order_items ADD COLUMN notes TEXT');
        debugPrint('[LocalDb] v13: notes added to order_items');
      } catch (e) {
        debugPrint('[LocalDb] v13: notes already exists ($e)');
      }
      try {
        await db.execute(
          'ALTER TABLE product_variants ADD COLUMN cost_price REAL NOT NULL DEFAULT 0',
        );
        debugPrint('[LocalDb] v13: cost_price added to product_variants');
      } catch (e) {
        debugPrint('[LocalDb] v13: cost_price already exists ($e)');
      }
    }

    if (oldVersion < 14) {
      try {
        await db.execute('ALTER TABLE staff_members ADD COLUMN pin_salt TEXT');
        debugPrint('[LocalDb] v14: pin_salt added to staff_members');
      } catch (e) {
        debugPrint('[LocalDb] v14: pin_salt already exists ($e)');
      }
    }
    if (oldVersion < 15) {
      try {
        await db.execute('ALTER TABLE order_items ADD COLUMN variant_id TEXT');
        debugPrint('[LocalDb] v15: variant_id added to order_items');
      } catch (e) {
        debugPrint('[LocalDb] v15: variant_id already exists ($e)');
      }
    }

    if (oldVersion < 16) {
      try {
        await db.execute(
          'ALTER TABLE orders ADD COLUMN tip_amount REAL NOT NULL DEFAULT 0',
        );
        debugPrint('[LocalDb] v16: tip_amount added to orders');
      } catch (e) {
        debugPrint('[LocalDb] v16: tip_amount already exists ($e)');
      }
    }

    if (oldVersion < 17) {
      try {
        await db.execute(
          'ALTER TABLE products ADD COLUMN local_image_path TEXT',
        );
        debugPrint('[LocalDb] v17: local_image_path added to products');
      } catch (e) {
        debugPrint('[LocalDb] v17: local_image_path already exists ($e)');
      }
    }

    if (oldVersion < 18) {
      try {
        await db.execute(
          "ALTER TABLE sync_queue ADD COLUMN status TEXT NOT NULL DEFAULT 'pending'",
        );
        debugPrint('[LocalDb] v18: status added to sync_queue');
      } catch (e) {
        debugPrint('[LocalDb] v18: status already exists ($e)');
      }
    }

    if (oldVersion < 19) {
      try {
        await db.execute('ALTER TABLE order_items ADD COLUMN promo_id TEXT');
        await db.execute(
          'ALTER TABLE order_items ADD COLUMN promo_group_id TEXT',
        );
        debugPrint(
          '[LocalDb] v19: promo_id/promo_group_id added to order_items',
        );
      } catch (e) {
        debugPrint('[LocalDb] v19: promo columns already exist ($e)');
      }
      await db.execute('''
        CREATE TABLE IF NOT EXISTS promos (
          id TEXT PRIMARY KEY,
          business_id TEXT NOT NULL,
          name TEXT NOT NULL,
          description TEXT,
          image_url TEXT,
          promo_type TEXT NOT NULL,
          bundle_price REAL,
          buy_quantity INTEGER,
          get_quantity INTEGER,
          get_discount_percent REAL,
          is_active INTEGER NOT NULL DEFAULT 1,
          start_date TEXT,
          end_date TEXT,
          synced_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS promo_items (
          id TEXT PRIMARY KEY,
          promo_id TEXT NOT NULL,
          product_id TEXT NOT NULL,
          variant_id TEXT,
          quantity INTEGER NOT NULL,
          role TEXT NOT NULL DEFAULT 'bundle',
          product_name TEXT,
          variant_name TEXT,
          product_price REAL,
          product_track_inventory INTEGER,
          product_send_to_kitchen INTEGER,
          FOREIGN KEY (promo_id) REFERENCES promos(id)
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_promo_items_promo ON promo_items(promo_id)',
      );
      debugPrint('[LocalDb] v19: promos/promo_items tables created');
    }

    if (oldVersion < 21) {
      try {
        await db.execute(
          'ALTER TABLE orders ADD COLUMN is_split_payment INTEGER NOT NULL DEFAULT 0',
        );
        debugPrint('[LocalDb] v21: is_split_payment added to orders');
      } catch (e) {
        debugPrint('[LocalDb] v21: is_split_payment already exists ($e)');
      }
      await db.execute('''
        CREATE TABLE IF NOT EXISTS order_payments (
          id TEXT PRIMARY KEY,
          order_id TEXT NOT NULL,
          business_id TEXT NOT NULL,
          method TEXT NOT NULL,
          amount REAL NOT NULL,
          reference_number TEXT,
          created_at TEXT NOT NULL,
          FOREIGN KEY (order_id) REFERENCES orders(id)
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_order_payments_order ON order_payments(order_id)',
      );
      debugPrint('[LocalDb] v21: order_payments table created');
    }

    if (oldVersion < 22) {
      try {
        await db.execute(
          'ALTER TABLE order_items ADD COLUMN send_to_kitchen INTEGER NOT NULL DEFAULT 1',
        );
      } catch (e) {
        debugPrint('[LocalDb] v22: send_to_kitchen already exists ($e)');
      }
    }
    if (oldVersion < 20) {
      // SQLite has no ALTER COLUMN to drop a NOT NULL constraint, so
      // product_id's constraint change requires a recreate-copy-swap —
      // same technique as any other structural SQLite migration.
      try {
        await db.execute('DROP TABLE IF EXISTS void_order_items_v20tmp');
        await db.execute('''
          CREATE TABLE void_order_items_v20tmp (
            id TEXT PRIMARY KEY,
            order_id TEXT NOT NULL,
            product_id TEXT,
            product_name TEXT NOT NULL,
            unit_price REAL NOT NULL,
            quantity INTEGER NOT NULL,
            subtotal REAL NOT NULL,
            reason TEXT NOT NULL,
            voided_by_staff_id TEXT NOT NULL,
            voided_by_staff_name TEXT NOT NULL,
            voided_at TEXT NOT NULL,
            synced INTEGER NOT NULL DEFAULT 0,
            promo_id TEXT,
            promo_group_id TEXT,
            FOREIGN KEY (order_id) REFERENCES orders(id)
          )
        ''');
        await db.execute('''
          INSERT INTO void_order_items_v20tmp
            (id, order_id, product_id, product_name, unit_price, quantity,
             subtotal, reason, voided_by_staff_id, voided_by_staff_name,
             voided_at, synced)
          SELECT
            id, order_id, product_id, product_name, unit_price, quantity,
            subtotal, reason, voided_by_staff_id, voided_by_staff_name,
            voided_at, synced
          FROM void_order_items
        ''');
        await db.execute('DROP TABLE void_order_items');
        await db.execute(
          'ALTER TABLE void_order_items_v20tmp RENAME TO void_order_items',
        );
        debugPrint(
          '[LocalDb] v20: void_order_items rebuilt with promo columns',
        );
      } catch (e) {
        debugPrint('[LocalDb] v20: void_order_items migration error ($e)');
      }
    }
    if (oldVersion < 23) {
      // product_id must be nullable so a promo header row can be stored.
      try {
        await _ensureOrderItemColumns(db); // old DBs may not have these yet
        await db.execute('DROP TABLE IF EXISTS order_items_v23tmp');
        await db.execute('''
          CREATE TABLE order_items_v23tmp (
            id TEXT PRIMARY KEY,
            order_id TEXT NOT NULL,
            product_id TEXT,
            product_name TEXT NOT NULL,
            unit_price REAL NOT NULL,
            cost_at_sale REAL NOT NULL DEFAULT 0,
            quantity INTEGER NOT NULL,
            subtotal REAL NOT NULL,
            notes TEXT,
            variant_id TEXT,
            promo_id TEXT,
            promo_group_id TEXT,
            send_to_kitchen INTEGER NOT NULL DEFAULT 1,
            round INTEGER NOT NULL DEFAULT 1,
            discount_amount REAL NOT NULL DEFAULT 0,
            kitchen_status TEXT NOT NULL DEFAULT 'pending',
            discount_type TEXT NOT NULL DEFAULT 'fixed',
            FOREIGN KEY (order_id) REFERENCES orders(id)
          )
        ''');
        await db.execute('''
          INSERT INTO order_items_v23tmp
            (id, order_id, product_id, product_name, unit_price, cost_at_sale,
             quantity, subtotal, notes, variant_id, promo_id, promo_group_id,
             send_to_kitchen, round, discount_amount, kitchen_status,
             discount_type)
          SELECT
            id, order_id, product_id, product_name, unit_price, cost_at_sale,
            quantity, subtotal, notes, variant_id, promo_id, promo_group_id,
            send_to_kitchen, round, discount_amount, kitchen_status,
            discount_type
          FROM order_items
        ''');
        await db.execute('DROP TABLE order_items');
        await db.execute(
          'ALTER TABLE order_items_v23tmp RENAME TO order_items',
        );
        debugPrint('[LocalDb] v23: order_items.product_id now nullable');
      } catch (e) {
        debugPrint('[LocalDb] v23: order_items migration error ($e)');
      }
    }

    if (oldVersion < 25) {
      // No try/catch on purpose: sqflite runs onUpgrade in a transaction, so
      // a throw rolls the upgrade back and opening the DB fails loudly.
      await migrateSamgyupToV25(db);
    }
    if (oldVersion < 26) {
      final hasStaff =
          (await db.rawQuery(
            "SELECT 1 FROM sqlite_master "
            "WHERE type='table' AND name='staff_members'",
          )).isNotEmpty;
      if (hasStaff) {
        final cols =
            (await db.rawQuery(
              'PRAGMA table_info(staff_members)',
            )).map((r) => r['name'] as String).toSet();
        if (!cols.contains('auto_lock')) {
          await db.execute(
            'ALTER TABLE staff_members '
            'ADD COLUMN auto_lock INTEGER NOT NULL DEFAULT 1',
          );
          debugPrint('[LocalDb] v26: auto_lock added to staff_members');
        }
      }
    }
    if (oldVersion < 27) {
      // FP-058: force-close columns. No try/catch on purpose (see v25): a
      // throw rolls the upgrade back and opening the DB fails loudly.
      final shiftCols =
          (await db.rawQuery(
            'PRAGMA table_info(cashier_shifts)',
          )).map((r) => r['name'] as String).toSet();
      const newCols = {
        'closed_by_staff_id': 'TEXT',
        'closed_by_staff_name': 'TEXT',
        'force_closed': 'INTEGER NOT NULL DEFAULT 0',
        'force_close_reason': 'TEXT',
        'expected_cash': 'REAL',
        'variance_reason': 'TEXT',
      };
      // PRAGMA returns no rows when the table does not exist (minimal test DBs).
      for (final c in newCols.entries) {
        if (shiftCols.isNotEmpty && !shiftCols.contains(c.key)) {
          await db.execute(
            'ALTER TABLE cashier_shifts ADD COLUMN ${c.key} ${c.value}',
          );
        }
      }
      debugPrint('[LocalDb] v27: force-close columns added to cashier_shifts');
    }
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // PRODUCTS
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> upsertProducts(List<Product> products) => _write((d) async {
    final batch = d.batch();
    final now = DateTime.now().toIso8601String();
    for (final p in products) {
      // Insert-if-missing, then update. Not "ON CONFLICT DO UPDATE": that
      // needs SQLite 3.24, and Android 10 and older ship an earlier one, so
      // the product cache could never be written there.
      // Not a plain replace either: local_image_path has to survive a cloud
      // sync, because Product.fromMap from Supabase never carries it.
      batch.rawInsert(
        '''
            INSERT OR IGNORE INTO products (id, business_id, name, price, synced_at)
            VALUES (?, ?, ?, ?, ?)
          ''',
        [p.id, p.businessId, p.name, p.price, now],
      );
      // Right-hand sides see the row as it was before this update.
      batch.rawUpdate(
        '''
            UPDATE products SET
              business_id = ?,
              category_id = ?,
              name = ?,
              description = ?,
              price = ?,
              local_image_path = CASE WHEN ? IS image_url THEN COALESCE(?, local_image_path) ELSE ? END,
              image_url = ?,
              barcode = ?,
              sku = ?,
              track_inventory = ?,
              stock_quantity = ?,
              is_available = ?,
              is_active = ?,
              category_name = ?,
              synced_at = ?,
              send_to_kitchen = ?
            WHERE id = ?
          ''',
        [
          p.businessId,
          p.categoryId,
          p.name,
          p.description,
          p.price,
          p.imageUrl,
          p.localImagePath,
          p.localImagePath,
          p.imageUrl,
          p.barcode,
          p.sku,
          p.trackInventory ? 1 : 0,
          p.stockQuantity,
          p.isAvailable ? 1 : 0,
          p.isActive ? 1 : 0,
          p.category,
          now,
          p.sendToKitchen ? 1 : 0,
          p.id,
        ],
      );
    }
    await batch.commit(noResult: true);
  });

  /// Fetches products and attaches their variants in one call.
  Future<List<Product>> getProducts(String businessId) async {
    final d = await db;
    final rows = await d.query(
      'products',
      where: 'business_id = ? AND is_active = 1',
      whereArgs: [businessId],
      orderBy: 'name',
    );

    final variantRows = await d.query(
      'product_variants',
      where:
          'product_id IN (SELECT id FROM products WHERE business_id = ? AND is_active = 1)',
      whereArgs: [businessId],
    );

    // Group variants by product_id
    final variantMap = <String, List<ProductVariant>>{};
    for (final vr in variantRows) {
      final pid = vr['product_id'] as String;
      variantMap.putIfAbsent(pid, () => []);
      variantMap[pid]!.add(ProductVariant.fromLocalRow(vr));
    }

    return rows.map((row) {
      final product = _productFromRow(row);
      final variants = variantMap[product.id] ?? [];
      return product.copyWith(variants: variants);
    }).toList();
  }

  Future<void> updateProductStock(String productId, int newStock) async {
    final d = await db;
    await d.update(
      'products',
      {'stock_quantity': newStock, 'is_available': newStock > 0 ? 1 : 0},
      where: 'id = ?',
      whereArgs: [productId],
    );
  }

  Future<Product?> findByBarcode(String barcode, String businessId) async {
    final d = await db;
    final rows = await d.query(
      'products',
      where: 'barcode = ? AND business_id = ? AND is_active = 1',
      whereArgs: [barcode, businessId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _productFromRow(rows.first);
  }

  Future<void> reactivateProductLocal(String productId) => _write((d) async {
    await d.update(
      'products',
      {'is_active': 1},
      where: 'id = ?',
      whereArgs: [productId],
    );
  });

  /// Removed (soft-deleted) products, for the "Show removed" view when offline.
  Future<List<Product>> getInactiveProducts(String businessId) async {
    final d = await db;
    final rows = await d.query(
      'products',
      where: 'business_id = ? AND is_active = 0',
      whereArgs: [businessId],
      orderBy: 'name',
    );
    return rows.map(_productFromRow).toList();
  }

  /// Soft delete: getProducts / findByBarcode both filter is_active = 1,
  /// so the product disappears everywhere. order_items history is untouched.
  Future<void> deactivateProductLocal(String productId) => _write((d) async {
    await d.update(
      'products',
      {'is_active': 0},
      where: 'id = ?',
      whereArgs: [productId],
    );
  });

  /// The server only returns ACTIVE products, so anything cached locally
  /// that the server no longer lists was removed on another device.
  Future<void> deactivateMissingProducts(
    String businessId,
    List<String> keepIds,
  ) => _write((d) async {
    final rows = await d.query(
      'products',
      columns: ['id'],
      where: 'business_id = ? AND is_active = 1',
      whereArgs: [businessId],
    );
    final keep = keepIds.toSet();
    final stale = rows
        .map((r) => r['id'] as String)
        .where((id) => !keep.contains(id));
    if (stale.isEmpty) return;
    final batch = d.batch();
    for (final id in stale) {
      batch.update(
        'products',
        {'is_active': 0},
        where: 'id = ?',
        whereArgs: [id],
      );
    }
    await batch.commit(noResult: true);
  });

  Future<void> updateProductAvailability(
    String productId,
    bool isAvailable,
  ) async {
    final d = await db;
    await d.update(
      'products',
      {'is_available': isAvailable ? 1 : 0},
      where: 'id = ?',
      whereArgs: [productId],
    );
  }

  /// Sets the local cached file path right after a capture is compressed
  /// and saved to disk. Pass null to clear it (photo removed).
  Future<void> updateProductLocalImage(
    String productId,
    String? localImagePath,
  ) async {
    final d = await db;
    await d.update(
      'products',
      {'local_image_path': localImagePath},
      where: 'id = ?',
      whereArgs: [productId],
    );
  }

  /// Sets the cloud image_url once a queued upload completes.
  Future<void> updateProductImageUrl(String productId, String imageUrl) async {
    final d = await db;
    await d.update(
      'products',
      {'image_url': imageUrl},
      where: 'id = ?',
      whereArgs: [productId],
    );
  }

  Product _productFromRow(Map<String, dynamic> row) => Product(
    id: row['id'] as String,
    businessId: row['business_id'] as String,
    categoryId: row['category_id'] as String?,
    name: row['name'] as String,
    description: row['description'] as String?,
    price: (row['price'] as num).toDouble(),
    imageUrl: row['image_url'] as String?,
    localImagePath: row['local_image_path'] as String?,
    barcode: row['barcode'] as String?,
    sku: row['sku'] as String?,
    trackInventory: (row['track_inventory'] as int) == 1,
    stockQuantity: row['stock_quantity'] as int,
    isAvailable: (row['is_available'] as int) == 1,
    isActive: (row['is_active'] as int) == 1,
    category: row['category_name'] as String? ?? '',
    sendToKitchen: ((row['send_to_kitchen'] as int?) ?? 1) == 1,

    // variants attached by caller
  );

  // ─────────────────────────────────────────────────────────────────────────────
  // PRODUCT VARIANTS
  // ─────────────────────────────────────────────────────────────────────────────

  /// Replaces all variants for a product — used after a Supabase fetch.
  Future<void> upsertVariants(
    String productId,
    List<ProductVariant> variants,
  ) => _write((d) async {
    final now = DateTime.now().toIso8601String();
    await d.transaction((txn) async {
      // Remove stale variants no longer returned by server
      await txn.delete(
        'product_variants',
        where: 'product_id = ?',
        whereArgs: [productId],
      );
      for (final v in variants) {
        await txn.insert('product_variants', {
          'id': v.id,
          'product_id': v.productId,
          'name': v.name,
          'option_type': v.optionType,
          'price_delta': v.priceDelta,
          'sku': v.sku,
          'barcode': v.barcode,
          'stock_quantity': v.stockQuantity,
          'cost_price': v.costPrice,
          'is_active': v.isActive ? 1 : 0,
          'synced_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  });

  /// Bulk upsert — used when syncing all variants for a business at once.
  Future<void> upsertAllVariants(List<ProductVariant> variants) =>
      _write((d) async {
        final now = DateTime.now().toIso8601String();
        final batch = d.batch();
        for (final v in variants) {
          batch.insert('product_variants', {
            'id': v.id,
            'product_id': v.productId,
            'name': v.name,
            'option_type': v.optionType,
            'price_delta': v.priceDelta,
            'sku': v.sku,
            'barcode': v.barcode,
            'stock_quantity': v.stockQuantity,
            'cost_price': v.costPrice,
            'is_active': v.isActive ? 1 : 0,
            'synced_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      });

  Future<List<ProductVariant>> getVariantsForProduct(String productId) async {
    final d = await db;
    final rows = await d.query(
      'product_variants',
      where: 'product_id = ? AND is_active = 1',
      whereArgs: [productId],
      orderBy: 'name',
    );
    return rows.map(ProductVariant.fromLocalRow).toList();
  }

  Future<void> updateVariantStock(String variantId, int newStock) =>
      _write((d) async {
        await d.update(
          'product_variants',
          {'stock_quantity': newStock},
          where: 'id = ?',
          whereArgs: [variantId],
        );
      });

  Future<void> deactivateVariant(String variantId) => _write((d) async {
    await d.update(
      'product_variants',
      {'is_active': 0},
      where: 'id = ?',
      whereArgs: [variantId],
    );
  });

  // ─────────────────────────────────────────────────────────────────────────────
  // PROMOS
  // ─────────────────────────────────────────────────────────────────────────────

  /// Full replace — mirrors upsertVariants' pattern (server is source of
  /// truth; local cache is read-through only, so a full replace per business
  /// is simpler and safer than diffing individual promo rows).
  Future<void> replacePromos(String businessId, List<Promo> promos) => _write((
    d,
  ) async {
    final now = DateTime.now().toIso8601String();
    await d.transaction((txn) async {
      final existingIds =
          (await txn.query(
            'promos',
            columns: ['id'],
            where: 'business_id = ?',
            whereArgs: [businessId],
          )).map((r) => r['id'] as String).toList();

      if (existingIds.isNotEmpty) {
        final placeholders = List.filled(existingIds.length, '?').join(',');
        await txn.delete(
          'promo_items',
          where: 'promo_id IN ($placeholders)',
          whereArgs: existingIds,
        );
        await txn.delete(
          'promos',
          where: 'business_id = ?',
          whereArgs: [businessId],
        );
      }

      for (final p in promos) {
        await txn.insert('promos', {
          'id': p.id,
          'business_id': p.businessId,
          'name': p.name,
          'description': p.description,
          'image_url': p.imageUrl,
          'promo_type': p.promoType.value,
          'bundle_price': p.bundlePrice,
          'buy_quantity': p.buyQuantity,
          'get_quantity': p.getQuantity,
          'get_discount_percent': p.getDiscountPercent,
          'is_active': p.isActive ? 1 : 0,
          'start_date': p.startDate?.toIso8601String(),
          'end_date': p.endDate?.toIso8601String(),
          'synced_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        for (final i in p.items) {
          await txn.insert('promo_items', {
            'id': i.id,
            'promo_id': p.id,
            'product_id': i.productId,
            'variant_id': i.variantId,
            'quantity': i.quantity,
            'role': i.role.value,
            'product_name': i.productName,
            'variant_name': i.variantName,
            'product_price': i.productPrice,
            'product_track_inventory': i.productTrackInventory == true ? 1 : 0,
            'product_send_to_kitchen': i.productSendToKitchen == true ? 1 : 0,
            'choice_group': i.choiceGroup,
            'pick_count': i.pickCount,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
    });
  });

  Future<List<Promo>> getPromos(String businessId) async {
    final d = await db;
    final promoRows = await d.query(
      'promos',
      where: 'business_id = ?',
      whereArgs: [businessId],
      orderBy: 'name',
    );

    final itemRows = await d.query(
      'promo_items',
      where: 'promo_id IN (SELECT id FROM promos WHERE business_id = ?)',
      whereArgs: [businessId],
    );

    final itemsByPromo = <String, List<PromoItem>>{};
    for (final r in itemRows) {
      final item = PromoItem(
        id: r['id'] as String,
        promoId: r['promo_id'] as String,
        productId: r['product_id'] as String,
        variantId: r['variant_id'] as String?,
        quantity: r['quantity'] as int,
        role: PromoItemRoleX.fromString(r['role'] as String),
        productName: r['product_name'] as String?,
        variantName: r['variant_name'] as String?,
        productPrice: (r['product_price'] as num?)?.toDouble(),
        productTrackInventory: (r['product_track_inventory'] as int?) == 1,
        productSendToKitchen: (r['product_send_to_kitchen'] as int?) == 1,
        choiceGroup: r['choice_group'] as String?,
        pickCount: r['pick_count'] as int?,
      );
      itemsByPromo.putIfAbsent(item.promoId, () => []).add(item);
    }

    return promoRows.map((row) {
      final id = row['id'] as String;
      return Promo.fromMap({
        'id': id,
        'business_id': row['business_id'],
        'name': row['name'],
        'description': row['description'],
        'image_url': row['image_url'],
        'promo_type': row['promo_type'],
        'bundle_price': row['bundle_price'],
        'buy_quantity': row['buy_quantity'],
        'get_quantity': row['get_quantity'],
        'get_discount_percent': row['get_discount_percent'],
        'is_active': (row['is_active'] as int) == 1,
        'start_date': row['start_date'],
        'end_date': row['end_date'],
      }, items: itemsByPromo[id] ?? []);
    }).toList();
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // ORDERS
  // ─────────────────────────────────────────────────────────────────────────────
  /// Writes all order_items rows for [order], including promo header +
  /// component rows. Shared by insertOfflineOrder and upsertOrders.
  /// Lines with nothing for the kitchen to cook start as already served.
  String _ks(CartItem i) =>
      (i.kitchenStatus == 'pending' && !i.hasKitchenWork)
          ? 'served'
          : i.kitchenStatus;

  Future<void> _writeOrderItems(
    Transaction txn,
    Order order, {
    int startIndex = 0,
  }) async {
    for (int n = 0; n < order.items.length; n++) {
      final i = n + startIndex;
      final item = order.items[n];
      if (!item.isPromo) {
        await txn.insert('order_items', {
          'id': '${order.id}_${item.product.id}_$i',
          'order_id': order.id,
          'product_id': item.isServiceLine ? null : item.product.id,
          'line_kind': item.lineKind,
          'guest_package_id': item.guestPackageId,
          'product_name': item.product.name,
          'unit_price': item.effectivePrice,
          'cost_at_sale': item.costAtSale,
          'quantity': item.quantity,
          'subtotal': item.total,
          'notes': item.notes,
          'variant_id': item.selectedVariant?.id,
          'send_to_kitchen': item.product.sendToKitchen ? 1 : 0,
          'round': item.round,
          'kitchen_status': _ks(item),
          'discount_amount': item.discountAmount,
          'discount_type': item.discountType.wire,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        continue;
      }

      final groupId = '${order.id}_promo_$i';
      await txn.insert('order_items', {
        'id': '${order.id}_${item.product.id}_${i}_hdr',
        'order_id': order.id,
        'product_id': null,
        'product_name': item.product.name,
        'unit_price': item.product.price,
        'cost_at_sale': item.costAtSale,
        'quantity': item.quantity,
        'subtotal': item.total,
        'notes': item.notes,
        'variant_id': null,
        'promo_id': item.promoId,
        'promo_group_id': groupId,
        'send_to_kitchen': 1,
        'round': item.round,
        'kitchen_status': _ks(item),
        'discount_amount': item.discountAmount,
        'discount_type': item.discountType.wire,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      for (int j = 0; j < item.promoComponents!.length; j++) {
        final c = item.promoComponents![j];
        await txn.insert('order_items', {
          'id': '${order.id}_${item.product.id}_${i}_c$j',
          'order_id': order.id,
          'product_id': c.productId,
          'product_name': c.productName,
          'unit_price': 0,
          'cost_at_sale': 0,
          'quantity': c.quantity * item.quantity,
          'subtotal': 0,
          'notes': null,
          'variant_id': c.variantId,
          'promo_id': item.promoId,
          'promo_group_id': groupId,
          'send_to_kitchen': c.sendToKitchen ? 1 : 0,
          'round': item.round,
          'kitchen_status': _ks(item),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    }
  }

  // ── Add-to-tab support ──────────────────────────────────────────────────────

  Future<({bool paid, bool cancelled, bool billedOut, int maxRound})?>
  getOrderAppendInfo(
    String orderId,
  ) async {
    final d = await db;
    final o = await d.query(
      'orders',
      columns: ['status', 'paid_at', 'billed_out_at'],
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (o.isEmpty) return null;
    final r = await d.rawQuery(
      'SELECT MAX(round) AS m FROM order_items WHERE order_id = ?',
      [orderId],
    );
    return (
      paid: o.first['paid_at'] != null,
      cancelled: o.first['status'] == 'cancelled',
      billedOut: o.first['billed_out_at'] != null,
      maxRound: (r.first['m'] as int?) ?? 1,
    );
  }

  /// Appends [items] (already stamped with their round) to a local order and
  /// bumps its totals. Mirrors what the server replay does.
  Future<void> appendOrderItems({
    required String orderId,
    required List<CartItem> items,
    required double addSubtotal,
    required double addTax,
    required bool reopen,
  }) => _write((d) async {
    await d.transaction((txn) async {
      final count =
          Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COALESCE(MAX(rowid), 0) + 1 FROM order_items',
            ),
          ) ??
          0;
      await _writeOrderItems(
        txn,
        Order(
          id: orderId,
          businessId: '',
          orderNumber: 0,
          subtotal: 0,
          totalAmount: 0,
          createdAt: DateTime.now(),
          items: items,
        ),
        startIndex: count,
      );
      await txn.rawUpdate(
        '''
            UPDATE orders SET
              subtotal = subtotal + ?,
              tax_amount = tax_amount + ?,
              total_amount = total_amount + ?,
              status = CASE WHEN ? = 1 AND paid_at IS NULL AND status != 'cancelled'
                            THEN 'pending' ELSE status END
            WHERE id = ?
          ''',
        [addSubtotal, addTax, addSubtotal + addTax, reopen ? 1 : 0, orderId],
      );
    });
  });
  Future<void> insertOfflineOrder(Order order) async {
    final d = await db;
    await d.transaction((txn) async {
      await txn.insert('orders', {
        'id': order.id,
        'business_id': order.businessId,
        'table_id': order.tableId,
        'cashier_id': order.cashierId,
        'order_number': order.orderNumber,
        'order_type': order.orderType.value,
        'status': order.status.value,
        'subtotal': order.subtotal,
        'tax_amount': order.taxAmount,
        'discount_amount': order.discountAmount,
        'total_amount': order.totalAmount,
        'payment_method': order.paymentMethod?.value,
        'amount_tendered': order.amountTendered,
        'change_amount': order.changeAmount,
        'reference_number': order.referenceNumber,
        'notes': order.notes,
        'tip_amount': order.tipAmount,
        'paid_at': order.paidAt?.toIso8601String(),
        'created_at': order.createdAt.toIso8601String(),
        'customer_name': order.customerName,
        'shift_id': order.shiftId,
        'samgyup_session_id': order.samgyupSessionId,
        'billed_out_at': order.billedOutAt?.toIso8601String(),
        'is_offline': 1,
        'synced_at': null,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      await _writeOrderItems(txn, order);
    });
  }

  // (removed — replaced by markQueueDead below; dead entries are now kept
  // and surfaced instead of silently deleted)

  Future<void> upsertOrders(List<Order> orders) => _write((d) async {
    final now = DateTime.now().toIso8601String();
    final pending =
        (await d.rawQuery(
          "SELECT DISTINCT record_id FROM sync_queue WHERE status = 'pending'",
        )).map((r) => r['record_id'] as String).toSet();
    await d.transaction((txn) async {
      for (final order in orders) {
        if (pending.contains(order.id)) continue; // local copy is newer
        await txn.insert('orders', {
          'id': order.id,
          'business_id': order.businessId,
          'table_id': order.tableId,
          'cashier_id': order.cashierId,
          'order_number': order.orderNumber,
          'order_type': order.orderType.value,
          'status': order.status.value,
          'subtotal': order.subtotal,
          'tax_amount': order.taxAmount,
          'discount_amount': order.discountAmount,
          'total_amount': order.totalAmount,
          'payment_method': order.paymentMethod?.value,
          'amount_tendered': order.amountTendered,
          'change_amount': order.changeAmount,
          'reference_number': order.referenceNumber,
          'notes': order.notes,
          'tip_amount': order.tipAmount,
          'paid_at': order.paidAt?.toIso8601String(),
          'created_at': order.createdAt.toIso8601String(),
          'customer_name': order.customerName,
          'shift_id': order.shiftId,
          'samgyup_session_id': order.samgyupSessionId,
          'billed_out_at': order.billedOutAt?.toIso8601String(),
          'is_offline': 0,
          'synced_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);

        await txn.delete(
          'order_items',
          where: 'order_id = ?',
          whereArgs: [order.id],
        );
        await _writeOrderItems(txn, order);
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────────
  // ORDER PAYMENTS (split payments)
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> insertOrderPayments(
    List<Map<String, dynamic>> rows, {
    required String orderId,
    required PaymentMethod primaryMethod,
    required double amountTendered,
    required double changeAmount,
  }) => _write((d) async {
    await d.transaction((txn) async {
      for (final row in rows) {
        await txn.insert(
          'order_payments',
          row,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await txn.update(
        'orders',
        {
          'payment_method': primaryMethod.value,
          'amount_tendered': amountTendered,
          'change_amount': changeAmount,
          'is_split_payment': 1,
          'paid_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );
    });
  });

  Future<List<OrderPayment>> getOrderPayments(String orderId) async {
    final d = await db;
    final rows = await d.query(
      'order_payments',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'created_at ASC',
    );
    return rows.map(OrderPayment.fromMap).toList();
  }

  /// Saves the discount/tip chosen at checkout on an unpaid order.
  Future<void> updateOrderAdjustments({
    required String orderId,
    required double discount,
    required double tip,
  }) => _write((d) async {
    await d.rawUpdate(
      '''
          UPDATE orders SET
            discount_amount = ?,
            tip_amount = ?,
            total_amount = subtotal + tax_amount - ? + ?
          WHERE id = ? AND paid_at IS NULL
        ''',
      [discount, tip, discount, tip, orderId],
    );
  });

  Future<void> updateOrderPayment({
    required String orderId,
    required PaymentMethod method,
    required double amountTendered,
    required double changeAmount,
    String? referenceNumber,
  }) => _write((d) async {
    await d.update(
      'orders',
      {
        'payment_method': method.value,
        'amount_tendered': amountTendered,
        'change_amount': changeAmount,
        'reference_number': referenceNumber,
        'paid_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [orderId],
    );
  });

  /// Deletes locally cached orders for [businessId] that are no longer in
  /// [keepIds] — used by the kitchen device to mirror the server's active-
  /// order snapshot so stale (completed/cancelled) orders don't resurface
  /// after a reboot.
  Future<void> pruneKitchenOrders(
    String businessId,
    List<String> keepIds,
  ) => _write((d) async {
    if (keepIds.isEmpty) {
      await d.delete(
        'order_items',
        where: 'order_id IN (SELECT id FROM orders WHERE business_id = ?)',
        whereArgs: [businessId],
      );
      await d.delete(
        'orders',
        where: 'business_id = ?',
        whereArgs: [businessId],
      );
      return;
    }
    final placeholders = List.filled(keepIds.length, '?').join(',');
    await d.delete(
      'order_items',
      where:
          'order_id IN (SELECT id FROM orders WHERE business_id = ? AND id NOT IN ($placeholders))',
      whereArgs: [businessId, ...keepIds],
    );
    await d.delete(
      'orders',
      where: 'business_id = ? AND id NOT IN ($placeholders)',
      whereArgs: [businessId, ...keepIds],
    );
  });

  Future<List<Order>> getOrders(String businessId) async {
    final d = await db;
    final orderRows = await d.query(
      'orders',
      where: 'business_id = ?',
      whereArgs: [businessId],
      orderBy: 'created_at DESC',
    );

    return Future.wait(
      orderRows.map((row) async {
        final items = await _getOrderItems(d, row['id'] as String);
        return _orderFromRow(row, items);
      }),
    );
  }

  Future<List<Order>> getPendingOfflineOrders() async {
    final d = await db;
    final rows = await d.query(
      'orders',
      where: 'is_offline = 1 AND synced_at IS NULL',
      orderBy: 'created_at ASC',
    );
    return Future.wait(
      rows.map((row) async {
        final items = await _getOrderItems(d, row['id'] as String);
        return _orderFromRow(row, items);
      }),
    );
  }

  Future<List<Order>> getActiveKitchenOrders(String businessId) async {
    final d = await db;
    final rows = await d.query(
      'orders',
      where: "business_id = ? AND status IN ('pending','preparing','ready')",
      whereArgs: [businessId],
      orderBy: 'created_at ASC',
    );
    return Future.wait(
      rows.map((row) async {
        final all = await _getOrderItems(d, row['id'] as String);
        final kitchen = all.where((i) => i.hasKitchenWork).toList();
        return _orderFromRow(row, kitchen);
      }),
    );
  }

  Future<Set<String>> getUnsyncedOrderIds() async {
    final d = await db;
    final rows = await d.query(
      'orders',
      columns: ['id'],
      where: 'is_offline = 1 AND synced_at IS NULL',
    );
    return rows.map((r) => r['id'] as String).toSet();
  }

  Future<bool> isOrderPendingSync(String orderId) async {
    final d = await db;
    final rows = await d.query(
      'orders',
      columns: ['id'],
      where: 'id = ? AND is_offline = 1 AND synced_at IS NULL',
      whereArgs: [orderId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Temporary number for an order made offline: one past the highest number
  /// used TODAY (device local day), so it restarts at 001 each day. The
  /// server's official number replaces it on sync. The < 1e9 filter ignores
  /// old millisecond-style numbers.
  Future<int> nextLocalOrderNumber(String businessId) async {
    final d = await db;
    final rows = await d.rawQuery(
      'SELECT order_number, created_at FROM orders '
      'WHERE business_id = ? AND order_number < 1000000000 '
      'ORDER BY created_at DESC LIMIT 2000',
      [businessId],
    );
    final now = DateTime.now();
    var highest = 0;
    for (final r in rows) {
      final t = DateTime.tryParse(r['created_at'] as String? ?? '')?.toLocal();
      if (t == null) continue;
      if (t.year != now.year || t.month != now.month || t.day != now.day) {
        continue;
      }
      final n = r['order_number'] as int? ?? 0;
      if (n > highest) highest = n;
    }
    return highest + 1;
  }

  /// Offline orders get a temporary local number; once the server assigns
  /// the official per-business number, overwrite the local one.
  Future<void> updateOrderNumber(String orderId, int orderNumber) =>
      _write((d) async {
        await d.update(
          'orders',
          {'order_number': orderNumber},
          where: 'id = ?',
          whereArgs: [orderId],
        );
      });

  Future<void> markOrderSynced(String orderId) async {
    final d = await db;
    await d.update(
      'orders',
      {'is_offline': 0, 'synced_at': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: [orderId],
    );
  }

  Future<List<CartItem>> _getOrderItems(Database d, String orderId) async {
    final rows = await d.rawQuery(
      '''
      SELECT oi.*, pv.name AS variant_name, p.track_inventory AS p_track
      FROM order_items oi
      LEFT JOIN product_variants pv ON pv.id = oi.variant_id
      LEFT JOIN products p ON p.id = oi.product_id
      WHERE oi.order_id = ?
      ORDER BY oi.rowid
    ''',
      [orderId],
    );
    return CartItem.groupOrderItemRows<Map<String, dynamic>>(
      rows,
      promoGroupId: (r) => r['promo_group_id'] as String?,
      isHeaderRow:
          (r) =>
              r['product_id'] == null &&
              ((r['line_kind'] as String?) ?? 'item') == 'item',
      buildItem: (r) {
        final kind = (r['line_kind'] as String?) ?? 'item';
        if (kind == 'package' || kind == 'overtime') {
          return CartItem.service(
            lineKind: kind,
            guestPackageId: (r['guest_package_id'] as String?) ?? '',
            name: r['product_name'] as String,
            unitPrice: (r['unit_price'] as num).toDouble(),
            quantity: r['quantity'] as int,
            round: (r['round'] as int?) ?? 1,
            kitchenStatus: (r['kitchen_status'] as String?) ?? 'served',
            discountAmount: (r['discount_amount'] as num?)?.toDouble() ?? 0,
            discountType: CartItem.discountTypeFromString(
              r['discount_type'] as String?,
            ),
          );
        }
        if (r['product_id'] == null) {
          return CartItem(
            product: Product.promo(
              id: 'promo_${r['promo_id']}',
              name: r['product_name'] as String,
              price: (r['unit_price'] as num).toDouble(),
            ),
            quantity: r['quantity'] as int,
            costAtSale: (r['cost_at_sale'] as num?)?.toDouble() ?? 0,
            notes: r['notes'] as String?,
            promoId: r['promo_id'] as String?,
            round: (r['round'] as int?) ?? 1,
            kitchenStatus: (r['kitchen_status'] as String?) ?? 'pending',
            discountAmount: (r['discount_amount'] as num?)?.toDouble() ?? 0,
            discountType: CartItem.discountTypeFromString(
              r['discount_type'] as String?,
            ),
          );
        }
        final product = Product(
          id: r['product_id'] as String,
          businessId: '',
          name: r['product_name'] as String,
          price: (r['unit_price'] as num).toDouble(),
          sendToKitchen: ((r['send_to_kitchen'] as int?) ?? 1) == 1,
          trackInventory: (r['p_track'] as int?) == 1,
        );
        final variantId = r['variant_id'] as String?;
        final selectedVariant =
            variantId != null
                ? ProductVariant(
                  id: variantId,
                  productId: r['product_id'] as String,
                  name: (r['variant_name'] as String?) ?? '',
                )
                : null;
        return CartItem(
          product: product,
          quantity: r['quantity'] as int,
          lineKind: kind,
          guestPackageId: r['guest_package_id'] as String?,
          costAtSale: (r['cost_at_sale'] as num?)?.toDouble() ?? 0,
          notes: r['notes'] as String?,
          selectedVariant: selectedVariant,
          round: (r['round'] as int?) ?? 1,
          kitchenStatus: (r['kitchen_status'] as String?) ?? 'pending',
          discountAmount: (r['discount_amount'] as num?)?.toDouble() ?? 0,
          discountType: CartItem.discountTypeFromString(
            r['discount_type'] as String?,
          ),
        );
      },
      buildComponent:
          (r) => PromoComponent(
            promoId: r['promo_id'] as String? ?? '',
            productId: r['product_id'] as String,
            variantId: r['variant_id'] as String?,
            productName: r['product_name'] as String,
            quantity: r['quantity'] as int,
            variantName: r['variant_name'] as String?,
            trackInventory: (r['p_track'] as int?) == 1,
            sendToKitchen: ((r['send_to_kitchen'] as int?) ?? 1) == 1,
          ),
    );
  }

  Order _orderFromRow(Map<String, dynamic> row, List<CartItem> items) => Order(
    id: row['id'] as String,
    businessId: row['business_id'] as String,
    tableId: row['table_id'] as String?,
    cashierId: row['cashier_id'] as String?,
    shiftId: row['shift_id'] as String?,
    orderNumber: row['order_number'] as int,
    orderType: OrderTypeX.fromString(row['order_type'] as String),
    status: OrderStatusX.fromString(row['status'] as String),
    subtotal: (row['subtotal'] as num).toDouble(),
    taxAmount: (row['tax_amount'] as num).toDouble(),
    discountAmount: (row['discount_amount'] as num).toDouble(),
    tipAmount: (row['tip_amount'] as num?)?.toDouble() ?? 0.0,
    totalAmount: (row['total_amount'] as num).toDouble(),
    paymentMethod:
        row['payment_method'] != null
            ? PaymentMethodX.fromString(row['payment_method'] as String)
            : null,
    amountTendered: (row['amount_tendered'] as num?)?.toDouble(),
    changeAmount: (row['change_amount'] as num?)?.toDouble(),
    referenceNumber: row['reference_number'] as String?,
    notes: row['notes'] as String?,
    customerName: row['customer_name'] as String?,
    paidAt:
        row['paid_at'] != null
            ? DateTime.parse(row['paid_at'] as String).toLocal()
            : null,
    createdAt: DateTime.parse(row['created_at'] as String).toLocal(),
    samgyupSessionId: row['samgyup_session_id'] as String?,
    billedOutAt:
        row['billed_out_at'] != null
            ? DateTime.parse(row['billed_out_at'] as String).toLocal()
            : null,
    items: items,
  );

  // ─────────────────────────────────────────────────────────────────────────────
  // VOID ITEMS
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> voidOrderItem({
    required String voidId,
    required String orderId,
    required String productId,
    required String productName,
    required double unitPrice,
    required int quantity,
    required double subtotal,
    required String reason,
    required String voidedByStaffId,
    required String voidedByStaffName,
    String? variantId,
    int round = 1,
  }) => _write((d) async {
    final now = DateTime.now().toIso8601String();

    await d.transaction((txn) async {
      await txn.insert('void_order_items', {
        'id': voidId,
        'order_id': orderId,
        'product_id': productId,
        'product_name': productName,
        'unit_price': unitPrice,
        'quantity': quantity,
        'subtotal': subtotal,
        'reason': reason,
        'voided_by_staff_id': voidedByStaffId,
        'voided_by_staff_name': voidedByStaffName,
        'voided_at': now,
        'synced': 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      await txn.rawDelete(
        '''
            DELETE FROM order_items WHERE id = (
              SELECT id FROM order_items
              WHERE order_id = ? AND product_id = ? AND promo_group_id IS NULL
                AND round = ? AND quantity = ?
                AND ${variantId != null ? 'variant_id = ?' : 'variant_id IS NULL'}
              LIMIT 1)
          ''',
        [orderId, productId, round, quantity, if (variantId != null) variantId],
      );

      final remaining = await txn.query(
        'order_items',
        where: 'order_id = ?',
        whereArgs: [orderId],
      );

      if (remaining.isEmpty) {
        await txn.update(
          'orders',
          {'status': 'cancelled'},
          where: 'id = ?',
          whereArgs: [orderId],
        );
      } else {
        final newSubtotal = remaining.fold<double>(
          0,
          (s, r) => s + (r['subtotal'] as num).toDouble(),
        );

        final orderRows = await txn.query(
          'orders',
          where: 'id = ?',
          whereArgs: [orderId],
        );
        final existingTax = (orderRows.first['tax_amount'] as num).toDouble();
        final existingDiscount =
            (orderRows.first['discount_amount'] as num).toDouble();
        final oldSubtotal = (orderRows.first['subtotal'] as num).toDouble();

        final taxRate = oldSubtotal > 0 ? existingTax / oldSubtotal : 0.0;
        final newTax = newSubtotal * taxRate;
        final newDiscount = existingDiscount.clamp(0.0, newSubtotal);
        final tip = (orderRows.first['tip_amount'] as num?)?.toDouble() ?? 0.0;
        final newTotal = newSubtotal + newTax - newDiscount + tip;

        await txn.update(
          'orders',
          {
            'subtotal': newSubtotal,
            'tax_amount': newTax,
            'discount_amount': newDiscount,
            'total_amount': newTotal,
          },
          where: 'id = ?',
          whereArgs: [orderId],
        );
      }
    });
  });

  /// Writes pre-built void_order_items rows in one batch — used by a
  /// whole-order void (see OrderService.voidOrder), which unlike
  /// voidOrderItem needs to record N rows (a promo's header + components,
  /// or one row per plain item) rather than a single row.
  Future<void> recordVoidedItems(List<Map<String, dynamic>> rows) =>
      _write((d) async {
        final batch = d.batch();
        for (final row in rows) {
          batch.insert(
            'void_order_items',
            row,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await batch.commit(noResult: true);
      });

  Future<List<Map<String, dynamic>>> getVoidedItemsForOrder(
    String orderId,
  ) async {
    final d = await db;
    return d.query(
      'void_order_items',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'voided_at DESC',
    );
  }

  Future<void> markVoidSynced(String voidId) => _write((d) async {
    await d.update(
      'void_order_items',
      {'synced': 1},
      where: 'id = ?',
      whereArgs: [voidId],
    );
  });

  Future<List<Map<String, dynamic>>> getUnsyncedVoids() async {
    final d = await db;
    return d.query(
      'void_order_items',
      where: 'synced = 0',
      orderBy: 'voided_at ASC',
    );
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // CREDIT TRANSACTIONS
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> insertCreditTransaction({
    required String id,
    required String customerId,
    required String businessId,
    required String type,
    required double amount,
    String? note,
    String? orderId,
    required String createdAt,
  }) => _write((d) async {
    await d.insert('credit_transactions', {
      'id': id,
      'customer_id': customerId,
      'business_id': businessId,
      'type': type,
      'amount': amount,
      'note': note,
      'order_id': orderId,
      'created_at': createdAt,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  });

  Future<void> updateCreditCustomerOwed({
    required String customerId,
    required double delta,
  }) => _write((d) async {
    await d.rawUpdate(
      'UPDATE credit_customers '
      'SET total_owed = MAX(0, total_owed + ?), '
      '    updated_at = ? '
      'WHERE id = ?',
      [delta, DateTime.now().toIso8601String(), customerId],
    );
  });

  // ─────────────────────────────────────────────────────────────────────────────
  // STAFF
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> upsertStaff(List<StaffMember> members) => _write((d) async {
    final batch = d.batch();
    final now = DateTime.now().toIso8601String();
    for (final m in members) {
      batch.insert('staff_members', {
        'id': m.id,
        'business_id': m.businessId,
        'name': m.name,
        'role': m.role.value,
        'pin_hash': m.pinHash,
        'pin_salt': m.pinSalt,
        'is_active': m.isActive ? 1 : 0,
        'auto_lock': m.autoLock ? 1 : 0,
        'synced_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  });

  /// Makes the local staff set for [businessId] exactly match the server
  /// snapshot. upsertStaff alone never removes anyone, so a deactivated
  /// employee stayed in SQLite and could still unlock a device by PIN offline.
  /// An empty snapshot is ignored (the owner always exists) so a bad fetch
  /// can never wipe the cache and lock everyone out.
  Future<void> replaceStaff(String businessId, List<StaffMember> members) =>
      _write((d) async {
        if (members.isEmpty) return;
        final now = DateTime.now().toIso8601String();
        await d.transaction((txn) async {
          await txn.delete(
            'staff_members',
            where: 'business_id = ?',
            whereArgs: [businessId],
          );
          for (final m in members) {
            await txn.insert('staff_members', {
              'id': m.id,
              'business_id': m.businessId,
              'name': m.name,
              'role': m.role.value,
              'pin_hash': m.pinHash,
              'pin_salt': m.pinSalt,
              'is_active': m.isActive ? 1 : 0,
              'auto_lock': m.autoLock ? 1 : 0,
              'synced_at': now,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        });
      });

  /// Immediately blocks a removed staff member from PIN unlock on this
  /// device, without waiting for the next server sync.
  Future<void> deactivateStaffLocal(String staffId) => _write((d) async {
    await d.update(
      'staff_members',
      {'is_active': 0},
      where: 'id = ?',
      whereArgs: [staffId],
    );
  });

  Future<List<StaffMember>> getStaff(String businessId) async {
    final d = await db;
    final rows = await d.query(
      'staff_members',
      where: 'business_id = ? AND is_active = 1',
      whereArgs: [businessId],
    );
    return rows
        .map(
          (r) => StaffMember(
            id: r['id'] as String,
            businessId: r['business_id'] as String,
            name: r['name'] as String,
            role: StaffRole.values.firstWhere(
              (e) => e.value == r['role'],
              orElse: () => StaffRole.cashier,
            ),
            pinHash: r['pin_hash'] as String,
            pinSalt: r['pin_salt'] as String?,
            isActive: (r['is_active'] as int) == 1,
            autoLock: (r['auto_lock'] as int? ?? 1) == 1,
          ),
        )
        .toList();
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // SYNC QUEUE
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> enqueue({
    required String operation,
    required String tableName,
    required String recordId,
    required Map<String, dynamic> payload,
  }) async {
    final d = await db;
    await d.insert('sync_queue', {
      'operation': operation,
      'table_name': tableName,
      'record_id': recordId,
      'payload': jsonEncode(payload),
      'created_at': DateTime.now().toIso8601String(),
      'retries': 0,
      'status': 'pending',
    });
  }

  /// Only entries still being actively retried. Dead-lettered entries
  /// (status = 'failed') are excluded so they stop being replayed forever.
  Future<List<Map<String, dynamic>>> getPendingQueue() async {
    final d = await db;
    return d.query(
      'sync_queue',
      where: "status = 'pending'",
      orderBy: 'id ASC',
    );
  }

  Future<void> dequeue(int queueId) async {
    final d = await db;
    await d.delete('sync_queue', where: 'id = ?', whereArgs: [queueId]);
  }

  Future<void> incrementRetry(int queueId, String error) async {
    final d = await db;
    await d.rawUpdate(
      'UPDATE sync_queue SET retries = retries + 1, last_error = ? WHERE id = ?',
      [error, queueId],
    );
  }

  /// Moves an entry from 'pending' to 'failed' instead of deleting it —
  /// keeps the row (and its payload/error) visible in Settings.
  Future<void> markQueueDead(int queueId) async {
    final d = await db;
    await d.update(
      'sync_queue',
      {'status': 'failed'},
      where: 'id = ?',
      whereArgs: [queueId],
    );
  }

  /// Dead-lettered entries — surfaced in Settings so a failed payment/order
  /// sync doesn't vanish silently.
  Future<List<Map<String, dynamic>>> getFailedQueue() async {
    final d = await db;
    return d.query(
      'sync_queue',
      where: "status = 'failed'",
      orderBy: 'id DESC',
    );
  }

  /// Re-queues a dead-lettered entry for another attempt (e.g. user tapped
  /// "Retry" in Settings after fixing whatever caused it to fail).
  Future<void> retryQueueEntry(int queueId) async {
    final d = await db;
    await d.update(
      'sync_queue',
      {'status': 'pending', 'retries': 0},
      where: 'id = ?',
      whereArgs: [queueId],
    );
  }

  Future<int> failedQueueCount() async {
    final d = await db;
    final result = await d.rawQuery(
      "SELECT COUNT(*) as c FROM sync_queue WHERE status = 'failed'",
    );
    return (result.first['c'] as int?) ?? 0;
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // REPORTS CACHE
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> upsertReportDay({
    required String date,
    required String businessId,
    required double totalSales,
    required int orderCount,
    required double avgOrderValue,
    required List<Map<String, dynamic>> topProducts,
  }) async {
    final d = await db;
    await d.insert('reports_cache', {
      'date': date,
      'business_id': businessId,
      'total_sales': totalSales,
      'order_count': orderCount,
      'avg_order_value': avgOrderValue,
      'top_products': jsonEncode(topProducts),
      'synced_at': DateTime.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, dynamic>>> getReports(
    String businessId, {
    String? fromDate,
    String? toDate,
  }) async {
    final d = await db;
    String where = 'business_id = ?';
    final args = <dynamic>[businessId];
    if (fromDate != null) {
      where += ' AND date >= ?';
      args.add(fromDate);
    }
    if (toDate != null) {
      where += ' AND date <= ?';
      args.add(toDate);
    }
    final rows = await d.query(
      'reports_cache',
      where: where,
      whereArgs: args,
      orderBy: 'date DESC',
    );
    return rows
        .map(
          (r) => {
            ...r,
            'top_products': jsonDecode(r['top_products'] as String),
          },
        )
        .toList();
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // UTILITIES
  // ─────────────────────────────────────────────────────────────────────────────

  /// Order-related queue entries still pending OR dead-lettered. If any exist,
  /// the server doesn't have all sales yet, so shift totals use local data.
  Future<int> pendingOrderQueueCount() async {
    final d = await db;
    final r = await d.rawQuery('''
      SELECT COUNT(*) AS c FROM sync_queue
      WHERE status IN ('pending','failed')
        AND operation IN ('insert_order','insert_order_items','append_order_items',
          'process_payment','process_split_payment','update_order_adjustments',
          'update_order_status','void_order','void_order_item')
    ''');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<int> pendingQueueCount() async {
    final d = await db;
    final result = await d.rawQuery(
      "SELECT COUNT(*) as c FROM sync_queue WHERE status = 'pending'",
    );
    return (result.first['c'] as int?) ?? 0;
  }

  Future<void> clearStaleData(String businessId) async {
    final d = await db;
    final cutoff =
        DateTime.now().subtract(const Duration(days: 30)).toIso8601String();

    await pruneSamgyupStale(
      d,
      businessId,
      DateTime.now()
          .subtract(const Duration(days: 30))
          .toUtc()
          .toIso8601String(),
    );

    await d.rawDelete(
      '''
      DELETE FROM order_items
      WHERE order_id IN (
        SELECT id FROM orders
        WHERE business_id = ?
          AND created_at < ?
          AND is_offline = 0
      )
    ''',
      [businessId, cutoff],
    );

    await d.delete(
      'orders',
      where: 'business_id = ? AND created_at < ? AND is_offline = 0',
      whereArgs: [businessId, cutoff],
    );

    await d.delete(
      'reports_cache',
      where: 'business_id = ? AND date < ?',
      whereArgs: [
        businessId,
        DateTime.now()
            .subtract(const Duration(days: 90))
            .toIso8601String()
            .substring(0, 10),
      ],
    );

    debugPrint('[LocalDb] Pruned stale data older than 30 days');
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // PARKED ORDERS
  // ─────────────────────────────────────────────────────────────────────────────

  Future<void> insertParkedOrder(Map<String, dynamic> map) => _write((d) async {
    await d.insert(
      'parked_orders',
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  });

  Future<List<Map<String, dynamic>>> getParkedOrders() async {
    final d = await db;
    return d.query('parked_orders', orderBy: 'parked_at ASC');
  }

  Future<void> deleteParkedOrder(String id) => _write((d) async {
    await d.delete('parked_orders', where: 'id = ?', whereArgs: [id]);
  });

  // ─────────────────────────────────────────────────────────────────────────────
  // LOW STOCK ALERTS
  // ─────────────────────────────────────────────────────────────────────────────

  /// Returns product IDs that have already been alerted recently (within 24h).
  Future<Set<String>> getRecentlyAlertedProductIds(String businessId) async {
    final d = await db;
    final cutoff =
        DateTime.now().subtract(const Duration(hours: 24)).toIso8601String();
    final rows = await d.query(
      'low_stock_alerts',
      columns: ['product_id'],
      where: 'business_id = ? AND alerted_at > ?',
      whereArgs: [businessId, cutoff],
    );
    return rows.map((r) => r['product_id'] as String).toSet();
  }

  /// Marks a product as alerted. Call this after firing the notification.
  Future<void> markLowStockAlerted({
    required String productId,
    required String businessId,
    required String productName,
    required int stockQuantity,
  }) => _write((d) async {
    await d.insert('low_stock_alerts', {
      'product_id': productId,
      'business_id': businessId,
      'product_name': productName,
      'stock_quantity': stockQuantity,
      'alerted_at': DateTime.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  });

  /// Clears stale alert records older than 24h — call on app start.
  Future<void> pruneStaleAlerts() async {
    final d = await db;
    final cutoff =
        DateTime.now().subtract(const Duration(hours: 24)).toIso8601String();
    await d.delete(
      'low_stock_alerts',
      where: 'alerted_at < ?',
      whereArgs: [cutoff],
    );
  }
}
