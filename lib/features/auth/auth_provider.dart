// lib/features/auth/auth_provider.dart

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'dart:math';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/models/profile.dart';
import '../../core/models/business.dart';
import '../../core/services/feature_manager.dart';
import '../../core/services/lan_server_service.dart';
import '../../core/models/staff.dart';
import '../../core/services/local_db_service.dart';
import '../../core/services/connectivity_service.dart';
import '../../core/utils/trusted_clock.dart';

// Simple static flag — set BEFORE signUp(), cleared after completeRegistration()
// Used to prevent the auth listener from navigating during the 2-step registration flow.
class RegistrationGuard {
  static bool isRegistering = false;
}

// Set while the user is mid-password-reset so MyApp's auth listener
// doesn't navigate on the temporary recovery session.
class RecoveryGuard {
  static bool isRecovering = false;
}
// ── Providers ─────────────────────────────────────────────────────────────────

final supabaseClientProvider = Provider<SupabaseClient>(
  (_) => Supabase.instance.client,
);

// ── FIX: Filtered auth stream ─────────────────────────────────────────────────
//
// The raw onAuthStateChange stream fires for EVERY Supabase internal event:
//   signedIn, tokenRefreshed, userUpdated, signedOut, initialSession, etc.
//
// The old code mapped ALL of them to a user, meaning:
//   1. login()  → signedIn fires  → profileProvider rebuilds
//              → tokenRefreshed fires immediately after (user still set)
//              → profileProvider rebuilds AGAIN mid-flight
//              → .asData is null for a moment → _PendingPosScreen shows
//              → featureManager is null → router can't resolve /pos
//              → gets stuck or loops back to /login
//
//   2. signOut() → signedOut fires → user = null
//              → nobody in the old code was listening to navigate to /login
//              → stuck on whatever screen was showing
//
// The fix: only emit on events we actually care about, and deduplicate
// by user ID so multiple rapid events for the same user don't re-trigger
// profileProvider rebuilds unnecessarily.
final authStateProvider = StreamProvider<User?>((ref) {
  final client = ref.watch(supabaseClientProvider);

  return client.auth.onAuthStateChange
      // Transient failures (AuthRetryableFetchException, SocketException, ...)
      // arrive as stream ERRORS, not signedOut events. A genuinely invalid
      // refresh token makes the SDK clear the session and emit a real
      // signedOut event, which still passes the filter below. So dropping
      // errors here never hides a real sign-out.
      .handleError((Object error, StackTrace stack) {
        debugPrint(
          '[Auth] Ignoring auth stream error (not a sign-out): $error',
        );
      })
      .where(
        (event) =>
            // Only react to these four meaningful transitions.
            // tokenRefreshed, userUpdated, passwordRecovery etc. are filtered out.
            event.event == AuthChangeEvent.signedIn ||
            event.event == AuthChangeEvent.signedOut ||
            event.event == AuthChangeEvent.initialSession ||
            // ignore: deprecated_member_use
            event.event == AuthChangeEvent.userDeleted,
      )
      .map((event) => event.session?.user)
      // Deduplicate: only emit when the user ID actually changes.
      // This prevents profileProvider from rebuilding when Supabase fires
      // a second signedIn event (e.g. after token refresh at startup).
      .distinct((a, b) => a?.id == b?.id);
});
const _offlineGrace = Duration(days: 7);

/// Offline only: if the cached dates say "expired" but we verified online
/// recently, keep access until the grace window ends.
Map<String, dynamic> _applyOfflineGrace(Map<String, dynamic> m) {
  final verified = DateTime.tryParse(m['_verified_at'] as String? ?? '');
  final biz = m['businesses'];
  if (verified == null || biz is! Map) return m;
  final b = Map<String, dynamic>.from(biz);
  final now = TrustedClock.now();
  DateTime? d(String k) => DateTime.tryParse(b[k] as String? ?? '');
  final sub = d('subscription_expires_at');
  final trial = d('trial_ends_at');
  bool liveAt(DateTime t) =>
      (sub != null && sub.isAfter(t)) || (trial != null && trial.isAfter(t));
  final graceEnd = verified.add(_offlineGrace);
  // Grace only continues access the server had confirmed at the last check.
  // If that check already showed "expired", there is no grace.
  if (!liveAt(now) && liveAt(verified) && now.isBefore(graceEnd)) {
    b['subscription_expires_at'] = graceEnd.toIso8601String();
  }
  return {...m, 'businesses': b};
}

