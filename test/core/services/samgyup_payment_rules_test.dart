// Regression: paying a bill NEVER ends a Samgyup session, whether the timer
// is running or already stopped. Only endDining may close it.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/samgyup.dart';
import 'package:fluxpoint/core/services/connectivity_service.dart';
import 'package:fluxpoint/core/services/samgyup_repository.dart';
import 'package:fluxpoint/core/services/samgyup_service.dart';

/// Any repository method the code under test calls that is not overridden
/// here throws, so an unexpected call fails the test instead of passing.
class _FakeRepo extends Fake implements SamgyupRepository {
  _FakeRepo(this.session, {this.events = const []});

  final SamgyupSession? session;
  final List<ClockEvent> events;
  int closeCalls = 0;

  @override
  Future<SamgyupSession?> sessionForBill(String orderId) async => session;

  @override
  Future<List<ClockEvent>> clockEvents(String sessionId) async => events;

  @override
  Future<bool> closeSession({
    required String sessionId,
    required String status,
    required DateTime endedAt,
    required String? orderId,
    String? notes,
  }) async {
    closeCalls++;
    return true;
  }
}

SamgyupSession _openSession() => SamgyupSession(
  id: 's1',
  businessId: 'b1',
  tableId: 't1',
  orderId: 'o1',
  staffId: 'st1',
  staffName: 'Ana',
  shiftId: null,
  startedAt: DateTime.utc(2026, 12, 15, 10),
  notes: null,
);

ClockEvent _event(String id, ClockEventType type, int minute) => ClockEvent(
  id: id,
  businessId: 'b1',
  sessionId: 's1',
  type: type,
  occurredAt: DateTime.utc(2026, 12, 15, 10, minute),
  staffId: 'st1',
);

ProviderContainer _container(_FakeRepo repo) {
  final c = ProviderContainer(
    overrides: [
      samgyupRepositoryProvider.overrideWithValue(repo),
      isOnlineProvider.overrideWith((ref) => false),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  group('closeAfterPayment', () {
    test('timer running: session stays open, table stays occupied', () async {
      final repo = _FakeRepo(
        _openSession(),
        events: [_event('e1', ClockEventType.start, 0)],
      );
      final stillOpen = await _container(
        repo,
      ).read(samgyupServiceProvider).closeAfterPayment('o1');
      expect(stillOpen, isTrue);
      expect(repo.closeCalls, 0);
    });

    test('timer STOPPED: paying still does not close the session', () async {
      final repo = _FakeRepo(
        _openSession(),
        events: [
          _event('e1', ClockEventType.start, 0),
          _event('e2', ClockEventType.stop, 90),
        ],
      );
      final stillOpen = await _container(
        repo,
      ).read(samgyupServiceProvider).closeAfterPayment('o1');
      expect(stillOpen, isTrue);
      expect(repo.closeCalls, 0);
    });

    test('a bill with no session is a normal order: false, nothing closed', () async {
      final repo = _FakeRepo(null);
      final stillOpen = await _container(
        repo,
      ).read(samgyupServiceProvider).closeAfterPayment('o9');
      expect(stillOpen, isFalse);
      expect(repo.closeCalls, 0);
    });
  });
}
