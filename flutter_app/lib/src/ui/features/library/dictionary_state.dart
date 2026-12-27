part of 'dictionary_page.dart';

const _noDictionary = '该方案没有可浏览的词典';

/// The number of words on one page.
const _pageSize = 40;

/// What the page knows and does. Its look is in dictionary_page.dart.
abstract class _DictionaryLogic extends State<DictionaryEditor> {
  late final _search = TextEditingController(text: widget.initialCode);
  Timer? _debounce;
  int _request = 0;
  int _offset = 0;
  String? _table;
  List<String> _tables = const [];
  bool _modified = false;
  bool _homographs = false;
  late String _package;
  String? _schema;
  List<PackageSchemaDto> _schemas = [];
  core.DictionaryPageDto? _page;

  /// Stays while another part is loading, so that the buttons to turn the page
  /// don't jump away.
  core.DictionaryPageDto? _lastPage;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  bool _deploying = false;

  /// The last one. Tells whether it worked.
  Future<bool>? _deployment;
  bool _needsDeploy = false;
  String? _status;
  late final _drafts = DictionaryDrafts(c);
  Widget? _shortcutEditor;
  Completer<ChainEdit?>? _shortcutDecision;
  bool _shortcutSaved = false;

  AppController get c => widget.controller;
  bool get _keytao => c.canContributeDictionary(_package, _schema);

  @override
  void initState() {
    super.initState();
    _package =
        widget.initialPackage ??
        c.activeIsolatedPackageKey ??
        c.activeSchemeKey;
    _drafts.addListener(_changed);
    c.addListener(_accountChanged);
    _selectPackage(_package, initial: true);
  }

  void _changed() => _set(() {});

  /// Saving and deploying go on after the page is gone.
  void _set(VoidCallback change) {
    if (mounted) setState(change);
  }

  void _accountChanged() {
    if (_drafts.followAccount() && widget.quickAction == null) {
      unawaited(_loadDrafts());
    }
  }

  Future<void> _loadDrafts() async {
    if (_keytao) await _drafts.load();
  }

  @override
  void dispose() {
    final decision = _shortcutDecision;
    if (decision != null && !decision.isCompleted) decision.complete(null);
    _debounce?.cancel();
    unawaited(core.releaseUserWordsStockCache());
    c.removeListener(_accountChanged);
    // The dialog 同步与草稿 can outlive the page and still use it.
    _drafts.removeListener(_changed);
    _search.dispose();
    super.dispose();
  }

  Future<void> _selectPackage(String package, {bool initial = false}) async {
    _debounce?.cancel();
    final request = ++_request;
    setState(() {
      _package = package;
      _schemas = [];
      _table = null;
      _tables = const [];
      _schema = null;
      _page = _lastPage = null;
      _error = null;
      _loading = true;
      _offset = 0;
      _status = null;
      _needsDeploy = false;
      if (!initial) _search.clear();
    });
    try {
      final schemas = await c.packageSchemas(package);
      if (!mounted || request != _request) return;
      final requested = initial ? widget.initialSchema : null;
      final preferred =
          requested ??
          (package == c.activeSchemeKey ? c.currentSchemaId : null);
      final selected =
          schemas.where((s) => s.id == preferred).firstOrNull ??
          schemas.where((s) => s.selected).firstOrNull ??
          schemas.firstOrNull;
      if (selected == null) throw StateError(_noDictionary);
      if (requested != null && selected.id != requested) {
        throw StateError('输入方案已切换，请重新选择词库');
      }
      setState(() {
        _schemas = schemas;
        _schema = selected.id;
      });
      if (widget.shortcut) {
        setState(() => _loading = false);
        if (widget.quickAction == null) await _loadDrafts();
        if (mounted) {
          await _edit(widget.initialCode!, focusWord: widget.initialWord);
        }
        return;
      }
      await _load(0);
      if (!mounted || package != _package || selected.id != _schema) return;
      if (initial && widget.initialCode?.isNotEmpty == true) {
        await _loadDrafts();
        if (mounted && package == _package && selected.id == _schema) {
          await _edit(widget.initialCode!, focusWord: widget.initialWord);
        }
      } else {
        unawaited(_loadDrafts());
      }
    } catch (failure) {
      if (mounted && request == _request) {
        setState(() {
          _error = errorText(failure);
          _loading = false;
        });
      }
    }
  }

