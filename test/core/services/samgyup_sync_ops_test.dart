// test/core/services/samgyup_sync_ops_test.dart
//
// Run: flutter test test/core/services/samgyup_sync_ops_test.dart
//
// Covers the pure logic only. The replay itself (upserts, version-checked
// updates, 23505 mapping) needs a Supabase stack and is exercised against the
// local stack once `supabase start` works.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/samgyup_sync_ops.dart';

Map<String, dynamic> entry(
  String op,
  String recordId, [
  Map<String, dynamic> payload = const {},
]) => {
  'operation': op,
  'record_id': recordId,
  'payload': jsonEncode(payload),
};

void main() {
  group('isSamgyupOp', () {
    test('recognises every samgyup op and nothing else', () {
      for (final op in kSamgyupOps) {
        expect(isSamgyupOp(op), isTrue, reason: op);
      }
      expect(isSamgyupOp('insert_order'), isFalse);
      expect(isSamgyupOp('samgyup_extend_session'), isFalse); // v24 op, gone
    });
  });

  group('samgyupConflictKey', () {
    test('every session op with an order_id shares the order key', () {
      for (final op in const [
        'samgyup_start_session',
        'samgyup_assign_guest_package',
        'samgyup_update_guest_package',
        'samgyup_add_clock_event',
        'samgyup_add_refill',
        'samgyup_close_session',
      ]) {
        expect(
          samgyupConflictKey(
            entry(op, 'r1', {'order_id': 'o1', 'session_id': 's1'}),
          ),
          'order:o1',
          reason: op,
        );
      }
    });

    test('without an order, start/close key on the session id (record_id)', () {
      expect(
        samgyupConflictKey(entry('samgyup_start_session', 's1')),
        'samgyup_session:s1',
      );
      expect(
        samgyupConflictKey(entry('samgyup_close_session', 's1')),
        'samgyup_session:s1',
      );
    });

    test('without an order, child ops key on payload.session_id', () {
      for (final op in const [
        'samgyup_assign_guest_package',
        'samgyup_update_guest_package',
        'samgyup_add_clock_event',
        'samgyup_add_refill',
      ]) {
        expect(
          samgyupConflictKey(entry(op, 'row9', {'session_id': 's1'})),
          'samgyup_session:s1',
          reason: op,
        );
      }
    });

    test('start and its children land on the same key either way', () {
      final start = samgyupConflictKey(
        entry('samgyup_start_session', 's1', {'order_id': 'o1'}),
      );
      final refill = samgyupConflictKey(
        entry('samgyup_add_refill', 'f1', {
          'order_id': 'o1',
          'session_id': 's1',
        }),
      );
      expect(refill, start);
    });

    test('packages have their own key, ignoring order_id', () {
      expect(
        samgyupConflictKey(
          entry('samgyup_upsert_package', 'p1', {'order_id': 'o1'}),
        ),
        'samgyup_pkg:p1',
      );
    });
  });

  group('samgyupAlreadyApplied', () {
    test('matches equal values', () {
      expect(
        samgyupAlreadyApplied(
          {'status': 'closed', 'notes': null, 'version': 3},
          {'status': 'closed', 'notes': null},
        ),
        isTrue,
      );
    });

    test('detects a different value', () {
      expect(
        samgyupAlreadyApplied({'head_count': 4}, {'head_count': 5}),
        isFalse,
      );
    });

    test('timestamps compare by instant, not by string', () {
      expect(
        samgyupAlreadyApplied(
          {'ended_at': '2026-11-18T08:30:00+00:00'},
          {'ended_at': '2026-11-18T08:30:00.000Z'},
        ),
        isTrue,
      );
      expect(
        samgyupAlreadyApplied(
          {'ended_at': '2026-11-18T08:30:00+00:00'},
          {'ended_at': '2026-11-18T08:31:00.000Z'},
        ),
        isFalse,
      );
    });

    test('int vs double of the same value match', () {
      expect(
        samgyupAlreadyApplied({'head_count': 4}, {'head_count': 4.0}),
        isTrue,
      );
    });

    test('null vs value does not match', () {
      expect(
        samgyupAlreadyApplied({'notes': null}, {'notes': 'x'}),
        isFalse,
      );
    });
  });
}