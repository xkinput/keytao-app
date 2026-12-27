import 'dart:async';

/// Forward-only lifecycle state of one store order inside an account's order book.
enum StoreOrderState {
  /// Paid order observed for this account; server verification not yet confirmed.
  seen,

  /// Server confirmed and credited this order; store finalization still pending.
  verified,

  /// Finalized (finished / acknowledged / consumed) in the store. Terminal.
  finished,

  /// Confirmed to belong to another account. Terminal for this account's book.
  foreign,
}

enum OrderVerifyResult { verified, foreign }

abstract interface class OrderStepTimer {
  void cancel();
}

typedef OrderTimerFactory =
    OrderStepTimer Function(Duration duration, void Function() onTimeout);

class _DartOrderStepTimer implements OrderStepTimer {
  _DartOrderStepTimer(Duration duration, void Function() onTimeout)
    : _timer = Timer(duration, onTimeout);

  final Timer _timer;

  @override
  void cancel() => _timer.cancel();
}

OrderStepTimer _defaultTimerFactory(
  Duration duration,
  void Function() onTimeout,
) => _DartOrderStepTimer(duration, onTimeout);

/// Mutable entry for a single store order id in a [StoreOrderBook].
class StoreOrderEntry {
  StoreOrderEntry({
    required this.id,
    required this.productId,
    required this.state,
    this.payload,
    this.lastError,
  });

  final String id;
  String productId;
  StoreOrderState state;
  Map<String, dynamic>? payload;
  String? lastError;

  bool get isOpen =>
      state == StoreOrderState.seen || state == StoreOrderState.verified;

  bool get isTerminal =>
      state == StoreOrderState.finished || state == StoreOrderState.foreign;
}

/// Per-account store order book.
///
/// Plain Dart (no widgets, no channels, injectable timer). Every order source
/// (purchase, restore, transactionUpdated, restart) only adds orders here.
/// States only move forward (`seen -> verified -> finished`, or `foreign`).
/// At most one worker runs per order, one step at a time, each step bounded by
/// its own time limit; no order waits for another, and a late success still
/// moves the order forward.
class StoreOrderBook {
  StoreOrderBook({
    required this.verify,
    required this.finish,
    this.canVerify,
    this.onVerified,
    this.onChanged,
    this.formatError,
    OrderTimerFactory? timerFactory,
  }) : _timerFactory = timerFactory ?? _defaultTimerFactory;

  final Future<OrderVerifyResult> Function(StoreOrderEntry entry) verify;
  final Future<void> Function(StoreOrderEntry entry) finish;
  final bool Function()? canVerify;
  final void Function(StoreOrderEntry entry)? onVerified;
  final void Function()? onChanged;
  final String Function(Object error)? formatError;
  final OrderTimerFactory _timerFactory;

  final Map<String, StoreOrderEntry> _entries = {};
  final Map<String, Future<StoreOrderState>> _workers = {};
  final Set<OrderStepTimer> _activeTimers = {};
  bool _disposed = false;

  StoreOrderEntry? operator [](String id) => _entries[id];

  bool get hasOpenOrders => _entries.values.any((e) => e.isOpen);

  List<StoreOrderEntry> get openOrders => [
    for (final entry in _entries.values)
      if (entry.isOpen) entry,
  ];

  Set<String> get openIds => {
    for (final entry in _entries.values)
      if (entry.isOpen) entry.id,
  };

  Set<String> get finishedIds => {
    for (final entry in _entries.values)
      if (entry.state == StoreOrderState.finished) entry.id,
  };

  /// Adds an order to the book. Never moves an existing order backward.
  StoreOrderEntry add(
    String id, {
    required String productId,
    Map<String, dynamic>? payload,
    bool foreign = false,
  }) {
    final existing = _entries[id];
    if (existing != null) {
      if (existing.isTerminal) return existing;
      if (foreign && existing.state == StoreOrderState.seen) {
        existing.state = StoreOrderState.foreign;
        existing.lastError = null;
        onChanged?.call();
        return existing;
      }
      if (payload != null) existing.payload = payload;
      if (productId.isNotEmpty) existing.productId = productId;
      return existing;
    }

    final entry = StoreOrderEntry(
      id: id,
      productId: productId,
      state: foreign ? StoreOrderState.foreign : StoreOrderState.seen,
      payload: payload,
    );
    _entries[id] = entry;
    if (!foreign) onChanged?.call();
    return entry;
  }

  /// Removes an order externally (used for test reset).
  bool remove(String id) {
    final removed = _entries.remove(id);
    if (removed == null) return false;
    if (removed.isOpen) onChanged?.call();
    return true;
  }

