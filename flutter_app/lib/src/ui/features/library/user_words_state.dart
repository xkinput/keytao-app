part of 'user_words_page.dart';

const _contributionOff = '请先在「Rime 词库」开启公共词库草稿';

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
  UserWordDto? _pendingDelete;
  Future<bool>? _deleteCommit;
  Timer? _deleteTimer;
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
    unawaited(_commitPendingDelete());
    _stockDebounce?.cancel();
    if (_usedStockCache && _pendingStockRequests == 0) {
      unawaited(core.releaseUserWordsStockCache());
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
        _pendingDelete == null &&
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
    if (!await _commitPendingDelete() || !mounted) return;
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
    if (entry != null) {
      final target = await _resolveAfterCommit(entry);
      if (target == null || !mounted) return;
      entry = target;
    } else {
      if (!await _commitPendingDelete() || !mounted) return;
      final controller = widget.controller;
      final package = _wordPackage;
      final schema =
          package == controller.activeIsolatedPackageKey ||
              scheme == controller.activeSchemeKey
          ? controller.currentSchemaId
          : null;
      if (controller.isIos) {
        await showQuickAddUserWordDialog(
          context,
          controller,
          packageKey: package,
          schemaId: schema,
        );
        if (mounted) await _load();
        return;
      }
      if (await openWordActionWindow(
        controller,
        package: package,
        schema: schema,
      )) {
        return;
      }
      if (!mounted) return;
    }
    final changed = await showWordEditor(
      context,
      widget.controller,
      schemeKey: scheme,
      entry: entry,
      lookup: (word, code) => _trackStockRequest(
        core.lookupUserWord(schemeKey: scheme, word: word, code: code),
      ),
    );
    if (!mounted) return;
    if (changed == true) _controllerChanged();
    if (changed == false) {
      await _load();
      if (mounted) setState(() => _error = '词条已变更，已刷新');
    }
  }

  /// Whether [row] waits for its undo. Exact match so sibling rows with the
  /// same word and code (for example, another weight) stay untouched.
  bool _isPendingDelete(UserWordComparisonDto row) => switch (_pendingDelete) {
    final word? => row.status != 'stock' && row.entry == word,
    null => false,
  };

  bool _sameEntry(UserWordDto a, UserWordDto b) =>
      a.word == b.word &&
      a.code == b.code &&
      a.weight == b.weight &&
      a.remove == b.remove;

  /// Commits any pending deletion and locates [entry] in the reloaded list by
  /// its exact fields and occurrence order, refusing to guess if the list
  /// changed unexpectedly.
  Future<UserWordDto?> _resolveAfterCommit(UserWordDto entry) async {
    final previous = _pendingDelete;
    if (previous == null) {
      if (!await _commitPendingDelete() || !mounted || _leaving) return null;
      return _entries.any((row) => row.entry == entry) ? entry : null;
    }
    final sameBefore = [
      for (final row in _entries)
        if (_sameEntry(row.entry, entry) && row.entry != previous) row.entry,
    ];
    final rank = sameBefore.indexOf(entry);
    if (rank < 0) return null;
    if (!await _commitPendingDelete() || !mounted || _leaving) return null;
    final sameAfter = [
      for (final row in _entries)
        if (_sameEntry(row.entry, entry)) row.entry,
    ];
    if (sameAfter.length != sameBefore.length) {
      setState(() => _error = '词条已变更，已刷新');
      return null;
    }
    return sameAfter[rank];
  }

  bool get _hasPendingDelete => _pendingDelete != null || _deleteCommit != null;

  Future<bool> _leave() async {
    _leaving = true;
    final ok = await _commitPendingDelete();
    if (!ok && mounted && !_disposed) _leaving = false;
    return ok;
  }

  Future<void> _delete(UserWordDto entry) async {
    final target = await _resolveAfterCommit(entry);
    if (target == null || !mounted || _leaving) return;
    setState(() => _pendingDelete = target);
    widget.controller.setUserWordDeletePending(_scheme, true);
    _deleteTimer = Timer(
      const Duration(seconds: 4),
      () => unawaited(_commitPendingDelete()),
    );
  }

  void _undoDelete() {
    if (_deleteCommit != null || _pendingDelete == null) return;
    _deleteTimer?.cancel();
    setState(() => _pendingDelete = null);
    widget.controller.setUserWordDeletePending(_scheme, false);
  }

  Future<bool> _commitPendingDelete() {
    if (_deleteCommit case final commit?) return commit;
    final entry = _pendingDelete;
    if (entry == null) return Future.value(true);
    return _deleteCommit = _persistDelete(entry, _scheme);
  }

  Future<bool> _persistDelete(UserWordDto entry, String scheme) async {
    final c = widget.controller;
    _deleteTimer?.cancel();
    String? failureMessage;
    try {
      // Defer the write until undo expires, or flush before the next action.
      await core.deleteUserWord(
        schemeKey: scheme,
        id: entry.id,
        expectedWord: entry.word,
        expectedCode: entry.code,
      );
      c.markUserWordsChanged(scheme);
    } catch (failure) {
      final message = errorText(failure);
      failureMessage = message.contains('Stale user word')
          ? '词条已变更，已刷新'
          : message;
      c.error = failureMessage;
      c.addOperationLogs(['[ERROR] $failureMessage']);
    } finally {
      c.setUserWordDeletePending(scheme, false);
    }
    _pendingDelete = null;
    if (!_disposed && mounted) {
      setState(() {
        if (failureMessage == null) {
          _entries = [
            for (final row in _entries)
              if (row.entry != entry) row,
          ];
        }
      });
      if (!_leaving || failureMessage != null) {
        await _load();
      }
      if (!_disposed && mounted && failureMessage != null) {
        setState(() => _error = failureMessage);
      }
    }
    _deleteCommit = null;
    return failureMessage == null;
  }

  Future<void> _deploy() async {
    if (!await _commitPendingDelete() || !mounted) return;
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
    if (!await _commitPendingDelete() ||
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
      if (!await _commitPendingDelete() || !mounted) return;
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
    if (!await _commitPendingDelete() || !mounted) return;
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
    if (!await _commitPendingDelete() || !mounted) return;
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
    if (key == _scheme || !await _commitPendingDelete() || !mounted) return;
    setState(() {
      _scheme = key;
      _entries = [];
      _loadedRevision = -1;
      _comparisonAvailable = false;
      _selected.clear();
      _submitted.clear();
      _published.clear();
      _pending.clear();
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
