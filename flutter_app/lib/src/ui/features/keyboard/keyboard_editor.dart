import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show LeaveGuard, openSubPage;
import 'board_panel.dart';
import 'editor_parts.dart';
import 'editor_stage.dart';
import 'key_panel.dart';
import 'keyboard_actions.dart';
import 'keyboard_draft.dart';
import 'keyboard_library_page.dart';

/// Opens the editor on [id], or on the keyboard in use.
Future<void> openKeyboardEditor(
  BuildContext context,
  AppController controller, {
  String? id,
  bool fromLibrary = false,
}) => openSubPage(
  context,
  controller,
  (_) => KeyboardDetailPage(
    controller: controller,
    initialKeyboardId: id,
    fromLibrary: fromLibrary,
  ),
);

enum _Mode { keys, board }

/// The editor of one keyboard: a live keyboard, and the settings of the
/// selected key or of the whole layout.
class KeyboardDetailPage extends StatefulWidget {
  const KeyboardDetailPage({
    super.key,
    required this.controller,
    this.initialKeyboardId,
    this.fromLibrary = false,
  });

  final AppController controller;
  final String? initialKeyboardId;

  /// The library lies below this page.
  final bool fromLibrary;

  @override
  State<KeyboardDetailPage> createState() => _KeyboardDetailPageState();
}

