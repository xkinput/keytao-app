import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'library_widgets.dart';
import 'submission.dart';
import 'word_window.dart';

/// Adds or changes a word. False: the word was changed elsewhere meanwhile.
Future<bool?> showWordEditor(
  BuildContext context,
  AppController controller, {
  required String schemeKey,
  UserWordDto? entry,
  required Future<UserWordComparisonDto> Function(String word, String code)
  lookup,
}) => showAppDialog<bool>(
  context,
  dismissible: false,
  builder: (_) => WordEditor(
    controller: controller,
    schemeKey: schemeKey,
    entry: entry,
    lookup: lookup,
    onChanged: () => controller.markUserWordsChanged(schemeKey),
  ),
);

class WordEditor extends StatefulWidget {
  const WordEditor({
    super.key,
    required this.controller,
    required this.schemeKey,
    required this.lookup,
    required this.onChanged,
    this.entry,
    this.quickAdd = false,
    this.standalone = false,
    this.sourcePackage,
    this.schemaId,
    this.initialWord,
    this.initialCode,
  });
  final AppController controller;
  final String schemeKey;
  final Future<UserWordComparisonDto> Function(String word, String code) lookup;
  final VoidCallback onChanged;
  final UserWordDto? entry;
  final bool quickAdd;
  final bool standalone;
  final String? sourcePackage;
  String get packageKey =>
      sourcePackage ?? controller.userDictionaryPackage(schemeKey);
  final String? schemaId;
  final String? initialWord;
  final String? initialCode;

  @override
  State<WordEditor> createState() => _WordEditorState();
}

typedef _SavedWords = ({
  List<UserWordDto> entries,
  String summary,
  AccountUserDto? account,
  bool explicitConsent,
});

const _suggestDebounceDuration = Duration(milliseconds: 400);
const _maxSuggestWordChars = 32;
const _officialKeytaoSchemas = {
  'keytao',
  'keytao-dz',
  'keytao-bj',
  'keytao-yjl',
};

/// Package must be official `keytao` or `builtin/keytao` and schema one of the
/// four official KeyTao 6 schemas. Unknown package or non-official schema -> false.
bool isKeytaoSuggestPackage(String? packageKey, String? schemaId) {
  final pkg = packageKey?.trim().toLowerCase() ?? '';
  if (pkg != 'keytao' && pkg != 'builtin/keytao') return false;
  final schema = schemaId?.trim().toLowerCase() ?? '';
  return _officialKeytaoSchemas.contains(schema);
}

bool _isHanCodePoint(int cp) =>
    cp == 0x3007 ||
    (cp >= 0x3400 && cp <= 0x4DBF) ||
    (cp >= 0x4E00 && cp <= 0x9FFF) ||
    (cp >= 0xF900 && cp <= 0xFAFF) ||
    (cp >= 0x20000 && cp <= 0x2A6DF) ||
    (cp >= 0x2A700 && cp <= 0x2B73F) ||
    (cp >= 0x2B740 && cp <= 0x2B81F) ||
    (cp >= 0x2B820 && cp <= 0x2CEAF) ||
    (cp >= 0x2CEB0 && cp <= 0x2EBEF) ||
    (cp >= 0x2EBF0 && cp <= 0x2EE5F) ||
    (cp >= 0x2F800 && cp <= 0x2FA1F) ||
    (cp >= 0x30000 && cp <= 0x3134F) ||
    (cp >= 0x31350 && cp <= 0x323AF);

String? normalizeSuggestWord(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  var count = 0;
  var hasHan = false;
  for (final cp in trimmed.runes) {
    count++;
    if (count > _maxSuggestWordChars) return null;
    if (_isHanCodePoint(cp)) hasHan = true;
  }
  return hasHan ? trimmed : null;
}

