import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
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
  Map<String, dynamic>? previewTheme,
  String? schemeName,
}) => openEditor(
  context,
  controller,
  (work) => KeyboardDetailPage(
    controller: controller,
    work: work,
    initialKeyboardId: id,
    fromLibrary: fromLibrary,
    previewTheme: previewTheme,
    schemeName: schemeName,
  ),
);

Future<void> showKeyboardDetailPage(
  BuildContext context, {
  required AppController controller,
  Map<String, dynamic>? previewTheme,
  String? schemeName,
}) => openKeyboardEditor(
  context,
  controller,
  previewTheme: previewTheme,
  schemeName: schemeName,
);

enum _Mode { keys, board }

/// The editor of one keyboard: a live keyboard, and the settings of the
/// selected key or of the whole layout.
class KeyboardDetailPage extends StatefulWidget {
  const KeyboardDetailPage({
    super.key,
    required this.controller,
    this.work,
    this.initialKeyboardId,
    this.fromLibrary = false,
    this.previewTheme,
    this.schemeName,
  });

  final AppController controller;
  final UnsavedWork? work;
  final String? initialKeyboardId;

  /// The library lies below this page.
  final bool fromLibrary;

  /// Without them the page shows the saved input theme.
  final Map<String, dynamic>? previewTheme;
  final String? schemeName;

  @override
  State<KeyboardDetailPage> createState() => _KeyboardDetailPageState();
}