class _KeyboardDetailPageState extends State<KeyboardDetailPage>
    with KeyboardActions {
  @override
  late final controller = widget.controller;

  /// The keyboard (or keyboard#variant) to load, also after a failure.
  late String _id = () {
    if (widget.initialKeyboardId case final initial?) return initial;
    final boards = controller.displayedKeyboards;
    final board =
        boards.where((k) => k.current).firstOrNull ??
        boards.firstOrNull;
    if (board == null) return 'keytao.qwerty26';
    return activeVariantOf(board)?.id ?? board.id;
  }();

  KeyboardDocumentDto? _doc;
  KeyboardDraft? _draft;
  bool _failed = false, _saving = false;
  int _loadSeq = 0;
  Completer<void>? _actionDone;
  Completer<void>? _saveDone;

  bool get _acting => _actionDone != null;
  bool get _editingLocked => working || _acting;

  _Mode _mode = _Mode.keys;
  KeyTab _tab = KeyTab.show;
  String? _open;

  @override
  void initState() {
    super.initState();
    _load(_id);
  }

  static const _maxNonMainVariants = 8;

  String get _baseId => keyboardBaseId(_id);

  String? get _variantId => keyboardVariantId(_id);

  KeyboardSummaryDto? get _summary =>
      controller.displayedKeyboards.where((k) => k.id == _baseId).firstOrNull;

  List<KeyboardVariantSummaryDto> get _variants =>
      _summary?.variants ?? const [];

  bool get _hasVariants => _variants.isNotEmpty;

  KeyboardVariantSummaryDto? get _variant {
    final summary = _summary;
    if (summary == null || summary.variants.isEmpty) return null;
    return variantOf(summary, _id);
  }

  bool get _isMainVariant {
    final variant = _variant;
    if (variant == null) return true;
    final suffix = keyboardVariantId(variant.id);
    return suffix == null || suffix == 'main';
  }

  bool get _canAddVariant =>
      !_hasVariants || _variants.length - 1 < _maxNonMainVariants;

  String get _title {
    final baseName = _draft?.name ?? _summary?.name ?? _doc?.name;
    if (baseName == null || baseName.isEmpty) return '键盘详情与编辑';
    return baseName;
  }

  bool get _isCurrent =>
      _variant?.current ?? _summary?.current ?? _doc?.current ?? false;

  bool get _dirty => _draft?.dirty ?? false;

  /// The page may be left while a keyboard loads.
  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  /// After a save, [sent] is the layout that was saved.
  Future<void> _load(String id, {String? sent}) async {
    final seq = ++_loadSeq;
    _update(() {
      _id = id;
      _failed = false;
      problem = null;
      if (sent == null) _doc = _draft = null;
    });
    try {
      final doc = await controller.getKeyboardDocument(id);
      if (seq != _loadSeq) return;
      final resolvedId =
          keyboardVariantId(doc.id) == null &&
              keyboardVariantId(id) != null &&
              keyboardBaseId(doc.id) == keyboardBaseId(id)
          ? id
          : doc.id;
      _update(() {
        _id = resolvedId;
        _doc = doc;
        if (sent == null) {
          _draft = KeyboardDraft(resolvedId, doc.layoutJson);
          _open = null;
        } else {
          _draft!.rebase(resolvedId, doc.layoutJson, sent: sent);
        }
      });
    } catch (failure) {
      if (seq != _loadSeq) return;
      _update(() {
        problem = errorText(failure);
        _failed = _draft == null;
      });
    }
  }

  void _edit(VoidCallback change) {
    if (_editingLocked) return;
    setState(change);
  }

  void _select(VoidCallback change) {
    if (_editingLocked) return;
    setState(() {
      final before = _draft!.scope;
      change();
      if (_draft!.scope != before) _open = null;
    });
  }

  Future<bool> _save() async {
    final draft = _draft;
    if (draft == null || _saving) return false;
    final done = Completer<void>();
    _saveDone = done;
    _update(() {
      _saving = true;
      problem = null;
    });
    try {
      final id = draft.id, sent = jsonEncode(draft.layout);
      final saved = await controller.saveKeyboardDocument(
        id,
        sent,
        apply: true,
      );
      draft.dirty = jsonEncode(draft.layout) != sent;
      final suffix = keyboardVariantId(id);
      final nextId =
          keyboardVariantId(saved.id) == null &&
              suffix != null &&
              saved.variants.any((v) => keyboardVariantId(v.id) == suffix)
          ? '${saved.id}#$suffix'
          : saved.id;
      draft.id = nextId;
      await _load(nextId, sent: sent);
      controller.showToast(
        keyboardBaseId(saved.id) == keyboardBaseId(id)
            ? '已保存「${saved.name}」'
            : '已保存为自定义键盘「${saved.name}」${saved.current ? '并启用' : ''}',
      );
      return !draft.dirty;
    } catch (failure) {
      _update(() => problem = errorText(failure));
      return false;
    } finally {
      _saveDone = null;
      if (!done.isCompleted) done.complete();
      _update(() => _saving = false);
    }
  }

  Future<bool> _mayLeave() async =>
      !_dirty || await mayLeave(context, _draft!.name, save: _save);

  Future<bool> _leave() async {
    while (_acting || _saving || working) {
      await Future.wait([
        if (_actionDone case final done?) done.future,
        if (_saveDone case final done?) done.future,
        waitForWork(),
      ]);
      if (!mounted) return true;
    }
    return _mayLeave();
  }

  /// One guard for switch, add, rename, and delete: blocks concurrent variant
  /// actions and editing while running, asks to save/discard first, and lets
  /// leaving wait until it completes.
  Future<void> _variantAction(Future<void> Function() action) async {
    if (!_free) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final done = Completer<void>();
    setState(() => _actionDone = done);
    try {
      if (!await _mayLeave() || !mounted) return;
      await action();
    } finally {
      _actionDone = null;
      if (!done.isCompleted) done.complete();
      if (mounted) setState(() {});
    }
  }

  static String? _checkVariantName(
    String text, {
    required Iterable<String> usedNames,
    String emptyMessage = '请填写名称',
  }) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return emptyMessage;
    if (trimmed.runes.length > 20) return '名称最多 20 个字符';
    if (usedNames.any((used) => used.trim() == trimmed)) {
      return '变体名称「$trimmed」已存在';
    }
    return null;
  }

  Future<void> _switchVariant(String nextId) async {
    if (nextId == _variant?.id || nextId == _id) return;
    final targetSuffix = keyboardVariantId(nextId);
    await _variantAction(() async {
      final target = targetSuffix != null ? '$_baseId#$targetSuffix' : nextId;
      await _load(target);
    });
  }

  Future<void> _addVariant() async {
    if (!_canAddVariant) return;
    await _variantAction(() async {
      final variants = _variants;
      final shown = _variant;
      final input = await showAppDialog<_AddVariantInput>(
        context,
        builder: (_) => _AddVariantPane(variants: variants, current: shown),
      );
      if (input == null || !mounted) return;
      await perform(() async {
        final sourceId = input.sourceId ?? _id;
        final result = await controller.addKeyboardVariant(
          sourceId,
          input.name,
          mainVariantName: input.mainVariantName,
          apply: false,
        );
        if (!mounted) return;
        await _load(result.openId);
        say('已添加变体「${input.name}」');
      });
    });
  }

  Future<void> _renameVariant() async {
    if (_variant == null) return;
    await _variantAction(() async {
      final latest = _variant;
      if (latest == null) return;
      final otherNames = [
        for (final v in _variants)
          if (v.id != latest.id) v.name,
      ];
      final next = await askText(
        context,
        title: '重命名变体',
        label: '名称',
        ok: '确定',
        value: latest.name,
        check: (text) => _checkVariantName(text, usedNames: otherNames),
      );
      if (next == null || next == latest.name.trim() || !mounted) return;
      await perform(() async {
        final result = await controller.renameKeyboardVariant(latest.id, next);
        if (!mounted) return;
        await _load(result.openId);
        say('已重命名为「$next」');
      });
    });
  }

  Future<void> _deleteVariant() async {
    if (_variant == null || _isMainVariant) return;
    await _variantAction(() async {
      final latest = _variant;
      if (latest == null || _isMainVariant) return;
      if (!await confirm(
        context,
        title: '删除变体「${latest.name}」？',
        ok: '删除',
        danger: true,
      )) {
        return;
      }
      if (!mounted) return;
      await perform(() async {
        final result = await controller.deleteKeyboardVariant(latest.id);
        if (!mounted) return;
        await _load(result.openId);
        say('已删除变体「${latest.name}」');
      });
    });
  }

  Future<void> _duplicate() async {
    if (!await _mayLeave() || !mounted) return;
    await perform(() async {
      final suffix = _variantId;
      final copy = await controller.duplicateKeyboardProfile(_baseId);
      if (!mounted) return;
      final nextId =
          suffix != null &&
              copy.variants.any((v) => keyboardVariantId(v.id) == suffix)
          ? '${copy.id}#$suffix'
          : copy.id;
      await _load(nextId);
      say('已创建副本「${copy.name}」');
    });
  }

  Future<void> _rename() => perform(() async {
    final name = await renameKeyboard(_baseId, _draft!.name);
    if (name != null && mounted) {
      setState(() => _draft!.layout['name'] = name);
    }
  });

  Future<void> _delete() => perform(() async {
    if (!await deleteKeyboard(_baseId, _draft!.name) || !mounted) return;
    Navigator.pop(context);
  });

  Future<void> _showLibrary() async {
    if (!await _mayLeave() || !mounted) return;
    final navigator = Navigator.of(context)..pop();
    if (!widget.fromLibrary) {
      await openKeyboardLibrary(navigator.context, controller);
    }
  }

  Future<void> _editJson() async {
    if (_editingLocked) return;
    final next = await showAppDialog<Map<String, dynamic>>(
      context,
      large: true,
      fullPage: true,
      builder: (_) =>
          _JsonPane(const JsonEncoder.withIndent('  ').convert(_draft!.layout)),
    );
    if (next != null && mounted) _change(() => _draft!.replaceLayout(next));
  }

  // -------------------------------------------------------- keys and rows

  static bool _isHandwritingKey(Map<String, dynamic>? key) =>
      key != null &&
      KeyboardDraft.commandOf(key['action'])?['type'] == 'handwriting';

  static int _handwritingKeyCount(KeyboardDraft draft) {
    var count = 0;
    for (final row in draft.rows) {
      for (final key in row) {
        if (_isHandwritingKey(key)) count++;
      }
    }
    return count;
  }

  Future<void> _deleteKey() async {
    if (_editingLocked) return;
    final draft = _draft!;
    final isLastPad =
        _isHandwritingKey(draft.key) && _handwritingKeyCount(draft) <= 1;
    if (await confirm(
      context,
      title: '删除按键「${draft.key?['label'] ?? ''}」？',
      text: isLastPad ? '这是键盘上唯一的手写区，删除后将没有手写输入区域。' : null,
      ok: '删键',
      danger: true,
    )) {
      _change(draft.deleteKey);
    }
  }

  Future<void> _deleteRow() async {
    if (_editingLocked) return;
    final draft = _draft!, row = draft.selected!.$1;
    if (await confirm(
      context,
      title: '删除第 ${row + 1} 行？',
      text: '这一行的 ${draft.rows[row].length} 个按键会一起删除。',
      ok: '删本行',
      danger: true,
    )) {
      _change(draft.deleteRow);
    }
  }

  /// Another key is selected afterwards.
  void _change(VoidCallback change) => _edit(() {
    change();
    _open = null;
  });

  late final _keyTools = <_Tool>[
    (
      id: 'left',
      label: '左移',
      icon: AppIcons.arrowLeft,
      run: () => _change(() => _draft!.moveKey(-1)),
      can: () => _draft!.canMoveLeft,
    ),
    (
      id: 'right',
      label: '右移',
      icon: AppIcons.arrowRight,
      run: () => _change(() => _draft!.moveKey(1)),
      can: () => _draft!.canMoveRight,
    ),
    (
      id: 'before',
      label: '左加键',
      icon: AppIcons.plus,
      run: () => _change(() => _draft!.insertKey(after: false)),
      can: () => true,
    ),
    (
      id: 'after',
      label: '右加键',
      icon: AppIcons.plus,
      run: () => _change(() => _draft!.insertKey(after: true)),
      can: () => true,
    ),
    (
      id: 'copy',
      label: '复制键',
      icon: AppIcons.copy,
      run: () => _change(_draft!.duplicateKey),
      can: () => true,
    ),
    (
      id: 'delete',
      label: '删键',
      icon: AppIcons.trash,
      run: _deleteKey,
      can: () => _draft!.canDeleteKey,
    ),
  ];
  late final _rowTools = <_Tool>[
    (
      id: 'row-above',
      label: '上加行',
      icon: AppIcons.rowInsertTop,
      run: () => _change(() => _draft!.insertRow(below: false)),
      can: () => true,
    ),
    (
      id: 'row-below',
      label: '下加行',
      icon: AppIcons.rowInsertBottom,
      run: () => _change(() => _draft!.insertRow(below: true)),
      can: () => true,
    ),
    (
      id: 'row-delete',
      label: '删本行',
      icon: AppIcons.rowRemove,
      run: _deleteRow,
      can: () => _draft!.canDeleteRow,
    ),
  ];

  static bool _deletes(_Tool tool) =>
      tool.icon == AppIcons.trash || tool.icon == AppIcons.rowRemove;

  /// Next to the name of the key, where there is no room for all of them.
  List<Widget> _smallTools({required bool phone}) {
    MenuEntry entry(_Tool tool) => MenuEntry(
      tool.label,
      icon: tool.icon,
      danger: _deletes(tool),
      onPress: !_editingLocked && tool.can() ? tool.run : null,
    );
    return [
      for (final tool in _keyTools)
        if (tool.id == 'left' ||
            tool.id == 'right' ||
            tool.id == 'copy' && !phone)
          AppIconButton(
            tool.icon,
            key: ValueKey('key-tool-${tool.id}'),
            label: tool.label,
            onPress: !_editingLocked && tool.can() ? tool.run : null,
          ),
      AppMenuButton(
        key: const ValueKey('key-tools'),
        label: '按键操作，更多',
        groups: [
          [
            for (final tool in _keyTools.skip(2))
              if (!_deletes(tool)) entry(tool),
          ],
          [
            for (final tool in _rowTools)
              if (!_deletes(tool)) entry(tool),
          ],
          [
            for (final tool in [..._keyTools, ..._rowTools])
              if (_deletes(tool)) entry(tool),
          ],
        ],
      ),
    ];
  }

  Widget _toolCard() {
    final palette = AppPalette.of(context);
    final groups = [('按键', _keyTools), ('行', _rowTools)];
    Widget row(String label, List<_Tool> tools) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s4,
        ),
        child: Row(
          spacing: AppSpace.s16,
          children: [
            Text(label, style: AppDensity.of(context).labelStyle),
            Expanded(
              child: ActionBar(
                alignment: WrapAlignment.end,
                children: [
                  for (final tool in tools)
                    AppButton(
                      tool.label,
                      key: ValueKey('key-tool-${tool.id}'),
                      rank: _deletes(tool)
                          ? ButtonRank.danger
                          : ButtonRank.secondary,
                      onPress: !_editingLocked && tool.can() ? tool.run : null,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return SurfaceCard(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              row(groups[0].$1, groups[0].$2),
              Stack(
                children: [
                  row(groups[1].$1, groups[1].$2),
                  Positioned(
                    left: AppSpace.s16,
                    right: AppSpace.s16,
                    top: 0,
                    height: 1,
                    child: ColoredBox(color: palette.line),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------- page

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final wide = width >= WidthClass.expanded;
    final draft = _draft;
    final stage = ExcludeFocus(
      excluding: _editingLocked,
      child: AbsorbPointer(
        absorbing: _editingLocked,
        child: EditorStage(
          controller: controller,
          draft: draft,
          mnemonics: _doc?.hasMnemonics ?? true,
          picking: _mode == _Mode.keys,
          onSelect: _select,
          onEdit: _change,
        ),
      ),
    );
    final modes = Segmented<_Mode>(
      key: const ValueKey('keyboard-editor-mode'),
      label: '编辑内容',
      full: wide,
      options: const {_Mode.keys: '编辑按键', _Mode.board: '整体布局'},
      value: _mode,
      onChanged: draft == null || _editingLocked
          ? null
          : (mode) => setState(() => _mode = mode),
    );
    final variantStrip = !_hasVariants
        ? null
        : _VariantStrip(
            keyboardId: _baseId,
            keyboardName: _title,
            variants: _variants,
            current: _variant,
            full: width == WidthClass.compact,
            enabled: draft != null && _free,
            canAdd: draft != null && _free && _canAddVariant,
            onSelect: _switchVariant,
            onAdd: _addVariant,
          );
    final phoneModesRow = Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpace.s8,
      runSpacing: AppSpace.s8,
      children: [modes, if (draft != null || _summary != null) _state()],
    );
    final banner = _failed
        ? null
        : wide
        ? (variantStrip == null && problemBanner == null
              ? null
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s12,
                  children: [?variantStrip, ?problemBanner],
                ))
        : variantStrip == null
        ? phoneModesRow
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s12,
            children: [variantStrip, phoneModesRow],
          );
    return LeaveGuard(
      dirty: () => _dirty || _saving || working || _acting,
      ask: _leave,
      child: PageScaffold(
        key: const ValueKey('keyboard-detail-page'),
        title: _title,
        onBack: () => Navigator.maybePop(context),
        gap: AppSpace.s16,
        actions: _failed ? const [] : _actions(wide: wide),
        banner: banner,
        sticky: wide || _failed
            ? null
            : problemBanner == null
            ? stage
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s12,
                children: [problemBanner!, stage],
              ),
        children: [
          if (_failed)
            AppCard(
              children: [
                EmptyState(
                  icon: AppIcons.alertCircle,
                  title: problem ?? '键盘加载失败',
                  actions: [AppButton('重试', onPress: () => _load(_id))],
                ),
              ],
            )
          else if (!wide)
            _panel(draft, width)
          else
            PageColumns(
              flex: const [7, 5],
              children: [
                StickySide(child: _side(stage, draft)),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s16,
                  children: [modes, _panel(draft, width)],
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// 未保存, 使用中, or the button that switches to this keyboard.
  Widget _state() {
    final name = _draft?.name ?? _summary?.name ?? '';
    return _dirty
        ? const StatusBadge('未保存', tone: Tone.warning)
        : _isCurrent
        ? const StatusBadge('使用中', tone: Tone.accent)
        : AppButton(
            '启用',
            key: const ValueKey('keyboard-apply'),
            semanticsLabel: '启用$name',
            busy: working,
            onPress: _doc != null && _free
                ? () => perform(() async {
                    await applyKeyboard(_id);
                    say('已启用当前键盘');
                  })
                : null,
          );
  }

  bool get _free => !working && !_saving && !_acting && !controller.busy;

  List<Widget> _actions({required bool wide}) {
    final doc = _doc, summary = _summary;
    if (doc == null && summary == null) return const [];
    final builtIn = doc?.builtIn ?? summary!.builtIn;
    final ready = doc != null;
    return [
      if (wide) ...[StatusBadge(builtIn ? '内置' : '自定义'), _state()],
      AppMenuButton(
        key: const ValueKey('keyboard-more'),
        label: '更多',
        groups: [
          [
            MenuEntry(
              '添加变体',
              icon: AppIcons.plus,
              onPress: ready && _free && _canAddVariant ? _addVariant : null,
            ),
            if (_hasVariants) ...[
              MenuEntry(
                '重命名变体',
                icon: AppIcons.pencil,
                onPress: ready && _free ? _renameVariant : null,
              ),
              MenuEntry(
                '删除变体',
                icon: AppIcons.trash,
                danger: true,
                onPress: ready && _free && !_isMainVariant
                    ? _deleteVariant
                    : null,
              ),
            ],
          ],
          ...keyboardMenu(
            free: ready && _free,
            builtIn: builtIn,
            onDuplicate: _duplicate,
            onRename: _rename,
            onShareToMarket: () => shareKeyboardToMarket(_baseId),
            onCopy: () => perform(() => exportKeyboard(_baseId, copy: true)),
            onExport: () => perform(() => exportKeyboard(_baseId)),
            onDelete: _delete,
            extra: [
              MenuEntry(
                '全部键盘',
                icon: AppIcons.layoutGrid,
                onPress: ready && _free ? _showLibrary : null,
              ),
              MenuEntry(
                '原始 JSON',
                icon: AppIcons.code,
                onPress: ready && _free ? _editJson : null,
              ),
            ],
          ),
        ],
      ),
      AppButton(
        builtIn ? '保存为自定义' : '保存',
        key: const ValueKey('keyboard-save'),
        rank: ButtonRank.primary,
        busy: _saving,
        onPress: ready && _dirty && _free ? _save : null,
      ),
    ];
  }

  Widget _panel(KeyboardDraft? draft, WidthClass width) {
    if (draft == null) {
      return const AppCard(children: [Skeleton(lines: 6, label: '正在加载键盘…')]);
    }
    final wide = width >= WidthClass.expanded;
    final content = _mode == _Mode.keys
        ? KeyPanel(
            draft: draft,
            edit: _edit,
            tab: _tab,
            onTab: (tab) => setState(() {
              _tab = tab;
              _open = null;
            }),
            open: _open,
            onOpen: (open) => setState(() => _open = open),
            tools: wide
                ? const []
                : _smallTools(phone: width == WidthClass.compact),
            withActions: !wide,
            flickKeysEnabled:
                widget.controller.androidSettings?.flickKeysEnabled ?? true,
          )
        : wide
        ? BoardPanel(draft: draft, edit: _edit)
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s24,
            children: [
              BoardSizes(draft: draft, edit: _edit),
              BoardPanel(draft: draft, edit: _edit),
            ],
          );
    return ExcludeFocus(
      excluding: _editingLocked,
      child: AbsorbPointer(absorbing: _editingLocked, child: content),
    );
  }

  Widget _side(Widget stage, KeyboardDraft? draft) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        stage,
        if (draft != null)
          ExcludeFocus(
            excluding: _editingLocked,
            child: AbsorbPointer(
              absorbing: _editingLocked,
              child: _mode == _Mode.board
                  ? BoardSizes(draft: draft, edit: _edit)
                  : draft.key == null
                  ? const SizedBox.shrink()
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: AppSpace.s16,
                      children: [
                        _toolCard(),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: AppSpace.s8,
                          children: [
                            const SectionHeader(title: '动作'),
                            SurfaceCard(
                              children: commandRowList(
                                palette,
                                actionRows(
                                  draft: draft,
                                  edit: _edit,
                                  open: _open,
                                  onOpen: (open) =>
                                      setState(() => _open = open),
                                  flickKeysEnabled:
                                      widget
                                          .controller
                                          .androidSettings
                                          ?.flickKeysEnabled ??
                                      true,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
            ),
          ),
      ],
    );
  }
}

typedef _AddVariantInput = ({
  String name,
  String? sourceId,
  String? mainVariantName,
});

/// Horizontal single-line variant switcher followed by the `+` add button.
class _VariantStrip extends StatelessWidget {
  const _VariantStrip({
    required this.keyboardId,
    required this.keyboardName,
    required this.variants,
    required this.current,
    required this.full,
    required this.enabled,
    required this.canAdd,
    required this.onSelect,
    required this.onAdd,
  });

  final String keyboardId, keyboardName;
  final List<KeyboardVariantSummaryDto> variants;
  final KeyboardVariantSummaryDto? current;
  final bool full, enabled, canAdd;
  final ValueChanged<String> onSelect;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final options = {for (final v in variants) v.id: v.name};
    final addButton = AppIconButton(
      AppIcons.plus,
      key: const ValueKey('keyboard-variant-add-button'),
      label: '添加变体',
      rank: ButtonRank.secondary,
      onPress: canAdd ? onAdd : null,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final density = AppDensity.of(context);
        final availWidth = math.max(
          0.0,
          box.maxWidth - density.control - AppSpace.s8,
        );
        final naturalWidth = Segmented.widthOf(context, options.values);
        final control = Segmented<String>(
          key: ValueKey('keyboard-editor-variants-$keyboardId'),
          label: '$keyboardName变体',
          full: full && naturalWidth <= availWidth,
          options: options,
          value: current?.id,
          onChanged: enabled ? onSelect : null,
        );
        final strip = ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(
            dragDevices: PointerDeviceKind.values.toSet(),
            scrollbars: false,
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: full && naturalWidth <= availWidth
                ? SizedBox(width: availWidth, child: control)
                : control,
          ),
        );
        return Row(
          spacing: AppSpace.s8,
          children: [
            if (full) Expanded(child: strip) else Flexible(child: strip),
            addButton,
          ],
        );
      },
    );
  }
}

class _AddVariantPane extends StatefulWidget {
  const _AddVariantPane({required this.variants, required this.current});

  final List<KeyboardVariantSummaryDto> variants;
  final KeyboardVariantSummaryDto? current;

  @override
  State<_AddVariantPane> createState() => _AddVariantPaneState();
}

class _AddVariantPaneState extends State<_AddVariantPane> {
  final _name = TextEditingController();
  final _mainName = TextEditingController();
  late String? _sourceId =
      widget.current?.id ?? widget.variants.firstOrNull?.id;
  String? _nameError;
  String? _mainNameError;

  bool get _hasVariants => widget.variants.isNotEmpty;

  @override
  void dispose() {
    _name.dispose();
    _mainName.dispose();
    super.dispose();
  }

  Map<String, String> get _orderedSourceOptions {
    final ordered = <String, String>{};
    if (widget.current case final shown?) {
      ordered[shown.id] = shown.name;
    }
    for (final v in widget.variants) {
      ordered.putIfAbsent(v.id, () => v.name);
    }
    return ordered;
  }

  void _submit() {
    final name = _name.text.trim();
    final mainName = _mainName.text.trim();
    String? nameError;
    String? mainError;

    if (_hasVariants) {
      nameError = _KeyboardDetailPageState._checkVariantName(
        name,
        usedNames: widget.variants.map((v) => v.name),
      );
    } else {
      nameError = _KeyboardDetailPageState._checkVariantName(
        name,
        usedNames: const [],
      );
      mainError = _KeyboardDetailPageState._checkVariantName(
        mainName,
        usedNames: const [],
        emptyMessage: '请填写现有布局的名称',
      );
      if (nameError == null && mainError == null && name == mainName) {
        nameError = '变体名称不能与现有布局重名';
      }
    }

    if (nameError != null || mainError != null) {
      setState(() {
        _nameError = nameError;
        _mainNameError = mainError;
      });
      return;
    }

    Navigator.pop<_AddVariantInput>(context, (
      name: name,
      sourceId: _hasVariants ? _sourceId : null,
      mainVariantName: _hasVariants ? null : mainName,
    ));
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: '添加变体',
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton('添加', rank: ButtonRank.primary, onPress: _submit),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        AppTextField(
          key: const ValueKey('variant-name-input'),
          label: '名称',
          controller: _name,
          autofocus: true,
          error: _nameError,
          textInputAction: _hasVariants
              ? TextInputAction.done
              : TextInputAction.next,
          onChanged: (_) {
            if (_nameError != null) setState(() => _nameError = null);
          },
          onSubmitted: _hasVariants ? (_) => _submit() : null,
        ),
        if (_hasVariants)
          AppSelect<String>(
            key: const ValueKey('variant-source-select'),
            label: '从哪个变体开始',
            showLabel: true,
            options: _orderedSourceOptions,
            value: _sourceId,
            onChanged: (value) => setState(() => _sourceId = value),
          )
        else
          AppTextField(
            key: const ValueKey('variant-main-name-input'),
            label: '现有布局的名称',
            controller: _mainName,
            error: _mainNameError,
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_mainNameError != null) setState(() => _mainNameError = null);
            },
            onSubmitted: (_) => _submit(),
          ),
      ],
    ),
  );
}

typedef _Tool = ({
  String id,
  String label,
  IconData icon,
  VoidCallback run,
  bool Function() can,
});

/// The whole layout as text.
class _JsonPane extends StatefulWidget {
  const _JsonPane(this.text);
  final String text;

  @override
  State<_JsonPane> createState() => _JsonPaneState();
}

class _JsonPaneState extends State<_JsonPane> {
  late final _text = TextEditingController(text: widget.text);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _apply() {
    try {
      final layout = jsonDecode(_text.text) as Map<String, dynamic>;
      if (layout['rows'] case [_, ...]) return Navigator.pop(context, layout);
      setState(() => _error = '必须包含非空 rows 字段');
    } catch (failure) {
      setState(() => _error = 'JSON 解析失败：$failure');
    }
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: '编辑原始布局 JSON',
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton('应用到预览', rank: ButtonRank.primary, onPress: _apply),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        SizedBox(
          height: 360,
          child: DefaultTextStyle.merge(
            style: TextStyle(
              fontFamily: 'Menlo',
              fontFamilyFallback: [
                'Consolas',
                'monospace',
                ...?DefaultTextStyle.of(context).style.fontFamilyFallback,
              ],
            ),
            child: AppTextField(
              key: const ValueKey('keyboard-json'),
              label: '布局 JSON',
              hideLabel: true,
              controller: _text,
              autocorrect: false,
              expands: true,
            ),
          ),
        ),
        if (_error case final error?)
          Semantics(
            liveRegion: true,
            child: Text(
              error,
              style: AppType.caption.copyWith(
                color: AppPalette.of(context).error,
              ),
            ),
          ),
      ],
    ),
  );
}
