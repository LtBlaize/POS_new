// test/core/utils/samgyup_clock_test.dart
// Run: flutter test test/core/utils/samgyup_clock_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/samgyup.dart';
import 'package:fluxpoint/core/utils/samgyup_clock.dart';

final t0 = DateTime.utc(2026, 11, 18, 12, 0);
DateTime at(int minutes, [int seconds = 0]) =>
    t0.add(Duration(minutes: minutes, seconds: seconds));

var _n = 0;
ClockEvent ev(ClockEventType type, DateTime when, {int? minutes}) => ClockEvent(
  id: 'e${(_n++).toString().padLeft(3, '0')}',
  businessId: 'b',
  sessionId: 's',
  type: type,
  minutes: minutes,
  occurredAt: when,
);

GuestPackage guest({
  int limit = 90,
  int grace = 0,
  int block = 30,
  int fee = 5000,
  int heads = 2,
  bool active = true,
}) => GuestPackage(
  id: 'g',
  businessId: 'b',
  sessionId: 's',
  packageId: 'p',
  packageName: 'Unlimited',
  guestType: GuestType.adult,
  headCount: heads,
  unitPriceCents: 39900,
  timeLimitMinutes: limit,
  graceMinutes: grace,
  overtimeFeeCents: fee,
  overtimeBlockMinutes: block,
  isActive: active,
);

ClockState runFor(int activeMinutes, {int extension = 0}) => ClockState(
  active: Duration(minutes: activeMinutes),
  extensionMinutes: extension,
  running: true,
  paused: false,
  stopped: false,
  startedAt: t0,
);

void main() {
  group('computeClock', () {
    test('no events -> empty', () {
      final c = computeClock([], at(10));
      expect(c.active, Duration.zero);
      expect(c.running, isFalse);
      expect(c.startedAt, isNull);
    });

    test('running clock counts up to now', () {
      final c = computeClock([ev(ClockEventType.start, at(0))], at(60));
      expect(c.active, const Duration(minutes: 60));
      expect(c.running, isTrue);
    });

    test('pause then resume excludes the paused span', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.pause, at(30)),
        ev(ClockEventType.resume, at(40)),
      ], at(70));
      expect(c.active, const Duration(minutes: 60));
      expect(c.running, isTrue);
    });

    test('currently paused freezes the total', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.pause, at(30)),
      ], at(500));
      expect(c.active, const Duration(minutes: 30));
      expect(c.paused, isTrue);
      expect(c.running, isFalse);
    });

    test('stop ends the clock; later events are ignored', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.stop, at(90)),
        ev(ClockEventType.resume, at(100)),
        ev(ClockEventType.extend, at(101), minutes: 30),
      ], at(500));
      expect(c.active, const Duration(minutes: 90));
      expect(c.stopped, isTrue);
      expect(c.running, isFalse);
      expect(c.paused, isFalse);
      expect(c.extensionMinutes, 0);
    });

    test('stop while paused keeps the paused total', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.pause, at(30)),
        ev(ClockEventType.stop, at(50)),
      ], at(500));
      expect(c.active, const Duration(minutes: 30));
      expect(c.stopped, isTrue);
    });

    test('extend adds minutes', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.extend, at(10), minutes: 15),
        ev(ClockEventType.extend, at(20), minutes: 15),
      ], at(30));
      expect(c.extensionMinutes, 30);
    });

    test('duplicate pause / resume are ignored', () {
      final c = computeClock([
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.pause, at(30)),
        ev(ClockEventType.pause, at(35)),
        ev(ClockEventType.resume, at(40)),
        ev(ClockEventType.resume, at(45)),
      ], at(70));
      expect(c.active, const Duration(minutes: 60));
    });

    test('events arriving out of order replay in time order', () {
      final c = computeClock([
        ev(ClockEventType.resume, at(40)),
        ev(ClockEventType.start, at(0)),
        ev(ClockEventType.pause, at(30)),
      ], at(70));
      expect(c.active, const Duration(minutes: 60));
    });

    test('a pause/resume before any start is ignored', () {
      final c = computeClock([
        ev(ClockEventType.pause, at(0)),
        ev(ClockEventType.resume, at(5)),
      ], at(30));
      expect(c.startedAt, isNull);
      expect(c.active, Duration.zero);
    });
  });

  group('overtime', () {
    test('within the limit: nothing', () {
      expect(overtimeCentsFor(guest(), runFor(90)), 0);
    });

    test('one minute over = one block', () {
      expect(overtimeCentsFor(guest(), runFor(91)), 10000); // 1 * 5000 * 2
    });

    test('exactly one block over is still one block', () {
      expect(overtimeCentsFor(guest(), runFor(120)), 10000);
    });

    test('one second past a block boundary adds a block', () {
      final c = ClockState(
        active: const Duration(minutes: 120, seconds: 1),
        extensionMinutes: 0,
        running: true,
        paused: false,
        stopped: false,
        startedAt: t0,
      );
      expect(overtimeCentsFor(guest(), c), 20000);
    });

    test('grace delays overtime', () {
      expect(overtimeCentsFor(guest(grace: 10), runFor(100)), 0);
      expect(overtimeCentsFor(guest(grace: 10), runFor(101)), 10000);
    });

    test('extensions raise the allowance', () {
      expect(overtimeCentsFor(guest(), runFor(120, extension: 30)), 0);
      expect(overtimeCentsFor(guest(), runFor(121, extension: 30)), 10000);
    });

    test('inactive guest package never charges', () {
      expect(overtimeCentsFor(guest(active: false), runFor(500)), 0);
    });

    test('session total sums guest packages with their own terms', () {
      final a = guest(heads: 2, fee: 5000, block: 30); // 2 blocks at 130 min
      final b = guest(heads: 1, fee: 3000, block: 60, limit: 60);
      // active 130: a over 40 -> 2 blocks -> 20000; b over 70 -> 2 blocks -> 6000
      expect(sessionOvertimeCents([a, b], runFor(130)), 26000);
    });
  });

  group('remainingFor', () {
    test('counts down and floors at zero', () {
      expect(remainingFor(guest(), runFor(60)), const Duration(minutes: 30));
      expect(remainingFor(guest(), runFor(200)), Duration.zero);
    });

    test('includes grace and extensions', () {
      expect(
        remainingFor(guest(grace: 10), runFor(60, extension: 20)),
        const Duration(minutes: 60),
      );
    });
  });

  group('GuestPackage.snapshot', () {
    const pkg = SamgyupPackage(
      id: 'p',
      businessId: 'b',
      name: 'Pork',
      priceAdultCents: 39900,
      priceChildCents: 19900,
    );

    test('snapshots price and limits', () {
      final g = GuestPackage.snapshot(
        id: 'g1',
        sessionId: 's',
        package: pkg,
        type: GuestType.child,
        headCount: 3,
      );
      expect(g.unitPriceCents, 19900);
      expect(g.lineCents, 59700);
      expect(g.timeLimitMinutes, 90);
    });

    test('rejects a guest type the package does not offer', () {
      expect(
        () => GuestPackage.snapshot(
          id: 'g1',
          sessionId: 's',
          package: pkg,
          type: GuestType.senior,
          headCount: 1,
        ),
        throwsArgumentError,
      );
    });

    test('rejects a non-positive head count', () {
      expect(
        () => GuestPackage.snapshot(
          id: 'g1',
          sessionId: 's',
          package: pkg,
          type: GuestType.adult,
          headCount: 0,
        ),
        throwsArgumentError,
      );
    });
  });
}