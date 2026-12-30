part of 'user_words_page.dart';

const _contributionOff = '请先在「Rime 词库」开启公共词库草稿';

class _PendingDeletion {
  _PendingDeletion({required this.scheme, required this.entry});
  final String scheme;
  final UserWordDto entry;
}

/// What the page knows and does. Its look is in user_words_page.dart.
abstract class _UserWordsLogic extends State<UserWordsPage> {
  final _search = TextEditingController();
  late String _scheme = widget.schemeKey;
  late final String? _previousPageScheme;
  String get _wordPackage => widget.controller.userDictionaryPackage(_scheme);
  late bool _conflictsOnly = widget.conflictsOnly;
  List<UserWordComparisonDto> _entries = [];
  List<UserWordDto> _stockWords = [];
  Timer? _stockDebounce;
  int _stockRequest = 0;
  int _pendingStockRequests = 0;
  bool _usedStockCache = false;
  bool _searchingStock = false;
  bool _loading = true;
  bool _saving = false;
  bool _submitting = false;
  bool _editing = false;
  bool _comparisonAvailable = false;
  Object? _pendingRequest;
  bool get _pendingLoading => _pendingRequest != null;
  bool _opening = false;
  int _schemeVisit = 0;
  bool _confirmingSync = false;
  UserDictionarySyncDto? _shownSyncConfirmation;
  Object? _accountId;
  Object? _pendingAccountId;
  final Set<WordKey> _selected = {};
  final Set<WordKey> _pending = {};
  final Set<WordKey> _submitted = {};
  final Set<WordKey> _published = {};
  int _selectedRevision = 0;
  int _pendingRevision = 0;
  int _submittedRevision = 0;
  int _publishedRevision = 0;
  int _writeQueueRevision = 0;
  UserWordDto? get _pendingDelete => _undoable?.entry;
  _PendingDeletion? _undoable;
  Timer? _undoTimer;
  final List<_PendingDeletion> _writeQueue = [];
  Future<bool>? _drainFuture;
  bool _needsReloadAfterDeletes = false;
  bool _switching = false;
  bool _leaving = false;
  bool _disposed = false;

  /// Whether 自动创建公共词库草稿 is on. Null while nobody knows.
  bool? _contributes;
  String? _error;

  /// Why the words were not read. Reading them again helps against nothing else.
  String? _loadError;
  int _request = 0;
  int _loadedRevision = -1;

  @override
  void initState() {
    super.initState();
    _previousPageScheme = widget.controller.userWordsPageScheme;
    _accountId = widget.controller.accountUser?.id;
    widget.controller.addListener(_controllerChanged);
    unawaited(_openScheme());
  }

  @override
  void dispose() {
    _disposed = true;
    widget.controller.removeListener(_controllerChanged);
    widget.controller.userWordsPageScheme = _previousPageScheme;
    unawaited(_flushPendingDeletes());
    _stockDebounce?.cancel();
    if (_usedStockCache && _pendingStockRequests == 0) {
      try {
        unawaited(core.releaseUserWordsStockCache());
      } catch (_) {}
    }
    _search.dispose();
    super.dispose();
  }

