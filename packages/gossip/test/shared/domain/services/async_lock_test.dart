import 'dart:async';

import 'package:gossip/src/shared/domain/services/async_lock.dart';
import 'package:test/test.dart';

void main() {
  group('AsyncLock', () {
    test('bodies run one at a time in arrival order', () async {
      final lock = AsyncLock();
      final order = <String>[];
      final first = Completer<void>();
      final a = lock.synchronized(() async {
        order.add('a-in');
        await first.future;
        order.add('a-out');
      });
      final b = lock.synchronized(() async {
        order.add('b-in');
      });
      await Future<void>.delayed(Duration.zero);
      expect(order, ['a-in']);
      first.complete();
      await Future.wait([a, b]);
      expect(order, ['a-in', 'a-out', 'b-in']);
    });

    test('a body that throws releases the lock for the next holder', () async {
      final lock = AsyncLock();
      await expectLater(
        lock.synchronized(() async => throw StateError('x')),
        throwsStateError,
      );
      expect(lock.isLocked, isFalse);
      expect(await lock.synchronized(() async => 42), 42);
    });

    test('acquire and release pair across awaits', () async {
      final lock = AsyncLock();
      await lock.acquire();
      expect(lock.isLocked, isTrue);
      final waiter = lock.acquire();
      lock.release();
      await waiter;
      expect(lock.isLocked, isTrue);
      lock.release();
      expect(lock.isLocked, isFalse);
    });

    test('release without a holder throws', () {
      expect(() => AsyncLock().release(), throwsStateError);
    });
  });
}
