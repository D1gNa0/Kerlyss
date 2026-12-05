import 'dart:async';

/// Runs [tasks] and returns the first result that [accept]s, instead of waiting for each one
/// to finish or time out before starting the next.
///
/// Task 0 starts at once. Task N+1 starts when task N has FAILED, or when [stagger] has
/// passed and task N is still running, whichever comes first. So a slow first choice no longer
/// holds everything up, but the later choices are not started when they are not needed.
/// Every task is given [timeout]. When all tasks failed, the last error is thrown.
///
/// Used for the YouTube clients: before, they were tried one after another with 6 seconds
/// each, so a song could take 24 seconds to start.
Future<T> firstSuccess<T>(
  List<Future<T> Function()> tasks, {
  Duration stagger = const Duration(milliseconds: 2500),
  Duration timeout = const Duration(seconds: 8),
  bool Function(T value)? accept,
  void Function(int index, Object error)? onFailure,
}) {
  if (tasks.isEmpty) return Future<T>.error(StateError('No tasks to run'));

  final completer = Completer<T>();
  Object? lastError;
  var started = 0;
  var failed = 0;

  void startNext() {
    if (completer.isCompleted || started >= tasks.length) return;
    final index = started++;
    // If this one is slow, the next one starts anyway after [stagger].
    if (started < tasks.length) Timer(stagger, startNext);

    () async {
      try {
        final value = await tasks[index]().timeout(timeout);
        if (accept == null || accept(value)) {
          if (!completer.isCompleted) completer.complete(value);
          return;
        }
        lastError = StateError('Task $index gave an unusable result');
      } catch (e) {
        lastError = e;
      }
      onFailure?.call(index, lastError!);
      failed++;
      if (failed >= tasks.length) {
        if (!completer.isCompleted) completer.completeError(lastError!);
      } else {
        startNext(); // the next choice starts now, no need to wait for the stagger
      }
    }();
  }

  startNext();
  return completer.future;
}
