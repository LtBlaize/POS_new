// lib/core/providers/staff_provider.dart
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter/foundation.dart';
import '../models/staff.dart';
import '../services/connectivity_service.dart';
import '../services/local_db_service.dart';
import '../services/sync_queue_service.dart';
import '../../features/auth/auth_provider.dart';
import 'app_context_provider.dart';
import 'dart:async';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

// ── Staff list ────────────────────────────────────────────────────────────────

final staffListProvider =
    StateNotifierProvider<StaffListNotifier, AsyncValue<List<StaffMember>>>((
      ref,
    ) {
      final client = ref.watch(supabaseClientProvider);
      final businessId = ref.watch(activeBusinessIdProvider);
      final local = ref.read(localDbServiceProvider);
      final syncQueue = ref.read(syncQueueServiceProvider);

      return StaffListNotifier(
        client: client,
        businessId: businessId,
        local: local,
        syncQueue: syncQueue,
        ref: ref,
      );
    });

class StaffListNotifier extends StateNotifier<AsyncValue<List<StaffMember>>> {
  final SupabaseClient _client;
  final String? _businessId;
  final LocalDbService _local;
  final SyncQueueService _syncQueue;
  final Ref _ref;

  StaffListNotifier({
    required SupabaseClient client,
    required String? businessId,
    required LocalDbService local,
    required SyncQueueService syncQueue,
    required Ref ref,
  }) : _client = client,
       _businessId = businessId,
       _local = local,
       _syncQueue = syncQueue,
       _ref = ref,
       super(const AsyncValue.loading()) {
    debugPrint('[Staff] StaffListNotifier constructed, businessId=$businessId');
    load();
    _ref.listen<bool>(isOnlineProvider, (prev, next) {
      if (next && prev == false) load();
    });
  }

  // Read connectivity fresh at call time — never cache it
  bool get _isOnline => _ref.read(isOnlineProvider);

  Future<void> load({bool retrying = false}) async {
    debugPrint(
      '[Staff] load() called, businessId=$_businessId, retrying=$retrying',
    );
    if (_businessId == null) {
      state = const AsyncValue.loading();
      return;
    }

    // Serve cache immediately so PIN lock isn't blocked
    try {
      final cached = await _local.getStaff(_businessId);
      if (cached.isNotEmpty) {
        state = AsyncValue.data(cached);
      }
    } catch (_) {}

    if (!_isOnline) {
      // Offline with nothing cached: show an empty list, not a spinner.
      if (!state.hasValue) state = const AsyncValue.data([]);
      return;
    }

    // Keep showing the cached staff while refreshing; only spin if none.
    if (!state.hasValue) state = const AsyncValue.loading();
    try {
      debugPrint(
        '[Staff] Querying Supabase for business_id=$_businessId, isOnline=$_isOnline',
      );
      final rows = await _client
          .from('staff_members')
          .select()
          .eq('business_id', _businessId)
          .eq('is_active', true)
          .order('created_at')
          .timeout(const Duration(seconds: 6));

      debugPrint('[Staff] Supabase returned ${(rows as List).length} raw rows');

      final members = (rows).map((r) => StaffMember.fromJson(r)).toList();

      debugPrint('[Staff] Parsed ${members.length} StaffMember objects');

      await _local.replaceStaff(_businessId, members);

      // Auto-create owner staff row for accounts registered before
      // staff_members insert was added to completeRegistration.
      // retrying guard prevents infinite recursion if RLS/replication
      // delays mean the row isn't visible immediately after insert.
      final hasOwner = members.any((m) => m.role == StaffRole.owner);
      if (!hasOwner && !retrying) {
        try {
          final profileRow =
              await _client
                  .from('profiles')
                  .select('full_name')
                  .eq('business_id', _businessId)
                  .eq('role', 'owner')
                  .maybeSingle();

          if (profileRow != null) {
            debugPrint(
              '[Staff] No owner staff row — auto-creating for existing account...',
            );
            // Generate a random 6-digit PIN and hash it.
            // The owner will be prompted to set a proper PIN on next login,
            // but at least the hash is non-empty so PIN unlock works.
            final tempPin =
                (100000 + (DateTime.now().millisecondsSinceEpoch % 900000))
                    .toString();
            final tempSalt = StaffMember.generateSalt();
            await _client.from('staff_members').insert({
              'business_id': _businessId,
              'name': profileRow['full_name'] as String,
              'role': 'owner',
              'pin_hash': StaffMember.hashPin(tempPin, tempSalt),
              'pin_salt': tempSalt,
              'is_active': true,
            });
            assert(() {
              debugPrint(
                '[Staff] Owner auto-created with temp PIN: $tempPin — owner must update this in Settings.',
              );
              return true;
            }());
            return load(retrying: true);
          }
        } catch (e) {
          debugPrint('[Staff] Could not auto-create owner staff row: $e');
        }
      }

      debugPrint(
        '[Staff] Setting state to AsyncValue.data with ${members.length} members',
      );
      state = AsyncValue.data(members);
    } catch (e, s) {
      debugPrint('[Staff] FETCH FAILED: $e');
      debugPrint('[Staff] Stack: $s');
      try {
        final cached = await _local.getStaff(_businessId);
        debugPrint('[Staff] Falling back to ${cached.length} cached rows');
        state = AsyncValue.data(cached);
      } catch (e2) {
        debugPrint('[Staff] Cache fallback ALSO failed: $e2');
        state = AsyncValue.error(e, s);
      }
    }
  }

