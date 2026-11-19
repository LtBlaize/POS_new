// lib/core/services/samgyup_local_schema.dart
//
// Local (SQLite) schema for Samgyup / unlimited-buffet mode. SCHEMA v25.
//
// v24 shipped an earlier shape (REAL money, status active/ended, package on
// the session). Prod and local tables were empty and no UI wrote to them, so
// v25 drops and recreates. Column names mirror the Supabase v2 tables 1:1
// (money = INTEGER centavos) so sync payloads upsert without remapping.
// Local-only columns: synced_at (all tables), is_offline (sessions,
// guest_packages).
//
// `version` is the last server-known version of the row. A queued edit sends
// it as the expected version; a mismatch must throw SyncConflictException.
//
// Failure policy: migrations here never swallow errors. sqflite runs
// onCreate/onUpgrade in a transaction, so a throw rolls the whole upgrade back
// and the DB stays at its previous user_version.

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

const kSamgyupLocalTables = <String>[
  'samgyup_packages',
  'samgyup_package_items',
  'samgyup_sessions',
  'samgyup_guest_packages',
  'samgyup_clock_events',
  'samgyup_refills',
];

/// v24 tables that no longer exist in v25.
const kSamgyupLegacyTables = <String>[
  'samgyup_session_guests',
  'samgyup_session_events',
];

const _kExpectedColumns = <String, Set<String>>{
  'samgyup_packages': {
    'id', 'business_id', 'name', 'description', 'price_adult_cents',
    'price_child_cents', 'price_senior_cents', 'time_limit_minutes',
    'grace_minutes', 'overtime_fee_cents', 'overtime_block_minutes',
    'sort_order', 'is_active', 'created_at', 'updated_at', 'version',
    'synced_at',
  },
  'samgyup_package_items': {
    'id', 'business_id', 'package_id', 'product_id', 'product_name',
    'max_per_head', 'is_active', 'created_at', 'updated_at', 'version',
    'synced_at',
  },
  'samgyup_sessions': {
    'id', 'business_id', 'table_id', 'order_id', 'staff_id', 'staff_name',
    'shift_id', 'status', 'started_at', 'ended_at', 'notes', 'created_at',
    'updated_at', 'version', 'is_offline', 'synced_at',
  },
  'samgyup_guest_packages': {
    'id', 'business_id', 'session_id', 'package_id', 'package_name',
    'guest_type', 'head_count', 'unit_price_cents', 'time_limit_minutes',
    'grace_minutes', 'overtime_fee_cents', 'overtime_block_minutes',
    'is_active', 'created_at', 'updated_at', 'version', 'is_offline',
    'synced_at',
  },
  'samgyup_clock_events': {
    'id', 'business_id', 'session_id', 'event_type', 'minutes',
    'occurred_at', 'recorded_at', 'staff_id', 'note', 'synced_at',
  },
  'samgyup_refills': {
    'id', 'business_id', 'session_id', 'order_id', 'order_item_id',
    'product_id', 'variant_id', 'product_name', 'quantity', 'staff_id',
    'created_at', 'synced_at',
  },
};

const _kExpectedIndexes = <String>[
  'idx_samgyup_packages_business',
  'idx_samgyup_package_items_package',
  'idx_samgyup_sessions_one_open_per_table',
  'idx_samgyup_sessions_one_per_order',
  'idx_samgyup_sessions_business_started',
  'idx_samgyup_guest_packages_session',
  'idx_samgyup_clock_one_start_per_session',
  'idx_samgyup_clock_events_session',
  'idx_samgyup_refills_session_product',
  'idx_samgyup_refills_order',
];

