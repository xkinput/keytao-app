import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/billing/order_book.dart';

class _FakeClock {
  Duration _now = Duration.zero;
  final List<_FakeTimer> _timers = [];

  void Function() createTimer(Duration duration, void Function() onTimeout) {
    final timer = _FakeTimer(_now + duration, onTimeout, this);
    _timers.add(timer);
    return timer.cancel;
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

class _FakeTimer {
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
      startTimer: clock.createTimer,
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
      startTimer: clock.createTimer,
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
      startTimer: clock.createTimer,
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
      startTimer: clock.createTimer,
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
      startTimer: clock.createTimer,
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

  test('PROBE_H2: late foreign from attempt 1 must not drop verified from attempt 2', () async {
    final timers = <void Function()>[];
    final vGates = <Completer<OrderVerifyResult>>[];
    var finishCalls = 0;
    final book = StoreOrderBook(
      startTimer: (_, onTimeout) {
        timers.add(onTimeout);
        return () => timers.remove(onTimeout);
      },
      verify: (_) {
        final g = Completer<OrderVerifyResult>();
        vGates.add(g);
        return g.future;
      },
      finish: (_) async {
        finishCalls++;
      },
    );

    book.add('o-h2', productId: 'p1', payload: {'id': 'o-h2'});
    final r1 = book.runOrder('o-h2', stepTimeout: const Duration(seconds: 45));
    timers.first(); // verify1 times out
    await r1;

    final r2 = book.runOrder('o-h2', stepTimeout: const Duration(seconds: 45));
    vGates[0].complete(OrderVerifyResult.foreign);
    await Future<void>.delayed(Duration.zero);
    vGates[1].complete(OrderVerifyResult.verified);
    final finalState = await r2;

    expect(
      finalState,
      StoreOrderState.finished,
      reason: 'late foreign from attempt 1 dropped verified credit from attempt 2; finishCalls=$finishCalls',
    );
    expect(finishCalls, 1);
  });

  test('alias adoption takes over an open bare token into token:orderId once and allows later renewal', () async {
    var verifyCalls = 0;
    var finishCalls = 0;
    var failFirst = true;
    final book = StoreOrderBook(
      verify: (_) async {
        verifyCalls++;
        if (failFirst) throw StateError('503');
        return OrderVerifyResult.verified;
      },
      finish: (_) async {
        finishCalls++;
      },
    );

    // 1) Bare token arrives first and stays open after a transient failure.
    book.add('ptok-1', productId: 'p1', payload: {'purchaseToken': 'ptok-1'});
    expect(await book.runOrder('ptok-1', stepTimeout: const Duration(seconds: 5)), StoreOrderState.seen);
    expect(verifyCalls, 1);
    expect(book.hasOpenOrders, isTrue);

    // 2) Same open payment arrives with orderId -> adopted as the existing open entry -> 1 finish, nothing left open.
    failFirst = false;
    final adopted = book.add(
      'ptok-1:GPA.1',
      alias: 'ptok-1',
      productId: 'p1',
      payload: {'purchaseToken': 'ptok-1', 'orderId': 'GPA.1'},
    );
    expect(adopted.state, StoreOrderState.seen);
    expect(book['ptok-1'], isNull);
    await book.runAllOpen(stepTimeout: const Duration(seconds: 5));
    expect(book['ptok-1:GPA.1']?.state, StoreOrderState.finished);
    expect(verifyCalls, 2);
    expect(finishCalls, 1);
    expect(book.hasOpenOrders, isFalse);

    // 3) Renewal with same token and new orderId -> distinct order, verified & finished.
    final renewal = book.add(
      'ptok-1:GPA.1..0',
      alias: 'ptok-1',
      productId: 'p1',
      payload: {'purchaseToken': 'ptok-1', 'orderId': 'GPA.1..0'},
    );
    expect(renewal.state, StoreOrderState.seen);
    await book.runAllOpen(stepTimeout: const Duration(seconds: 5));
    expect(verifyCalls, 3);
    expect(finishCalls, 2);
    expect(book['ptok-1:GPA.1..0']?.state, StoreOrderState.finished);
  });

  test('server foreign reopens on non-foreign add; token foreign stays foreign; late yes wins over both', () async {
    final clock = _FakeClock();
    var verifyCalls = 0;
    var finishCalls = 0;
    var returnForeign = true;
    final book = StoreOrderBook(
      startTimer: clock.createTimer,
      verify: (_) async {
        verifyCalls++;
        return returnForeign
            ? OrderVerifyResult.foreign
            : OrderVerifyResult.verified;
      },
      finish: (_) async {
        finishCalls++;
      },
    );

    // Token-mismatched foreign stays foreign when re-added as foreign: true.
    book.add('f-tok', productId: 'p1', payload: {'id': 'f-tok'}, foreign: true);
    book.add('f-tok', productId: 'p1', payload: {'id': 'f-tok'}, foreign: true);
    expect(book['f-tok']!.state, StoreOrderState.foreign);
    await book.runAllOpen(stepTimeout: const Duration(seconds: 5));
    expect(verifyCalls, 0);

    // Legacy order rejected by server goes foreign (not open), then reopens on add(foreign: false).
    book.add('leg-1', productId: 'p1', payload: {'id': 'leg-1'});
    expect(await book.runOrder('leg-1', stepTimeout: const Duration(seconds: 5)), StoreOrderState.foreign);
    expect(book.hasOpenOrders, isFalse);

    returnForeign = false;
    book.add('leg-1', productId: 'p1', payload: {'id': 'leg-1'});
    expect(book['leg-1']!.state, StoreOrderState.seen);
    expect(await book.runOrder('leg-1', stepTimeout: const Duration(seconds: 5)), StoreOrderState.finished);
    expect(verifyCalls, 2);
    expect(finishCalls, 1);
  });

  test('R2_E1: runAllOpen while add mutates entries must not throw ConcurrentModificationError', () async {
    late StoreOrderBook book;
    var injected = false;
    book = StoreOrderBook(
      verify: (entry) async {
        if (!injected) {
          injected = true;
          book.add('o-new', productId: 'p2', payload: {'id': 'o-new'});
        }
        return OrderVerifyResult.verified;
      },
      finish: (_) async {},
    );

    book.add('o1', productId: 'p1', payload: {'id': 'o1'});
    book.add('o2', productId: 'p1', payload: {'id': 'o2'});

    await book.runAllOpen(stepTimeout: const Duration(seconds: 5));
    expect(book['o1']!.state, StoreOrderState.finished);
    expect(book['o2']!.state, StoreOrderState.finished);
    expect(book['o-new']!.state, StoreOrderState.finished);
  });

  test('R2_A2: finished bare token stays finished; renewal with orderId enters as new order and verifies', () async {
    var verifyCalls = 0;
    final book = StoreOrderBook(
      verify: (_) async {
        verifyCalls++;
        return OrderVerifyResult.verified;
      },
      finish: (_) async {},
    );

    book.add('ptok-1', productId: 'p1', payload: {'purchaseToken': 'ptok-1'});
    expect(
      await book.runOrder('ptok-1', stepTimeout: const Duration(seconds: 5)),
      StoreOrderState.finished,
    );
    expect(verifyCalls, 1);

    final p2 = book.add(
      'ptok-1:GPA.2',
      alias: 'ptok-1',
      productId: 'p1',
      payload: {'purchaseToken': 'ptok-1', 'orderId': 'GPA.2'},
    );
    expect(p2.state, StoreOrderState.seen);
    await book.runAllOpen(stepTimeout: const Duration(seconds: 5));
    expect(verifyCalls, 2);
    expect(book['ptok-1']!.state, StoreOrderState.finished);
    expect(book['ptok-1:GPA.2']!.state, StoreOrderState.finished);
  });
}
