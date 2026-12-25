import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/auth/auth_provider.dart';
import 'package:flutter/foundation.dart';
import '../../core/models/order.dart';
import '../../core/services/local_db_service.dart';

enum TableStatus { available, occupied, reserved }

class TableEntry {
  final String name;
  final String? uuid;
  final TableStatus status;
  final String? orderId;
  final double x;
  final double y;
  final double w;
  final double h;

  const TableEntry({
    required this.name,
    this.uuid,
    this.status = TableStatus.available,
    this.orderId,
    this.x = 0,
    this.y = 0,
    this.w = 80,
    this.h = 80,
  });

  /// True when the table is not free for a new party. Use this for blocking
  /// checks, so a status added later cannot silently count as free.
  bool get isBusy => status != TableStatus.available;

  TableEntry copyWith({
    String? uuid,
    TableStatus? status,
    String? orderId,
    bool clearOrder = false,
    double? x,
    double? y,
    double? w,
    double? h,
  }) {
    return TableEntry(
      name: name,
      uuid: uuid ?? this.uuid,
      status: status ?? this.status,
      orderId: clearOrder ? null : (orderId ?? this.orderId),
      x: x ?? this.x,
      y: y ?? this.y,
      w: w ?? this.w,
      h: h ?? this.h,
    );
  }
}

class TableState {
  final List<TableEntry> tables;
  final String? selectedTableName;
  final bool isLoading;

  const TableState({
    required this.tables,
    this.selectedTableName,
    this.isLoading = false,
  });

  TableState copyWith({
    List<TableEntry>? tables,
    String? selectedTableName,
    bool clearSelection = false,
    bool? isLoading,
  }) {
    return TableState(
      tables: tables ?? this.tables,
      selectedTableName:
          clearSelection ? null : selectedTableName ?? this.selectedTableName,
      isLoading: isLoading ?? this.isLoading,
    );
  }

  String? uuidForTable(String name) {
    try {
      return tables.firstWhere((t) => t.name == name).uuid;
    } catch (_) {
      return null;
    }
  }

  String? tableNameForUuid(String uuid) {
    try {
      return tables.firstWhere((t) => t.uuid == uuid).name;
    } catch (_) {
      return null;
    }
  }
}

class TableNotifier extends StateNotifier<TableState> {
  final SupabaseClient _client;
  final String? _businessId;

  RealtimeChannel? _channel;
  Timer? _reloadTimer;

  /// Only the newest load may write its result, so a slow reload cannot
  /// overwrite a newer one.
  int _loadGen = 0;

  /// Tables dragged but not yet saved; a reload must not snap them back.
  bool _layoutDirty = false;

  TableNotifier({required SupabaseClient client, required String? businessId})
    : _client = client,
      _businessId = businessId,
      super(const TableState(tables: [], isLoading: true)) {
    if (businessId != null) {
      _loadTables();
      _subscribe(businessId);
    }
  }