final profileProvider = FutureProvider<Profile?>((ref) async {
  // Use currentUser directly as fallback — authStateProvider.future may
  // never resolve if initialSession fired before this provider was watched.
  final userAsync = await ref
      .watch(authStateProvider.future)
      .timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          debugPrint(
            '[Profile] authState timeout — falling back to currentUser',
          );
          return Supabase.instance.client.auth.currentUser;
        },
      );
  debugPrint('[Profile] authState resolved, user: ${userAsync?.id}');
  final user = userAsync;
  if (user == null) {
    debugPrint('[Profile] user is null — returning null');
    return null;
  }
  debugPrint('[Profile] fetching from Supabase for ${user.id}');

  final client = ref.watch(supabaseClientProvider);
  final local = ref.read(localDbServiceProvider);
  final cacheKey = 'profile:${user.id}';
  Map<String, dynamic>? map;
  try {
    map = await client
        .from('profiles')
        .select('*, businesses(*)')
        .eq('id', user.id)
        .maybeSingle()
        .timeout(Duration(seconds: ref.read(isOnlineProvider) ? 6 : 1));
  } catch (e) {
    debugPrint('[Profile] query failed or timed out: $e');
    final cached = await local.getKv(cacheKey);
    if (cached is Map) {
      debugPrint('[Profile] offline, using cached profile');
      // Refresh from the server as soon as we're back online.
      ref.listen<bool>(isOnlineProvider, (prev, next) {
        if (next && prev == false) ref.invalidateSelf();
      });
      final cachedMap = Map<String, dynamic>.from(cached);
      final v = DateTime.tryParse(cachedMap['_verified_at'] as String? ?? '');
      if (v != null) TrustedClock.setFloor(v);
      return Profile.fromMap(_applyOfflineGrace(cachedMap));
    }
    rethrow; // no cache = first run on this device
  }

  var verifiedAt = DateTime.now().toUtc();
  try {
    final s = await client
        .rpc('server_now')
        .timeout(const Duration(seconds: 3));
    final t = DateTime.tryParse(s?.toString() ?? '');
    if (t != null) {
      verifiedAt = t.toUtc();
      TrustedClock.sync(verifiedAt);
    }
  } catch (_) {
    // server_now not deployed or unreachable: fall back to device time.
  }
  if (map != null) {
    await local.setKv(cacheKey, {
      ...map,
      '_verified_at': verifiedAt.toIso8601String(),
    });
  }
  return map != null ? Profile.fromMap(map) : null;
});

final businessTypeProvider = Provider<BusinessType?>((ref) {
  return ref.watch(profileProvider).value?.businessType;
});

final businessProvider = Provider<Business?>((ref) {
  return ref.watch(profileProvider).value?.business;
});

final featureConfigProvider = FutureProvider<Map<String, dynamic>?>((
  ref,
) async {
  final businessId = ref.watch(businessProvider.select((b) => b?.id));
  if (businessId == null) return null;
  final client = ref.watch(supabaseClientProvider);
  final local = ref.read(localDbServiceProvider);
  final key = 'feature_cfg:$businessId';
  try {
    final row = await client
        .from('business_configs')
        .select(
          'enable_barcode_scanner, enable_kitchen_display, enable_table_management, low_stock_threshold, dining_mode',
        )
        .eq('business_id', businessId)
        .maybeSingle()
        .timeout(Duration(seconds: ref.read(isOnlineProvider) ? 5 : 1));
    if (row != null) await local.setKv(key, row);
    return row;
  } catch (e) {
    debugPrint('[FeatureConfig] load failed, using cache: $e');
    ref.listen<bool>(isOnlineProvider, (prev, next) {
      if (next && prev == false) ref.invalidateSelf();
    });
    final cached = await local.getKv(key);
    return cached is Map ? Map<String, dynamic>.from(cached) : null;
  }
});

final featureManagerProvider = Provider<FeatureManager>((ref) {
  final business = ref.watch(businessProvider);
  final config = ref.watch(featureConfigProvider).value;
  debugPrint(
    '[FM] business=${business?.id} type=${business?.businessType.value} '
    'plan=${business?.subscriptionPlan.value} trialEndsAt=${business?.trialEndsAt} '
    'isOnActiveTrial=${business?.isOnActiveTrial}',
  );
  debugPrint('[FM] config=$config');
  // Re-evaluate when a trial/subscription boundary passes while the app stays
  // open (also offline, where the periodic refresh doesn't run).
  if (business != null) {
    final now = TrustedClock.now();
    DateTime? next;
    for (final d in [business.trialEndsAt, business.subscriptionExpiresAt]) {
      if (d != null && d.isAfter(now) && (next == null || d.isBefore(next))) {
        next = d;
      }
    }
    if (next != null) {
      var wait = next.difference(now) + const Duration(seconds: 1);
      if (wait > const Duration(hours: 6)) wait = const Duration(hours: 6);
      final timer = Timer(wait, () => ref.invalidateSelf());
      ref.onDispose(timer.cancel);
    }
  }
  final fm = FeatureManager(
    business,
    configBarcodeEnabled: config?['enable_barcode_scanner'] as bool? ?? false,
    configKitchenEnabled: config?['enable_kitchen_display'] as bool? ?? false,
    configTablesEnabled: config?['enable_table_management'] as bool? ?? false,
    configSamgyupEnabled: config?['dining_mode'] == 'samgyup',
  );
  // Keep the LAN server's terminal cap in sync whenever plan/business changes.
  ref.read(lanServerServiceProvider).maxTerminals = fm.limits.maxTerminals;
  debugPrint(
    '[FM] hasCoreAccess=${fm.hasCoreAccess} plan=${fm.currentPlan.value} hasFeature(kitchen)=${fm.hasFeature('kitchen')}',
  );
  return fm;
});

