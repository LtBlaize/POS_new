import 'dart:async';

/// Runs async actions one at a time per key, in call order.
class KeyedLock {
  final Map<String, Future<void>> _tails = {};

  Future<T> run<T>(String key, Future<T> Function() action) async {
    final prev = _tails[key] ?? Future<void>.value();
    final done = Completer<void>();
    final mine = done.future;
    _tails[key] = mine;
    try {
      await prev.catchError((_) {});
      return await action();
    } finally {
      done.complete();
      if (identical(_tails[key], mine)) _tails.remove(key);
    }
  }
}