  /// Reload when another device changes a table or an order.
  void _subscribe(String businessId) {
    try {
      var channel = _client.channel('tables_$businessId');
      for (final table in const ['restaurant_tables', 'orders']) {
        channel = channel.onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: table,
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'business_id',
            value: businessId,
          ),
          callback: (_) => _scheduleReload(),
        );
      }
      // Also reload on every (re)connect: events sent while away are lost.
      _channel = channel.subscribe((status, _) {
        if (status == RealtimeSubscribeStatus.subscribed) _scheduleReload();
      });
    } catch (e) {
      debugPrint('[Tables] realtime subscribe failed: $e');
    }
  }

  /// One order change fires several events; reload once after they settle.
  void _scheduleReload() {
    if (!mounted) return;
    _reloadTimer?.cancel();
    _reloadTimer = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_loadTables(silent: true, keepOnError: true)),
    );
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    final channel = _channel;
    if (channel != null) unawaited(_client.removeChannel(channel));
    super.dispose();
  }

  /// Soft-hides a table (is_active = false) so historical orders keep their
  /// reference. Returns null on success, or a message to show the user.
  Future<String?> deleteTable(String uuid) async {
    try {
      final rows = await _client
          .from('restaurant_tables')
          .update({'is_active': false})
          .eq('id', uuid)
          .select('id');
      if ((rows as List).isEmpty) {
        return 'Could not hide the table. It was not found or you do not have permission.';
      }
    } catch (e) {
      return 'Could not hide the table: $e';
    }
    await _loadTables();
    return null;
  }

  List<TableEntry> _parseRows(List rows) =>
      rows.map((r) {
        final row = Map<String, dynamic>.from(r as Map);
        final meta = (row['metadata'] as Map?)?.cast<String, dynamic>() ?? {};
        final openOrder =
            (row['orders'] as List?)
                ?.cast<Map<String, dynamic>>()
                .where(
                  (o) =>
                      o['paid_at'] == null &&
                      o['status'] != 'cancelled' &&
                      o['billed_out_at'] == null,
                )
                .firstOrNull;
        return TableEntry(
          name: row['table_number'].toString(),
          uuid: row['id'] as String,
          // Occupied = has a real open order. The is_occupied flag goes
          // stale whenever the fire-and-forget update fails.
          status:
              openOrder != null ? TableStatus.occupied : TableStatus.available,
          x: (meta['x'] as num?)?.toDouble() ?? 0,
          y: (meta['y'] as num?)?.toDouble() ?? 0,
          w: (meta['w'] as num?)?.toDouble() ?? 80,
          h: (meta['h'] as num?)?.toDouble() ?? 80,
          orderId: openOrder?['id'] as String?,
        );
      }).toList();

  /// [silent] skips the loading spinner. [keepOnError] keeps what is on screen
  /// instead of falling back to the cache when a background reload fails.
  Future<void> _loadTables({
    bool silent = false,
    bool keepOnError = false,
  }) async {
    if (_businessId == null || !mounted) return;
    final gen = ++_loadGen;
    final local = LocalDbService();
    final key = 'tables:$_businessId';
    if (!silent) state = state.copyWith(isLoading: true);
    try {
      final tableRows = await _client
          .from('restaurant_tables')
          .select('id, table_number, is_occupied, metadata')
          .eq('business_id', _businessId)
          .eq('is_active', true)
          .order('table_number')
          .timeout(const Duration(seconds: 8));
      // Only open orders (uses your idx_orders_open_tickets index).
      final openRows = await _client
          .from('orders')
          .select('id, status, paid_at, billed_out_at, table_id')
          .eq('business_id', _businessId)
          .isFilter('paid_at', null)
          .neq('status', 'cancelled')
          .not('table_id', 'is', null)
          .timeout(const Duration(seconds: 8));
      final byTable = <String, List<Map<String, dynamic>>>{};
      for (final o in openRows as List) {
        final m = Map<String, dynamic>.from(o as Map);
        byTable.putIfAbsent(m['table_id'] as String, () => []).add(m);
      }
      final rows = [
        for (final t in tableRows as List)
          {
            ...Map<String, dynamic>.from(t as Map),
            'orders': byTable[(t)['id']] ?? <Map<String, dynamic>>[],
          },
      ];
      await local.setKv(key, rows);
      var loaded = await _overlayPendingOrders(_parseRows(rows as List), local);
      loaded = await _overlayOpenSessions(loaded, local);
      if (!mounted || gen != _loadGen) return;
      state = state.copyWith(
        tables: _keepUnsavedLayout(loaded),
        isLoading: false,
      );
    } catch (e) {
      debugPrint('[Tables] load failed: $e');
      // Nothing on screen yet: the cache is still better than a spinner.
      if (keepOnError && !state.isLoading) return;
      final cached = await local.getKv(key);
      var tables = cached is List ? _parseRows(cached) : <TableEntry>[];
      tables = await _overlayLocalOccupancy(tables, local);
      tables = await _overlayOpenSessions(tables, local);
      if (!mounted || gen != _loadGen) return;
      state = state.copyWith(
        tables: _keepUnsavedLayout(tables),
        isLoading: false,
      );
    }
  }

  List<TableEntry> _keepUnsavedLayout(List<TableEntry> loaded) {
    if (!_layoutDirty) return loaded;
    final current = {for (final t in state.tables) t.name: t};
    return [
      for (final t in loaded)
        t.copyWith(x: current[t.name]?.x, y: current[t.name]?.y),
    ];
  }

  /// Orders taken on this device that the server has not received yet still
  /// hold their table.
  Future<List<TableEntry>> _overlayPendingOrders(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final d = await local.db;
      final rows = await d.rawQuery(
        'SELECT id, table_id FROM orders '
        'WHERE table_id IS NOT NULL AND paid_at IS NULL '
        "AND status != 'cancelled' AND billed_out_at IS NULL "
        'AND id IN (SELECT record_id FROM sync_queue '
        "WHERE status = 'pending')",
      );
      if (rows.isEmpty) return tables;
      final byTable = <String, String>{
        for (final r in rows) r['table_id'] as String: r['id'] as String,
      };
      return [
        for (final t in tables)
          if (!t.isBusy && byTable.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: byTable[t.uuid])
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  /// Samgyup prepaid dining: a table with a running session stays occupied
  /// even while every bill on it is paid. No-op when there are no sessions.
  Future<List<TableEntry>> _overlayOpenSessions(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final d = await local.db;
      final rows = await d.rawQuery(
        "SELECT table_id, order_id FROM samgyup_sessions "
        "WHERE status = 'open' AND table_id IS NOT NULL",
      );
      if (rows.isEmpty) return tables;
      final byTable = <String, String?>{
        for (final r in rows) r['table_id'] as String: r['order_id'] as String?,
      };
      return [
        for (final t in tables)
          if (t.uuid != null &&
              t.status != TableStatus.occupied &&
              byTable.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: byTable[t.uuid])
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  /// Offline: work out which tables are occupied from local unpaid orders.
  Future<List<TableEntry>> _overlayLocalOccupancy(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final orders = await local.getOrders(_businessId!);
      final byId = {for (final o in orders) o.id: o};
      final open = <String, Order>{};
      for (final o in orders) {
        if (o.tableId == null || !o.holdsTable) continue;
        open.putIfAbsent(o.tableId!, () => o); // newest first
      }
      return [
        for (final t in tables)
          if (t.uuid != null && open.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: open[t.uuid]!.id)
          else if (t.orderId != null && byId[t.orderId] != null)
            t.copyWith(status: TableStatus.available, clearOrder: true)
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  Future<void> refresh() => _loadTables(silent: true);

  void selectTable(String name) {
    if (state.selectedTableName == name) {
      state = state.copyWith(clearSelection: true);
    } else {
      state = state.copyWith(selectedTableName: name);
    }
  }

  void clearSelection() => state = state.copyWith(clearSelection: true);

  void occupyTable(String name, String orderId) {
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name == name)
            t.copyWith(status: TableStatus.occupied, orderId: orderId)
          else
            t,
      ],
    );
    _updateOccupied(name, occupied: true);
  }

  void freeTable(String name) {
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name == name)
            t.copyWith(status: TableStatus.available, clearOrder: true)
          else
            t,
      ],
      clearSelection: state.selectedTableName == name,
    );
    _updateOccupied(name, occupied: false);
  }

  void moveTable(String name, double x, double y) {
    _layoutDirty = true;
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name == name) t.copyWith(x: x, y: y) else t,
      ],
    );
  }

  Future<void> saveLayout() async {
    if (_businessId == null) return;
    for (final t in state.tables) {
      if (t.uuid == null) continue;
      try {
        await _client
            .from('restaurant_tables')
            .update({
              'metadata': {'x': t.x, 'y': t.y, 'w': t.w, 'h': t.h},
            })
            .eq('id', t.uuid!);
      } catch (_) {}
    }
    _layoutDirty = false;
  }

  Future<void> _updateOccupied(String name, {required bool occupied}) async {
    if (_businessId == null) return;
    try {
      await _client
          .from('restaurant_tables')
          .update({'is_occupied': occupied})
          .eq('business_id', _businessId)
          .eq('table_number', name);
    } catch (_) {}
  }
}

final tableProvider = StateNotifierProvider<TableNotifier, TableState>((ref) {
  final client = ref.watch(supabaseClientProvider);
  final businessId = ref.watch(
    profileProvider.select((p) => p.value?.businessId),
  );
  return TableNotifier(client: client, businessId: businessId);
});

final selectedTableProvider = Provider<String?>((ref) {
  return ref.watch(tableProvider).selectedTableName;
});