  /// Drops orders that were open before a store restore snapshot started, are
  /// absent from that store snapshot, still `seen`, and have no active worker.
  void dropMissing(Set<String> openBefore, Set<String> returnedIds) {
    var changed = false;
    for (final id in openBefore) {
      if (returnedIds.contains(id) || _workers.containsKey(id)) continue;
      final entry = _entries[id];
      if (entry != null && entry.state == StoreOrderState.seen) {
        _entries.remove(id);
        changed = true;
      }
    }
    if (changed) onChanged?.call();
  }

  /// Runs the single worker for [id], advancing through at most one server step
  /// and one store step, each bounded by [stepTimeout].
  Future<StoreOrderState> runOrder(
    String id, {
    required Duration stepTimeout,
  }) {
    final entry = _entries[id];
    if (_disposed || entry == null || entry.isTerminal || entry.payload == null) {
      return Future<StoreOrderState>.value(
        entry?.state ?? StoreOrderState.seen,
      );
    }
    final active = _workers[id];
    if (active != null) return active;

    final worker = _work(entry, stepTimeout);
    _workers[id] = worker;
    return worker.whenComplete(() {
      if (identical(_workers[id], worker)) _workers.remove(id);
    });
  }

  /// Runs workers for all open orders with payloads in parallel; no order waits
  /// for another.
  Future<void> runAllOpen({required Duration stepTimeout}) async {
    final ids = [
      for (final entry in _entries.values)
        if (entry.isOpen && entry.payload != null) entry.id,
    ];
    if (ids.isEmpty) return;
    await Future.wait([
      for (final id in ids) runOrder(id, stepTimeout: stepTimeout),
    ]);
  }

  Future<StoreOrderState> _work(
    StoreOrderEntry entry,
    Duration stepTimeout,
  ) async {
    if (!_disposed && entry.state == StoreOrderState.seen) {
      if (canVerify != null && !canVerify!()) return entry.state;
      await _runStep<OrderVerifyResult>(
        timeout: stepTimeout,
        timeoutMessage: '验证超时，请稍后重试恢复购买。',
        run: () => verify(entry),
        onSuccess: (result, {required bool late}) {
          if (_disposed || entry.state != StoreOrderState.seen) return;
          switch (result) {
            case OrderVerifyResult.verified:
              entry.state = StoreOrderState.verified;
              entry.lastError = null;
              onChanged?.call();
              onVerified?.call(entry);
              if (late && !_workers.containsKey(entry.id)) {
                unawaited(runOrder(entry.id, stepTimeout: stepTimeout));
              }
            case OrderVerifyResult.foreign:
              entry.state = StoreOrderState.foreign;
              entry.lastError = null;
              onChanged?.call();
          }
        },
        onFailure: (message) {
          if (entry.state == StoreOrderState.seen) entry.lastError = message;
        },
      );
    }

    if (!_disposed && entry.state == StoreOrderState.verified) {
      await _runStep<void>(
        timeout: stepTimeout,
        timeoutMessage: '应用商店确认超时，请稍后重试恢复购买。',
        run: () => finish(entry),
        onSuccess: (_, {required bool late}) {
          if (_disposed || entry.state != StoreOrderState.verified) return;
          entry.state = StoreOrderState.finished;
          entry.lastError = null;
          onChanged?.call();
        },
        onFailure: (message) {
          if (entry.state == StoreOrderState.verified) {
            entry.lastError = message;
          }
        },
      );
    }

    return entry.state;
  }

  Future<void> _runStep<T>({
    required Duration timeout,
    required String timeoutMessage,
    required Future<T> Function() run,
    required void Function(T value, {required bool late}) onSuccess,
    required void Function(String message) onFailure,
  }) {
    final done = Completer<void>();
    var timedOut = false;
    late final OrderStepTimer timer;
    timer = _timerFactory(timeout, () {
      timedOut = true;
      _activeTimers.remove(timer);
      onFailure(timeoutMessage);
      if (!done.isCompleted) done.complete();
    });
    _activeTimers.add(timer);

    unawaited(
      Future<T>.sync(run).then(
        (value) {
          timer.cancel();
          _activeTimers.remove(timer);
          onSuccess(value, late: timedOut);
          if (!done.isCompleted) done.complete();
        },
        onError: (Object error) {
          timer.cancel();
          _activeTimers.remove(timer);
          if (!timedOut) {
            onFailure(formatError?.call(error) ?? error.toString());
          }
          if (!done.isCompleted) done.complete();
        },
      ),
    );
    return done.future;
  }

  void dispose() {
    _disposed = true;
    for (final timer in List.of(_activeTimers)) {
      timer.cancel();
    }
    _activeTimers.clear();
  }
}
