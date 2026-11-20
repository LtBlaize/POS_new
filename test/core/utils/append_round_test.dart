import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/utils/keyed_lock.dart';
import 'package:fluxpoint/core/utils/round_allocator.dart';

void main() {
  group('nextRound', () {
    test('first append is round 2', () => expect(nextRound(), 2));
    test('uses surviving item rounds', () {
      expect(nextRound(serverItemMax: 3), 4);
    });
    test('fully voided round is still used (ticket exists)', () {
      // round 2 items all voided, ticket for round 2 remains
      expect(nextRound(serverItemMax: 1, serverTicketMax: 2), 3);
    });
    test('unsynced local round counts', () {
      expect(nextRound(serverItemMax: 2, localMax: 4), 5);
    });
  });

  group('KeyedLock', () {
    test('five concurrent appends get unique consecutive rounds', () async {
      final lock = KeyedLock();
      var stored = 1; // pretend server max round
      Future<int> append() => lock.run('order-1', () async {
            final r = nextRound(serverItemMax: stored); // read
            await Future<void>.delayed(const Duration(milliseconds: 10));
            stored = r; // write
            return r;
          });
      final rounds = await Future.wait(List.generate(5, (_) => append()));
      expect(rounds, [2, 3, 4, 5, 6]);
    });

    test('without the lock the same scenario collides (sanity check)', () async {
      var stored = 1;
      Future<int> append() async {
        final r = nextRound(serverItemMax: stored);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        stored = r;
        return r;
      }
      final rounds = await Future.wait(List.generate(5, (_) => append()));
      expect(rounds.toSet().length, lessThan(5));
    });

    test('a failing action does not block the next one', () async {
      final lock = KeyedLock();
      final failing = lock.run<int>('k', () async => throw StateError('x'));
      final next = lock.run<int>('k', () async => 42);
      await expectLater(failing, throwsStateError);
      expect(await next, 42);
    });

    test('different keys run independently', () async {
      final lock = KeyedLock();
      final order = <String>[];
      final a = lock.run('a', () async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        order.add('a');
      });
      final b = lock.run('b', () async => order.add('b'));
      await Future.wait([a, b]);
      expect(order, ['b', 'a']);
    });
  });
}