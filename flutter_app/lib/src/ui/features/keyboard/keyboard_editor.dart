import 'dart:convert';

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
    final board =
        controller.keyboards.where((k) => k.current).firstOrNull ??
        controller.keyboards.firstOrNull;
    if (board == null) return 'keytao.qwerty26';
    return activeVariantOf(board)?.id ?? board.id;
  }();

  KeyboardDocumentDto? _doc;
  KeyboardDraft? _draft;
  bool _failed = false, _saving = false;

  _Mode _mode = _Mode.keys;
  KeyTab _tab = KeyTab.show;
  String? _open;

  @override
  void initState() {
    super.initState();
    _load(_id);
  }

  String get _baseId => keyboardBaseId(_id);

  String? get _variantId => keyboardVariantId(_id);

  KeyboardSummaryDto? get _summary =>
      controller.keyboards.where((k) => k.id == _baseId).firstOrNull;

  KeyboardVariantSummaryDto? get _variant {
    final summary = _summary;
    if (summary == null || summary.variants.isEmpty) return null;
    return variantOf(summary, _id);
  }

  String get _title {
    final baseName = _draft?.name ?? _summary?.name ?? _doc?.name;
    if (baseName == null || baseName.isEmpty) return '键盘详情与编辑';
    final variantName = _variant?.name;
    return keyboardVariantDisplayName(baseName, variantName);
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
    _update(() {
      _id = id;
      _failed = false;
      problem = null;
      if (sent == null) _doc = _draft = null;
    });
    try {
      final doc = await controller.getKeyboardDocument(id);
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
      _update(() {
        problem = errorText(failure);
        _failed = _draft == null;
      });
    }
  }

  void _edit(VoidCallback change) => setState(change);

  void _select(VoidCallback change) => setState(() {
    final before = _draft!.scope;
    change();
    if (_draft!.scope != before) _open = null;
  });

  Future<bool> _save() async {
    final draft = _draft;
    if (draft == null || _saving) return false;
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
      _update(() => _saving = false);
    }
  }

  Future<bool> _mayLeave() async =>
      !_dirty || await mayLeave(context, _draft!.name, save: _save);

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

  Future<void> _deleteKey() async {
    final draft = _draft!;
    if (await confirm(
      context,
      title: '删除按键「${draft.key?['label'] ?? ''}」？',
      ok: '删键',
      danger: true,
    )) {
      _change(draft.deleteKey);
    }
  }

  Future<void> _deleteRow() async {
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
      onPress: tool.can() ? tool.run : null,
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
            onPress: tool.can() ? tool.run : null,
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
                      onPress: tool.can() ? tool.run : null,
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
    final stage = EditorStage(
      controller: controller,
      draft: draft,
      mnemonics: _doc?.hasMnemonics ?? true,
      picking: _mode == _Mode.keys,
      onSelect: _select,
      onEdit: _change,
    );
    final modes = Segmented<_Mode>(
      key: const ValueKey('keyboard-editor-mode'),
      label: '编辑内容',
      full: wide,
      options: const {_Mode.keys: '编辑按键', _Mode.board: '整体布局'},
      value: _mode,
      onChanged: draft == null ? null : (mode) => setState(() => _mode = mode),
    );
    return LeaveGuard(
      dirty: () => _dirty || _saving,
      ask: () async => !_saving && await _mayLeave(),
      child: PageScaffold(
        key: const ValueKey('keyboard-detail-page'),
        title: _title,
        onBack: () => Navigator.maybePop(context),
        gap: AppSpace.s16,
        actions: _failed ? const [] : _actions(wide: wide),
        banner: _failed
            ? null
            : wide
            ? problemBanner
            : Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpace.s8,
                runSpacing: AppSpace.s8,
                children: [
                  modes,
                  if (draft != null || _summary != null) _state(),
                ],
              ),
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

  bool get _free => !working && !_saving && !controller.busy;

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
        groups: keyboardMenu(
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
              onPress: ready ? _editJson : null,
            ),
          ],
        ),
      ),
      AppButton(
        builtIn ? '保存为自定义' : '保存',
        key: const ValueKey('keyboard-save'),
        rank: ButtonRank.primary,
        busy: _saving,
        onPress: ready && _dirty && !working ? _save : null,
      ),
    ];
  }

  Widget _panel(KeyboardDraft? draft, WidthClass width) {
    if (draft == null) {
      return const AppCard(children: [Skeleton(lines: 6, label: '正在加载键盘…')]);
    }
    final wide = width >= WidthClass.expanded;
    if (_mode == _Mode.keys) {
      return KeyPanel(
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
      );
    }
    final board = BoardPanel(draft: draft, edit: _edit);
    if (wide) return board;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        BoardSizes(draft: draft, edit: _edit),
        board,
      ],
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
          if (_mode == _Mode.board)
            BoardSizes(draft: draft, edit: _edit)
          else if (draft.key != null) ...[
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
                      onOpen: (open) => setState(() => _open = open),
                      flickKeysEnabled:
                          widget.controller.androidSettings?.flickKeysEnabled ??
                          true,
                    ),
                  ),
                ),
              ],
            ),
          ],
      ],
    );
  }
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