class _KeyboardDetailPageState extends State<KeyboardDetailPage>
    with KeyboardActions {
  @override
  late final controller = widget.controller;
  late final _work = (widget.work ?? UnsavedWork())..save = _save;

  /// The keyboard to load, also after a failure.
  late String _id =
      widget.initialKeyboardId ??
      controller.keyboards.where((k) => k.current).firstOrNull?.id ??
      controller.keyboards.firstOrNull?.id ??
      'keytao.qwerty26';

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

  KeyboardSummaryDto? get _summary =>
      controller.keyboards.where((k) => k.id == _id).firstOrNull;

  bool get _isCurrent => _summary?.current ?? _doc?.current ?? false;

  /// Also runs after the page is gone.
  void _update(VoidCallback change) => mounted ? setState(change) : change();

  Future<void> _load(String id, {KeyboardDraft? resume}) async {
    setState(() {
      _id = id;
      _failed = false;
      problem = null;
      if (resume == null) _doc = _draft = null;
    });
    try {
      final doc = await controller.getKeyboardDocument(id);
      final draft = KeyboardDraft(
        doc.id,
        doc.layoutJson,
        english: resume?.english ?? false,
      );
      if (resume != null) draft.resume(resume);
      if (!mounted) return;
      setState(() {
        _id = doc.id;
        _doc = doc;
        _draft = draft;
        if (resume == null) _open = null;
        _sync();
      });
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        problem = errorText(failure);
        _failed = _draft == null;
      });
    }
  }

  void _sync() => _work
    ..dirty = _draft?.dirty ?? false
    ..name = _draft?.name ?? '';

  void _edit(VoidCallback change) => setState(() {
    change();
    _sync();
  });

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
      final saved = await controller.saveKeyboardDocument(
        draft.id,
        jsonEncode(draft.layout),
        apply: true,
      );
      _work.dirty = draft.dirty = false;
      if (mounted) await _load(saved.id, resume: draft);
      controller.showToast(
        saved.id == draft.id
            ? '已保存「${saved.name}」'
            : '已保存为自定义键盘「${saved.name}」${saved.current ? '并启用' : ''}',
      );
      return true;
    } catch (failure) {
      // Without the page the question for it says what went wrong.
      if (!mounted) rethrow;
      setState(() => problem = errorText(failure));
      return false;
    } finally {
      _update(() => _saving = false);
    }
  }

  Future<void> _duplicate() async {
    if (!await mayLeave(context, _work) || !mounted) return;
    await perform(() async {
      final copy = await controller.duplicateKeyboardProfile(_id);
      if (!mounted) return;
      await _load(copy.id);
      say('已创建副本「${copy.name}」');
    });
  }

  Future<void> _rename() => perform(() async {
    final name = await renameKeyboard(_id, _draft!.name);
    if (name != null && mounted) {
      setState(() => _draft!.layout['name'] = name);
      _sync();
    }
  });

  Future<void> _delete() => perform(() async {
    if (!await deleteKeyboard(_id, _draft!.name) || !mounted) return;
    _work.dirty = _draft!.dirty = false;
    Navigator.pop(context);
  });

  Future<void> _showLibrary() async {
    if (!await mayLeave(context, _work) || !mounted) return;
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
    if (next != null && mounted) _edit(() => _draft!.replaceLayout(next));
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
      icon: AppIcons.plus,
      run: () => _change(() => _draft!.insertRow(below: false)),
      can: () => true,
    ),
    (
      id: 'row-below',
      label: '下加行',
      icon: AppIcons.plus,
      run: () => _change(() => _draft!.insertRow(below: true)),
      can: () => true,
    ),
    (
      id: 'row-delete',
      label: '删本行',
      icon: AppIcons.trash,
      run: _deleteRow,
      can: () => _draft!.canDeleteRow,
    ),
  ];

  static bool _deletes(_Tool tool) => tool.icon == AppIcons.trash;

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

  Widget _toolCard() => SettingGroup(
    children: [
      for (final (label, tools) in [('按键', _keyTools), ('行', _rowTools)])
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpace.s16,
            vertical: AppSpace.s8,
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
    ],
  );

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
      previewTheme: widget.previewTheme,
      schemeName: widget.schemeName,
    );
    final modes = Segmented<_Mode>(
      key: const ValueKey('keyboard-editor-mode'),
      label: '编辑内容',
      full: wide,
      options: const {_Mode.keys: '编辑按键', _Mode.board: '整体布局'},
      value: _mode,
      onChanged: draft == null ? null : (mode) => setState(() => _mode = mode),
    );
    return PopScope(
      canPop: !_work.dirty,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || !await mayLeave(context, _work)) return;
        if (context.mounted) Navigator.pop(context);
      },
      child: PageScaffold(
        key: const ValueKey('keyboard-detail-page'),
        title: switch (draft?.name ?? _summary?.name) {
          null || '' => '键盘详情与编辑',
          final name => name,
        },
        onBack: () => Navigator.maybePop(context),
        actions: _failed ? const [] : _actions(wide: wide),
        banner: _failed
            ? null
            : wide
            ? problemBanner
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s16,
                children: [
                  ?problemBanner,
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpace.s8,
                    runSpacing: AppSpace.s8,
                    children: [modes, if (draft != null) _state()],
                  ),
                ],
              ),
        sticky: wide || _failed ? null : stage,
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
  Widget _state() => _work.dirty
      ? const StatusBadge('未保存', tone: Tone.warning)
      : _isCurrent
      ? const StatusBadge('使用中', tone: Tone.accent)
      : AppButton(
          '启用',
          key: const ValueKey('keyboard-apply'),
          semanticsLabel: '启用${_draft!.name}',
          busy: working,
          onPress: _free
              ? () => perform(() async {
                  await applyKeyboard(_id);
                  say('已启用当前键盘');
                })
              : null,
        );

  bool get _free => !working && !_saving && !controller.busy;

  List<Widget> _actions({required bool wide}) {
    final doc = _doc;
    if (doc == null) return const [];
    return [
      if (wide) ...[StatusBadge(doc.builtIn ? '内置' : '自定义'), _state()],
      AppMenuButton(
        key: const ValueKey('keyboard-more'),
        label: '更多',
        groups: keyboardMenu(
          free: _free,
          builtIn: doc.builtIn,
          onDuplicate: _duplicate,
          onRename: _rename,
          onCopy: () => perform(() => exportKeyboard(_id, copy: true)),
          onExport: () => perform(() => exportKeyboard(_id)),
          onDelete: _delete,
          extra: [
            MenuEntry(
              '全部键盘',
              icon: AppIcons.keyboard,
              onPress: _free ? _showLibrary : null,
            ),
            MenuEntry('原始 JSON', icon: AppIcons.code, onPress: _editJson),
          ],
        ),
      ),
      AppButton(
        doc.builtIn ? '保存为自定义' : '保存',
        key: const ValueKey('keyboard-save'),
        rank: ButtonRank.primary,
        busy: _saving,
        onPress: _work.dirty && !working ? _save : null,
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

  Widget _side(Widget stage, KeyboardDraft? draft) => Column(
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
          SettingGroup(
            title: '动作',
            children: actionRows(
              draft: draft,
              edit: _edit,
              open: _open,
              onOpen: (open) => setState(() => _open = open),
            ),
          ),
        ],
    ],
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
        lines: 16,
        error: _error,
      ),
    ),
  );
}
