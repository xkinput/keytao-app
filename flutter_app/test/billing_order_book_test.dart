import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/billing/order_book.dart';

class _FakeClock {
  Duration _now = Duration.zero;
  final List<_FakeTimer> _timers = [];

  OrderStepTimer createTimer(Duration duration, void Function() onTimeout) {
    final timer = _FakeTimer(_now + duration, onTimeout, this);
    _timers.add(timer);
    return timer;
  }

  void elapse(Duration delta) {
    _now += delta;
    while (true) {
      _timers.sort((a, b) => a.deadline.compareTo(b.deadline));
      final ready = _timers.where((t) => !t.canceled && t.deadline <= _now);
      if (ready.isEmpty) break;
      final next = ready.first;
      _timers.remove(next);
      next.fire();
    }
  }

  int get activeTimerCount => _timers.where((t) => !t.canceled).length;
}

class _FakeTimer implements OrderStepTimer {
  _FakeTimer(this.deadline, this._onTimeout, this._clock);

  final Duration deadline;
  final void Function() _onTimeout;
  final _FakeClock _clock;
  bool canceled = false;

  void fire() {
    if (!canceled) {
      canceled = true;
      _onTimeout();
    }
  }

  @override
  void cancel() {
    canceled = true;
    _clock._timers.remove(this);
  }
}

