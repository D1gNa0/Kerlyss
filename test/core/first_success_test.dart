import 'package:flutter_test/flutter_test.dart';
import 'package:kerlyss/core/utils/first_success.dart';

Future<String> after(int ms, String value) async {
  await Future<void>.delayed(Duration(milliseconds: ms));
  return value;
}

Future<String> failAfter(int ms, String message) async {
  await Future<void>.delayed(Duration(milliseconds: ms));
  throw Exception(message);
}

void main() {
  const stagger = Duration(milliseconds: 100);

  test('the first task wins when it is fast', () async {
    final started = <int>[];
    final result = await firstSuccess<String>(
      [
        () {
          started.add(0);
          return after(10, 'first');
        },
        () {
          started.add(1);
          return after(10, 'second');
        },
      ],
      stagger: stagger,
    );
    expect(result, 'first');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(started, [0], reason: 'the second task is not needed, so it must not start');
  });

  test('a slow first task does not hold up the second one', () async {
    final watch = Stopwatch()..start();
    final result = await firstSuccess<String>(
      [() => after(1000, 'slow'), () => after(10, 'fast')],
      stagger: stagger,
    );
    expect(result, 'fast');
    expect(watch.elapsedMilliseconds, lessThan(500));
  });

  test('a failed task starts the next one at once (no waiting for the stagger)', () async {
    final watch = Stopwatch()..start();
    final result = await firstSuccess<String>(
      [() => failAfter(10, 'broken'), () => after(10, 'works')],
      stagger: const Duration(seconds: 5),
    );
    expect(result, 'works');
    expect(watch.elapsedMilliseconds, lessThan(1000));
  });

  test('a result that is not accepted counts as a failure', () async {
    final result = await firstSuccess<String>(
      [() => after(10, ''), () => after(10, 'good')],
      stagger: stagger,
      accept: (value) => value.isNotEmpty,
    );
    expect(result, 'good');
  });

  test('a task that hangs is given up after the timeout', () async {
    final result = await firstSuccess<String>(
      [() => after(5000, 'never'), () => failAfter(10, 'bad'), () => after(10, 'last')],
      stagger: stagger,
      timeout: const Duration(milliseconds: 300),
    );
    expect(result, 'last');
  });

  test('when every task fails, the last error is thrown', () async {
    final failures = <int>[];
    await expectLater(
      firstSuccess<String>(
        [() => failAfter(10, 'one'), () => failAfter(10, 'two')],
        stagger: stagger,
        onFailure: (index, error) => failures.add(index),
      ),
      throwsA(isA<Exception>()),
    );
    expect(failures.length, 2);
  });

  test('no tasks is an error', () async {
    await expectLater(firstSuccess<String>([]), throwsA(isA<StateError>()));
  });
}