  Future<void> addStaff({
    required String name,
    required StaffRole role,
    required String pin,
    int? maxStaffAccounts,
    bool autoLock = true,
  }) async {
    if (_businessId == null) return;

    if (maxStaffAccounts != null) {
      // "2 staff" means non-owner staff — matches the existing UI
      // convention (nonOwners filter in staff_settings_section.dart).
      // Owner is separate and unlimited.
      final currentCount =
          (state.asData?.value ?? [])
              .where((m) => m.role != StaffRole.owner)
              .length;
      if (currentCount >= maxStaffAccounts) {
        state = AsyncValue.error(
          'Staff limit reached for your plan ($maxStaffAccounts max).',
          StackTrace.current,
        );
        return;
      }
    }

    final salt = StaffMember.generateSalt();
    final newId = const Uuid().v4();
    final member = StaffMember(
      id: '',
      businessId: _businessId,
      name: name,
      role: role,
      pinHash: StaffMember.hashPin(pin, salt),
      pinSalt: salt,
        isActive: true,
        autoLock: autoLock,
    );

    if (_isOnline) {
      await _client.from('staff_members').insert(member.toJson());
      await load();
    } else {
      await _syncQueue.enqueue(
        operation: 'add_staff',
        tableName: 'staff_members',
        recordId: newId,
        payload: {...member.toJson(), 'id': newId},
      );
      final current = state.asData?.value ?? [];
      state = AsyncValue.data([
        ...current,
        StaffMember(
          id: newId,
          businessId: _businessId,
          name: name,
          role: role,
          pinHash: StaffMember.hashPin(pin, salt),
          pinSalt: salt,
        isActive: true,
        autoLock: autoLock,
        ),
      ]);
    }
  }

  Future<void> updateStaff({
    required String id,
    required String name,
    required StaffRole role,
    String? newPin,
    bool? autoLock,
  }) async {
    final data = <String, dynamic>{
      'name': name,
      'role': role.value,
      'updated_at': DateTime.now().toIso8601String(),
      if (autoLock != null) 'auto_lock': autoLock,
    };
    if (newPin != null && newPin.isNotEmpty) {
      final salt = StaffMember.generateSalt();
      data['pin_hash'] = StaffMember.hashPin(newPin, salt);
      data['pin_salt'] = salt;
    }

    if (_isOnline) {
      await _client.from('staff_members').update(data).eq('id', id);
      await load();
    } else {
      await _syncQueue.enqueue(
        operation: 'update_staff',
        tableName: 'staff_members',
        recordId: id,
        payload: data,
      );
    }
  }