List<CodeSuggestionItemDto> _orderedSuggestionChips(
  CodeSuggestionDto dto,
  String word,
) {
  final sameWord = <CodeSuggestionItemDto>[];
  final free = <CodeSuggestionItemDto>[];
  final takenOther = <CodeSuggestionItemDto>[];
  for (final item in dto.codes) {
    final owner = item.takenBy;
    if (owner == null) {
      free.add(item);
    } else if (owner == word) {
      sameWord.add(item);
    } else {
      takenOther.add(item);
    }
  }
  final preferred = dto.codes.isNotEmpty ? dto.suggestion : null;
  if (preferred != null && preferred.isNotEmpty) {
    final idx = free.indexWhere((item) => item.code == preferred);
    if (idx > 0) {
      final chosen = free.removeAt(idx);
      free.insert(0, chosen);
    }
  }
  return [...sameWord, ...free, ...takenOther];
}

class _WordEditorState extends State<WordEditor> {
  late final _word = TextEditingController(
    text: widget.entry?.word ?? widget.initialWord,
  );
  late final _code = TextEditingController(
    text: widget.entry?.code ?? widget.initialCode,
  );
  final _batch = TextEditingController();
  final _codeFocus = FocusNode();
  bool _batchMode = false;
  AccountUserDto? _draftAccount;
  bool _draftByDefault = false;
  bool? _draftChoice;
  Timer? _debounce;
  int _request = 0;
  Timer? _suggestDebounce;
  int _suggestRequest = 0;
  String? _lastSuggestWord;
  final Map<String, CodeSuggestionDto> _suggestCache = {};
  CodeSuggestionDto? _suggestions;
  String? _suggestionsWord;
  bool _applyingCodeChange = false;
  late bool _userEditedCode =
      widget.entry != null || (widget.initialCode?.isNotEmpty ?? false);
  bool _codeSuggestedSelected = false;
  bool _suggestionDismissedForWord = false;
  late String _lastCodeText = _code.text;
  bool _submitted = false;
  bool _saving = false;
  _SavedWords? _pendingDeployment;
  bool _runtimeWordsPrepared = false;
  bool _finished = false;
  String? _completionMessage;
  String? _error;
  String? _hint;

  bool get _supportsCodeSuggest {
    final schema = widget.schemaId?.trim();
    final effectiveSchema =
        (schema != null && schema.isNotEmpty) ? schema : widget.schemeKey;
    return isKeytaoSuggestPackage(widget.packageKey, effectiveSchema);
  }

  bool get _offerDraft =>
      widget.entry == null &&
      widget.controller.canContributeDictionary(
        widget.packageKey,
        widget.schemaId ?? widget.schemeKey,
      );

  String? get _wordError => _word.text.trim().isEmpty
      ? '请输入词语'
      : RegExp(r'[\t\r\n]').hasMatch(_word.text)
      ? '词语不能包含制表符或换行'
      : null;
  String? get _codeError => _code.text.isEmpty
      ? '请输入编码'
      : RegExp(r'\s').hasMatch(_code.text)
      ? '编码不能包含空白字符'
      : null;
  ({core.RimeDictPreviewDto? summary, String? error}) _previewBatch() {
    if (_batch.text.trim().isEmpty) {
      return (summary: null, error: '请输入 Rime dict 格式词条');
    }
    try {
      final summary = core.previewRimeDictText(text: _batch.text);
      return (
        summary: summary,
        error: summary.validCount == 0
            ? '未识别到有效词条，请使用“词语<Tab>编码”格式'
            : null,
      );
    } catch (failure) {
      return (summary: null, error: errorText(failure));
    }
  }

  String? get _batchError => _previewBatch().error;

  /// Whether closing would lose something. What is saved and only waits for its
  /// deployment is not lost.
  bool get _dirty =>
      _pendingDeployment == null &&
      !_finished &&
      (_word.text != (widget.entry?.word ?? widget.initialWord ?? '') ||
          (_code.text != (widget.entry?.code ?? widget.initialCode ?? '') &&
              !_codeSuggestedSelected) ||
          _batch.text.trim().isNotEmpty);

