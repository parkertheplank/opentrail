/// A minimal async mutex: serialises futures so that read-modify-write
/// sequences on a shared file cannot interleave.
///
/// `run` queues the callback behind every callback that was queued before
/// it; failures of earlier callbacks do not block later ones.
library;

import 'dart:async';

class AsyncMutex {
  Future<void>? _tail;

  /// Runs [action] after every previously queued [run] call finished.
  Future<T> run<T>(Future<T> Function() action) {
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    // A plain async closure (not `Future(...)`) — scheduling through the
    // Future constructor would create a zero timer, which trips
    // fake-async-based widget tests with pending timers.
    return () async {
      try {
        await prev;
      } catch (_) {
        // Earlier failures must not prevent later callbacks from running.
      }
      try {
        return await action();
      } finally {
        done.complete();
      }
    }();
  }
}
