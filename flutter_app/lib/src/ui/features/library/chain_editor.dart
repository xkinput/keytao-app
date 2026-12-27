import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import 'library_widgets.dart';
import 'sortable_lines.dart';

/// What the user made of the words of one code.
class ChainEdit {
  const ChainEdit(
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

final _control = RegExp(r'[\x00-\x1f\x7f]');

/// The words of one code: order, names, codes, and one word to insert.
class ChainEditor extends StatefulWidget {
  const ChainEditor({
    super.key,
    required this.code,
    required this.words,
    required this.offerDraft,
    this.insertAtCandidate = false,
    this.candidate = false,
    required this.loadWords,
    this.focusWord,
    this.window = false,
    required this.onSave,
    this.onLeave,
  });
  final String code;
  final List<String> words;
  final String? focusWord;
  final bool offerDraft;

  /// Adds one word next to [focusWord].
  final bool insertAtCandidate;

  /// Opened from a candidate of the input method: [focusWord] can be renamed.
  final bool candidate;
  final Future<List<String>> Function(String) loadWords;

  /// In a window of its own.
  final bool window;

  /// Writes the edit. The form stays open with its changes when this throws.
  final Future<void> Function(ChainEdit edit) onSave;

  /// Closes the form without saving, where it is not a dialog of its own.
  final VoidCallback? onLeave;

  @override
  State<ChainEditor> createState() => _ChainEditorState();
}

class _ChainEditorState extends State<ChainEditor> {
  late final _words = [...widget.words];
  late bool _draft = widget.offerDraft;
  String? _recodeWord, _newCode;
  late final _entry = TextEditingController(
    text: widget.insertAtCandidate ? '' : widget.focusWord ?? '',
  );
  late final _target = TextEditingController(text: widget.code);
  late String _targetCode = widget.code;
  late List<String>? _targetWords = widget.words;
  late int _insertPosition = _defaultPosition;
  String? _targetError, _error;
  Timer? _codeLookup;
  int _lookupId = 0;
  bool _saving = false;

  int get _defaultPosition => _anchor < 0 ? widget.words.length : _anchor + 1;

  int get _anchor => widget.candidate && widget.focusWord != null
      ? _words.indexOf(widget.focusWord!)
      : -1;

  @override
  void dispose() {
    _codeLookup?.cancel();
    _entry.dispose();
    _target.dispose();
    super.dispose();
  }

  void _changeTargetCode(String code) {
    if (_targetCode == code) return;
    _codeLookup?.cancel();
    final request = ++_lookupId;
    setState(() {
      _targetCode = code;
      _targetError =
          code.trim().isEmpty || code != code.trim() || _control.hasMatch(code)
          ? '请输入有效编码'
          : null;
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
        if (mounted && request == _lookupId) {
          setState(() => _targetError = errorText(failure));
        }
      }
    });
  }

  String get _entryWord => _entry.text.trim();

  String? get _entryError {
    final word = _entryWord;
    if (word.startsWith('#') || _control.hasMatch(word)) return '词语含有无效字符';
    final words = widget.insertAtCandidate ? _targetWords : _words;
    if (words?.contains(word) == true &&
        (widget.insertAtCandidate || word != widget.focusWord)) {
      return '这个词已在候选列表中';
    }
    return null;
  }

  void _save() {
    if (widget.insertAtCandidate) {
      final target = _targetWords;
      final word = _entryWord;
      if (target == null || word.isEmpty || _entryError != null) return;
      final ordered = [...target]..insert(_insertPosition, word);
      _write(
        ChainEdit(
          ordered,
          destination: (code: _targetCode, expected: target),
          draft: _draft,
        ),
      );
      return;
    }
    final words = [..._words];
    final index = _anchor;
    String? replacement;
    if (index >= 0) {
      final word = _entryWord;
      if (word.isEmpty || _entryError != null) return;
      if (_recodeWord == widget.focusWord) {
        if (word != widget.focusWord) replacement = word;
      } else {
        words[index] = word;
      }
    }
    _write(
      ChainEdit(
        words,
        recodeWord: _recodeWord,
        newCode: _newCode,
        replacementWord: replacement,
        draft: _draft && _recodeWord == null,
      ),
    );
  }

  Future<void> _write(ChainEdit edit) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(edit);
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _move(int from, int to) =>
      setState(() => _words.insert(to, _words.removeAt(from)));

  Future<void> _input({String? recodeWord}) async {
    final value = await showAppDialog<String>(
      context,
      builder: (_) => _WordInput(
        title: recodeWord == null ? '添加词条' : '修改编码',
        about: recodeWord == null
            ? '添加到编码 ${widget.code}'
            : '$recodeWord · 当前编码 ${widget.code}',
        label: recodeWord == null ? '词语' : '新编码',
        code: recodeWord != null,
        check: (text) {
          if (recodeWord == null && _words.contains(text)) return '这个词已在候选列表中';
          if (recodeWord != null &&
              (text == widget.code ||
                  recodeWord == _recodeWord && text == _newCode)) {
            return '请输入不同的编码';
          }
          return null;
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
    final confirmed = await confirm(
      context,
      title: '还原 ${widget.code} 的词典顺序？',
      text: '将移除这个编码的本地新增、隐藏和排序覆盖。',
      ok: '还原',
      danger: true,
    );
    if (confirmed && mounted) {
      await _write(ChainEdit(widget.words, restore: true));
    }
  }

  void _hide(int index, String word) => setState(() {
    _words.removeAt(index);
    if (_recodeWord == word) {
      _recodeWord = null;
      _newCode = null;
    }
  });

  @override
  Widget build(BuildContext context) {
    final inserting = widget.insertAtCandidate;
    final anchor = _anchor;
    final wordReady = _entryWord.isNotEmpty && _entryError == null;
    final ready = inserting
        ? _targetWords != null && wordReady
        : anchor < 0 || wordReady;
    final edited =
        anchor >= 0 && !inserting && _entryWord != widget.focusWord ||
        _recodeWord != null ||
        !listEquals(_words, widget.words);
    final phone =
        !widget.window &&
        AppDensity.of(context).isTouch &&
        WidthClass.of(context) == WidthClass.compact;
    return EditGuard(
      dirty: inserting
          ? _entryWord.isNotEmpty || _targetCode != widget.code
          : edited,
      locked: _saving,
      onLeave: widget.onLeave,
      child: EditorPane(
        window: widget.window,
        fullPage: phone,
        onBack: phone && !_saving ? () => EditGuard.close(context) : null,
        title: '同码词条 · ${inserting ? _targetCode : widget.code}',
        actions: [
          if (!phone)
            AppButton(
              AppStrings.close,
              onPress: _saving ? null : () => EditGuard.close(context),
            ),
          AppButton(
            '保存并部署',
            rank: ButtonRank.primary,
            busy: _saving,
            onPress: (inserting || edited) && ready ? _save : null,
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            if (inserting)
              ..._insertion(anchor)
            else if (anchor >= 0)
              _rename(anchor),
            _list(context),
            if (widget.offerDraft)
              AppCheckbox(
                label: '纳入公共词库草稿',
                description: _recodeWord == null ? null : '改码操作不生成公共草稿。',
                value: _draft && _recodeWord == null,
                onChanged: _recodeWord == null && !_saving
                    ? (value) => setState(() => _draft = value)
                    : null,
              ),
            if (_error case final error?)
              NoticeBanner(tone: Tone.error, title: error),
          ],
        ),
      ),
    );
  }

  Widget _word(String label, {bool autofocus = false}) => AppTextField(
    key: const ValueKey('candidate-word'),
    label: label,
    controller: _entry,
    autofocus: autofocus,
    enabled: !_saving,
    error: _entryError,
    onChanged: (_) => setState(() {}),
  );

  Widget _rename(int index) {
    final field = _word('修改词语 · 第 ${index + 1} 位');
    final recode = AppButton(
      '改码 · ${_recodeWord == widget.focusWord ? _newCode : widget.code}',
      icon: AppIcons.pencil,
      onPress: _saving ? null : () => _input(recodeWord: widget.focusWord),
    );
    return WidthClass.of(context) == WidthClass.compact || largeText(context)
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [field, recode],
          )
        : Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: AppSpace.s8,
            children: [
              Expanded(child: field),
              recode,
            ],
          );
  }

  List<Widget> _insertion(int index) {
    String position(List<String> words, int slot) {
      if (words.isEmpty) return '第 1 位';
      if (slot == 0 || _targetCode == widget.code && slot == index) {
        return '第 ${slot + 1} 位 · 在「${words[slot]}」之前';
      }
      return '第 ${slot + 1} 位 · 在「${words[slot - 1]}」之后';
    }

    final targetField = AppTextField(
      key: const ValueKey('insertion-code'),
      label: '目标编码',
      controller: _target,
      autocorrect: false,
      keyboardType: TextInputType.visiblePassword,
      enabled: !_saving,
      error: _targetError,
      onChanged: _changeTargetCode,
    );
    final Widget? positionField = switch (_targetWords) {
      final words? => AppSelect<int>(
        label: '插入位置',
        showLabel: true,
        options: {
          for (var slot = 0; slot <= words.length; slot++)
            slot: position(words, slot),
        },
        value: _insertPosition,
        onChanged: _saving
            ? null
            : (slot) => setState(() => _insertPosition = slot),
      ),
      null =>
        _targetError == null ? const AppProgress(label: '正在读取编码') : null,
    };
    final pair =
        WidthClass.of(context) == WidthClass.compact || largeText(context)
        ? [targetField, ?positionField]
        : [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s16,
              children: [
                Expanded(child: targetField),
                if (positionField != null) Expanded(child: positionField),
              ],
            ),
          ];
    return [
      if (index < 0 && _targetCode == widget.code)
        Text(
          '「${widget.focusWord}」没有固定词条，可在此编码下插入新词。',
          style: AppType.body.copyWith(color: AppPalette.of(context).muted),
        ),
      _word('要插入的词语', autofocus: true),
      ...pair,
    ];
  }

  Widget _list(BuildContext context) {
    final palette = AppPalette.of(context);
    final inserting = widget.insertAtCandidate;
    final words = inserting ? _targetWords ?? const <String>[] : _words;
    final selected = inserting && _targetCode != widget.code
        ? -1
        : words.indexOf(widget.focusWord ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '候选顺序 · ${words.length}',
              style: AppType.label.copyWith(color: palette.muted),
            ),
            if (!inserting)
              Wrap(
                spacing: AppSpace.s8,
                children: [
                  _InlineActionButton(
                    '添加词条',
                    icon: AppIcons.plus,
                    onPress: _saving ? null : _input,
                  ),
                  _InlineActionButton(
                    '还原此编码',
                    icon: AppIcons.arrowBackUp,
                    onPress: _saving ? null : _restore,
                  ),
                ],
              ),
          ],
        ),
        if (words.isEmpty) ...[
          if (!inserting || _targetWords != null)
            Padding(
              padding: const EdgeInsets.all(AppSpace.s16),
              child: Text(
                '暂无候选词',
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: palette.muted),
              ),
            ),
        ] else
          SortableLines(
            names: words,
            onMove: inserting || _saving ? null : _move,
            selected: selected < 0 ? null : selected,
            line: (context, index) => _line(
              context,
              index,
              words[index],
              selected: index == selected,
              sorted: !inserting && !_saving && words.length > 1,
              wideRank: !inserting && !_saving && words.length > 1 || words.length >= 10,
            ),
          ),
      ],
    );
  }

  Widget _line(
    BuildContext context,
    int index,
    String word, {
    required bool selected,
    required bool sorted,
    required bool wideRank,
  }) {
    final palette = AppPalette.of(context);
    return Row(
      spacing: AppSpace.s8,
      children: [
        SizedBox(
          width: MediaQuery.textScalerOf(context).scale(wideRank ? 24 : 12),
          child: Text(
            '${index + 1}',
            maxLines: 1,
            softWrap: false,
            textAlign: TextAlign.center,
            style: AppType.body
                .merge(AppType.tabular)
                .copyWith(color: palette.muted),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.s8),
            child: Wrap(
              spacing: AppSpace.s8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(word, style: AppType.strong),
                if (_recodeWord == word)
                  Text(
                    '新编码 $_newCode',
                    style: AppType.caption.copyWith(color: palette.accentText),
                  ),
              ],
            ),
          ),
        ),
        if (selected) const StatusBadge('当前候选', tone: Tone.accent),
        if (!widget.insertAtCandidate && !_saving)
          AppMenuButton(
            label: '编辑 $word',
            groups: [
              [
                if (index != 0)
                  MenuEntry(
                    '置顶',
                    icon: AppIcons.arrowBarToUp,
                    onPress: () => _move(index, 0),
                  ),
                if (widget.words.contains(word))
                  MenuEntry(
                    '修改编码',
                    icon: AppIcons.pencil,
                    onPress: () => _input(recodeWord: word),
                  ),
                MenuEntry(
                  '隐藏此词',
                  icon: AppIcons.eyeOff,
                  onPress: () => _hide(index, word),
                ),
              ],
            ],
          )
        else
          const SizedBox(width: AppSpace.s8),
      ],
    );
  }
}