  @override
  void initState() {
    super.initState();
    _word.addListener(_onWordListener);
    _code.addListener(_onCodeListener);
    _codeFocus.addListener(_onCodeFocusChanged);
    _batch.addListener(_batchChanged);
    if (_offerDraft) {
      final account = _draftAccount = widget.controller.accountUser;
      widget.controller.addListener(_draftAccountChanged);
      if (account != null) unawaited(_loadDraftPreference(account));
    }
    _lookup();
    if (_supportsCodeSuggest && normalizeSuggestWord(_word.text) != null) {
      _scheduleCodeSuggest(immediate: true);
    }
  }

  void _draftAccountChanged() {
    final account = widget.controller.accountUser;
    if (_draftAccount?.id == account?.id) return;
    setState(() {
      _draftAccount = account;
      _draftByDefault = false;
      // An open form may still contain the previous account's words.
      _draftChoice = false;
    });
  }

  Future<void> _loadDraftPreference(AccountUserDto account) async {
    try {
      final enabled = await core.contributionEnabled();
      if (mounted && _draftAccount?.id == account.id && enabled) {
        setState(() => _draftByDefault = true);
      }
    } catch (_) {
      // Local entry stays available when the preference cannot be read.
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_draftAccountChanged);
    _debounce?.cancel();
    _suggestDebounce?.cancel();
    _suggestCache.clear();
    _codeFocus.dispose();
    _word.dispose();
    _code.dispose();
    _batch.dispose();
    super.dispose();
  }

  void _onWordListener() {
    _lookup();
    if (_supportsCodeSuggest &&
        !_batchMode &&
        !_saving &&
        _pendingDeployment == null &&
        !_finished) {
      _scheduleCodeSuggest();
    }
  }

  void _onCodeListener() {
    if (_applyingCodeChange) return;
    final text = _code.text;
    final textChanged = text != _lastCodeText;
    if (textChanged) {
      _lastCodeText = text;
      if (text.isEmpty) {
        if (_codeSuggestedSelected && !_userEditedCode) {
          _codeSuggestedSelected = false;
          _suggestionDismissedForWord = true;
        } else if (_userEditedCode) {
          _userEditedCode = false;
          _suggestionDismissedForWord = false;
          if (widget.entry == null &&
              _suggestions != null &&
              _suggestions!.codes.isNotEmpty &&
              _suggestionsWord == _lastSuggestWord) {
            final free = _suggestions!.suggestion;
            if (free != null && free.isNotEmpty) {
              _setCodeProgrammatically(free, selectAll: true);
              _codeSuggestedSelected = true;
            }
          }
        }
      } else {
        _userEditedCode = true;
        _codeSuggestedSelected = false;
        _suggestionDismissedForWord = false;
      }
    }
    _lookup();
  }

