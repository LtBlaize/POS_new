// test/core/services/shift_adopt_test.dart
// FP-084, FP-128, FP-062: offline shift adoption must re-stamp local data,
// and a failed queue row must not hide an offline-opened shift.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/local_db_service.dart';
import 'package:fluxpoint/core/services/shift_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _now = '2026-12-01T08:00:00.000Z';
const _local = 'local-shift';
const _server = 'server-shift';
const _other = 'other-shift';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;

  setUp(() async {
    await LocalDbService().close();
    dir = Directory.systemTemp.createTempSync('fluxpoint_adopt_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDown(() async {
    await LocalDbService().close();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Map<String, Object?> shiftRow(String id) => {
    'id': id,
    'business_id': 'biz1',
    'staff_id': 'staff1',
    'staff_name': 'Raven',
    'device_id': 'dev1',
    'opening_cash': 100.0,
    'opened_at': _now,
    'status': 'open',
    'total_sales': 0.0,
    'cash_sales': 0.0,
    'gcash_sales': 0.0,
    'other_sales': 0.0,
    'credit_given': 0.0,
    'credits_paid': 0.0,
    'expenses': 0.0,
  };

  Future<void> queue(
    Database db,
    String op,
    String recordId,
    String payload,
    String status,
  ) => db.insert('sync_queue', {
    'operation': op,
    'table_name': 't',
    'record_id': recordId,
    'payload': payload,
    'created_at': _now,
    'retries': 0,
    'status': status,
  });

  Future<Map<String, dynamic>> payloadOf(Database db, String recordId) async {
    final r = await db.query(
      'sync_queue',
      where: 'record_id = ?',
      whereArgs: [recordId],
    );
    return jsonDecode(r.first['payload'] as String) as Map<String, dynamic>;
  }

  test('item 1: a shift whose queue row failed is still found', () async {
    final db = await LocalDbService().db;
    await db.insert('cashier_shifts', shiftRow(_local));
    await queue(db, 'upsert_shift', _local, '{}', 'failed');
    final service = ShiftService(
      LocalDbService(),
      SupabaseClient('http://localhost:54321', 'anon'),
      isOnline: () => false,
    );
    final found = await service.pendingLocalOpenShiftForTest('biz1', 'staff1');
    expect(found?.id, _local);
  });

  test(
    'item 2: adoption re-stamps orders, sessions and queue payloads',
    () async {
      final db = await LocalDbService().db;
      await db.insert('cashier_shifts', shiftRow(_local));
      for (final o in [('o1', _local), ('o2', _other)]) {
        await db.insert('orders', {
          'id': o.$1,
          'business_id': 'biz1',
          'order_number': o.$1 == 'o1' ? 1 : 2,
          'subtotal': 10.0,
          'total_amount': 10.0,
          'created_at': _now,
          'shift_id': o.$2,
        });
      }
      await db.insert('samgyup_sessions', {
        'id': 's1',
        'business_id': 'biz1',
        'table_id': 't1',
        'shift_id': _local,
        'status': 'open',
        'started_at': _now,
        'created_at': _now,
        'updated_at': _now,
      });
      await queue(
        db,
        'insert_order',
        'o1',
        jsonEncode({'id': 'o1', 'shift_id': _local}),
        'pending',
      );
      await queue(
        db,
        'insert_order',
        'o3',
        jsonEncode({'id': 'o3', 'shift_id': _local}),
        'failed',
      );
      await queue(
        db,
        'insert_order',
        'o2',
        jsonEncode({'id': 'o2', 'shift_id': _other}),
        'pending',
      );
      await queue(
        db,
        'samgyup_start_session',
        's1',
        jsonEncode({'id': 's1', 'shift_id': _local, 'guests': []}),
        'pending',
      );
      await queue(
        db,
        'upsert_shift',
        _local,
        jsonEncode({'id': _local, 'shift_id': _local}),
        'pending',
      );
      await queue(db, 'insert_order', 'bad', 'not json', 'pending');

      await LocalDbService().adoptServerShift(
        localId: _local,
        server: {...shiftRow(_server)},
      );

      String? shiftOf(List<Map<String, Object?>> r) =>
          r.first['shift_id'] as String?;
      expect(shiftOf(await db.query('orders', where: "id = 'o1'")), _server);
      expect(shiftOf(await db.query('orders', where: "id = 'o2'")), _other);
      expect(shiftOf(await db.query('samgyup_sessions')), _server);
      expect((await payloadOf(db, 'o1'))['shift_id'], _server);
      expect((await payloadOf(db, 'o3'))['shift_id'], _server);
      expect((await payloadOf(db, 'o2'))['shift_id'], _other);
      expect((await payloadOf(db, 's1'))['shift_id'], _server);
      expect((await payloadOf(db, _local))['shift_id'], _local);
      final bad = await db.query('sync_queue', where: "record_id = 'bad'");
      expect(bad.length, 1);
      expect(bad.first['payload'], 'not json');
      expect(
        await db.query('cashier_shifts', where: 'id = ?', whereArgs: [_local]),
        isEmpty,
      );
    },
  );
}
