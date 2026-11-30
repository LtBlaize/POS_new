// test/core/services/samgyup_migration_test.dart
//
// Run: flutter test test/core/services/samgyup_migration_test.dart
//
// The v20 / v23 fixtures are MINIMAL: only the tables and columns the 21..25
// upgrade branches and LocalDbService.onOpen touch. They are not full copies
// of those schema versions. For a stronger guarantee, drop a real
// pos_offline.db captured from a v20 device into test/fixtures/ and add a
// golden test that opens it.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/local_db_service.dart';
import 'package:fluxpoint/core/services/samgyup_local_schema.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _now = '2026-11-18T08:00:00.000Z';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late String dbPath;

  setUp(() async {
    await LocalDbService().close();
    dir = Directory.systemTemp.createTempSync('fluxpoint_mig_');
    await databaseFactory.setDatabasesPath(dir.path);
    dbPath = p.join(dir.path, 'pos_offline.db');
  });

  tearDown(() async {
    await LocalDbService().close();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> seed(int version, Future<void> Function(Database) build) async {
    final db = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: version,
        onCreate: (db, _) => build(db),
      ),
    );
    await db.close();
  }

  Future<Set<String>> columns(Database db, String table) async =>
      (await db.rawQuery('PRAGMA table_info($table)'))
          .map((r) => r['name'] as String)
          .toSet();

  Future<bool> tableExists(Database db, String name) async =>
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [name],
      )).isNotEmpty;

  Future<int> userVersion(Database db) async =>
      (await db.rawQuery('PRAGMA user_version')).first['user_version'] as int;

  Map<String, Object?> session(String id, String table,
          {String status = 'open', String? endedAt}) =>
      {
        'id': id,
        'business_id': 'biz1',
        'table_id': table,
        'status': status,
        'started_at': _now,
        'ended_at': endedAt,
        'created_at': _now,
        'updated_at': _now,
      };

  group('fresh install', () {
    test('creates v25 and passes verification', () async {
      final db = await LocalDbService().db;
      expect(await userVersion(db), 27);
      await verifySamgyupSchema(db);
      for (final t in kSamgyupLegacyTables) {
        expect(await tableExists(db, t), isFalse, reason: t);
      }
    });

    test('one open session per table; reopen after close is allowed', () async {
      final db = await LocalDbService().db;
      await db.insert('samgyup_sessions', session('s1', 't1'));

      await expectLater(
        db.insert('samgyup_sessions', session('s2', 't1')),
        throwsA(isA<DatabaseException>()),
      );

      await db.update(
        'samgyup_sessions',
        {'status': 'closed', 'ended_at': _now},
        where: 'id = ?',
        whereArgs: ['s1'],
      );
      await db.insert('samgyup_sessions', session('s3', 't1'));
    });

    test('status / ended_at CHECK rejects an open session with ended_at',
        () async {
      final db = await LocalDbService().db;
      await expectLater(
        db.insert('samgyup_sessions', session('s1', 't1', endedAt: _now)),
        throwsA(isA<DatabaseException>()),
      );
    });

    test('only one start clock event per session; extend needs minutes',
        () async {
      final db = await LocalDbService().db;
      await db.insert('samgyup_sessions', session('s1', 't1'));
      Map<String, Object?> ev(String id, String type, {int? minutes}) => {
            'id': id,
            'business_id': 'biz1',
            'session_id': 's1',
            'event_type': type,
            'minutes': minutes,
            'occurred_at': _now,
          };
      await db.insert('samgyup_clock_events', ev('e1', 'start'));
      await expectLater(
        db.insert('samgyup_clock_events', ev('e2', 'start')),
        throwsA(isA<DatabaseException>()),
      );
      await expectLater(
        db.insert('samgyup_clock_events', ev('e3', 'extend')),
        throwsA(isA<DatabaseException>()),
      );
      await db.insert('samgyup_clock_events', ev('e4', 'extend', minutes: 15));
    });

    test('migrateSamgyupToV25 is re-runnable', () async {
      final db = await LocalDbService().db;
      await migrateSamgyupToV25(db);
      await migrateSamgyupToV25(db);
      await verifySamgyupSchema(db);
    });
  });

  group('verifySamgyupSchema fails loudly', () {
    test('stale table from an older shape is caught', () async {
      // The trap: CREATE TABLE IF NOT EXISTS silently keeps an old table.
      await seed(25, (db) async {
        await db.execute(
          'CREATE TABLE samgyup_packages '
          '(id TEXT PRIMARY KEY, business_id TEXT NOT NULL, '
          'sort_order INTEGER NOT NULL DEFAULT 0, price_adult REAL NOT NULL)',
        );
        await createSamgyupTables(db);
      });
      final db = await databaseFactory.openDatabase(dbPath);
      await expectLater(
        verifySamgyupSchema(db),
        throwsA(
          predicate(
            (e) =>
                e is StateError &&
                e.message.contains('samgyup_packages') &&
                e.message.contains('price_adult'),
          ),
        ),
      );
      await db.close();
    });

    test('missing table is caught', () async {
      final db = await LocalDbService().db;
      await db.execute('DROP TABLE samgyup_refills');
      await expectLater(
        verifySamgyupSchema(db),
        throwsA(
          predicate(
            (e) => e is StateError && e.message.contains('samgyup_refills'),
          ),
        ),
      );
    });
  });

  group('upgrade', () {
    test('v23 DB with legacy v24 samgyup tables -> v25', () async {
      await seed(23, (db) async {
        await _commonTables(db);
        await db.execute('''
          CREATE TABLE orders (
            id TEXT PRIMARY KEY, business_id TEXT NOT NULL,
            order_number INTEGER NOT NULL, subtotal REAL NOT NULL,
            total_amount REAL NOT NULL, created_at TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            tip_amount REAL NOT NULL DEFAULT 0,
            is_split_payment INTEGER NOT NULL DEFAULT 0,
            customer_name TEXT, shift_id TEXT)
        ''');
        await db.execute('''
          CREATE TABLE order_items (
            id TEXT PRIMARY KEY, order_id TEXT NOT NULL, product_id TEXT,
            product_name TEXT NOT NULL, unit_price REAL NOT NULL,
            cost_at_sale REAL NOT NULL DEFAULT 0, quantity INTEGER NOT NULL,
            subtotal REAL NOT NULL, notes TEXT, variant_id TEXT,
            promo_id TEXT, promo_group_id TEXT,
            send_to_kitchen INTEGER NOT NULL DEFAULT 1,
            round INTEGER NOT NULL DEFAULT 1,
            discount_amount REAL NOT NULL DEFAULT 0,
            kitchen_status TEXT NOT NULL DEFAULT 'pending',
            discount_type TEXT NOT NULL DEFAULT 'fixed')
        ''');
        // Legacy v24 shapes (compact, but with the legacy columns that matter).
        await db.execute('''
          CREATE TABLE samgyup_packages (
            id TEXT PRIMARY KEY, business_id TEXT NOT NULL,
            name TEXT NOT NULL, price_adult REAL NOT NULL,
            synced_at TEXT NOT NULL)
        ''');
        await db.execute('''
          CREATE TABLE samgyup_sessions (
            id TEXT PRIMARY KEY, business_id TEXT NOT NULL, table_id TEXT,
            package_id TEXT, package_name TEXT NOT NULL,
            started_at TEXT NOT NULL, extended_minutes INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL DEFAULT 'active', created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL)
        ''');
        await db.execute('''
          CREATE TABLE samgyup_session_guests (
            id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
            head_count INTEGER NOT NULL, unit_price REAL NOT NULL)
        ''');
        await db.execute('''
          CREATE TABLE samgyup_session_events (
            id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
            event_type TEXT NOT NULL, created_at TEXT NOT NULL)
        ''');
        await db.insert('samgyup_sessions', {
          'id': 'old-s1', 'business_id': 'biz1', 'table_id': 't1',
          'package_name': 'Old', 'started_at': _now,
          'created_at': _now, 'updated_at': _now,
        });
        await db.insert('orders', {
          'id': 'o1', 'business_id': 'biz1', 'order_number': 7,
          'subtotal': 100.0, 'total_amount': 100.0, 'created_at': _now,
        });
        await _queue(db, 'samgyup_start_session', 'old-s1');
        await _queue(db, 'insert_order', 'o1');
      });

      final db = await LocalDbService().db;
      expect(await userVersion(db), 27);
      await verifySamgyupSchema(db);

      expect(await columns(db, 'samgyup_sessions'),
          isNot(contains('extended_minutes')));
      expect(await columns(db, 'samgyup_sessions'), contains('version'));
      expect(
        (await db.query('samgyup_sessions')),
        isEmpty,
      );

      final ops = (await db.query('sync_queue'))
          .map((r) => r['operation'] as String)
          .toList();
      expect(ops, ['insert_order']);

      expect((await db.query('orders')).single['id'], 'o1');
    });

    test('v20 DB -> v25 keeps orders and items, adds samgyup v25', () async {
      await seed(20, (db) async {
        await _commonTables(db);
        await db.execute('''
          CREATE TABLE orders (
            id TEXT PRIMARY KEY, business_id TEXT NOT NULL,
            order_number INTEGER NOT NULL, subtotal REAL NOT NULL,
            total_amount REAL NOT NULL, created_at TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            tip_amount REAL NOT NULL DEFAULT 0)
        ''');
        await db.execute('''
          CREATE TABLE order_items (
            id TEXT PRIMARY KEY, order_id TEXT NOT NULL,
            product_id TEXT NOT NULL, product_name TEXT NOT NULL,
            unit_price REAL NOT NULL, cost_at_sale REAL NOT NULL DEFAULT 0,
            quantity INTEGER NOT NULL, subtotal REAL NOT NULL, notes TEXT,
            variant_id TEXT, promo_id TEXT, promo_group_id TEXT,
            FOREIGN KEY (order_id) REFERENCES orders(id))
        ''');
        await db.insert('orders', {
          'id': 'o1', 'business_id': 'biz1', 'order_number': 1,
          'subtotal': 250.0, 'total_amount': 250.0, 'created_at': _now,
        });
        await db.insert('order_items', {
          'id': 'i1', 'order_id': 'o1', 'product_id': 'p1',
          'product_name': 'Pork Belly', 'unit_price': 125.0,
          'quantity': 2, 'subtotal': 250.0,
        });
      });

      final db = await LocalDbService().db;
      expect(await userVersion(db), 27);
      await verifySamgyupSchema(db);

      final item = (await db.query('order_items')).single;
      expect(item['product_name'], 'Pork Belly');
      expect(item['quantity'], 2);
      expect(item['round'], 1);
      expect(item['kitchen_status'], 'pending');
      expect(item['send_to_kitchen'], 1);

      // v23 step relaxed product_id to nullable.
      final productId = (await db.rawQuery('PRAGMA table_info(order_items)'))
          .firstWhere((r) => r['name'] == 'product_id');
      expect(productId['notnull'], 0);

      expect(await tableExists(db, 'order_payments'), isTrue);
      expect((await db.query('orders')).single['id'], 'o1');
    });
  });
}

/// Tables LocalDbService.onOpen and the upgrade branches expect to exist.
Future<void> _commonTables(Database db) async {
  await db.execute('''
    CREATE TABLE products (
      id TEXT PRIMARY KEY, business_id TEXT NOT NULL, name TEXT NOT NULL,
      price REAL NOT NULL, synced_at TEXT NOT NULL)
  ''');
  await db.execute('''
    CREATE TABLE sync_queue (
      id INTEGER PRIMARY KEY AUTOINCREMENT, operation TEXT NOT NULL,
      table_name TEXT NOT NULL, record_id TEXT NOT NULL,
      payload TEXT NOT NULL, created_at TEXT NOT NULL,
      retries INTEGER NOT NULL DEFAULT 0, last_error TEXT,
      status TEXT NOT NULL DEFAULT 'pending')
  ''');
}

Future<void> _queue(Database db, String op, String recordId) => db.insert(
      'sync_queue',
      {
        'operation': op,
        'table_name': 'x',
        'record_id': recordId,
        'payload': '{}',
        'created_at': _now,
      },
    );