/// CREATE ... IF NOT EXISTS. NOTE: this will NOT repair a stale table of an
/// older shape; always follow it with [verifySamgyupSchema].
Future<void> createSamgyupTables(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_packages (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      name TEXT NOT NULL,
      description TEXT,
      price_adult_cents INTEGER NOT NULL CHECK (price_adult_cents >= 0),
      price_child_cents INTEGER CHECK (price_child_cents >= 0),
      price_senior_cents INTEGER CHECK (price_senior_cents >= 0),
      time_limit_minutes INTEGER NOT NULL DEFAULT 90 CHECK (time_limit_minutes > 0),
      grace_minutes INTEGER NOT NULL DEFAULT 0 CHECK (grace_minutes >= 0),
      overtime_fee_cents INTEGER NOT NULL DEFAULT 0 CHECK (overtime_fee_cents >= 0),
      overtime_block_minutes INTEGER NOT NULL DEFAULT 30 CHECK (overtime_block_minutes > 0),
      sort_order INTEGER NOT NULL DEFAULT 0,
      is_active INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1,
      synced_at TEXT NOT NULL
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_packages_business '
    'ON samgyup_packages(business_id, sort_order)',
  );

  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_package_items (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      package_id TEXT NOT NULL,
      product_id TEXT NOT NULL,
      product_name TEXT NOT NULL,
      max_per_head INTEGER CHECK (max_per_head IS NULL OR max_per_head > 0),
      is_active INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1,
      synced_at TEXT NOT NULL,
      UNIQUE (package_id, product_id),
      FOREIGN KEY (package_id) REFERENCES samgyup_packages(id)
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_package_items_package '
    'ON samgyup_package_items(package_id)',
  );

  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_sessions (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      table_id TEXT,
      order_id TEXT,
      staff_id TEXT,
      staff_name TEXT,
      shift_id TEXT,
      status TEXT NOT NULL DEFAULT 'open'
        CHECK (status IN ('open','closed','cancelled')),
      started_at TEXT NOT NULL,
      ended_at TEXT,
      notes TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1,
      is_offline INTEGER NOT NULL DEFAULT 0,
      synced_at TEXT,
      CHECK ((status = 'open') = (ended_at IS NULL))
    )
  ''');
  // Same invariants as Postgres: one open session per table, one per order.
  await db.execute(
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_samgyup_sessions_one_open_per_table '
    "ON samgyup_sessions(table_id) WHERE status = 'open' AND table_id IS NOT NULL",
  );
  await db.execute(
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_samgyup_sessions_one_per_order '
    'ON samgyup_sessions(order_id) WHERE order_id IS NOT NULL',
  );
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_sessions_business_started '
    'ON samgyup_sessions(business_id, started_at)',
  );

  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_guest_packages (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      session_id TEXT NOT NULL,
      package_id TEXT NOT NULL,
      package_name TEXT NOT NULL,
      guest_type TEXT NOT NULL DEFAULT 'adult'
        CHECK (guest_type IN ('adult','child','senior')),
      head_count INTEGER NOT NULL CHECK (head_count > 0),
      unit_price_cents INTEGER NOT NULL CHECK (unit_price_cents >= 0),
      time_limit_minutes INTEGER NOT NULL CHECK (time_limit_minutes > 0),
      grace_minutes INTEGER NOT NULL DEFAULT 0 CHECK (grace_minutes >= 0),
      overtime_fee_cents INTEGER NOT NULL DEFAULT 0 CHECK (overtime_fee_cents >= 0),
      overtime_block_minutes INTEGER NOT NULL DEFAULT 30 CHECK (overtime_block_minutes > 0),
      is_active INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1,
      is_offline INTEGER NOT NULL DEFAULT 0,
      synced_at TEXT,
      FOREIGN KEY (session_id) REFERENCES samgyup_sessions(id),
      FOREIGN KEY (package_id) REFERENCES samgyup_packages(id)
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_guest_packages_session '
    'ON samgyup_guest_packages(session_id)',
  );

  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_clock_events (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      session_id TEXT NOT NULL,
      event_type TEXT NOT NULL
        CHECK (event_type IN ('start','pause','resume','extend','stop')),
      minutes INTEGER,
      occurred_at TEXT NOT NULL,
      recorded_at TEXT,
      staff_id TEXT,
      note TEXT,
      synced_at TEXT,
      CHECK ((event_type = 'extend') = (minutes IS NOT NULL)),
      CHECK (minutes IS NULL OR minutes > 0),
      FOREIGN KEY (session_id) REFERENCES samgyup_sessions(id)
    )
  ''');
  await db.execute(
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_samgyup_clock_one_start_per_session '
    "ON samgyup_clock_events(session_id) WHERE event_type = 'start'",
  );
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_clock_events_session '
    'ON samgyup_clock_events(session_id, occurred_at, id)',
  );

  await db.execute('''
    CREATE TABLE IF NOT EXISTS samgyup_refills (
      id TEXT PRIMARY KEY,
      business_id TEXT NOT NULL,
      session_id TEXT NOT NULL,
      order_id TEXT,
      order_item_id TEXT,
      product_id TEXT NOT NULL,
      variant_id TEXT,
      product_name TEXT NOT NULL,
      quantity INTEGER NOT NULL CHECK (quantity > 0),
      staff_id TEXT,
      created_at TEXT NOT NULL,
      synced_at TEXT,
      FOREIGN KEY (session_id) REFERENCES samgyup_sessions(id)
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_refills_session_product '
    'ON samgyup_refills(session_id, product_id)',
  );
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_samgyup_refills_order '
    'ON samgyup_refills(order_id)',
  );
}

/// Drops every Samgyup table (v25 and v24 legacy). Children first.
Future<void> dropSamgyupTables(Database db) async {
  for (final t in const [
    'samgyup_refills',
    'samgyup_clock_events',
    'samgyup_guest_packages',
    'samgyup_session_events', // v24 legacy
    'samgyup_session_guests', // v24 legacy
    'samgyup_package_items',
    'samgyup_sessions',
    'samgyup_packages',
  ]) {
    await db.execute('DROP TABLE IF EXISTS $t');
  }
}

/// v24 -> v25 (also run for any DB older than 24, which never had the tables).
///
/// Queued v24-era samgyup_* ops are deleted: no shipped code ever enqueued
/// them, their payloads are the wrong shape for v25, and leaving them
/// dead-lettered would block their conflict key (`order:ID`) forever.
Future<void> migrateSamgyupToV25(Database db) async {
  final purged = await db.rawDelete(
    "DELETE FROM sync_queue WHERE operation LIKE 'samgyup\\_%' ESCAPE '\\'",
  );
  if (purged > 0) {
    debugPrint('[LocalDb] v25: purged $purged legacy samgyup sync entries');
  }
  await dropSamgyupTables(db);
  await createSamgyupTables(db);
  await verifySamgyupSchema(db);
  debugPrint('[LocalDb] v25: samgyup tables rebuilt');
}

/// Throws StateError listing every deviation: missing/extra tables, columns
/// that differ from the expected set, missing indexes, leftover legacy tables.
Future<void> verifySamgyupSchema(DatabaseExecutor db) async {
  final problems = <String>[];

  for (final e in _kExpectedColumns.entries) {
    final cols =
        (await db.rawQuery('PRAGMA table_info(${e.key})'))
            .map((r) => r['name'] as String)
            .toSet();
    if (cols.isEmpty) {
      problems.add('${e.key}: table missing');
      continue;
    }
    final missing = e.value.difference(cols);
    final extra = cols.difference(e.value);
    if (missing.isNotEmpty) problems.add('${e.key}: missing columns $missing');
    if (extra.isNotEmpty) problems.add('${e.key}: unexpected columns $extra');
  }

  for (final t in kSamgyupLegacyTables) {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      [t],
    );
    if (rows.isNotEmpty) problems.add('$t: legacy table still present');
  }

  final idx =
      (await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'"))
          .map((r) => r['name'] as String)
          .toSet();
  for (final i in _kExpectedIndexes) {
    if (!idx.contains(i)) problems.add('index $i missing');
  }

  if (problems.isNotEmpty) {
    throw StateError('Samgyup local schema invalid: ${problems.join('; ')}');
  }
}/// Deletes closed/cancelled sessions older than [cutoffIso] and their
/// children. Keeps anything not yet synced or still in the sync queue
/// (matched by session id OR by the session's order id).
Future<void> pruneSamgyupStale(
  DatabaseExecutor db,
  String businessId,
  String cutoffIso,
) async {
  const old =
      "SELECT id FROM samgyup_sessions WHERE business_id = ? "
      "AND status != 'open' AND started_at < ? AND is_offline = 0 "
      "AND id NOT IN (SELECT record_id FROM sync_queue) "
      "AND (order_id IS NULL OR order_id NOT IN (SELECT record_id FROM sync_queue)) "
      "AND id NOT IN ("
      "SELECT session_id FROM samgyup_clock_events "
      "WHERE id IN (SELECT record_id FROM sync_queue) "
      "UNION SELECT session_id FROM samgyup_refills "
      "WHERE id IN (SELECT record_id FROM sync_queue) "
      "UNION SELECT session_id FROM samgyup_guest_packages "
      "WHERE id IN (SELECT record_id FROM sync_queue))";
  for (final t in const [
    'samgyup_refills',
    'samgyup_clock_events',
    'samgyup_guest_packages',
  ]) {
    await db.rawDelete('DELETE FROM $t WHERE session_id IN ($old)', [
      businessId,
      cutoffIso,
    ]);
  }
  await db.rawDelete(
    'DELETE FROM samgyup_sessions WHERE id IN ($old)',
    [businessId, cutoffIso],
  );
}