import 'dart:async';

enum StoreOrderState { seen, verified, finished, foreign }

enum OrderVerifyResult { verified, foreign }

typedef OrderTimer =
    void Function() Function(Duration duration, void Function() onTimeout);

void Function() _defaultOrderTimer(Duration d, void Function() onTimeout) =>
    Timer(d, onTimeout).cancel;

class StoreOrderEntry {
  StoreOrderEntry({
    required this.id,
    required this.productId,
    required this.state,
    this.planSlug = '',
    this.payload,
    this.lastError,
  });

  final String id;
  String productId, planSlug;
  StoreOrderState state;
  Map<String, dynamic>? payload;
  String? lastError;

  bool get isOpen =>
      state == StoreOrderState.seen || state == StoreOrderState.verified;
  bool get isTerminal =>
      state == StoreOrderState.finished || state == StoreOrderState.foreign;
}

/// Per-account store order book (plain Dart, no widgets, no channels).
/// States move forward only: `seen -> verified -> finished`, or `foreign`.
/// One worker per order, one bounded step at a time; no order waits for another.
class StoreOrderBook {
  StoreOrderBook({
    required this.verify,
    required this.finish,
    this.canVerify,
    this.onVerified,
    this.onChanged,
    this.formatError,
    OrderTimer? startTimer,
  }) : _startTimer = startTimer ?? _defaultOrderTimer;

  final Future<OrderVerifyResult> Function(StoreOrderEntry entry) verify;
  final Future<void> Function(StoreOrderEntry entry) finish;
  final bool Function()? canVerify;
  final void Function(StoreOrderEntry entry)? onVerified;
  final void Function()? onChanged;
  final String Function(Object error)? formatError;
  final OrderTimer _startTimer;

  final Map<String, StoreOrderEntry> _entries = {};
  final Map<String, Future<StoreOrderState>> _workers = {};
  final Set<void Function()> _cancels = {};
  bool _disposed = false;

  StoreOrderEntry? operator [](String id) => _entries[id];
  bool get hasOpenOrders => _entries.values.any((e) => e.isOpen);
  List<StoreOrderEntry> get openOrders => [
    for (final e in _entries.values)
      if (e.isOpen) e,
  ];
  Set<String> get openIds => {
    for (final e in _entries.values)
      if (e.isOpen) e.id,
  };
  Set<String> get finishedIds => {
    for (final e in _entries.values)
      if (e.state == StoreOrderState.finished) e.id,
  };

  StoreOrderEntry add(
    String id, {
    required String productId,
    String planSlug = '',
    Map<String, dynamic>? payload,
    bool foreign = false,
  }) {
    final existing = _entries[id];
    if (existing != null) {
      if (existing.isTerminal) return existing;
      if (foreign && existing.state == StoreOrderState.seen) {
        existing
          ..state = StoreOrderState.foreign
          ..lastError = null;
        onChanged?.call();
        return existing;
      }
      if (payload != null) existing.payload = payload;
      if (productId.isNotEmpty) existing.productId = productId;
      if (planSlug.isNotEmpty) existing.planSlug = planSlug;
      return existing;
    }
    final entry = StoreOrderEntry(
      id: id,
      productId: productId,
      planSlug: planSlug,
      state: foreign ? StoreOrderState.foreign : StoreOrderState.seen,
      payload: payload,
    );
    _entries[id] = entry;
    if (!foreign) onChanged?.call();
    return entry;
  }

  bool remove(String id) {
    final removed = _entries.remove(id);
    if (removed == null) return false;
    if (removed.isOpen) onChanged?.call();
    return true;
  }

  void dropMissing(Set<String> openBefore, Set<String> returnedIds) {
    var changed = false;
    for (final id in openBefore) {
      if (returnedIds.contains(id) || _workers.containsKey(id)) continue;
      if (_entries[id]?.state == StoreOrderState.seen) {
        _entries.remove(id);
        changed = true;
      }
    }
    if (changed) onChanged?.call();
  }

  Future<StoreOrderState> runOrder(String id, {required Duration stepTimeout}) {
    final entry = _entries[id];
    if (_disposed || entry == null || entry.isTerminal || entry.payload == null) {
      return Future<StoreOrderState>.value(entry?.state ?? StoreOrderState.seen);
    }
    final active = _workers[id];
    if (active != null) return active;
    final worker = _work(entry, stepTimeout);
    _workers[id] = worker;
    return worker.whenComplete(() {
      if (identical(_workers[id], worker)) _workers.remove(id);
    });
  }

  Future<void> runAllOpen({required Duration stepTimeout}) => Future.wait([
    for (final e in _entries.values)
      if (e.isOpen && e.payload != null) runOrder(e.id, stepTimeout: stepTimeout),
  ]);

  Future<StoreOrderState> _work(StoreOrderEntry entry, Duration limit) async {
    if (!_disposed && entry.state == StoreOrderState.seen) {
      if (canVerify != null && !canVerify!()) return entry.state;
      await _step<OrderVerifyResult>(
        limit,
        '验证超时，请稍后重试恢复购买。',
        () => verify(entry),
        (res, late) {
          if (_disposed || entry.state != StoreOrderState.seen) return;
          entry
            ..state = res == OrderVerifyResult.verified
                ? StoreOrderState.verified
                : StoreOrderState.foreign
            ..lastError = null;
          onChanged?.call();
          if (entry.state == StoreOrderState.verified) {
            onVerified?.call(entry);
            if (late && !_workers.containsKey(entry.id)) {
              unawaited(runOrder(entry.id, stepTimeout: limit));
            }
          }
        },
        (msg) {
          if (entry.state == StoreOrderState.seen) entry.lastError = msg;
        },
      );
    }
    if (!_disposed && entry.state == StoreOrderState.verified) {
      await _step<void>(
        limit,
        '应用商店确认超时，请稍后重试恢复购买。',
        () => finish(entry),
        (_, _) {
          if (_disposed || entry.state != StoreOrderState.verified) return;
          entry
            ..state = StoreOrderState.finished
            ..lastError = null;
          onChanged?.call();
        },
        (msg) {
          if (entry.state == StoreOrderState.verified) entry.lastError = msg;
        },
      );
    }
    return entry.state;
  }

  Future<void> _step<T>(
    Duration limit,
    String timeoutMessage,
    Future<T> Function() run,
    void Function(T value, bool late) onYes,
    void Function(String message) onFail,
  ) {
    final done = Completer<void>();
    var timedOut = false;
    late final void Function() cancel;
    cancel = _startTimer(limit, () {
      timedOut = true;
      _cancels.remove(cancel);
      onFail(timeoutMessage);
      if (!done.isCompleted) done.complete();
    });
    _cancels.add(cancel);
    unawaited(
      Future<T>.sync(run).then(
        (value) {
          cancel();
          _cancels.remove(cancel);
          onYes(value, timedOut);
          if (!done.isCompleted) done.complete();
        },
        onError: (Object error) {
          cancel();
          _cancels.remove(cancel);
          if (!timedOut) onFail(formatError?.call(error) ?? error.toString());
          if (!done.isCompleted) done.complete();
        },
      ),
    );
    return done.future;
  }

  void dispose() {
    _disposed = true;
    for (final cancel in List.of(_cancels)) {
      cancel();
    }
    _cancels.clear();
  }
}
