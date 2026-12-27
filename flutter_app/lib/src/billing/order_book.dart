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
    required this.payload,
    this.planSlug = '',
    this.lastError,
  });

  String id, productId, planSlug;
  StoreOrderState state;
  Map<String, dynamic> payload;
  String? lastError;

  bool get isOpen =>
      state == StoreOrderState.seen || state == StoreOrderState.verified;
}

/// Per-account store order book (plain Dart, no widgets, no channels).
/// `finished` is terminal; `foreign` from server reopens on a non-foreign add;
/// server `verified` always wins over `foreign`. One worker per order, one
/// bounded step at a time; no order waits for another.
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
  int countState(StoreOrderState state) =>
      _entries.values.where((e) => e.state == state).length;

  StoreOrderEntry add(
    String id, {
    required String productId,
    String planSlug = '',
    required Map<String, dynamic> payload,
    String? alias,
    bool foreign = false,
  }) {
    if (alias != null && !_entries.containsKey(id)) {
      final bare = _entries[alias];
      if (bare != null && bare.isOpen) {
        _entries.remove(alias);
        bare.id = id;
        _entries[id] = bare;
        final worker = _workers.remove(alias);
        if (worker != null) _workers[id] = worker;
      }
    }
    final existing = _entries[id];
    if (existing != null) {
      if (existing.state == StoreOrderState.finished) return existing;
      if (existing.state == StoreOrderState.foreign) {
        if (foreign) return existing;
        existing
          ..state = StoreOrderState.seen
          ..lastError = null;
        onChanged?.call();
      } else if (foreign && existing.state == StoreOrderState.seen) {
        existing
          ..state = StoreOrderState.foreign
          ..lastError = null;
        onChanged?.call();
        return existing;
      }
      existing.payload = payload;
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

  Future<StoreOrderState> runOrder(String id, {required Duration stepTimeout}) {
    final entry = _entries[id];
    if (_disposed || entry == null || !entry.isOpen) {
      return Future<StoreOrderState>.value(entry?.state ?? StoreOrderState.seen);
    }
    final active = _workers[id];
    if (active != null) return active;
    final worker = _work(entry, stepTimeout);
    _workers[id] = worker;
    return worker.whenComplete(() {
      if (identical(_workers[entry.id], worker)) _workers.remove(entry.id);
    });
  }

  Future<void> runAllOpen({required Duration stepTimeout}) async {
    final tried = <StoreOrderEntry>{};
    while (!_disposed) {
      final batch = [
        for (final e in List.of(_entries.values))
          if (e.isOpen && tried.add(e)) e,
      ];
      if (batch.isEmpty) return;
      await Future.wait([
        for (final e in batch) runOrder(e.id, stepTimeout: stepTimeout),
      ]);
    }
  }

  Future<StoreOrderState> _work(StoreOrderEntry entry, Duration limit) async {
    if (!_disposed && entry.state == StoreOrderState.seen) {
      if (canVerify != null && !canVerify!()) return entry.state;
      await _step<OrderVerifyResult>(
        limit,
        '验证超时，请稍后重试恢复购买。',
        () => verify(entry),
        (res, late) {
          if (_disposed) return;
          if (res == OrderVerifyResult.verified) {
            if (entry.state == StoreOrderState.verified ||
                entry.state == StoreOrderState.finished) {
              return;
            }
            entry
              ..state = StoreOrderState.verified
              ..lastError = null;
            onChanged?.call();
            onVerified?.call(entry);
            if (late && !_workers.containsKey(entry.id)) {
              unawaited(runOrder(entry.id, stepTimeout: limit));
            }
          } else if (entry.state == StoreOrderState.seen) {
            entry
              ..state = StoreOrderState.foreign
              ..lastError = null;
            onChanged?.call();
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