final authServiceProvider = Provider<AuthService>((ref) {
  return AuthService(ref.watch(supabaseClientProvider));
});

// ── AuthService ───────────────────────────────────────────────────────────────

class AuthService {
  final SupabaseClient _client;
  AuthService(this._client);

  // ── PIN hashing ─────────────────────────────────────────────────────────────
  //
  // SHA-256 is sufficient for a 4-6 digit POS PIN because:
  //   • The PIN is never transmitted — it's only compared locally.
  //   • The plaintext is never stored anywhere (DB stores only the hash).
  //
  // If you need stronger protection in future, swap to bcrypt via
  // the `bcrypt` pub package. For now SHA-256 + constant-time compare
  // is a secure baseline.
  /// Hashes a new PIN with a fresh random salt.
  /// Returns a record with both hash and salt to store separately.
  ({String hash, String salt}) hashPin(String pin) {
    final salt = StaffMember.generateSalt();
    final hash = StaffMember.hashPin(pin, salt);
    return (hash: hash, salt: salt);
  }

  // ── UUID v4 generator (avoids needing the `uuid` package) ───────────────────
  String _generateUuidV4() {
    final rand = Random.secure();
    final bytes = List<int>.generate(16, (_) => rand.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  // ── Login ───────────────────────────────────────────────────────────────────
  //
  // FIX: login() now ONLY authenticates. Navigation is handled entirely
  // by the authStateProvider listener in MyApp (main.dart).
  // This eliminates the race between imperative Navigator calls and
  // the auth stream firing — the previous cause of the redirect loop.
  Future<void> login({required String email, required String password}) async {
    await _client.auth
        .signInWithPassword(email: email, password: password)
        .timeout(const Duration(seconds: 10));
    // ✅ Return immediately. MyApp's ref.listen on authStateProvider
    //    will fire and handle navigation to /pos or /role-select.
  }

  // ── Registration step 1: create Supabase auth user + trigger OTP email ──────
  // signUp() with email confirmation enabled sends a 6-digit OTP to the user.
  // We do NOT wait for a session here — the session is established in step 1b
  // (verifyOtp) after the user enters the code.
  Future<String> startRegistration({
    required String email,
    required String password,
  }) async {
    final response = await _client.auth.signUp(
      email: email,
      password: password,
    );

    // Supabase returns a fake user (empty identities) and sends no email
    // when the address is already registered.
    if (response.user?.identities?.isEmpty ?? false) {
      throw Exception('This email is already registered.');
    }

    final userId = response.user?.id;
    if (userId == null) throw Exception('Registration failed.');

    debugPrint('[Auth] signUp complete, OTP sent to $email, userId: $userId');
    return userId;
  }

  // ── Registration step 1b: verify OTP from email ──────────────────────────────
  // Calling verifyOTP with type=signup establishes the session.
  // After this returns, currentSession is non-null and completeRegistration
  // can safely insert DB records.
  Future<void> verifyRegistrationOtp({
    required String email,
    required String otp,
  }) async {
    await _client.auth.verifyOTP(
      email: email,
      token: otp,
      type: OtpType.signup,
    );

    // Wait for session to settle after OTP verification
    int attempts = 0;
    while (_client.auth.currentSession == null && attempts < 15) {
      await Future.delayed(const Duration(milliseconds: 200));
      attempts++;
    }

    if (_client.auth.currentSession == null) {
      throw Exception('Session could not be established. Please try again.');
    }

    debugPrint(
      '[Auth] OTP verified, session: ${_client.auth.currentSession!.user.id}',
    );
  }

  // ── Resend OTP ────────────────────────────────────────────────────────────────
  Future<void> resendOtp({required String email}) async {
    await _client.auth.resend(type: OtpType.signup, email: email);
    debugPrint('[Auth] OTP resent to $email');
  }

  // ── Registration step 2: insert DB records ──────────────────────────────────
  //
  // ownerPin is now passed from register_screen → business_type_screen.
  // It defaults to '0000' only as a safety net; the UI always collects it.
  Future<void> completeRegistration({
    required String userId,
    required String fullName,
    required String businessName,
    required String businessType,
    required String ownerPin,
    String selectedPlan = 'growth',
    String diningMode = 'standard',
  }) async {
    try {
      debugPrint('=== completeRegistration START ===');
      if (diningMode != 'standard' && diningMode != 'samgyup') {
        throw Exception('Invalid dining mode.');
      }
      if (diningMode == 'samgyup' &&
          (businessType != 'restaurant' || selectedPlan == 'starter')) {
        throw Exception('Samgyup requires a restaurant on Growth or Pro.');
      }

      if (_client.auth.currentSession == null) {
        debugPrint('[Auth] No session at completeRegistration — waiting...');
        int attempts = 0;
        while (_client.auth.currentSession == null && attempts < 10) {
          await Future.delayed(const Duration(milliseconds: 200));
          attempts++;
        }
        if (_client.auth.currentSession == null) {
          throw Exception('No active session. Please try again.');
        }
      }

      // 1. Business
      debugPrint('[Auth] Inserting business...');
      // Every plan is paid now (Starter/Growth/Pro) — all get the 7-day trial.
      final businessId = _generateUuidV4();
      // trial_started_at / trial_ends_at are intentionally NOT sent —
      // they're now set unconditionally by a server-side trigger
      // (trg_set_business_trial_defaults) so the client can never
      // influence its own trial period.
      await _client.from('businesses').insert({
        'id': businessId,
        'name': businessName,
        'business_type': businessType,
        'subscription_plan': selectedPlan,
      });
      debugPrint('[Auth] Business inserted: $businessId');

      // 2. Profile
      debugPrint('[Auth] Inserting profile...');
      await _client.from('profiles').insert({
        'id': userId,
        'business_id': businessId,
        'full_name': fullName,
        'role': 'owner',
      });
      debugPrint('[Auth] Profile inserted.');

      // 3. Owner as staff member — PIN is hashed, never stored as plain text
      debugPrint('[Auth] Inserting owner staff member...');
      final pinResult = hashPin(ownerPin);
      await _client.from('staff_members').insert({
        'business_id': businessId,
        'name': fullName,
        'role': 'owner',
        'pin_hash': pinResult.hash,
        'pin_salt': pinResult.salt,
        'is_active': true,
      });
      debugPrint('[Auth] Owner staff member inserted.');

      // 4. Business config
      debugPrint('[Auth] Inserting business_config...');
      final rolePermissions =
          businessType == 'restaurant'
              ? {
                'manager': [
                  'pos',
                  'orders',
                  'kitchen',
                  'inventory',
                  'reports',
                  'settings',
                ],
                'cashier': ['pos', 'orders', 'settings'],
                'kitchen': ['kitchen'],
              }
              : {
                'cashier': ['pos', 'orders', 'utang'],
              };

      await _client.from('business_configs').insert({
        'business_id': businessId,
        'tax_rate': 0.00,
        'enable_kitchen_display': businessType == 'restaurant',
        'enable_table_management': businessType == 'restaurant',
        'enable_barcode_scanner': businessType == 'retail',
        'enable_inventory_alerts': businessType == 'retail',
        'role_permissions': rolePermissions,
        'dining_mode': diningMode,
      });

      debugPrint('=== completeRegistration DONE ===');
      // ✅ Do NOT navigate here. MyApp's auth listener handles it.
      //    When completeRegistration finishes, the session is already
      //    active (set during startRegistration). authStateProvider has
      //    already emitted signedIn. MyApp will navigate to /pos.
    } catch (e, stack) {
      debugPrint('=== completeRegistration FAILED ===');
      debugPrint('Error: $e');
      debugPrint('Stack: $stack');
      rethrow;
    }
  }

  // ── Logout ──────────────────────────────────────────────────────────────────
  //
  // FIX: logout() only signs out. Navigation to /login is handled by
  // MyApp's authStateProvider listener (user becomes null → go to /login).
  Future<void> logout() async {
    await _client.auth.signOut();
    // ✅ MyApp's ref.listen fires with user=null and navigates to /login.
  }

  // ── Forgot Password ─────────────────────────────────────────────────────────
  Future<void> sendPasswordResetEmail({required String email}) async {
    await _client.auth.resetPasswordForEmail(email);
    debugPrint('[Auth] Password reset email sent to $email');
  }

  // ── Verify the 6-digit recovery code from the reset email ──────────────────
  Future<void> verifyRecoveryCode({
    required String email,
    required String code,
  }) async {
    await _client.auth.verifyOTP(
      email: email,
      token: code,
      type: OtpType.recovery,
    );
  }

  // ── Update Password (called after the recovery code is verified) ───────────
  Future<void> updatePassword({required String newPassword}) async {
    await _client.auth.updateUser(UserAttributes(password: newPassword));
    debugPrint('[Auth] Password updated successfully');
  }

  User? get currentUser => _client.auth.currentUser;
}