  Future<void> _load(int offset) async {
    final schema = _schema;
    if (schema == null) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _error = null;
      _page = null;
      _offset = offset;
    });
    try {
      final page = await core.browseDictionary(
        package: _package,
        schema: schema,
        query: _search.text.trim(),
        exactCode: false,
        offset: offset,
        limit: _pageSize,
        table: _table,
        modifiedOnly: _modified,
        homographsOnly: _homographs,
      );
      if (mounted && request == _request) {
        setState(() {
          _page = _lastPage = page;
          _tables = page.tables;
        });
      }
    } catch (failure) {
      if (mounted && request == _request) {
        setState(() => _error = errorText(failure));
      }
    } finally {
      if (mounted && request == _request) setState(() => _loading = false);
    }
  }

  void _searchChanged() {
    if (_schema == null) return;
    _debounce?.cancel();
    ++_request;
    setState(() {
      _page = _lastPage = null;
      _loading = true;
    });
    _debounce = Timer(const Duration(milliseconds: 250), () => _load(0));
  }

  /// Enter does not wait.
  void _searchNow() {
    if (_schema == null) return;
    _debounce?.cancel();
    _load(0);
  }

  void _selectSchema(String id) {
    _debounce?.cancel();
    setState(() {
      _schema = id;
      _table = null;
      _tables = const [];
      _status = null;
    });
    _load(0);
    _loadDrafts();
  }

  Future<bool> _deploy() => _deployment = _runDeployment();

  Future<bool> _runDeployment() async {
    final selected = _schemas.where((s) => s.id == _schema).firstOrNull;
    if (selected?.selected == false &&
        !(c.isUsingLibjd && c.currentSchemaId == _schema)) {
      _set(() {
        _needsDeploy = false;
        _status = '词库已保存，在方案选单启用此子方案后部署即可生效';
      });
      return false;
    }
    final alreadySaving = _saving;
    _set(() {
      _saving = _deploying = true;
      _status = '正在部署 $_schema…';
    });
    final ok = await c.deployActivePackage(
      schemeKey: _package,
      dictionaryPackage: _package,
      dictionarySchema: _schema,
    );
    final failed = '词库已保存，部署未完成：${c.error ?? '请重试'}';
    if (!mounted) {
      if (!ok) c.showToast(failed);
      return false;
    }
    setState(() {
      _saving = alreadySaving;
      _deploying = false;
      _needsDeploy = !ok;
      _status = ok ? c.progress : failed;
    });
    return ok;
  }

  Future<List<String>> _chainWords(
    String package,
    String schema,
    String code,
  ) async {
    final words = <String>[];
    while (true) {
      final page = await core.browseDictionary(
        package: package,
        schema: schema,
        query: code,
        exactCode: true,
        offset: words.length,
        limit: 500,
        modifiedOnly: false,
        homographsOnly: false,
      );
      words.addAll(page.rows.map((r) => r.word));
      if (words.length >= page.total) return words;
      if (page.rows.isEmpty) throw StateError('词典已变化，请重新打开此编码');
    }
  }

  Future<Set<String>> _hiddenCodes(
    String package,
    String schema,
    String word,
    String input,
  ) async {
    final hidden = <String>{};
    var offset = 0;
    while (true) {
      final page = await core.browseDictionary(
        package: package,
        schema: schema,
        query: word,
        exactCode: false,
        table: 'remove.txt',
        offset: offset,
        limit: 500,
        modifiedOnly: false,
        homographsOnly: false,
      );
      hidden.addAll(
        page.rows
            .where((r) => r.word == word && r.code.startsWith(input))
            .map((r) => r.code),
      );
      offset += page.rows.length;
      if (offset >= page.total) return hidden;
      if (page.rows.isEmpty) throw StateError('词库已变化，请重新打开候选菜单。');
    }
  }

  Future<String?> _chooseCandidateCode(
    String word,
    String input,
    List<String> codes, {
    bool ask = false,
  }) {
    final completions = codes.where((code) => code.startsWith(input)).toList();
    if (completions.length == 1 && !ask) {
      return Future.value(completions.single);
    }
    final list = completions.isEmpty ? codes : completions;
    if (widget.shortcut) {
      final chosen = Completer<String?>();
      void pick([String? code]) {
        if (!chosen.isCompleted) chosen.complete(code);
      }

      setState(() {
        _shortcutEditor = EditGuard(
          dirty: false,
          onLeave: pick,
          child: EditorPane(
            window: c.quickAddWindow,
            title: '选择「$word」的词库编码',
            actions: [AppButton(AppStrings.cancel, onPress: pick)],
            child: SettingGroup(
              children: [
                for (final code in list)
                  SettingTile.action(label: code, onPress: () => pick(code)),
              ],
            ),
          ),
        );
      });
      return chosen.future.whenComplete(() {
        if (mounted) setState(() => _shortcutEditor = null);
      });
    }
    return showAppDialog<String>(
      context,
      builder: (context) => DialogPane(
        title: '选择「$word」的词库编码',
        actions: [
          AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
        ],
        child: SettingGroup(
          children: [
            for (final code in list)
              SettingTile.action(
                label: code,
                onPress: () => Navigator.pop(context, code),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _edit(String code, {String? focusWord}) async {
    final package = _package;
    final schema = _schema;
    if (_saving || schema == null || code.isEmpty) return;
    final account = _drafts.account;
    final accountRevision = _drafts.revision;
    var windowLocked = false;
    var closeAfterSave = false;
    final quick = widget.quickAction;
    Future<void> lockWindow() async {
      if (widget.shortcut && c.quickAddWindow) {
        await quickAddChannel.invokeMethod<void>('setBusy', true);
        windowLocked = true;
      }
    }

    Future<void> unlockWindow() async {
      if (!windowLocked) return;
      windowLocked = false;
      await quickAddChannel.invokeMethod<void>('setBusy', false);
    }

    Future<void> deployExistingEdit() async {
      await lockWindow();
      if (!mounted) return;
      setState(() {
        _needsDeploy = true;
        _shortcutSaved = true;
      });
      closeAfterSave = await _deploy();
    }

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (widget.insertAtCandidate &&
          (focusWord == null || focusWord.isEmpty)) {
        throw StateError('缺少插入位置，请从候选词重新打开。');
      }
      if (quick != null && (focusWord == null || focusWord.isEmpty)) {
        throw StateError('缺少候选词，请重新打开候选菜单。');
      }
      var words = await _chainWords(package, schema, code);
      if (!mounted) return;
      if (widget.shortcut && focusWord != null && !words.contains(focusWord)) {
        final codes = await core.dictionaryCandidateCodes(
          package: package,
          schema: schema,
          word: focusWord,
        );
        var ask = false;
        if (quick != null) {
          final hidden = await _hiddenCodes(package, schema, focusWord, code);
          if (!mounted) return;
          final hasLiveCompletion = codes.any(
            (candidateCode) => candidateCode.startsWith(code),
          );
          if (!hasLiveCompletion &&
              (hidden.contains(code) ||
                  (hidden.length == 1 && codes.isEmpty))) {
            if (quick == CandidateQuickAction.hide) {
              await deployExistingEdit();
            } else {
              await _finishQuickAction('「$focusWord」已在该编码下隐藏。');
            }
            return;
          }
          // A replay after hiding one completion must not hide the next match.
          ask = hidden.isNotEmpty;
        }
        if (!mounted) return;
        if (codes.isEmpty) {
          if (!widget.insertAtCandidate) {
            throw StateError('当前方案的可编辑词库中没有「$focusWord」。');
          }
        } else {
          final selected = await _chooseCandidateCode(
            focusWord,
            code,
            codes,
            ask: ask,
          );
          if (!mounted) return;
          if (selected == null) {
            await _closeShortcut();
            return;
          }
          code = selected;
          words = await _chainWords(package, schema, code);
          if (!words.contains(focusWord)) throw StateError('候选词已变化，请重新打开。');
        }
      }
      if (!mounted) return;
      final ChainEdit? edit;
      Future<void> write(ChainEdit edit) async {
        final target = edit.destination;
        if (package == 'keytao' &&
            c.isKeytaoScheme(schema) &&
            (accountRevision != _drafts.revision ||
                account?.id != c.accountUser?.id)) {
          throw StateError('账号已切换，请重新打开此编码再编辑');
        }
        await lockWindow();
        try {
          await core.editDictionary(
            package: package,
            schema: schema,
            expectedAccountId: account?.id,
            code: target?.code ?? code,
            expected: target?.expected ?? words,
            ordered: edit.words,
            recodeWord: edit.recodeWord,
            newCode: edit.newCode,
            replacementWord: edit.replacementWord,
            restore: edit.restore,
          );
        } catch (_) {
          await unlockWindow();
          rethrow;
        }
      }

      if (quick != null) {
        if (quick == CandidateQuickAction.pin && words.first == focusWord) {
          final page = await core.browseDictionary(
            package: package,
            schema: schema,
            query: code,
            exactCode: true,
            offset: 0,
            limit: 1,
            modifiedOnly: false,
            homographsOnly: false,
          );
          if (!mounted) return;
          final first = page.rows.firstOrNull;
          if (first?.word != focusWord) throw StateError('此编码的词条已变化，请重试。');
          if (first!.overridden) {
            await deployExistingEdit();
          } else {
            await _finishQuickAction('「$focusWord」已在编码 $code 的词库首位。');
          }
          return;
        }
        edit = ChainEdit([
          if (quick == CandidateQuickAction.pin) focusWord!,
          ...words.where((word) => word != focusWord),
        ]);
        await write(edit);
        if (!mounted) return;
      } else {
        // It is written while the form is open: a failure loses nothing, and
        // neither does a page that something else closes below it.
        ChainEditor form(
          void Function(ChainEdit) onSaved, [
          VoidCallback? onLeave,
        ]) => ChainEditor(
          code: code,
          words: words,
          focusWord: focusWord,
          insertAtCandidate: widget.insertAtCandidate,
          candidate: widget.shortcut,
          window: c.quickAddWindow,
          loadWords: (target) => _chainWords(package, schema, target),
          offerDraft: account != null && _keytao && _drafts.enabled,
          onSave: (edit) async {
            await write(edit);
            onSaved(edit);
          },
          onLeave: onLeave,
        );
        if (widget.shortcut) {
          final decision = Completer<ChainEdit?>();
          void decide([ChainEdit? edit]) {
            if (!decision.isCompleted) decision.complete(edit);
          }

          setState(() {
            _shortcutDecision = decision;
            _shortcutEditor = form(decide, decide);
          });
          edit = await decision.future;
          if (!mounted) return;
          setState(() {
            _shortcutDecision = null;
            _shortcutEditor = null;
          });
        } else {
          edit = await showAppDialog<ChainEdit>(
            context,
            large: true,
            fullPage: true,
            dismissible: false,
            builder: (context) => form((edit) {
              if (context.mounted) Navigator.pop(context, edit);
            }),
          );
        }
      }
      if (edit == null) {
        if (mounted && widget.shortcut) await _closeShortcut();
        return;
      }
      if (edit.destination case final target?) {
        code = target.code;
        words = target.expected;
      }
      _set(() {
        _needsDeploy = true;
        _shortcutSaved = widget.shortcut;
      });
      closeAfterSave = await _deploy();
      if (c.canContributeDictionary(package, schema)) {
        c.scheduleUserDictionarySync();
      }
      if (mounted && !widget.shortcut) await _load(0);
      if (!edit.draft ||
          !c.canContributeDictionary(package, schema) ||
          account == null ||
          c.accountUser?.id != account.id) {
        return;
      }
      final added = edit.words.where((w) => !words.contains(w)).toList();
      if (added.isNotEmpty) {
        await draftAddedWords(c, account, package, schema, [
          for (final word in added) UserWordDto(id: 0, word: word, code: code),
        ]);
      } else if (words.length == edit.words.length &&
          !edit.restore &&
          edit.recodeWord == null) {
        final outcome = jsonDecode(
          await core.draftDictionaryContribution(
            expectedAccountId: account.id,
            schema: schema,
            entriesJson: jsonEncode({'package': package, 'entries': []}),
            orderJson: jsonEncode({'code': code, 'words': edit.words}),
          ),
        ) as Map<String, dynamic>;
        if (c.accountUser?.id == account.id) {
          c.showToast(outcome['message'] as String);
        }
      }
      if (mounted && widget.shortcut && c.quickAddWindow) {
        if (c.takePendingToast() case final message?) {
          setState(() => _status = [_status, message].nonNulls.join('\n'));
          closeAfterSave = false;
        }
      } else if (mounted) {
        await _loadDrafts();
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _error = errorText(failure));
      } else {
        c.showToast(errorText(failure));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        await unlockWindow();
        if (mounted && _shortcutSaved && closeAfterSave && _error == null) {
          await _finishShortcutSave();
        }
      }
    }
  }

  Future<void> _closeShortcut() async {
    if (c.quickAddWindow) {
      await quickAddChannel.invokeMethod<void>('close', _shortcutSaved);
    } else {
      Navigator.pop(context, _shortcutSaved);
    }
  }

  Future<void> _finishQuickAction(String message) async {
    if (c.quickAddWindow) {
      setState(() {
        _saving = true;
        _status = message;
      });
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!mounted) return;
    } else {
      c.showToast(message);
    }
    await _closeShortcut();
    if (mounted && c.quickAddWindow) setState(() => _saving = false);
  }

  Future<void> _finishShortcutSave() => widget.quickAction == null
      ? _closeShortcut()
      : _finishQuickAction(
          '已${widget.quickAction!.label}「${widget.initialWord}」并部署',
        );

  Future<void> _retryShortcutDeploy() async {
    if (_saving) return;
    setState(() => _saving = true);
    var deployed = false;
    try {
      if (c.quickAddWindow) {
        await quickAddChannel.invokeMethod<void>('setBusy', true);
      }
      deployed = await _deploy();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        if (c.quickAddWindow) {
          await quickAddChannel.invokeMethod<void>('setBusy', false);
        }
        if (mounted) setState(() => _saving = false);
      }
    }
    if (mounted && deployed) await _finishShortcutSave();
  }
}