void main() {
  test('states only move forward; finished and foreign orders are never verified again', () async {
    final clock = _FakeClock();
    var verifyCalls = 0;
    var finishCalls = 0;
    var verifiedCallbacks = 0;
    final book = StoreOrderBook(
      timerFactory: clock.createTimer,
      verify: (_) async {
        verifyCalls++;
        return OrderVerifyResult.verified;
      },
      finish: (_) async {
        finishCalls++;
      },
      onVerified: (_) => verifiedCallbacks++,
    );

    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    expect(book['o1']!.state, StoreOrderState.seen);
    expect(book.hasOpenOrders, isTrue);

    final s1 = await book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    expect(s1, StoreOrderState.finished);
    expect(verifyCalls, 1);
    expect(finishCalls, 1);
    expect(verifiedCallbacks, 1);
    expect(book.hasOpenOrders, isFalse);

    // Re-adding a finished order (second restore or late arrival) does nothing.
    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    book.add('o1', productId: 'p1', payload: {'id': 'o1'}, foreign: true);
    final s2 = await book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    expect(s2, StoreOrderState.finished);
    expect(verifyCalls, 1);
    expect(finishCalls, 1);

    // Foreign order is never verified.
    book.add('f1', productId: 'p1', payload: {'id': 'f1'}, foreign: true);
    expect(book['f1']!.state, StoreOrderState.foreign);
    expect(book.hasOpenOrders, isFalse);
    await book.runAllOpen(stepTimeout: const Duration(seconds: 45));
    expect(verifyCalls, 1);
    expect(clock.activeTimerCount, 0);
  });

  test('verify timeout keeps state seen, allows retry, and late yes moves forward to finish', () async {
    final clock = _FakeClock();
    var verifyCalls = 0;
    var finishCalls = 0;
    final gates = <Completer<OrderVerifyResult>>[];
    final book = StoreOrderBook(
      timerFactory: clock.createTimer,
      verify: (_) {
        verifyCalls++;
        final g = Completer<OrderVerifyResult>();
        gates.add(g);
        return g.future;
      },
      finish: (_) async {
        finishCalls++;
      },
    );

    // Case 1: timeout -> retry succeeds -> late yes from attempt 1 is a no-op.
    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    final run1 = book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    expect(verifyCalls, 1);
    clock.elapse(const Duration(seconds: 45));
    expect(await run1, StoreOrderState.seen);
    expect(book.hasOpenOrders, isTrue);

    final run2 = book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    expect(verifyCalls, 2);
    gates[1].complete(OrderVerifyResult.verified);
    expect(await run2, StoreOrderState.finished);
    expect(finishCalls, 1);
    expect(book.hasOpenOrders, isFalse);

    gates[0].complete(OrderVerifyResult.verified);
    await Future<void>.delayed(Duration.zero);
    expect(finishCalls, 1);
    expect(book['o1']!.state, StoreOrderState.finished);

    // Case 2: timeout -> NO retry -> late yes advances seen -> verified -> finished.
    book.add('o2', productId: 'p1', payload: {'id': 'o2'});
    final run3 = book.runOrder('o2', stepTimeout: const Duration(seconds: 45));
    clock.elapse(const Duration(seconds: 45));
    expect(await run3, StoreOrderState.seen);

    gates.last.complete(OrderVerifyResult.verified);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(book['o2']!.state, StoreOrderState.finished);
    expect(finishCalls, 2);
    expect(clock.activeTimerCount, 0);
  });

  test('finish timeout keeps state verified, never re-verifies server, and retries finish', () async {
    final clock = _FakeClock();
    var verifyCalls = 0;
    var finishCalls = 0;
    final finishGates = <Completer<void>>[];
    final book = StoreOrderBook(
      timerFactory: clock.createTimer,
      verify: (_) async {
        verifyCalls++;
        return OrderVerifyResult.verified;
      },
      finish: (_) {
        finishCalls++;
        final g = Completer<void>();
        finishGates.add(g);
        return g.future;
      },
    );

    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    final r1 = book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    await Future<void>.delayed(Duration.zero);
    expect(verifyCalls, 1);
    expect(finishCalls, 1);
    expect(book['o1']!.state, StoreOrderState.verified);

    clock.elapse(const Duration(seconds: 45));
    expect(await r1, StoreOrderState.verified);

    // Retry skips verify and retries finish only.
    final r2 = book.runOrder('o1', stepTimeout: const Duration(seconds: 45));
    expect(verifyCalls, 1);
    expect(finishCalls, 2);
    finishGates[1].complete();
    expect(await r2, StoreOrderState.finished);
    expect(book.hasOpenOrders, isFalse);

    // Late yes on attempt 1 is harmless.
    finishGates[0].complete();
    await Future<void>.delayed(Duration.zero);
    expect(book['o1']!.state, StoreOrderState.finished);
    expect(clock.activeTimerCount, 0);
  });

  test('no order waits for another; one worker per order deduplicates concurrent callers', () async {
    final clock = _FakeClock();
    final o1Gate = Completer<OrderVerifyResult>();
    final verifyCounts = <String, int>{};
    final finished = <String>[];
    final book = StoreOrderBook(
      timerFactory: clock.createTimer,
      verify: (entry) {
        verifyCounts[entry.id] = (verifyCounts[entry.id] ?? 0) + 1;
        if (entry.id == 'o1') return o1Gate.future;
        return Future.value(OrderVerifyResult.verified);
      },
      finish: (entry) async {
        finished.add(entry.id);
      },
    );

    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    book.add('o2', productId: 'p2', payload: {'id': 'o2'});

    final all1 = book.runAllOpen(stepTimeout: const Duration(seconds: 45));
    final all2 = book.runAllOpen(stepTimeout: const Duration(seconds: 45));
    await Future<void>.delayed(Duration.zero);

    // o2 finished immediately while o1 is still hanging; both verified at most once.
    expect(finished, ['o2']);
    expect(verifyCounts, {'o1': 1, 'o2': 1});

    clock.elapse(const Duration(seconds: 45));
    await Future.wait([all1, all2]);
    expect(book['o1']!.state, StoreOrderState.seen);
    expect(book['o2']!.state, StoreOrderState.finished);
    expect(clock.activeTimerCount, 0);
  });

  test('canVerify=false keeps seen orders unverified without failing; dispose cancels timers', () async {
    final clock = _FakeClock();
    var verifyCalls = 0;
    var active = false;
    final book = StoreOrderBook(
      timerFactory: clock.createTimer,
      canVerify: () => active,
      verify: (_) {
        verifyCalls++;
        return Completer<OrderVerifyResult>().future;
      },
      finish: (_) async {},
    );

    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    expect(await book.runOrder('o1', stepTimeout: const Duration(seconds: 45)), StoreOrderState.seen);
    expect(verifyCalls, 0);

    active = true;
    unawaited(book.runOrder('o1', stepTimeout: const Duration(seconds: 45)));
    expect(verifyCalls, 1);
    expect(clock.activeTimerCount, 1);
    book.dispose();
    expect(clock.activeTimerCount, 0);
  });
}
