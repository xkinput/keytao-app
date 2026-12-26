import 'dart:async';
import 'dart:convert';

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../rust/api/core.dart' as core;
import '../rust/api/types.dart';
import 'login.dart';
import 'app_icons.dart';
import 'theme.dart';
import 'user_words.dart';
import 'widgets.dart';

Future<void> openDictionaryEditor(
  BuildContext context,
  AppController controller,
) => Navigator.of(context).push<void>(
  MaterialPageRoute(builder: (_) => DictionaryEditor(controller: controller)),
);

Future<void> showShortcutWordEditor(
  BuildContext context,
  AppController controller, {
  required String package,
  required String? schema,
  required String? code,
  required String? word,
  bool insertAtCandidate = false,
  CandidateQuickAction? quickAction,
}) async {
  if (schema == null || schema.isEmpty || code == null || code.isEmpty) {
    controller.showToast('缺少输入方案或编码，请选中候选词后重新触发。');
    return;
  }
  if (await openWordActionWindow(controller, package: package, schema: schema,
      action: quickAction?.wireName ?? (insertAtCandidate ? 'insert_code_word' : 'edit_code_order'),
      word: word, code: code)) {
    return;
  }
  if (!context.mounted) return;
  final saved = await showFDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext, _, animation) {
      final mq = MediaQuery.of(dialogContext);
      final availW = (mq.size.width - mq.padding.horizontal - 32).clamp(240.0, 540.0);
      final availH = (mq.size.height - mq.padding.vertical - mq.viewInsets.bottom - 32).clamp(220.0, 480.0);
      return SafeArea(
        minimum: const EdgeInsets.all(16),
        child: FDialog(
          animation: animation,
          style: .delta(insetPadding: .value(EdgeInsets.zero)),
          semanticsLabel: quickAction == null ? '同码词条' : '${quickAction.label}候选词',
          clipBehavior: Clip.antiAlias,
          constraints: BoxConstraints(maxWidth: availW, maxHeight: availH),
          builder: (_, _) => SizedBox(
            width: availW,
            height: availH,
            child: DictionaryEditor(controller: controller, initialPackage: package,
              initialSchema: schema, initialCode: code, initialWord: word,
              insertAtCandidate: insertAtCandidate, shortcut: true, quickAction: quickAction),
          ),
        ),
      );
    },
  );
  if (saved == true) controller.didSaveInQuickAddWindow(package);
}

class DictionaryEditor extends StatefulWidget {
  const DictionaryEditor({
    super.key,
    required this.controller,
    this.initialPackage,
    this.initialSchema,
    this.initialCode,
    this.initialWord,
    this.shortcut = false,
    this.insertAtCandidate = false,
    this.quickAction,
  }) : assert(quickAction == null || (shortcut && !insertAtCandidate));
  final AppController controller;
  final String? initialPackage;
  final String? initialSchema;
  final String? initialCode;
  final String? initialWord;
  final bool shortcut;
  final bool insertAtCandidate;
  final CandidateQuickAction? quickAction;

  @override
  State<DictionaryEditor> createState() => _DictionaryEditorState();
}

class _DictionaryEditorState extends State<DictionaryEditor> {
  static const pageSize = 40;
  TextEditingValue _search = TextEditingValue.empty;
  Timer? _debounce;
  int _request = 0;
  int _offset = 0;
  String? _table;
  List<String> _tables = const [];
  bool _showSync = false;
  bool _modified = false;
  bool _homographs = false;
  late String _package;
  String? _schema;
  List<PackageSchemaDto> _schemas = [];
  core.DictionaryPageDto? _page;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  bool _needsDeploy = false;
  String? _status;
  bool _enabled = false;
  List<Map<String, dynamic>> _drafts = [];
  AccountUserDto? _account;
  int _accountRevision = 0;
  _ChainEditor? _shortcutEditor;
  Completer<_ChainEdit?>? _shortcutDecision;
  bool _shortcutSaved = false;

  AppController get c => widget.controller;
  bool get _keytao => c.canContributeDictionary(_package, _schema);

  @override
  void initState() {
    super.initState();
    _package = widget.initialPackage ?? c.activeIsolatedPackageKey ?? c.activeSchemeKey;
    _search = TextEditingValue(text: widget.initialCode ?? '');
    _account = c.accountUser;
    c.addListener(_accountChanged);
    _selectPackage(_package, initial: true);
  }

  void _accountChanged() {
    if (_account?.id == c.accountUser?.id) return;
    setState(() {
      _accountRevision++;
      _account = c.accountUser;
      _enabled = false;
      _drafts = [];
    });
    if (widget.quickAction == null) unawaited(_refreshDrafts());
  }