/// One word or code, checked while it is typed.
class _WordInput extends StatefulWidget {
  const _WordInput({
    required this.title,
    required this.about,
    required this.label,
    required this.code,
    required this.check,
  });
  final String title, about, label;

  /// A code instead of a word.
  final bool code;
  final String? Function(String text) check;

  @override
  State<_WordInput> createState() => _WordInputState();
}

class _WordInputState extends State<_WordInput> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _text.text.trim();
    if (text.isNotEmpty && widget.check(text) == null) {
      Navigator.pop(context, text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = _text.text.trim();
    final error = widget.check(text);
    return DialogPane(
      title: widget.title,
      actions: [
        AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
        AppButton(
          '确定',
          rank: ButtonRank.primary,
          onPress: text.isNotEmpty && error == null ? _submit : null,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          Text(
            widget.about,
            style: AppType.body.copyWith(color: AppPalette.of(context).muted),
          ),
          AppTextField(
            label: widget.label,
            controller: _text,
            autofocus: true,
            autocorrect: !widget.code,
            keyboardType: widget.code ? TextInputType.visiblePassword : null,
            textInputAction: TextInputAction.done,
            error: error,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
    );
  }
}

/// Ghost button with 8 px horizontal padding for the action strip above the
/// chain list.
class _InlineActionButton extends StatelessWidget {
  const _InlineActionButton(
    this.label, {
    required this.icon,
    required this.onPress,
  });
  final String label;
  final IconData icon;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    return Pressable(
      label: label,
      radius: density.controlRadius,
      onPress: onPress,
      builder: (context, state) {
        final ink = state == PressState.disabled
            ? palette.unselected
            : palette.ink;
        return Padding(
          padding: EdgeInsets.symmetric(vertical: touchSlop(context).top),
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.fast),
            curve: AppMotion.ease,
            constraints: BoxConstraints(minHeight: density.control),
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.s8),
            decoration: AppDecoration(
              color: state == PressState.pressed
                  ? palette.control
                  : state == PressState.hovered
                  ? palette.hover
                  : null,
              radius: density.controlRadius,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s8,
              children: [
                Icon(icon, size: density.icon, color: ink),
                Text(label, style: AppType.strong.copyWith(color: ink)),
              ],
            ),
          ),
        );
      },
    );
  }
}
