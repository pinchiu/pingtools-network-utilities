import 'dart:async';

/// A bounded worker pool that reports each result the moment it completes.
///
/// Unlike batch-based `Future.wait` loops, no worker waits for the slowest
/// sibling in its batch: as soon as one worker finishes, it pulls the next
/// item. This keeps fast probes flowing while slow probes are still running.
class ConcurrentPool {
  const ConcurrentPool._();

  /// Runs [worker] over [items] with at most [concurrency] calls in flight.
  ///
  /// [onResult] is invoked immediately after every successful item, in
  /// completion order. [completedCount] starts at 1 for the first result and
  /// increments once per success.
  ///
  /// [isCanceled] is polled before each new item is pulled. Once it returns
  /// true the pool stops pulling work, lets the in-flight items settle, and
  /// returns normally. Cancellation is cooperative: a worker already running
  /// cannot be interrupted, but it can observe the same flag itself.
  ///
  /// The first worker (or [onResult]) error stops new items from being pulled,
  /// drains the in-flight work, then rethrows that error.
  static Future<void> run<T, R>({
    required List<T> items,
    required int concurrency,
    required Future<R> Function(T item) worker,
    required bool Function() isCanceled,
    void Function(T item, R result, int completedCount)? onResult,
  }) async {
    if (items.isEmpty) return;

    final workerCount = concurrency < 1
        ? 1
        : (concurrency > items.length ? items.length : concurrency);
    var nextIndex = 0;
    var completed = 0;
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> drain() async {
      while (firstError == null && !isCanceled()) {
        final index = nextIndex;
        if (index >= items.length) return;
        nextIndex++;

        final item = items[index];
        try {
          final result = await worker(item);
          completed++;
          onResult?.call(item, result, completed);
        } catch (error, stackTrace) {
          firstError ??= error;
          firstStackTrace ??= stackTrace;
          return;
        }
      }
    }

    await Future.wait([for (var i = 0; i < workerCount; i++) drain()]);

    final error = firstError;
    if (error != null) {
      Error.throwWithStackTrace(error, firstStackTrace ?? StackTrace.current);
    }
  }
}