  @override
  void dispose() {
    final decision = _shortcutDecision;
    if (decision != null && !decision.isCompleted) decision.complete(null);
    _debounce?.cancel();
    unawaited(core.releaseUserWordsStockCache());
    c.removeListener(_accountChanged);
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
      _page = null;
      _error = null;
      _loading = true;
      _offset = 0;
      _status = null;
      _needsDeploy = false;
      if (!initial) _search = TextEditingValue.empty;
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
      if (selected == null) throw StateError('该方案没有可浏览的词典');
      if (requested != null && selected.id != requested) {
        throw StateError('输入方案已切换，请重新选择词库');
      }
      setState(() {
        _schemas = schemas;
        _schema = selected.id;
      });
      if (widget.shortcut) {
        setState(() => _loading = false);
        if (widget.quickAction == null) await _refreshDrafts();
        if (mounted) await _edit(widget.initialCode!, focusWord: widget.initialWord);
        return;
      }
      await _load(0);
      if (!mounted || package != _package || selected.id != _schema) return;
      if (initial && widget.initialCode?.isNotEmpty == true) {
        await _refreshDrafts();
        if (mounted && package == _package && selected.id == _schema) {
          await _edit(widget.initialCode!, focusWord: widget.initialWord);
        }
      } else {
        unawaited(_refreshDrafts());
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
        limit: pageSize,
        table: _table,
        modifiedOnly: _modified,
        homographsOnly: _homographs,
      );
      if (mounted && request == _request) {
        setState(() {
          _page = page;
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

  Future<void> _refreshDrafts() async {
    final account = _account;
    if (account == null || !_keytao) return;
    try {
      final enabled = await core.contributionEnabled();
      final drafts = (jsonDecode(
        await core.dictionaryContributionDrafts(),
      ) as List).cast<Map<String, dynamic>>();
      if (mounted && _account?.id == account.id) {
        setState(() {
          _enabled = enabled;
          _drafts = drafts;
        });
      }
    } catch (failure) {
      if (mounted && _account?.id == account.id) {
        setState(() => _error = errorText(failure));
      }
    }
  }

  Future<void> _setEnabled(bool value) async {
    final account = _account;
    if (account == null) return;
    setState(() => _saving = true);
    try {
      await core.setContributionEnabled(
        expectedAccountId: account.id,
        enabled: value,
      );
      await _refreshDrafts();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _deploy() async {
    final selected = _schemas.where((s) => s.id == _schema).firstOrNull;
    if (selected?.selected == false &&
        !(c.isUsingLibjd && c.currentSchemaId == _schema)) {
      setState(() {
        _needsDeploy = false;
        _status = '词库已保存，在方案选单启用此子方案后部署即可生效';
      });
      return false;
    }
    final alreadySaving = _saving;
    setState(() {
      _saving = true;
      _status = '正在部署 $_schema…';
    });
    final ok = await c.deployActivePackage(
      schemeKey: _package,
      dictionaryPackage: _package,
      dictionarySchema: _schema,
    );
    if (!mounted) return false;
    setState(() {
      _saving = alreadySaving;
      _needsDeploy = !ok;
      _status = ok ? c.progress : '词库已保存，部署未完成：${c.error ?? '请重试'}';
    });
    return ok;
  }

  Future<List<String>> _chainWords(String package, String schema, String code) async {
    final words = <String>[];
    while (true) {
      final page = await core.browseDictionary(
        package: package, schema: schema, query: code, exactCode: true,
        offset: words.length, limit: 500, modifiedOnly: false, homographsOnly: false,
      );
      words.addAll(page.rows.map((r) => r.word));
      if (words.length >= page.total) return words;
      if (page.rows.isEmpty) throw StateError('词典已变化，请重新打开此编码');
    }
  }

  Future<Set<String>> _hiddenCodes(String package, String schema, String word, String input) async {
    final hidden = <String>{};
    var offset = 0;
    while (true) {
      final page = await core.browseDictionary(
        package: package, schema: schema, query: word, exactCode: false, table: 'remove.txt',
        offset: offset, limit: 500, modifiedOnly: false, homographsOnly: false,
      );
      hidden.addAll(page.rows.where((r) => r.word == word && r.code.startsWith(input)).map((r) => r.code));
      offset += page.rows.length;
      if (offset >= page.total) return hidden;
      if (page.rows.isEmpty) throw StateError('词库已变化，请重新打开候选菜单。');
    }
  }

  Future<String?> _chooseCandidateCode(String word, String input, List<String> codes, {bool ask = false}) {
    final completions = codes.where((code) => code.startsWith(input)).toList();
    if (completions.length == 1 && !ask) return Future.value(completions.single);
    return showFDialog<String>(
      context: context,
      builder: (ctx, _, animation) => AppDialog(
        title: '选择「$word」的词库编码',
        animation: animation,
        actions: [ActionButton('取消', onPress: () => Navigator.pop(ctx))],
        child: FTileGroup(children: [
          for (final code in completions.isEmpty ? codes : completions)
            FTile(title: Text(code), onPress: () => Navigator.pop(ctx, code)),
        ]),
      ),
    );
  }

  Future<void> _edit(String code, {String? focusWord}) async {
    final package = _package;
    final schema = _schema;
    if (_saving || schema == null || code.isEmpty) return;
    final account = _account;
    final accountRevision = _accountRevision;
    var windowLocked = false;
    var closeAfterSave = false;
    final quick = widget.quickAction;
    Future<void> lockWindow() async {
      if (widget.shortcut && c.quickAddWindow) {
        await quickAddChannel.invokeMethod<void>('setBusy', true);
        windowLocked = true;
      }
    }
    Future<void> deployExistingEdit() async {
      await lockWindow();
      if (!mounted) return;
      setState(() { _needsDeploy = true; _shortcutSaved = true; });
      closeAfterSave = await _deploy();
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (widget.insertAtCandidate && (focusWord == null || focusWord.isEmpty)) {
        throw StateError('缺少插入位置，请从候选词重新打开。');
      }
      if (quick != null && (focusWord == null || focusWord.isEmpty)) {
        throw StateError('缺少候选词，请重新打开候选菜单。');
      }
      var words = await _chainWords(package, schema, code);
      if (!mounted) return;
      if (widget.shortcut && focusWord != null && !words.contains(focusWord)) {
        final codes = await core.dictionaryCandidateCodes(package: package, schema: schema, word: focusWord);
        var ask = false;
        if (quick != null) {
          final hidden = await _hiddenCodes(package, schema, focusWord, code);
          if (!mounted) return;
          final hasLiveCompletion = codes.any((candidateCode) => candidateCode.startsWith(code));
          if (!hasLiveCompletion && (hidden.contains(code) || (hidden.length == 1 && codes.isEmpty))) {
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
          if (!widget.insertAtCandidate) throw StateError('当前方案的可编辑词库中没有「$focusWord」。');
        } else {
          final selected = await _chooseCandidateCode(focusWord, code, codes, ask: ask);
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
      final _ChainEdit? edit;
      if (quick != null) {
        if (quick == CandidateQuickAction.pin && words.first == focusWord) {
          final page = await core.browseDictionary(
            package: package, schema: schema, query: code, exactCode: true,
            offset: 0, limit: 1, modifiedOnly: false, homographsOnly: false,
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
        edit = _ChainEdit([
          if (quick == CandidateQuickAction.pin) focusWord!,
          ...words.where((word) => word != focusWord),
        ]);
      } else {
        final decision = widget.shortcut ? Completer<_ChainEdit?>() : null;
        final form = _ChainEditor(
          code: code, words: words, focusWord: focusWord,
          insertAtCandidate: widget.insertAtCandidate,
          loadWords: (target) => _chainWords(package, schema, target),
          offerDraft: account != null && _keytao && _enabled,
          onDone: decision == null ? null : (result) {
            if (!decision.isCompleted) decision.complete(result);
          },
        );
        if (decision != null) {
          setState(() {
            _shortcutDecision = decision;
            _shortcutEditor = form;
          });
          edit = await decision.future;
          if (!mounted) return;
          setState(() {
            _shortcutDecision = null;
            _shortcutEditor = null;
          });
        } else {
          edit = await Navigator.push<_ChainEdit>(context, MaterialPageRoute(builder: (_) => form));
        }
      }
      if (!mounted) return;
      if (edit == null) {
        if (widget.shortcut) await _closeShortcut();
        return;
      }
      if (edit.destination case final target?) {
        code = target.code;
        words = target.expected;
      }
      if (package == 'keytao' && c.isKeytaoScheme(schema) &&
          (accountRevision != _accountRevision || account?.id != c.accountUser?.id)) {
        throw StateError('账号已切换，请重新打开此编码再编辑');
      }
      await lockWindow();
      await core.editDictionary(
        package: package,
        schema: schema,
        expectedAccountId: account?.id,
        code: code,
        expected: words,
        ordered: edit.words,
        recodeWord: edit.recodeWord,
        newCode: edit.newCode,
        replacementWord: edit.replacementWord,
        restore: edit.restore,
      );
      if (!mounted) return;
      setState(() {
        _needsDeploy = true;
        _shortcutSaved = widget.shortcut;
      });
      closeAfterSave = await _deploy();
      if (!mounted) return;
      if (_keytao) c.scheduleUserDictionarySync();
      if (!widget.shortcut) await _load(0);
      if (!mounted ||
          !edit.draft ||
          !c.canContributeDictionary(package, schema) ||
          account == null ||
          _account?.id != account.id) {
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
        if (mounted && _account?.id == account.id) {
          c.showToast(outcome['message'] as String);
        }
      }
      if (mounted && widget.shortcut && c.quickAddWindow) {
        if (c.takePendingToast() case final message?) {
          setState(() => _status = [_status, message].nonNulls.join('\n'));
          closeAfterSave = false;
        }
      } else if (mounted) {
        await _refreshDrafts();
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        if (windowLocked) {
          await quickAddChannel.invokeMethod<void>('setBusy', false);
        }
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
      setState(() { _saving = true; _status = message; });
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
      : _finishQuickAction('已${widget.quickAction!.label}「${widget.initialWord}」并部署');

  Future<void> _retryShortcutDeploy() async {
    if (_saving) return;
    setState(() => _saving = true);
    var deployed = false;
    try {
      if (c.quickAddWindow) await quickAddChannel.invokeMethod<void>('setBusy', true);
      deployed = await _deploy();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        if (c.quickAddWindow) await quickAddChannel.invokeMethod<void>('setBusy', false);
        if (mounted) setState(() => _saving = false);
      }
    }
    if (mounted && deployed) await _finishShortcutSave();
  }

  Future<void> _review(Map<String, dynamic> draft) async {
    setState(() => _saving = true);
    try {
      if (await reviewDictionaryDraft(context, draft) && mounted) {
        c.showToast('已提交审核');
      }
      if (mounted) await _refreshDrafts();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _selector({
    required Map<String, String> choices,
    required String label,
    required String? value,
    required ValueChanged<String> onChange,
    bool showLabel = true,
  }) => Semantics(
    label: showLabel ? null : label,
    child: FSelect<String>.rich(
      label: showLabel ? Text(label) : null,
      hint: label,
      enabled: !_saving && choices.isNotEmpty,
      control: FSelectControl.lifted(
        value: value,
        onChange: (id) {
          if (id != null) onChange(id);
        },
      ),
      format: (id) => choices[id] ?? id,
      children: [
        for (final entry in choices.entries)
          FSelectItem(title: Text(entry.value), value: entry.key),
      ],
    ),
  );

  Widget _scope(bool wide) {
    final packages = {
      _package,
      for (final p in c.isolatedPackages) p.packageKey,
      for (final p in c.installedPackages) p.schemeKey,
    };
    final selectors = Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      spacing: 12,
      children: [
        Expanded(
          child: _selector(
            choices: {for (final p in packages) p: c.packageDisplayName(p)},
            label: '方案包',
            value: _package,
            onChange: _selectPackage,
          ),
        ),
        Expanded(
          child: _selector(
            choices: {
              for (final s in _schemas) s.id: s.name.isEmpty ? s.id : s.name,
            },
            label: '输入方案',
            value: _schema,
            onChange: (id) {
              _debounce?.cancel();
              setState(() {
                _schema = id;
                _table = null;
                _tables = const [];
                _status = null;
              });
              _load(0);
              _refreshDrafts();
            },
          ),
        ),
      ],
    );
    final account = !_keytao
        ? null
        : _account == null
        ? ActionButton(
            '登录或注册',
            icon: AppIcons.login,
            tooltip: '同步个人词库、创建公共草稿',
            onPress: _saving ? null : () => showAccountDialog(context, c),
          )
        : Semantics(
            expanded: _showSync,
            child: ActionButton(
              _drafts.isEmpty ? '同步与草稿' : '同步与草稿 (${_drafts.length})',
              icon: _showSync ? AppIcons.chevronUp : AppIcons.cloud,
              onPress: () => setState(() => _showSync = !_showSync),
            ),
          );
    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 510),
                child: selectors,
              ),
            ),
          ),
          if (account != null) ...[const SizedBox(width: 16), account],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [selectors, ?account],
    );
  }

  Widget _syncSettings() => ListenableBuilder(
    listenable: c,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        FSwitch(
          label: const Text('自动创建公共词库草稿'),
          description: const Text('符合规则的新词和同码调序会传到加词平台，确认后提交审核。'),
          value: _enabled,
          enabled: !_saving,
          onChange: _setEnabled,
        ),
        ActionRow(
          children: [
            ActionButton(
              c.syncingDictionary ? '正在同步个人词库…' : '同步个人词库',
              icon: AppIcons.refresh,
              onPress: _saving || c.busy || c.syncingDictionary
                  ? null
                  : () async {
                      await c.syncUserDictionary();
                      if (mounted) await _load(0);
                    },
            ),
            if (c.pendingDictionarySync != null)
              ActionButton(
                '查看待确认的删除',
                onPress: () => openUserWords(context, c, schemeKey: 'keytao'),
              ),
          ],
        ),
        if (c.accountError case final error?)
          ErrorMessage(error)
        else if (c.accountMessage case final message?)
          Text(
            message,
            style: context.theme.typography.body.sm.copyWith(
              color: AppPalette.of(context).muted,
            ),
          ),
        if (_drafts.isNotEmpty)
          FTileGroup(children: [
            for (final draft in _drafts)
              FTile(
                title: Text('审核草稿 · ${(draft['items'] as List).length} 条'),
                subtitle: Text((draft['items'] as List)
                    .map((item) => item['word']).take(6).join('、')),
                suffix: const Icon(AppIcons.chevronRight, size: 16),
                enabled: !_saving,
                onPress: _saving ? null : () => _review(draft),
              ),
          ]),
      ],
    ),
  );

  Widget _filter(String label, bool value, ValueChanged<bool> change) =>
      Semantics(
        toggled: value,
        child: ActionButton(
          label,
          compact: true,
          primary: value,
          icon: value ? AppIcons.check : null,
          onPress: _saving || _schema == null
              ? null
              : () {
                  setState(() => change(!value));
                  _load(0);
                },
        ),
      );

  Widget _tools(bool wide) {
    final search = FTextField(
      hint: '搜索词语或编码',
      enabled: !_saving && _schema != null,
      prefixBuilder: (_, _, _) => Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Icon(
          AppIcons.search,
          size: 16,
          color: AppPalette.of(context).muted,
        ),
      ),
      control: FTextFieldControl.lifted(
        value: _search,
        onChange: (value) {
          final changed = _search.text != value.text;
          setState(() => _search = value);
          if (!changed) return;
          _debounce?.cancel();
          ++_request;
          setState(() {
            _page = null;
            _loading = true;
          });
          _debounce = Timer(const Duration(milliseconds: 250), () => _load(0));
        },
      ),
      onSubmit: (_) {
        _debounce?.cancel();
        _load(0);
      },
    );
    final tables = _selector(
      label: '来源词表',
      showLabel: false,
      choices: {'': '全部词表', for (final t in _tables) t: t},
      value: _tables.contains(_table) ? _table : '',
      onChange: (t) {
        setState(() => _table = t.isEmpty ? null : t);
        _load(0);
      },
    );
    final filters = [
      _filter('仅重码', _homographs, (v) => _homographs = v),
      _filter('仅已修改', _modified, (v) => _modified = v),
    ];
    if (wide) {
      return Row(
        spacing: 8,
        children: [
          Expanded(flex: 3, child: search),
          Expanded(flex: 2, child: tables),
          ...filters,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        search,
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(width: 145, child: tables),
            ...filters,
          ],
        ),
      ],
    );
  }

  Widget _results(bool wide) {
    final palette = AppPalette.of(context);
    final page = _page;
    final side = wide ? 20.0 : 12.0;
    return Material(
      color: palette.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(side, 12, side, 12),
            child: Column(
              spacing: 10,
              children: [
                Row(
                  spacing: 10,
                  children: [
                    Text(
                      '词条',
                      style: context.theme.typography.body.lg.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (page != null)
                      Text(
                        '共 ${page.total} 条',
                        style: context.theme.typography.body.sm.copyWith(
                          color: palette.muted,
                        ),
                      ),
                    const Spacer(),
                    if (_search.text.trim().isNotEmpty)
                      ActionButton(
                        '编辑此编码',
                        compact: true,
                        onPress: _saving || _schema == null
                            ? null
                            : () => _edit(_search.text.trim()),
                      ),
                  ],
                ),
                _tools(wide),
              ],
            ),
          ),
          if (_loading || _saving) const FProgress(),
          LayoutBuilder(
            builder: (context, area) {
              final detailed = area.maxWidth >= 560;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _DictionaryLine(detailed: detailed),
                  if (page != null)
                    for (final row in page.rows)
                      _DictionaryLine(
                        detailed: detailed,
                        row: row,
                        onPress: _saving
                            ? null
                            : () => _edit(row.code, focusWord: row.word),
                      ),
                ],
              );
            },
          ),
          if (page != null && page.rows.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text('没有匹配的词条', style: TextStyle(color: palette.muted)),
              ),
            ),
          if (page != null && page.total > 0)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: side, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${_offset + 1}–${_offset + page.rows.length} / ${page.total}',
                      style: context.theme.typography.body.sm.copyWith(
                        color: palette.muted,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '上一页',
                    color: palette.ink,
                    disabledColor: palette.unselected,
                    icon: const Icon(AppIcons.chevronLeft, size: 18),
                    onPressed: _saving || _offset == 0
                        ? null
                        : () => _load(_offset - pageSize),
                  ),
                  IconButton(
                    tooltip: '下一页',
                    color: palette.ink,
                    disabledColor: palette.unselected,
                    icon: const Icon(AppIcons.chevronRight, size: 18),
                    onPressed: _saving || _offset + pageSize >= page.total
                        ? null
                        : () => _load(_offset + pageSize),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.shortcut) {
      if (_shortcutEditor case final form?) return form;
      final working = _loading || _saving;
      return PopScope(
        canPop: !working,
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 12,
                  children: [
                    Text(widget.quickAction == null ? '同码词条 · ${widget.initialCode}'
                        : '${widget.quickAction!.label}「${widget.initialWord}」',
                      style: context.theme.typography.display.lg),
                    if (working) const FProgress(),
                    if (_error case final error?) ErrorMessage(error),
                    if (_status case final status?)
                      Semantics(liveRegion: true,
                        child: Text(status, style: context.theme.typography.body.sm)),
                    if (!working)
                      ActionRow(children: [
                        ActionButton('关闭', onPress: _closeShortcut),
                        if (_needsDeploy)
                          ActionButton('重试部署', primary: true, onPress: _retryShortcutDeploy),
                        if (!_shortcutSaved && _schema != null)
                          ActionButton('重新加载', primary: true, onPress: () =>
                              _edit(widget.initialCode!, focusWord: widget.initialWord)),
                      ]),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    final palette = AppPalette.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= 720;
    final inset = wide ? 28.0 : 14.0;
    final deploy = _needsDeploy ? '重试部署' : '重新部署词库';
    Future<void> redeploy() async {
      await _deploy();
      if (mounted) await _load(0);
    }

    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        backgroundColor: palette.ground,
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1080),
              child: Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      inset,
                      wide ? 16 : 8,
                      inset,
                      8,
                    ),
                    child: Row(
                      spacing: 8,
                      children: [
                        IconButton(
                          tooltip: '返回',
                          color: palette.ink,
                          icon: const Icon(AppIcons.arrowLeft),
                          onPressed: _saving
                              ? null
                              : () => Navigator.maybePop(context),
                        ),
                        Expanded(
                          child: Text(
                            'Rime 词库',
                            style: context.theme.typography.display.xl2
                                .copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        if (!c.isMobile)
                          IconButton(
                            tooltip: '打开方案词典目录',
                            color: palette.ink,
                            icon: const Icon(AppIcons.folderOpen, size: 19),
                            onPressed: () => c.openSchemeDirectory(_package),
                          ),
                        if (width < 420)
                          IconButton(
                            tooltip: deploy,
                            color: palette.ink,
                            icon: const Icon(AppIcons.refresh, size: 19),
                            onPressed: _saving || _schema == null
                                ? null
                                : redeploy,
                          )
                        else
                          ActionButton(
                            deploy,
                            compact: !wide,
                            primary: _needsDeploy,
                            icon: AppIcons.refresh,
                            onPress: _saving || _schema == null
                                ? null
                                : redeploy,
                          ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      padding: EdgeInsets.fromLTRB(inset, 8, inset, 24),
                      children: [
                        _scope(wide),
                        if (_keytao && _account != null && _showSync)
                          Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: _syncSettings(),
                          ),
                        SizedBox(height: wide ? 20 : 12),
                        if (_status case final status?)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              status,
                              style: context.theme.typography.body.sm,
                            ),
                          ),
                        if (_error case final error?) ErrorMessage(error),
                        _results(wide),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DictionaryLine extends StatelessWidget {
  const _DictionaryLine({required this.detailed, this.row, this.onPress});

  final bool detailed;
  final core.DictionaryRowDto? row;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final type = context.theme.typography.body;
    final entry = row;
    final heading = entry == null;
    final muted = type.sm.copyWith(color: palette.muted);
    final codeStyle = muted.copyWith(
      fontFamily: 'monospace',
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final cells = Row(
      spacing: detailed ? 16 : 8,
      children: [
        Expanded(
          flex: 4,
          child: Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                entry?.word ?? '词语',
                style: heading
                    ? muted
                    : type.md.copyWith(fontWeight: FontWeight.w600),
              ),
              if (entry?.overridden == true) const AppBadge('已修改'),
            ],
          ),
        ),
        Expanded(
          flex: detailed ? 2 : 3,
          child: Text(
            entry?.code ?? '编码',
            style: heading ? muted : codeStyle.copyWith(color: palette.ink),
          ),
        ),
        if (detailed) ...[
          Expanded(flex: 3, child: Text(entry?.table ?? '来源词表', style: muted)),
          SizedBox(
            width: 62,
            child: Text(
              entry == null
                  ? '权重'
                  : entry.weight.isEmpty
                  ? '—'
                  : entry.weight,
              textAlign: TextAlign.end,
              style: heading ? muted : codeStyle,
            ),
          ),
        ],
        SizedBox(
          width: 14,
          child: heading
              ? null
              : Icon(AppIcons.chevronRight, size: 14, color: palette.muted),
        ),
      ],
    );
    final line = Container(
      padding: EdgeInsets.symmetric(
        horizontal: detailed ? 20 : 12,
        vertical: heading ? 8 : 10,
      ),
      constraints: BoxConstraints(minHeight: heading ? 32 : 44),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: heading ? palette.controlSurface : null,
        border: Border(bottom: BorderSide(color: palette.hairline)),
      ),
      child: detailed || entry == null
          ? cells
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                cells,
                Text(
                  [
                    entry.table,
                    if (entry.weight.isNotEmpty) '权重 ${entry.weight}',
                  ].join(' · '),
                  style: type.xs.copyWith(color: palette.muted),
                ),
              ],
            ),
    );
    return heading ? line : InkWell(onTap: onPress, child: line);
  }
}

class _ChainEdit {
  const _ChainEdit(
    this.words, {
    this.recodeWord,
    this.newCode,
    this.replacementWord,
    this.destination,
    this.restore = false,
    this.draft = false,
  });
  final List<String> words;
  final String? recodeWord, newCode, replacementWord;
  final ({String code, List<String> expected})? destination;
  final bool restore, draft;
}

class _ChainEditor extends StatefulWidget {
  const _ChainEditor({
    required this.code,
    required this.words,
    required this.offerDraft,
    required this.insertAtCandidate,
    required this.loadWords,
    this.focusWord,
    this.onDone,
  });
  final String code;
  final List<String> words;
  final String? focusWord;
  final bool offerDraft;
  final bool insertAtCandidate;
  final Future<List<String>> Function(String) loadWords;
  final ValueChanged<_ChainEdit?>? onDone;
  @override
  State<_ChainEditor> createState() => _ChainEditorState();
}

class _ChainEditorState extends State<_ChainEditor> {
  late final _words = [...widget.words];
  late bool _draft = widget.offerDraft;
  String? _recodeWord, _newCode;
  late String _entryWord = widget.insertAtCandidate ? '' : widget.focusWord ?? '';
  late String _targetCode = widget.code;
  late List<String>? _targetWords = widget.words;
  late int _insertPosition = _defaultPosition;
  String? _targetError;
  Timer? _codeLookup;
  int _lookupId = 0;

  int get _defaultPosition => _anchor < 0 ? widget.words.length : _anchor + 1;

  @override
  void dispose() {
    _codeLookup?.cancel();
    super.dispose();
  }

  void _changeTargetCode(String code) {
    if (_targetCode == code) return;
    _codeLookup?.cancel();
    final request = ++_lookupId;
    setState(() {
      _targetCode = code;
      _targetError = code.trim().isEmpty || code != code.trim() || RegExp(r'[\x00-\x1f\x7f]').hasMatch(code)
          ? '请输入有效编码' : null;
      _targetWords = code == widget.code ? widget.words : null;
      _insertPosition = code == widget.code ? _defaultPosition : 0;
    });
    if (_targetError != null || code == widget.code) return;
    _codeLookup = Timer(const Duration(milliseconds: 150), () async {
      try {
        final words = await widget.loadWords(code);
        if (!mounted || request != _lookupId) return;
        setState(() {
          _targetWords = words;
          _insertPosition = words.length;
        });
      } catch (failure) {
        if (mounted && request == _lookupId) setState(() => _targetError = errorText(failure));
      }
    });
  }

  int get _anchor => widget.onDone != null && widget.focusWord != null
      ? _words.indexOf(widget.focusWord!) : -1;

  String? get _entryError {
    final word = _entryWord.trim();
    if (word.startsWith('#') || RegExp(r'[\x00-\x1f\x7f]').hasMatch(word)) return '词语含有无效字符';
    final words = widget.insertAtCandidate ? _targetWords : _words;
    if (words?.contains(word) == true && (widget.insertAtCandidate || word != widget.focusWord)) {
      return '这个词已在候选列表中';
    }
    return null;
  }

  void _save() {
    if (widget.insertAtCandidate) {
      final target = _targetWords;
      final word = _entryWord.trim();
      if (target == null || word.isEmpty || _entryError != null) return;
      final ordered = [...target]..insert(_insertPosition, word);
      _finish(_ChainEdit(ordered, destination: (code: _targetCode, expected: target), draft: _draft));
      return;
    }
    final words = [..._words];
    final index = _anchor;
    String? replacement;
    if (index >= 0) {
      final word = _entryWord.trim();
      if (word.isEmpty || _entryError != null) return;
      if (_recodeWord == widget.focusWord) {
        if (word != widget.focusWord) replacement = word;
      } else {
        words[index] = word;
      }
    }
    _finish(_ChainEdit(words, recodeWord: _recodeWord, newCode: _newCode,
        replacementWord: replacement, draft: _draft && _recodeWord == null));
  }

  Widget _candidateFields(int index) {
    final word = widget.focusWord!;
    final inserting = widget.insertAtCandidate;
    String positionLabel(List<String> words, int slot) {
      if (words.isEmpty) return '第 1 位';
      if (slot == 0 || (_targetCode == widget.code && slot == index)) {
        return '第 ${slot + 1} 位 · 在「${words[slot]}」之前';
      }
      return '第 ${slot + 1} 位 · 在「${words[slot - 1]}」之后';
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8, children: [
        if (inserting) ...[
          if (index < 0 && _targetCode == widget.code)
            Text('「$word」没有固定词条，可在此编码下插入新词。', style: context.theme.typography.body.sm),
          FTextField(
            key: const ValueKey('insertion-code'),
            label: const Text('目标编码'),
            autocorrect: false, enableSuggestions: false,
            control: FTextFieldControl.managed(initial: TextEditingValue(text: widget.code),
              onChange: (value) => _changeTargetCode(value.text)),
            error: _targetError == null ? null : Text(_targetError!),
          ),
          if (_targetWords case final words?)
            FSelect<int>(
              label: const Text('插入位置'),
              items: {for (var i = 0; i <= words.length; i++) positionLabel(words, i): i},
              control: FSelectControl.lifted(value: _insertPosition,
                onChange: (value) { if (value != null) setState(() => _insertPosition = value); }),
            )
          else if (_targetError == null) const LinearProgressIndicator(),
        ],
        FTextField(
          key: const ValueKey('candidate-word'),
          label: Text(inserting ? '要插入的词语' : '修改词语 · 第 ${index + 1} 位'),
          autofocus: inserting,
          control: FTextFieldControl.managed(
            initial: TextEditingValue(text: inserting ? '' : word),
            onChange: (value) => setState(() => _entryWord = value.text),
          ),
          error: _entryError == null ? null : Text(_entryError!),
        ),
        if (!inserting)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: ActionButton('改码 · ${_recodeWord == word ? _newCode : widget.code}',
              compact: true, icon: AppIcons.pencil, onPress: () => _input(recodeWord: word)),
          ),
      ]),
    );
  }
  void _finish(_ChainEdit? edit) {
    if (widget.onDone case final done?) {
      done(edit);
    } else {
      Navigator.pop(context, edit);
    }
  }
  void _move(int from, int to) =>
      setState(() => _words.insert(to, _words.removeAt(from)));

  Future<void> _input({String? recodeWord}) async {
    var input = TextEditingValue.empty;
    String? inputError(String text) {
      if (recodeWord == null && _words.contains(text)) return '这个词已在候选列表中';
      if (recodeWord != null && (text == widget.code || (recodeWord == _recodeWord && text == _newCode))) {
        return '请输入不同的编码';
      }
      return null;
    }
    final value = await showFDialog<String>(
      context: context,
      builder: (ctx, _, animation) => StatefulBuilder(
        builder: (ctx, update) {
          final text = input.text.trim();
          final error = inputError(text);
          void submit(String raw) {
            final value = raw.trim();
            if (value.isNotEmpty && inputError(value) == null) Navigator.pop(ctx, value);
          }
          return AppDialog(
            animation: animation,
            title: recodeWord == null ? '添加词条' : '修改编码',
            constraints: const BoxConstraints(maxWidth: 420),
            actions: [
              ActionButton('取消', onPress: () => Navigator.pop(ctx)),
              ActionButton('确定', primary: true, onPress: text.isNotEmpty && error == null ? () => submit(input.text) : null),
            ],
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Text(
                  recodeWord == null ? '添加到编码 ${widget.code}' : '$recodeWord · 当前编码 ${widget.code}',
                  style: ctx.theme.typography.body.sm.copyWith(color: AppPalette.of(ctx).muted),
                ),
                FTextField(
                  autofocus: true,
                  label: Text(recodeWord == null ? '词语' : '新编码'),
                  autocorrect: recodeWord == null,
                  enableSuggestions: recodeWord == null,
                  textInputAction: TextInputAction.done,
                  error: error == null ? null : Text(error),
                  control: FTextFieldControl.lifted(
                    value: input,
                    onChange: (v) => update(() => input = v),
                  ),
                  onSubmit: submit,
                ),
              ],
            ),
          );
        },
      ),
    );
    if (!mounted || value == null) return;
    setState(() {
      if (recodeWord == null) {
        _words.add(value);
      } else {
        _recodeWord = recodeWord;
        _newCode = value;
      }
    });
  }

  Future<void> _restore() async {
    final confirmed = await showFDialog<bool>(
      context: context,
      builder: (ctx, _, animation) => AppDialog(
        animation: animation,
        title: '还原 ${widget.code} 的词典顺序？',
        constraints: const BoxConstraints(maxWidth: 420),
        actions: [
          ActionButton('取消', onPress: () => Navigator.pop(ctx)),
          ActionButton('还原', icon: AppIcons.arrowBackUp, onPress: () => Navigator.pop(ctx, true)),
        ],
        child: const Text('将移除这个编码的本地新增、隐藏和排序覆盖。'),
      ),
    );
    if (confirmed == true && mounted) _finish(_ChainEdit(widget.words, restore: true));
  }

  Widget _wordMenu(int index, String word) => FPopoverMenu(
    menuAnchor: Alignment.topRight,
    childAnchor: Alignment.bottomRight,
    menuBuilder: (_, popover, _) => [
      FItemGroup(children: [
        if (index != 0)
          FItem(
            prefix: const Icon(AppIcons.arrowBarToUp),
            title: const Text('置顶'),
            onPress: () {
              popover.hide();
              _move(index, 0);
            },
          ),
        if (widget.words.contains(word))
          FItem(
            prefix: const Icon(AppIcons.pencil),
            title: const Text('修改编码'),
            onPress: () {
              popover.hide();
              _input(recodeWord: word);
            },
          ),
        if (!widget.insertAtCandidate || widget.focusWord != word)
        FItem(
          prefix: const Icon(AppIcons.eyeOff),
          title: const Text('隐藏此词'),
          onPress: () {
            popover.hide();
            setState(() {
              _words.removeAt(index);
              if (_recodeWord == word) {
                _recodeWord = null;
                _newCode = null;
              }
            });
          },
        ),
      ]),
    ],
    builder: (_, popover, _) => IconButton(
      tooltip: '编辑 $word',
      color: AppPalette.of(context).ink,
      icon: const Icon(AppIcons.dots, size: 18),
      onPressed: popover.toggle,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final type = context.theme.typography;
    final accent = ChromeAccent.of(context);
    final standalone = widget.onDone != null;
    final anchor = _anchor;
    final wordReady = _entryWord.trim().isNotEmpty && _entryError == null;
    final entryReady = widget.insertAtCandidate ? _targetWords != null && wordReady : anchor < 0 || wordReady;
    final displayedWords = widget.insertAtCandidate ? (_targetWords ?? const <String>[]) : _words;
    final changed = widget.insertAtCandidate || (anchor >= 0 && _entryWord.trim() != widget.focusWord) ||
        _recodeWord != null || jsonEncode(_words) != jsonEncode(widget.words);
    return Scaffold(
      backgroundColor: palette.ground,
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    spacing: 8,
                    children: [
                      IconButton(
                        tooltip: standalone ? '关闭' : '返回',
                        color: palette.ink,
                        icon: Icon(standalone ? AppIcons.x : AppIcons.arrowLeft),
                        onPressed: () => _finish(null),
                      ),
                      Expanded(
                        child: Text.rich(
                          TextSpan(text: '同码词条 · ', children: [
                            TextSpan(
                              text: widget.insertAtCandidate ? _targetCode : widget.code,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontFamilyFallback: appFontFallback(context),
                                color: accent,
                              ),
                            ),
                          ]),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: type.display.lg.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      ActionButton(
                        '保存并部署',
                        primary: true,
                        compact: true,
                        onPress: changed && entryReady ? _save : null,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: ReorderableListView.builder(
                      buildDefaultDragHandles: false,
                      itemCount: displayedWords.length,
                      onReorderItem: _move,
                      header: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (widget.insertAtCandidate || anchor >= 0) _candidateFields(anchor),
                          if (!widget.insertAtCandidate) Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            children: [
                              ActionButton('添加词条', icon: AppIcons.plus, onPress: _input),
                              ActionButton('还原此编码', icon: AppIcons.arrowBackUp, onPress: _restore),
                            ],
                          ),
                          if (widget.offerDraft)
                            Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: FCheckbox(
                                label: const Text('纳入公共词库草稿'),
                                description: _recodeWord == null ? null : const Text('改码操作不生成公共草稿。'),
                                enabled: _recodeWord == null,
                                value: _draft && _recodeWord == null,
                                onChange: (v) => setState(() => _draft = v),
                              ),
                            ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(0, 20, 0, 8),
                            child: Text(
                              '候选顺序 · ${displayedWords.length}',
                              style: type.body.sm.copyWith(color: palette.muted, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                      footer: displayedWords.isEmpty && (!widget.insertAtCandidate || _targetWords != null) ? Padding(
                        padding: const EdgeInsets.all(20),
                        child: Center(child: Text('暂无候选词', style: type.body.sm.copyWith(color: palette.muted))),
                      ) : null,
                      itemBuilder: (_, index) {
                        final word = displayedWords[index];
                        final selected = word == widget.focusWord && (!widget.insertAtCandidate || _targetCode == widget.code);
                        final rank = Text(
                          '${index + 1}',
                          style: type.body.sm.copyWith(
                            color: selected ? accent : palette.muted,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        );
                        return Semantics(
                          key: ValueKey(word),
                          selected: selected,
                          child: Container(
                            constraints: const BoxConstraints(minHeight: 54),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            decoration: BoxDecoration(
                              color: selected ? Color.alphaBlend(accent.withValues(alpha: .09), palette.surface) : palette.surface,
                              borderRadius: BorderRadius.vertical(
                                top: Radius.circular(index == 0 ? 12 : 0),
                                bottom: Radius.circular(index == displayedWords.length - 1 ? 12 : 0),
                              ),
                              border: Border(
                                top: index == 0 ? BorderSide(color: palette.hairline) : BorderSide.none,
                                left: BorderSide(color: palette.hairline),
                                right: BorderSide(color: palette.hairline),
                                bottom: BorderSide(color: palette.hairline),
                              ),
                            ),
                            child: Row(
                              children: [
                                if (!widget.insertAtCandidate && _words.length > 1)
                                  ReorderableDragStartListener(
                                    index: index,
                                    child: SizedBox.square(
                                      dimension: 40,
                                      child: Icon(AppIcons.gripVertical, size: 16, color: palette.muted, semanticLabel: '拖动排序'),
                                    ),
                                  ),
                                SizedBox(width: 32, child: Center(child: rank)),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 10),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(word, style: type.body.md.copyWith(color: palette.ink, fontWeight: FontWeight.w600)),
                                        if (_recodeWord == word)
                                          Text('新编码 $_newCode', style: type.body.sm.copyWith(color: accent)),
                                      ],
                                    ),
                                  ),
                                ),
                                if (selected) Icon(AppIcons.check, size: 16, color: accent, semanticLabel: '当前候选'),
                                if (!widget.insertAtCandidate) _wordMenu(index, word),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
