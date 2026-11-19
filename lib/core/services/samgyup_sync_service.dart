// lib/core/services/samgyup_sync_service.dart
//
// Pull side of Samgyup sync: Supabase -> SQLite, so every device sees the
// same sessions, clocks and refills. (The push side is the sync queue.)
//
//   * Pulls on start, when connectivity returns, after the queue flushes
//     (syncCompleteProvider) and on any realtime change, debounced.
//   * Realtime needs the six samgyup_* tables in the supabase_realtime
//     publication. If it isn't, pulls still happen on the other triggers.
//   * Start it only in Samgyup mode: ref.watch(samgyupSyncProvider) from
//     SamgyupHome.

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../features/auth/auth_provider.dart';
import '../../features/tables/table_provider.dart';
import '../providers/app_context_provider.dart';
import 'connectivity_service.dart';
import 'samgyup_repository.dart';
import 'sync_queue_service.dart';

/// Sessions started within this many days get their children pulled.
const _kChildWindowDays = 3;
const _kChunk = 20;

final samgyupSyncProvider = Provider<SamgyupSyncController>((ref) {
  final businessId = ref.watch(activeBusinessIdProvider);
  final c = SamgyupSyncController(ref, businessId);
  ref.listen<bool>(isOnlineProvider, (prev, next) {
    if (next && prev == false) c.schedulePull();
  });
  ref.listen<DateTime?>(syncCompleteProvider, (_, _) => c.schedulePull());
  ref.onDispose(c.dispose);
  c.start();
  return c;
});

class SamgyupSyncController {
  final Ref _ref;
  final String? _businessId;
  RealtimeChannel? _channel;
  Timer? _debounce;
  bool _pulling = false;
  bool _again = false;
  bool _disposed = false;

  SamgyupSyncController(this._ref, this._businessId);

  void start() {
    if (_businessId == null) return;
    _subscribe();
    schedulePull(immediate: true);
  }

  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    final ch = _channel;
    if (ch != null) {
      try {
        _ref.read(supabaseClientProvider).removeChannel(ch);
      } catch (_) {}
    }
  }

  void schedulePull({bool immediate = false}) {
    if (_disposed || _businessId == null) return;
    _debounce?.cancel();
    _debounce = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 800),
      () => unawaited(pull()),
    );
  }

  void _subscribe() {
    if (!_ref.read(isOnlineProvider)) return;
    try {
      var ch = _ref
          .read(supabaseClientProvider)
          .channel('samgyup_$_businessId');
      for (final t in const [
        'samgyup_packages',
        'samgyup_package_items',
        'samgyup_sessions',
        'samgyup_guest_packages',
        'samgyup_clock_events',
        'samgyup_refills',
      ]) {
        ch = ch.onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: t,
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'business_id',
            value: _businessId!,
          ),
          callback: (_) => schedulePull(),
        );
      }
      _channel = ch.subscribe();
    } catch (e) {
      debugPrint('[Samgyup] realtime subscribe failed: $e');
    }
  }

  List<Map<String, dynamic>> _rows(Object? r) =>
      List<Map<String, dynamic>>.from(r as List);

  Future<List<Map<String, dynamic>>> _byIds(
    SupabaseClient c,
    String table,
    List<String> ids,
  ) async {
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < ids.length; i += _kChunk) {
      final chunk = ids.sublist(i, min(i + _kChunk, ids.length));
      out.addAll(_rows(await c.from(table).select().inFilter('session_id', chunk)));
    }
    return out;
  }

  Future<void> pull() async {
    final businessId = _businessId;
    if (businessId == null || _disposed) return;
    if (!_ref.read(isOnlineProvider)) return;
    if (_pulling) {
      _again = true;
      return;
    }
    _pulling = true;
    try {
      final c = _ref.read(supabaseClientProvider);
      final cutoff =
          DateTime.now()
              .toUtc()
              .subtract(const Duration(days: _kChildWindowDays))
              .toIso8601String();

      final packages = _rows(
        await c.from('samgyup_packages').select().eq('business_id', businessId),
      );
      final items = _rows(
        await c
            .from('samgyup_package_items')
            .select()
            .eq('business_id', businessId),
      );
      final open = _rows(
        await c
            .from('samgyup_sessions')
            .select()
            .eq('business_id', businessId)
            .eq('status', 'open'),
      );
      final recent = _rows(
        await c
            .from('samgyup_sessions')
            .select()
            .eq('business_id', businessId)
            .gte('started_at', cutoff),
      );
      final byId = {for (final s in [...recent, ...open]) s['id'] as String: s};
      final sessions = byId.values.toList();
      final ids = byId.keys.toList();

      final result = await _ref
          .read(samgyupRepositoryProvider)
          .mergeRemote(
            packages: packages,
            packageItems: items,
            sessions: sessions,
            guestPackages: await _byIds(c, 'samgyup_guest_packages', ids),
            clockEvents: await _byIds(c, 'samgyup_clock_events', ids),
            refills: await _byIds(c, 'samgyup_refills', ids),
          );

      if (_disposed) return;
      _ref.read(samgyupRevisionProvider.notifier).state++;
      // Another device opened or closed a table: re-read table occupancy.
      if (result.sessionsChanged > 0) {
        unawaited(_ref.read(tableProvider.notifier).refresh());
      }
    } catch (e, s) {
      debugPrint('[Samgyup] pull failed: $e\n$s');
    } finally {
      _pulling = false;
      if (_again && !_disposed) {
        _again = false;
        schedulePull();
      }
    }
  }
}