  void _onCodeFocusChanged() {
    if (_codeFocus.hasFocus && _codeSuggestedSelected && _code.text.isNotEmpty) {
      _applyingCodeChange = true;
      _code.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _code.text.length,
      );
      _applyingCodeChange = false;
    }
  }

  void _setCodeProgrammatically(String value, {required bool selectAll}) {
    _applyingCodeChange = true;
    _lastCodeText = value;
    _code.value = TextEditingValue(
      text: value,
      selection: selectAll && value.isNotEmpty
          ? TextSelection(baseOffset: 0, extentOffset: value.length)
          : TextSelection.collapsed(offset: value.length),
    );
    _applyingCodeChange = false;
    _lookup();
  }

  void _clearSuggestionState() {
    _suggestions = null;
    _suggestionsWord = null;
    if (_codeSuggestedSelected) {
      _codeSuggestedSelected = false;
      _setCodeProgrammatically('', selectAll: false);
    }
    if (mounted) setState(() {});
  }

  void _scheduleCodeSuggest({bool immediate = false}) {
    if (_saving || _pendingDeployment != null || _finished) return;
    if (_word.value.composing.isValid) {
      _suggestDebounce?.cancel();
      return;
    }
    final normalized = normalizeSuggestWord(_word.text);
    if (!immediate && normalized == _lastSuggestWord) return;
    _lastSuggestWord = normalized;
    _suggestionDismissedForWord = false;
    _suggestDebounce?.cancel();
    final request = ++_suggestRequest;
    _suggestions = null;
    _suggestionsWord = null;
    if (_codeSuggestedSelected) {
      _codeSuggestedSelected = false;
      _setCodeProgrammatically('', selectAll: false);
    }
    if (normalized == null) {
      if (mounted) setState(() {});
      return;
    }
    final cached = _suggestCache[normalized];
    if (cached != null) {
      _applySuggestionResult(normalized, cached);
      return;
    }
    if (mounted) setState(() {});

    Future<void> run() async {
      if (!mounted ||
          request != _suggestRequest ||
          _batchMode ||
          _saving ||
          _pendingDeployment != null ||
          _finished) {
        return;
      }
      try {
        final result = await core.suggestKeytaoCodes(word: normalized);
        if (!mounted ||
            request != _suggestRequest ||
            _batchMode ||
            _saving ||
            _pendingDeployment != null ||
            _finished ||
            _lastSuggestWord != normalized) {
          return;
        }
        if (result == null) {
          _clearSuggestionState();
          return;
        }
        _suggestCache[normalized] = result;
        _applySuggestionResult(normalized, result);
      } catch (_) {
        if (!mounted ||
            request != _suggestRequest ||
            _batchMode ||
            _saving ||
            _pendingDeployment != null ||
            _finished ||
            _lastSuggestWord != normalized) {
          return;
        }
        _clearSuggestionState();
      }
    }

    if (immediate) {
      unawaited(run());
    } else {
      _suggestDebounce = Timer(_suggestDebounceDuration, () => unawaited(run()));
    }
  }

  void _applySuggestionResult(String word, CodeSuggestionDto result) {
    if (_saving || _pendingDeployment != null || _finished) return;
    final effective = result.codes.isEmpty ? null : result;
    _suggestions = effective;
    _suggestionsWord = effective == null ? null : word;
    if (widget.entry == null &&
        !_userEditedCode &&
        !_suggestionDismissedForWord) {
      final free = effective?.suggestion;
      if (free != null && free.isNotEmpty) {
        _setCodeProgrammatically(free, selectAll: true);
        _codeSuggestedSelected = true;
      } else if (_codeSuggestedSelected) {
        _codeSuggestedSelected = false;
        _setCodeProgrammatically('', selectAll: false);
      }
    }
    if (mounted) setState(() {});
  }

  void _selectSuggestedCode(String code) {
    _userEditedCode = true;
    _codeSuggestedSelected = false;
    _suggestionDismissedForWord = false;
    _setCodeProgrammatically(code, selectAll: false);
    if (mounted) setState(() {});
  }

  void _batchChanged() {
    if (mounted) setState(() => _error = null);
  }

  void _lookup() {
    _debounce?.cancel();
    if (_batchMode) return;
    final request = ++_request;
    setState(() {
      _hint = null;
      _error = null;
    });
    if ((_word.text.isEmpty && _code.text.isEmpty) ||
        RegExp(r'[\t\r\n]').hasMatch(_word.text) ||
        RegExp(r'\s').hasMatch(_code.text)) {
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 180), () async {
      try {
        final comparison = await widget.lookup(_word.text, _code.text);
        if (!mounted || request != _request) return;
        setState(() {
          _hint = switch (comparison.status) {
            'identical' => '已在方案中',
            'code_taken' => '该编码已有：${comparison.words.join('、')}',
            'word_has_code' => '官方编码：${comparison.codes.join('、')}',
            _ => null,
          };
        });
      } catch (failure) {
        if (mounted && request == _request) {
          setState(() => _error = errorText(failure));
        }
      }
    });
  }

  Future<void> _submit() async {
    if (_saving || _finished) return;
    _debounce?.cancel();
    _request++;
    setState(() {
      _submitted = true;
      _error = null;
    });
    if (_batchMode) {
      if (_batchError != null) return;
    } else {
      if (_wordError != null || _codeError != null) return;
    }
    _suggestDebounce?.cancel();
    _suggestRequest++;
    final draftAccount = (_draftChoice ?? _draftByDefault)
        ? _draftAccount
        : null;
    final explicitConsent = _draftChoice == true;
    setState(() => _saving = true);
    try {
      if (widget.standalone) {
        await quickAddChannel.invokeMethod<void>('setBusy', true);
      }
      if (_pendingDeployment case final pending?) {
        await _deploySaved(pending);
        return;
      }
      final addedEntries = <UserWordDto>[];
      final String summaryToast;
      if (_batchMode) {
        core.BatchAddUserWordsDto? batchResult;
        if (widget.controller.busy) {
          throw StateError('当前正在部署或执行其他操作，词条尚未添加，请稍后重试。');
        }
        final saved = await widget.controller.run(() async {
          batchResult = await core.addUserWordsBatch(
            schemeKey: widget.schemeKey,
            text: _batch.text,
          );
          if (batchResult!.addedCount > BigInt.zero) {
            widget.onChanged();
          }
        });
        if (!saved || batchResult == null) {
          throw StateError(
            widget.controller.busy
                ? '当前正在部署或执行其他操作，词条尚未添加，请稍后重试。'
                : (widget.controller.error ?? '批量添加失败'),
          );
        }
        final result = batchResult!;
        if (result.addedCount == BigInt.zero) {
          if (mounted) {
            if (result.duplicateCount > BigInt.zero) {
              setState(() => _error = '全部词条已存在（跳过 ${result.duplicateCount} 条）');
            } else if (result.invalidLines.isNotEmpty) {
              setState(() => _error = '格式无效：${result.invalidLines.first}');
            } else {
              setState(() => _error = '未识别到有效词条');
            }
          }
          return;
        }
        addedEntries.addAll(result.addedEntries);
        final parts = <String>['已添加 ${result.addedCount} 条自造词'];
        if (result.duplicateCount > BigInt.zero) {
          parts.add('跳过重复 ${result.duplicateCount} 条');
        }
        if (result.invalidLines.isNotEmpty) {
          parts.add('忽略无效 ${result.invalidLines.length} 行');
        }
        summaryToast = parts.join('，');
      } else {
        final entry = widget.entry;
        if (entry?.word == _word.text && entry?.code == _code.text) {
          if (mounted) await _close();
          return;
        }
        if (widget.controller.busy) {
          throw StateError(
            entry == null
                ? '当前正在部署或执行其他操作，词条尚未添加，请稍后重试。'
                : '当前正在部署或执行其他操作，修改尚未保存，请稍后重试。',
          );
        }
        UserWordMutationDto? result;
        final saved = await widget.controller.run(() async {
          result = entry == null
              ? await core.addUserWord(
                  schemeKey: widget.schemeKey,
                  word: _word.text,
                  code: _code.text,
                )
              : await core.updateUserWord(
                  schemeKey: widget.schemeKey,
                  id: entry.id,
                  expectedWord: entry.word,
                  expectedCode: entry.code,
                  expectedWeight: entry.weight,
                  expectedRemove: entry.remove,
                  word: _word.text,
                  code: _code.text,
                  weight: entry.weight,
                );
          if (!result!.alreadyExists) widget.onChanged();
        });
        if (!saved) {
          throw StateError(
            widget.controller.busy
                ? (entry == null
                      ? '当前正在部署或执行其他操作，词条尚未添加，请稍后重试。'
                      : '当前正在部署或执行其他操作，修改尚未保存，请稍后重试。')
                : (widget.controller.error ?? '保存失败'),
          );
        }
        if (result!.alreadyExists) {
          if (mounted) setState(() => _error = '已存在');
          return;
        }
        addedEntries.add(
          UserWordDto(id: 0, word: _word.text, code: _code.text),
        );
        summaryToast = '已添加「${_word.text}」';
      }

      if (!mounted) return;
      final saved = (
        entries: addedEntries,
        summary: summaryToast,
        account: draftAccount,
        explicitConsent: explicitConsent,
      );
      if (widget.quickAdd) {
        setState(() => _pendingDeployment = saved);
        await _deploySaved(saved);
      } else {
        await _finishSave(saved);
      }
    } catch (failure) {
      if (!mounted) return;
      final message = errorText(failure);
      if (message.contains('Stale user word')) {
        await _close(false);
      } else {
        setState(() => _error = message);
      }
    } finally {
      if (mounted && widget.standalone && !_finished) {
        await quickAddChannel.invokeMethod<void>('setBusy', false);
      }
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _deploySaved(_SavedWords saved) async {
    final controller = widget.controller;
    if (controller.busy) {
      setState(() => _error = '词条已保存到本地，请在当前操作完成后重试部署。');
      return;
    }
    if (!_runtimeWordsPrepared) {
      try {
        await core.prepareQuickAddDeploy(
          packageKey: widget.packageKey,
          words: saved.entries,
        );
        _runtimeWordsPrepared = true;
      } catch (failure) {
        if (mounted) {
          setState(() => _error = '词条已保存到本地，部署准备失败：${errorText(failure)}');
        }
        return;
      }
    }
    final deployed = await controller.deployActivePackage(
      schemeKey: widget.schemeKey,
      dictionaryPackage: widget.packageKey,
      dictionarySchema: widget.schemaId,
    );
    if (!mounted) return;
    if (!deployed) {
      final reason =
          controller.deploySteps.reversed
              .where((step) => step.state == DeployStepState.failed)
              .firstOrNull
              ?.message ??
          controller.error ??
          AppStrings.deployFailed;
      setState(() => _error = '词条已保存到本地，部署失败：$reason');
      return;
    }
    await _finishSave(saved);
  }

  Future<void> _close([bool? saved]) async {
    if (widget.standalone) {
      await quickAddChannel.invokeMethod<void>('setBusy', false);
      await quickAddChannel.invokeMethod<void>('close', saved ?? false);
    } else if (mounted) {
      Navigator.pop(context, saved);
    }
  }

  Future<void> _finishSave(_SavedWords saved) async {
    _finished = true;
    if (widget.quickAdd || _batchMode) {
      widget.controller.showToast(
        widget.quickAdd ? '${saved.summary}，已部署到目标方案' : saved.summary,
      );
    }
    final account = saved.account;
    if (account != null && widget.controller.accountUser?.id == account.id) {
      final draft = draftAddedWords(
        widget.controller,
        account,
        widget.packageKey,
        widget.schemaId ?? widget.schemeKey,
        saved.entries,
        explicitConsent: saved.explicitConsent,
      );
      if (widget.standalone) {
        await draft;
        if (!mounted) return;
        await quickAddChannel.invokeMethod<void>('setBusy', false);
        if (mounted) {
          setState(
            () => _completionMessage =
                widget.controller.takePendingToast() ?? saved.summary,
          );
        }
        return;
      }
      unawaited(draft);
    }
    if (mounted) await _close(true);
  }

  @override
  Widget build(BuildContext context) {
    if (_completionMessage case final message?) {
      return EditorPane(
        window: true,
        title: _title,
        actions: [
          AppButton(
            '完成',
            rank: ButtonRank.primary,
            onPress: () => _close(true),
          ),
        ],
        child: Text(message),
      );
    }
    final canEdit = !_saving && _pendingDeployment == null;
    final pane = EditorPane(
      window: widget.standalone,
      title: _title,
      actions: [
        AppButton(
          AppStrings.cancel,
          onPress: _saving
              ? null
              : widget.standalone
              ? _close
              : () => EditGuard.close(context),
        ),
        AppButton(
          _pendingDeployment != null
              ? (_saving ? '正在部署…' : '重试部署')
              : widget.quickAdd
              ? '添加并部署'
              : '保存',
          rank: ButtonRank.primary,
          busy: _saving,
          onPress: _submit,
        ),
      ],
      child: _fields(context, canEdit),
    );
    return widget.standalone
        ? pane
        : EditGuard(dirty: _dirty, locked: _saving, child: pane);
  }

  String get _title => widget.quickAdd
      ? '快捷添加自造词'
      : widget.entry == null
      ? '添加自造词'
      : '编辑自造词';

  Widget _fields(BuildContext context, bool canEdit) {
    final palette = AppPalette.of(context);
    final muted = palette.muted;
    final schema = widget.schemaId;
    final targetId = schema != null && schema.isNotEmpty
        ? schema
        : widget.schemeKey;
    final batchPreview = _batchMode ? _previewBatch() : null;
    final narrow =
        largeText(context) || MediaQuery.sizeOf(context).width < 340;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        if (widget.quickAdd)
          Text(
            '目标方案：${widget.controller.packageDisplayName(widget.schemeKey)}'
            '（$targetId）',
            style: AppType.body.copyWith(color: muted),
          ),
        if (widget.entry == null)
          Segmented<bool>(
            label: '添加方式',
            full: true,
            options: narrow
                ? const {false: '单个', true: '批量'}
                : const {false: '单个添加', true: '批量添加（Rime 格式）'},
            value: _batchMode,
            onChanged: canEdit
                ? (batch) => setState(() {
                    _batchMode = batch;
                    _submitted = false;
                    _error = null;
                    if (batch) {
                      _hint = null;
                      _suggestDebounce?.cancel();
                    } else if (_supportsCodeSuggest &&
                        normalizeSuggestWord(_word.text) != null) {
                      _scheduleCodeSuggest(immediate: true);
                    }
                  })
                : null,
          ),
        if (_batchMode) ...[
          AppTextField(
            key: const ValueKey('batch'),
            label: 'Rime 词库文本',
            placeholder: '每行一条，支持 Rime dict 格式（Tab 分隔）：\n词语\t编码\t权重(可选)\n自动跳过 --- ... 头部和 # 注释行',
            controller: _batch,
            autofocus: true,
            enabled: canEdit,
            lines: 6,
            error: _submitted ? batchPreview?.error : null,
          ),
          if (batchPreview?.summary case final preview?
              when _batch.text.trim().isNotEmpty)
            Text(
              '已识别 ${preview.validCount} 条词条'
              '${preview.invalidCount > 0 ? '，${preview.invalidCount} 行格式无效将被忽略' : ''}',
              style: AppType.caption.copyWith(color: muted),
            )
          else if (!_submitted &&
              batchPreview?.error != null &&
              _batch.text.trim().isNotEmpty)
            Text(
              batchPreview!.error!,
              style: AppType.caption.copyWith(color: palette.error),
            ),
        ] else ...[
          _wordAndCode(canEdit),
          if (_supportsCodeSuggest) _codeSuggestRow(context, canEdit),
          if (_hint case final hint?)
            Text(hint, style: AppType.caption.copyWith(color: muted)),
        ],
        if (_offerDraft)
          AppCheckbox(
            label: '自动提交到 KeyTao 加词网站',
            description: _draftAccount == null
                ? '登录或注册后可创建公共草稿。当前可以直接保存到本地。'
                : '勾选后将本次新增词条加入公共草稿，确认后送审。',
            value: _draftChoice ?? _draftByDefault,
            onChanged: _draftAccount != null && canEdit
                ? (value) => setState(() => _draftChoice = value)
                : null,
          ),
        if (_error case final error?)
          NoticeBanner(tone: Tone.error, title: error),
      ],
    );
  }

  Widget _wordAndCode(bool canEdit) {
    final word = AppTextField(
      key: const ValueKey('word'),
      label: '词语',
      controller: _word,
      autofocus: true,
      enabled: canEdit,
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _submit(),
      error: _submitted ? _wordError : null,
    );
    final code = AppTextField(
      key: const ValueKey('code'),
      label: '编码',
      controller: _code,
      focusNode: _codeFocus,
      enabled: canEdit,
      autocorrect: false,
      keyboardType: TextInputType.visiblePassword,
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _submit(),
      error: _submitted ? _codeError : null,
    );
    return LayoutBuilder(
      builder: (context, box) => box.maxWidth < 400
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s16,
              children: [word, code],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s16,
              children: [
                Expanded(child: word),
                Expanded(child: code),
              ],
            ),
    );
  }

  Widget _codeSuggestRow(BuildContext context, bool canEdit) {
    final palette = AppPalette.of(context);
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final rowHeight = math.max(40.0, (14.0 * scale + 20.0).ceilToDouble());
    final dto = _suggestions;
    final word = _suggestionsWord;
    if (dto == null || word == null || dto.codes.isEmpty) {
      return SizedBox(
        key: const ValueKey('code-suggest-row'),
        height: rowHeight,
      );
    }
    final chips = _orderedSuggestionChips(dto, word);
    final currentCode = _code.text.trim();
    return SizedBox(
      key: const ValueKey('code-suggest-row'),
      height: rowHeight,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: AppSpace.s8,
          children: [
            for (final item in chips)
              _codeSuggestChip(
                context,
                palette: palette,
                item: item,
                word: word,
                selected: currentCode.isNotEmpty && currentCode == item.code,
                height: rowHeight,
                onTap: canEdit ? () => _selectSuggestedCode(item.code) : null,
              ),
          ],
        ),
      ),
    );
  }

  Widget _codeSuggestChip(
    BuildContext context, {
    required AppPalette palette,
    required CodeSuggestionItemDto item,
    required String word,
    required bool selected,
    required double height,
    required VoidCallback? onTap,
  }) {
    final owner = item.takenBy;
    final taken = owner != null;
    final secondary = owner == null
        ? null
        : owner == word
        ? '已收录'
        : owner;
    final bg = selected ? palette.accentSoft : palette.fieldFill;
    final border = selected
        ? palette.accentUi
        : taken
        ? palette.hairline
        : palette.accentUi.withValues(alpha: 0.45);
    final codeColor = selected
        ? palette.onAccentSoft
        : taken
        ? palette.muted
        : palette.ink;
    final secondaryColor = selected ? palette.accentText : palette.muted;
    final label = secondary == null ? item.code : '${item.code} $secondary';

    return Pressable(
      key: ValueKey('code-suggest-chip-${item.code}'),
      label: label,
      toggled: selected,
      radius: AppRadius.sm,
      onPress: onTap,
      builder: (context, state) {
        final fill = state == PressState.hovered && !selected
            ? palette.hover
            : bg;
        return Container(
          height: height,
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(
              color: border,
              width: selected ? 1.2 : 1.0,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s4,
            children: [
              Text(
                item.code,
                maxLines: 1,
                softWrap: false,
                style: codeStyle(context, AppType.body).copyWith(
                  color: codeColor,
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (secondary != null)
                Text(
                  secondary,
                  maxLines: 1,
                  softWrap: false,
                  style: AppType.caption.copyWith(color: secondaryColor),
                ),
            ],
          ),
        );
      },
    );
  }
}