  Future<void> deleteStaff(String id) async {
    if (_isOnline) {
      await _client
          .from('staff_members')
          .update({'is_active': false})
          .eq('id', id);
      await _local.deactivateStaffLocal(id);
      await load();
    } else {
      await _syncQueue.enqueue(
        operation: 'delete_staff',
        tableName: 'staff_members',
        recordId: id,
        payload: {'is_active': false},
      );
      // Without this the person vanished from the list but stayed in SQLite,
      // reappearing after a restart and still passing offline PIN checks.
      await _local.deactivateStaffLocal(id);
      final current = state.asData?.value ?? [];
      state = AsyncValue.data(current.where((m) => m.id != id).toList());
    }
  }
}

// ── Active staff session ──────────────────────────────────────────────────────

// ── Active staff session ──────────────────────────────────────────────────────

final activeStaffProvider =
    StateNotifierProvider<ActiveStaffNotifier, StaffMember?>(
      (ref) => ActiveStaffNotifier(),
    );

class ActiveStaffNotifier extends StateNotifier<StaffMember?> {
  ActiveStaffNotifier() : super(null);

  void login(StaffMember staff) => state = staff;
  void logout() => state = null;
}

// ── Staff session conflict detection ─────────────────────────────────────────
//
// When a staff PIN is entered, we upsert a row in staff_sessions with
// this device's ID. Any other device watching the same staff_id will
// see the device_id change and lock itself.

final staffSessionServiceProvider = Provider<StaffSessionService>((ref) {
  return StaffSessionService(
    client: ref.watch(supabaseClientProvider),
    isOnline: () => ref.read(isOnlineProvider),
  );
});

class StaffSessionService {
  final SupabaseClient _client;
  final bool Function() _isOnline;
  Timer? _pollTimer;

  StaffSessionService({
    required SupabaseClient client,
    required bool Function() isOnline,
  }) : _client = client,
       _isOnline = isOnline;

  /// Call this immediately after a successful PIN unlock.
  /// Upserts this device as the active session for [staff].
  /// Any other device polling will see the device_id change and lock.
  Future<void> claimSession({
    required String businessId,
    required String staffId,
  }) async {
    final deviceId = await _getDeviceId();
    try {
      await _client.from('staff_sessions').upsert({
        'business_id': businessId,
        'staff_id': staffId,
        'device_id': deviceId,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'staff_id');
    } catch (e) {
      debugPrint('[SESSION] claim FAILED error=$e');
    }
  }

  /// Starts polling every 5 seconds.
  /// Calls [onKicked] if another device has claimed this staff's session.
  void startWatching({
    required String staffId,
    required VoidCallback onKicked,
  }) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      await _checkSession(staffId: staffId, onKicked: onKicked);
    });
  }

  void stopWatching() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _checkSession({
    required String staffId,
    required VoidCallback onKicked,
  }) async {
    if (!_isOnline()) return; // offline: nothing to poll
    final deviceId = await _getDeviceId();
    try {
      final rows = await _client
          .from('staff_sessions')
          .select('device_id, created_at')
          .eq('staff_id', staffId)
          .order('created_at', ascending: false)
          .limit(1);
      if (rows.isNotEmpty) {
        final activeDevice = rows.first['device_id'] as String?;
        if (activeDevice != null && activeDevice != deviceId) {
          onKicked();
        }
      }
    } catch (e) {
      debugPrint('[SESSION] poll FAILED error=$e');
    }
  }

  /// Remove this device's session row on logout/lock.
  Future<void> clearSession(String staffId) async {
    final deviceId = await _getDeviceId();
    try {
      await _client
          .from('staff_sessions')
          .delete()
          .eq('staff_id', staffId)
          .eq('device_id', deviceId);
    } catch (_) {}
  }

  static String? _cachedDeviceId;
  Future<String> _getDeviceId() async {
    if (_cachedDeviceId != null) return _cachedDeviceId!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('device_id');
    if (id == null) {
      id = const Uuid().v4();
      await prefs.setString('device_id', id);
    }
    _cachedDeviceId = id;
    return id;
  }

  void dispose() => stopWatching();
}

// ── Offline PIN verification helper ──────────────────────────────────────────

Future<StaffMember?> verifyPinOffline({
  required String businessId,
  required String pin,
  required LocalDbService local,
}) async {
  final staff = await local.getStaff(businessId);
  try {
    return staff.firstWhere((m) => m.checkPin(pin));
  } catch (_) {
    return null;
  }
}
