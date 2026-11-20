import 'package:shared_preferences/shared_preferences.dart';

class PinThrottle {
  static const int freeAttempts = 5;
  static const Duration baseLock = Duration(seconds: 30);
  static const Duration maxLock = Duration(minutes: 15);
  static const Duration forgetAfter = Duration(hours: 1);

  final DateTime Function() _now;

  PinThrottle({DateTime Function()? now}) : _now = now ?? DateTime.now;

  String _key(String scope) => 'pin_throttle:$scope';

  // [failures, lastFailMs, lockUntilMs]
  List<int> _read(SharedPreferences prefs, String scope) {
    final raw = prefs.getStringList(_key(scope));
    if (raw == null || raw.length != 3) return [0, 0, 0];
    return [for (final s in raw) int.tryParse(s) ?? 0];
  }

  /// Time left on an active lock, or null when not locked.
  Future<Duration?> remainingLock(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    final left = _read(prefs, scope)[2] - _now().millisecondsSinceEpoch;
    return left > 0 ? Duration(milliseconds: left) : null;
  }

  /// Records a wrong PIN. Returns the lock now in force, or null while the
  /// person still has free attempts.
  Future<Duration?> recordFailure(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    final s = _read(prefs, scope);
    final nowMs = _now().millisecondsSinceEpoch;
    var failures = s[0];
    if (failures > 0 && nowMs - s[1] > forgetAfter.inMilliseconds) {
      failures = 0;
    }
    failures++;
    Duration? lock;
    var lockUntil = 0;
    if (failures >= freeAttempts) {
      final steps = failures - freeAttempts;
      var d = baseLock * (1 << (steps > 10 ? 10 : steps));
      if (d > maxLock) d = maxLock;
      lock = d;
      lockUntil = nowMs + d.inMilliseconds;
    }
    await prefs.setStringList(_key(scope), [
      '$failures',
      '$nowMs',
      '$lockUntil',
    ]);
    return lock;
  }

  Future<void> recordSuccess(String scope) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(scope));
  }

  static String lockMessage(Duration d) {
    final secs = (d.inMilliseconds / 1000).ceil();
    final t = secs < 60 ? '$secs seconds' : '${(secs / 60).ceil()} min';
    return 'Too many wrong PINs. Try again in $t.';
  }
}