  void _controllerChanged() {
    final c = widget.controller;
    if (_accountId != c.accountUser?.id) {
      _accountId = c.accountUser?.id;
      _pendingRequest = null;
      _pendingAccountId = null;
      setState(() {
        _pending.clear();
        _submitted.clear();
        _selected.clear();
        _pendingRevision++;
        _submittedRevision++;
        _selectedRevision++;
        _contributes = null;
      });
      unawaited(_loadContribution());
      if (_accountId != null && c.isKeytaoScheme(_scheme)) {
        c.scheduleUserDictionaryPull();
      }
    }
    if (!widget.controller.busyOutsideDeployment &&
        !_loading &&
        !_saving &&
        !_hasPendingDelete &&
        _loadedRevision != widget.controller.userWordsRevision) {
      unawaited(_load());
    }
    if (c.isKeytaoScheme(_scheme) &&
        c.accountUser != null &&
        _pendingAccountId != c.accountUser?.id &&
        !c.busy &&
        !c.syncingDictionary &&
        !_loading &&
        !_saving &&
        !_opening &&
        !_pendingLoading) {
      unawaited(_refreshPending());
    }
    final confirmation = c.pendingDictionarySync;
    if (c.isKeytaoScheme(_scheme) &&
        confirmation != null &&
        !identical(confirmation, _shownSyncConfirmation) &&
        !c.busy &&
        !c.syncingDictionary &&
        !_loading &&
        !_saving &&
        !_opening &&
        !_pendingLoading &&
        !_editing &&
        !_confirmingSync) {
      _shownSyncConfirmation = confirmation;
      _confirmingSync = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_confirmPendingSync(confirmation));
      });
    }
  }

  Future<void> _openScheme() async {
    widget.controller.userWordsPageScheme = _scheme;
    final visit = ++_schemeVisit;
    _opening = true;
    _pendingRequest = null;
    _pendingAccountId = null;
    unawaited(_loadContribution());
    try {
      await _load();
      if (!mounted ||
          visit != _schemeVisit ||
          !widget.controller.isKeytaoScheme(_scheme)) {
        return;
      }
      final c = widget.controller;
      if (c.accountUser == null) return;
      if (c.pendingDictionarySync != null) return;
      if (c.busy) {
        c.scheduleUserDictionaryPull();
      } else {
        await c.syncUserDictionary(automatic: true);
      }
    } finally {
      if (mounted && visit == _schemeVisit) {
        _opening = false;
        _controllerChanged();
      }
    }
  }

  Future<void> _refreshPending() async {
    final c = widget.controller;
    final account = c.accountUser?.id;
    if (!c.isKeytaoScheme(_scheme) ||
        account == null ||
        _pendingLoading ||
        c.busy) {
      return;
    }
    final request = Object();
    setState(() => _pendingRequest = request);
    bool current() =>
        mounted &&
        identical(_pendingRequest, request) &&
        c.accountUser?.id == account;
    _pendingAccountId = account;
    try {
      final entries = submissionObjects(
        jsonDecode(await core.accountPendingWords()),
      );
      if (!current()) return;
      setState(() {
        _pending
          ..clear()
          ..addAll([
            for (final entry in entries)
              wordKey(entry['word'] as String, entry['code'] as String),
          ]);
        _selected.removeAll(_pending);
        _pendingRevision++;
        _selectedRevision++;
      });
    } catch (failure) {
      if (!current()) return;
      await c.reloadAccountSession(checkSchemeProfile: false);
      if (current()) setState(() => _error = errorText(failure));
    } finally {
      if (mounted && identical(_pendingRequest, request)) {
        setState(() => _pendingRequest = null);
        _controllerChanged();
      }
    }
  }

  bool _canSubmit(UserWordComparisonDto comparison) {
    final entry = comparison.entry;
    final key = wordKey(entry.word, entry.code);
    return widget.controller.accountUser != null &&
        !entry.remove &&
        comparison.status != 'stock' &&
        widget.controller.canContributeDictionary(_wordPackage, _scheme) &&
        _comparisonAvailable &&
        comparison.status != 'identical' &&
        !_pending.contains(key) &&
        !_submitted.contains(key) &&
        !_published.contains(key);
  }

  Future<void> _load() async {
    if (widget.controller.busyOutsideDeployment) {
      setState(() => _loading = false);
      return;
    }
    final request = ++_request;
    final scheme = _scheme;
    final revision = widget.controller.userWordsRevision;
    setState(() {
      _loading = true;
      _error = _loadError = null;
    });
    try {
      final words = await core.listUserWords(schemeKey: scheme);
      if (!mounted || request != _request) return;
      // A reload keeps what is known about a word until it is compared again:
      // the list must not jump.
      final known = {
        for (final row in _entries)
          wordKey(row.entry.word, row.entry.code, row.entry.remove): row,
      };
      var entries = [
        for (final word in words)
          if (known[wordKey(word.word, word.code, word.remove)] case final row?)
            UserWordComparisonDto(
              entry: word,
              status: row.status,
              words: row.words,
              codes: row.codes,
            )
          else
            UserWordComparisonDto(
              entry: word,
              status: word.remove ? 'removed' : 'none',
              words: const [],
              codes: const [],
            ),
      ];
      setState(() => _entries = entries);
      String? comparisonError;
      var comparisonAvailable = false;
      try {
        entries = await core.compareUserWords(schemeKey: scheme);
        comparisonAvailable = true;
      } catch (failure) {
        comparisonError = errorText(failure);
      }
      if (mounted && request == _request) {
        setState(() {
          _entries = entries;
          _comparisonAvailable = comparisonAvailable;
          _selected.retainAll({
            for (final comparison in entries)
              if (_canSubmit(comparison))
                wordKey(comparison.entry.word, comparison.entry.code),
          });
          _selectedRevision++;
          _error = _loadError = comparisonError;
        });
      }
    } catch (failure) {
      if (mounted && request == _request) {
        setState(() => _error = _loadError = errorText(failure));
      }
    } finally {
      if (mounted && request == _request) {
        setState(() {
          _loadedRevision = revision;
          _loading = false;
        });
        _searchChanged();
        _controllerChanged();
      }
    }
  }

  Future<T> _trackStockRequest<T>(Future<T> request) async {
    _usedStockCache = true;
    _pendingStockRequests++;
    try {
      return await request;
    } finally {
      _pendingStockRequests--;
      if (_pendingStockRequests == 0 && !mounted) {
        unawaited(core.releaseUserWordsStockCache());
      }
    }
  }

  void _searchChanged() {
    _stockDebounce?.cancel();
    final request = ++_stockRequest;
    final scheme = _scheme;
    final query = _search.text.trim();
    setState(() {
      _stockWords = [];
      _searchingStock =
          widget.controller.isKeytaoScheme(scheme) && query.isNotEmpty;
    });
    if (!_searchingStock) return;
    _stockDebounce = Timer(const Duration(milliseconds: 180), () async {
      try {
        final words = await _trackStockRequest(
          core.searchStockWords(schemeKey: scheme, query: query),
        );
        if (!mounted || request != _stockRequest) return;
        setState(() => _stockWords = words);
      } catch (failure) {
        if (mounted && request == _stockRequest) {
          setState(() => _error = errorText(failure));
        }
      } finally {
        if (mounted && request == _stockRequest) {
          setState(() => _searchingStock = false);
        }
      }
    });
  }

  Future<void> _setRemoved(UserWordDto entry, bool remove) async {
    if (!await _flushPendingDeletes() || !mounted) return;
    final scheme = _scheme;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await core.setUserWordRemoved(
        schemeKey: scheme,
        word: entry.word,
        code: entry.code,
        remove: remove,
      );
      widget.controller.markUserWordsChanged(scheme);
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
      return;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (mounted) await _load();
  }

  Future<void> _edit([UserWordDto? entry]) async {
    if (_editing) return;
    _editing = true;
    try {
      await _openEditor(entry);
    } finally {
      _editing = false;
      if (mounted) _controllerChanged();
    }
  }

  Future<void> _openEditor(UserWordDto? entry) async {
    final scheme = _scheme;
    Future<UserWordComparisonDto> lookup(String word, String code) =>
        _trackStockRequest(
          core.lookupUserWord(schemeKey: scheme, word: word, code: code),
        );
    if (entry != null) {
      if (!await _flushPendingDeletes() || !mounted || _leaving) return;
      final UserWordDto target;
      if (_loadError == null) {
        final matches = [
          for (final row in _entries)
            if (_sameEntry(row.entry, entry)) row.entry,
        ];
        if (matches.isEmpty) {
          setState(() => _error = '词条已变更，已刷新');
          return;
        }
        target = matches.reduce(
          (a, b) => (a.id - entry.id).abs() <= (b.id - entry.id).abs() ? a : b,
        );
      } else {
        target = entry;
      }
      final changed = await showWordEditor(
        context,
        widget.controller,
        schemeKey: scheme,
        entry: target,
        lookup: lookup,
      );
      if (!mounted) return;
      if (changed == true) _controllerChanged();
      if (changed == false) {
        await _load();
        if (mounted && _loadError == null) {
          setState(() => _error = '词条已变更，已刷新');
        }
      }
      return;
    }
    if (!await _flushPendingDeletes() || !mounted) return;
    final controller = widget.controller;
    final package = _wordPackage;
    final schema =
        package == controller.activeIsolatedPackageKey ||
            scheme == controller.activeSchemeKey
        ? controller.currentSchemaId
        : null;
    await showQuickAddUserWordDialog(
      context,
      controller,
      packageKey: package,
      schemaId: schema,
      lookup: lookup,
    );
    if (mounted) await _load();
  }

  /// Whether [row] waits for its undo. Exact match so sibling rows with the
  /// same word and code (for example, another weight) stay untouched.
  bool _isUndoableRow(UserWordComparisonDto row) =>
      row.status != 'stock' &&
      _undoable != null &&
      _undoable!.scheme == _scheme &&
      _undoable!.entry == row.entry;

  bool _isPendingDelete(UserWordComparisonDto row) =>
      _isUndoableRow(row) ||
      (row.status != 'stock' &&
          _writeQueue.any((d) => d.scheme == _scheme && d.entry == row.entry));

  bool _sameEntry(UserWordDto a, UserWordDto b) =>
      a.word == b.word &&
      a.code == b.code &&
      a.weight == b.weight &&
      a.remove == b.remove;

  bool get _hasPendingDelete =>
      _undoable != null || _writeQueue.isNotEmpty || _drainFuture != null;

  int _pendingCount(String scheme) =>
      (_undoable?.scheme == scheme ? 1 : 0) +
      _writeQueue.where((d) => d.scheme == scheme).length;

  void _syncSchemePending(String scheme) =>
      widget.controller.setUserWordDeletePending(
        scheme,
        _pendingCount(scheme) > 0,
      );

  static const _leaveFlushTimeout = Duration(seconds: 10);

  Future<bool> _leave() async {
    _leaving = true;
    try {
      return await _flushPendingDeletes().timeout(
        _leaveFlushTimeout,
        onTimeout: () => true,
      );
    } finally {
      if (!_disposed && mounted) _leaving = false;
    }
  }

  void _delete(UserWordDto entry) {
    if (_leaving || _disposed || _switching) return;
    if ((_undoable != null &&
            _undoable!.scheme == _scheme &&
            _undoable!.entry == entry) ||
        _writeQueue.any((d) => d.scheme == _scheme && d.entry == entry)) {
      return;
    }
    _enqueueUndoable();
    final deletion = _PendingDeletion(scheme: _scheme, entry: entry);
    setState(() => _undoable = deletion);
    _syncSchemePending(deletion.scheme);
    _undoTimer = Timer(const Duration(seconds: 4), _enqueueUndoable);
  }

  void _undoDelete() {
    final item = _undoable;
    if (item == null) return;
    _undoTimer?.cancel();
    _undoTimer = null;
    setState(() => _undoable = null);
    _syncSchemePending(item.scheme);
    if (_needsReloadAfterDeletes &&
        _writeQueue.isEmpty &&
        !_disposed &&
        mounted) {
      _needsReloadAfterDeletes = false;
      unawaited(_load());
    }
  }

  void _enqueueUndoable() {
    _undoTimer?.cancel();
    _undoTimer = null;
    final item = _undoable;
    if (item == null) return;
    _undoable = null;
    _writeQueue.add(item);
    _writeQueueRevision++;
    if (!_disposed && mounted) setState(() {});
    _startDrain();
  }

  void _startDrain() {
    if (_drainFuture != null || _writeQueue.isEmpty) return;
    final done = Completer<bool>();
    final future = done.future;
    _drainFuture = future;
    unawaited(
      _drainLoop().then(
        (ok) {
          if (identical(_drainFuture, future)) _drainFuture = null;
          done.complete(ok);
          if (_writeQueue.isNotEmpty) _startDrain();
        },
        onError: (Object _, StackTrace _) {
          if (identical(_drainFuture, future)) _drainFuture = null;
          done.complete(false);
          if (_writeQueue.isNotEmpty) _startDrain();
        },
      ),
    );
  }

  Future<bool> _flushPendingDeletes() async {
    _enqueueUndoable();
    var ok = true;
    while (_drainFuture != null) {
      if (!await _drainFuture!) ok = false;
      _enqueueUndoable();
    }
    return ok;
  }

  Future<bool> _drainLoop() async {
    // Yield once so a synchronous bridge error inside dispose() neither
    // mutates listeners during finalizeTree nor races _drainFuture setup.
    await Future<void>.value();
    final c = widget.controller;
    var allSucceeded = true;
    var wroteForCurrentScheme = false;
    String? lastFailure;
    while (_writeQueue.isNotEmpty) {
      final item = _writeQueue.first;
      String? failureMessage;
      try {
        await core.deleteUserWord(
          schemeKey: item.scheme,
          id: item.entry.id,
          expectedWord: item.entry.word,
          expectedCode: item.entry.code,
          expectedWeight: item.entry.weight,
          expectedRemove: item.entry.remove,
        );
        c.markUserWordsChanged(item.scheme);
        if (item.scheme == _scheme) wroteForCurrentScheme = true;
      } catch (failure) {
        allSucceeded = false;
        final message = errorText(failure);
        failureMessage = message.contains('Stale user word')
            ? '词条已变更，已刷新'
            : message;
        lastFailure = failureMessage;
        c.error = failureMessage;
        c.addOperationLogs(['[ERROR] $failureMessage']);
        if (item.scheme == _scheme) wroteForCurrentScheme = true;
      } finally {
        _writeQueue.removeAt(0);
        _writeQueueRevision++;
        _syncSchemePending(item.scheme);
      }
      if (!_disposed && mounted) {
        setState(() {
          if (failureMessage == null && item.scheme == _scheme) {
            _entries = [
              for (final row in _entries)
                if (row.entry != item.entry) row,
            ];
          }
          if (failureMessage != null) _error = failureMessage;
        });
      }
    }
    if (!_disposed && mounted) {
      if (_undoable != null || _writeQueue.isNotEmpty) {
        if (wroteForCurrentScheme) _needsReloadAfterDeletes = true;
      } else if ((!_leaving && !_switching || !allSucceeded) &&
          wroteForCurrentScheme) {
        _needsReloadAfterDeletes = false;
        await _load();
        if (!_disposed && mounted && lastFailure != null && _loadError == null) {
          setState(() => _error = lastFailure);
        }
      }
    }
    return allSucceeded;
  }

  Future<void> _deploy() async {
    if (!await _flushPendingDeletes() || !mounted) return;
    setState(() => _saving = true);
    final result = await widget.controller.deployActivePackage(
      schemeKey: _scheme,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (!result) _error = widget.controller.error ?? AppStrings.deployFailed;
    });
  }

  Future<void> _sync({UserDictionarySyncDto? confirmedDeletions}) async {
    final c = widget.controller;
    final account = c.accountUser?.id;
    final visit = _schemeVisit;
    bool current() =>
        mounted && visit == _schemeVisit && c.accountUser?.id == account;
    if (!await _flushPendingDeletes() ||
        !current() ||
        account == null ||
        !c.isKeytaoScheme(_scheme) ||
        _saving ||
        (_pendingLoading && confirmedDeletions == null) ||
        c.busy ||
        c.syncingDictionary) {
      return;
    }
    setState(() => _error = null);
    try {
      final synced = await c.syncUserDictionary(
        confirmedDeletions: confirmedDeletions,
        blockUi: false,
      );
      if (!current()) return;
      _pendingAccountId = synced ? null : account;
      if (!synced) setState(() => _error = c.accountError);
    } catch (failure) {
      if (current()) setState(() => _error = errorText(failure));
    } finally {
      if (current()) _controllerChanged();
    }
  }

  Future<void> _confirmPendingSync(UserDictionarySyncDto pending) async {
    final c = widget.controller;
    final account = c.accountUser?.id;
    try {
      if (!await _flushPendingDeletes() || !mounted) return;
      if (_editing ||
          account == null ||
          !c.isKeytaoScheme(_scheme) ||
          !identical(c.pendingDictionarySync, pending)) {
        _shownSyncConfirmation = null;
        return;
      }
      final confirmed = await confirmSyncDeletions(context, pending);
      if (c.accountUser?.id != account ||
          !identical(c.pendingDictionarySync, pending)) {
        return;
      }
      if (confirmed != true) {
        c.dismissDictionarySyncConfirmation();
        return;
      }
    } finally {
      _confirmingSync = false;
      if (mounted) _controllerChanged();
    }
    if (mounted) {
      await _sync(confirmedDeletions: pending);
    } else {
      // The dialog outlives a page that something else closed.
      await c.syncUserDictionary(confirmedDeletions: pending, blockUi: false);
    }
  }

  Future<void> _submitWords(List<UserWordDto> entries) async {
    final c = widget.controller;
    final accountId = c.accountUser?.id;
    final scheme = _scheme;
    final package = _wordPackage;
    if (!await _flushPendingDeletes() || !mounted) return;
    var confirmed = false;
    bool isCurrent() =>
        c.accountUser?.id == accountId &&
        (mounted ? _scheme == scheme : confirmed);
    if (!isCurrent() ||
        !c.canContributeDictionary(package, scheme) ||
        _saving ||
        _pendingLoading ||
        c.busy ||
        accountId == null ||
        entries.isEmpty) {
      return;
    }
    setState(() {
      _saving = true;
      _submitting = true;
      _error = null;
    });
    try {
      final entriesJson = jsonEncode({
        'package': package,
        'schema': scheme,
        'entries': [
          for (final entry in entries) {'word': entry.word, 'code': entry.code},
        ],
      });
      final previewJson = await core.accountPrepareSubmission(
        entriesJson: entriesJson,
      );
      var preview = jsonDecode(previewJson) as Map<String, dynamic>;
      if (!isCurrent()) return;
      if (preview['account_id'] != accountId) {
        throw StateError('登录账号已切换，请重新提交');
      }
      setState(() {
        for (final entry in submissionObjects(preview['already_published'])) {
          _published.add(
            wordKey(entry['word'] as String, entry['code'] as String),
          );
        }
        for (final entry in submissionObjects(preview['already_pending'])) {
          _pending.add(
            wordKey(entry['word'] as String, entry['code'] as String),
          );
        }
        _selected
          ..removeAll(_published)
          ..removeAll(_pending);
        _publishedRevision++;
        _pendingRevision++;
        _selectedRevision++;
      });
      if (submissionObjects(preview['items']).isEmpty) {
        c.showToast('这些词条已发布或正在审核');
        return;
      }
      var needsReview =
          submissionObjects(preview['warnings']).isNotEmpty ||
          submissionObjects(preview['conflicts']).isNotEmpty;
      while (isCurrent()) {
        if (needsReview) {
          if (!mounted) {
            // Confirmed before the page closed, and now there is more to ask.
            c.showToast('提交内容已变化，请重新提交');
            return;
          }
          setState(() => _submitting = false);
          if (!await confirmSubmission(context, preview)) return;
          // The dialog outlives a page that something else closed: what the
          // user confirmed there is still sent.
          confirmed = true;
          if (!isCurrent()) return;
          if (mounted) setState(() => _submitting = true);
        }
        final result = jsonDecode(
          await core.accountSubmitWords(previewJson: jsonEncode(preview)),
        ) as Map<String, dynamic>;
        if (result['confirmation']
            case final Map<String, dynamic> confirmation) {
          preview = confirmation;
          needsReview = true;
          continue;
        }
        if (result['status'] != 'Submitted') {
          throw StateError('${result['status']}');
        }
        final submitted = submissionObjects(result['items']).length;
        c.showToast('已提交审核 $submitted 条');
        if (!mounted || !isCurrent()) return;
        setState(() {
          for (final entry in submissionObjects(result['items'])) {
            final key = wordKey(
              entry['word'] as String,
              entry['code'] as String,
            );
            _submitted.add(key);
            _pending.add(key);
            _selected.remove(key);
          }
          _submittedRevision++;
          _pendingRevision++;
          _selectedRevision++;
        });
        break;
      }
    } catch (failure) {
      await c.reloadAccountSession();
      if (!mounted) {
        c.showToast(errorText(failure));
      } else if (isCurrent()) {
        setState(() => _error = errorText(failure));
      }
    } finally {
      if (mounted) {
        setState(() {
          _submitting = false;
          _saving = false;
        });
        _controllerChanged();
      }
    }
  }

  Future<void> _draftSelected() async {
    final account = widget.controller.accountUser;
    if (account == null || _saving) return;
    if (!await _flushPendingDeletes() || !mounted) return;
    final entries = [
      for (final row in _entries)
        if (_canSubmit(row) &&
            _selected.contains(wordKey(row.entry.word, row.entry.code)))
          row.entry,
    ];
    if (entries.isEmpty) return;
    setState(() => _saving = true);
    try {
      if (!await core.contributionEnabled()) {
        if (mounted) setState(() => _error = _contributionOff);
        return;
      }
      if (mounted) {
        await draftAddedWords(
          widget.controller,
          account,
          _wordPackage,
          _scheme,
          entries,
        );
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _switchScheme(String key) async {
    if (key == _scheme || _switching) return;
    setState(() => _switching = true);
    final flushed = await _flushPendingDeletes();
    if (!mounted || _disposed) return;
    if (!flushed) {
      setState(() => _switching = false);
      return;
    }
    setState(() {
      _switching = false;
      _scheme = key;
      _entries = [];
      _loadedRevision = -1;
      _comparisonAvailable = false;
      _selected.clear();
      _submitted.clear();
      _published.clear();
      _pending.clear();
      _selectedRevision++;
      _submittedRevision++;
      _publishedRevision++;
      _pendingRevision++;
      _stockRequest++;
      _stockDebounce?.cancel();
      _stockWords = [];
      _searchingStock = false;
    });
    unawaited(_openScheme());
  }

  bool get _canContribute =>
      widget.controller.canContributeDictionary(_wordPackage, _scheme);

  Future<void> _loadContribution() async {
    final account = widget.controller.accountUser?.id;
    if (account == null || !_canContribute) return;
    try {
      final enabled = await core.contributionEnabled();
      if (mounted && widget.controller.accountUser?.id == account) {
        setState(() => _contributes = enabled);
      }
    } catch (_) {
      // The page works without the switch.
    }
  }

  Future<void> _setContribution(bool enabled) async {
    final account = widget.controller.accountUser?.id;
    if (account == null) return;
    setState(() => _saving = true);
    try {
      await core.setContributionEnabled(
        expectedAccountId: account,
        enabled: enabled,
      );
      if (mounted && _error == _contributionOff) setState(() => _error = null);
      await _loadContribution();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}
