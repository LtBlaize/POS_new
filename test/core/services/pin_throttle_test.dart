import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluxpoint/core/services/pin_throttle.dart';

void main() {
  late DateTime now;
  PinThrottle make() => PinThrottle(now: () => now);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    now = DateTime(2026, 11, 19, 12);
  });

  test('first four wrong PINs do not lock', () async {
    final t = make();
    for (var i = 0; i < 4; i++) {
      expect(await t.recordFailure('a'), isNull);
    }
    expect(await t.remainingLock('a'), isNull);
  });

  test('fifth wrong PIN locks for 30 seconds, then expires', () async {
    final t = make();
    for (var i = 0; i < 4; i++) {
      await t.recordFailure('a');
    }
    expect(await t.recordFailure('a'), const Duration(seconds: 30));
    expect(await t.remainingLock('a'), const Duration(seconds: 30));
    now = now.add(const Duration(seconds: 31));
    expect(await t.remainingLock('a'), isNull);
  });

  test('lock doubles and caps at 15 minutes', () async {
    final t = make();
    for (var i = 0; i < 5; i++) {
      await t.recordFailure('a');
    }
    now = now.add(const Duration(minutes: 1));
    expect(await t.recordFailure('a'), const Duration(seconds: 60));
    now = now.add(const Duration(minutes: 2));
    expect(await t.recordFailure('a'), const Duration(seconds: 120));
    for (var i = 0; i < 10; i++) {
      now = now.add(const Duration(minutes: 20));
      await t.recordFailure('a');
    }
    expect(await t.remainingLock('a'), const Duration(minutes: 15));
  });

  test('success clears the counter', () async {
    final t = make();
    for (var i = 0; i < 4; i++) {
      await t.recordFailure('a');
    }
    await t.recordSuccess('a');
    for (var i = 0; i < 4; i++) {
      expect(await t.recordFailure('a'), isNull);
    }
  });

  test('failures older than an hour are forgotten', () async {
    final t = make();
    for (var i = 0; i < 4; i++) {
      await t.recordFailure('a');
    }
    now = now.add(const Duration(hours: 2));
    expect(await t.recordFailure('a'), isNull);
  });

  test('lock survives a new instance (app restart)', () async {
    for (var i = 0; i < 5; i++) {
      await make().recordFailure('a');
    }
    expect(await make().remainingLock('a'), isNotNull);
  });

  test('scopes are independent', () async {
    final t = make();
    for (var i = 0; i < 5; i++) {
      await t.recordFailure('a');
    }
    expect(await t.remainingLock('b'), isNull);
  });

  test('lock message', () {
    expect(
      PinThrottle.lockMessage(const Duration(seconds: 30)),
      contains('30 seconds'),
    );
    expect(
      PinThrottle.lockMessage(const Duration(seconds: 90)),
      contains('2 min'),
    );
  });
}