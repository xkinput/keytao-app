import 'package:material_ui/material_ui.dart';

import '../../../../app/controller.dart';
import '../../../app_icons.dart';
import '../../../components/components.dart';
import '../../../shell_frame.dart' show LeaveGuard;
import '../../search/search_match.dart'
    show matchesSearch, themeFieldSearchTexts;
import '../../search/search_reveal.dart' show SearchReveal;
import '../pinned_columns.dart';
import '../storage_missing.dart';
import '../theme_actions.dart';
import '../theme_library.dart';
import 'field_grid.dart';
import 'theme_draft.dart';
import 'theme_editor_stage.dart';
import 'theme_fields.dart';

/// 保存: writes the draft and says what became of it.
Future<bool> saveThemeDraft(BuildContext context, ThemeDraft draft) async {
  final builtIn = draft.builtIn;
  final saved = await draft.save();
  if (saved && context.mounted) {
    showToast(
      context,
      // The core keeps the themes of the App as they are.
      builtIn ? '已保存为我的主题「${draft.name}」' : '已保存「${draft.name}」',
    );
  }
  return saved;
}

/// Asks what to do with the changes before the theme is left. False means that
/// the editor stays. Changes that are given up are still in the draft.
Future<bool> leaveThemeDraft(BuildContext context, ThemeDraft draft) async {
  await draft.idle;
  if (!draft.dirty) return true;
  if (!context.mounted) return false;
  final save = await showAppDialog<bool>(
    context,
    builder: (context) => ListenableBuilder(
      listenable: draft,
      builder: (context, _) => DialogPane(
        title: '保存对主题的修改？',
        actions: [
          AppButton('取消', onPress: () => Navigator.pop(context)),
          AppButton(
            '放弃修改',
            rank: ButtonRank.danger,
            onPress: () => Navigator.pop(context, false),
          ),
          AppButton(
            '保存',
            rank: ButtonRank.primary,
            onPress: draft.canSave ? () => Navigator.pop(context, true) : null,
          ),
        ],
        child: Text('「${draft.name}」有 ${draft.changes} 处修改还没有保存。'),
      ),
    ),
  );
  if (save == null || !context.mounted) return false;
  return !save || await saveThemeDraft(context, draft);
}

/// 编辑主题: one category of settings at a time next to the preview.
class ThemeEditorPage extends StatefulWidget {
  const ThemeEditorPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<ThemeEditorPage> createState() => _ThemeEditorPageState();
}

class _ThemeEditorPageState extends State<ThemeEditorPage> {
  final _search = TextEditingController();
  final _focus = FocusNode(debugLabel: 'theme field');
  final _top = GlobalKey();
  final _keys = <ThemeField, GlobalKey>{};

  /// The open category of PC and 移动端.
  final _open = {false: 0, true: 1};

  late final _draft = ThemeDraft(widget.controller);
  late final _reveal = SearchReveal.of(widget.controller);
  List<ThemeCategory> get _categories => themeCategories(mobile: _draft.mobile);
  ThemeCategory get _category => _categories[_open[_draft.mobile]!];
  String get _query => _search.text.trim();

  late int _failures;

  @override
  void initState() {
    super.initState();
    _failures = _draft.failures;
    _draft.addListener(_showFailure);
    _reveal.enterThemeEditor();
    _reveal.addListener(_onReveal);
    _applyReveal(fromInit: true);
  }

  @override
  void dispose() {
    _reveal.removeListener(_onReveal);
    _reveal.leaveThemeEditor();
    _draft.dispose();
    _search.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onReveal() => _applyReveal();

  void _applyReveal({bool fromInit = false}) {
    final target = _reveal.revealedThemeField;
    if (target == null) return;
    final categories = themeCategories(mobile: target.mobile);
    var catIndex = _open[target.mobile] ?? 0;
    for (final (index, category) in categories.indexed) {
      if (category.fields.any(
        (field) =>
            field.path == target.path || field.paths.contains(target.path),
      )) {
        catIndex = index;
        break;
      }
    }
    _draft.showPlatform(mobile: target.mobile);
    _open[target.mobile] = catIndex;
    _draft.open(null);
    _search.clear();
    _reveal.clearRevealedThemeField();
    if (!fromInit && mounted) setState(() {});
  }

  void _show(ThemeCategory category) {
    setState(() {
      _search.clear();
      _open[_draft.mobile] = _categories.indexOf(category);
    });
    _draft.open(null);
    _toTop();
  }

  void _showFailure() {
    if (_failures == _draft.failures) return;
    _failures = _draft.failures;
    _toTop();
  }

  /// Where the settings of a category start, and where a failure stands.
  void _toTop() {
    if (_top.currentContext case final top?) {
      Scrollable.maybeOf(top)?.position.jumpTo(0);
    }
  }

  /// Opens the setting at [path], for a part of the preview.
  void _openField(String path) {
    final draft = _draft;
    if (!draft.enabled || !draft.supports(path)) return;
    final active = draft.active;
    // A key only plays its effect while the effects are edited.
    if (path.startsWith('mobile.keyboard.key') &&
        (_query.isEmpty && _category.tool == PreviewTool.demo ||
            active != null && isPressEffect(active))) {
      return;
    }
    // Another key of the same kind has the same settings.
    if (active != null && previewPart(active) == previewPart(path)) return;
    for (final category in _categories) {
      final field = category.fields
          .where((field) => field.paths.contains(path))
          .firstOrNull;
      if (field == null) continue;
      if (category != _category || _query.isNotEmpty) _show(category);
      draft.open(field);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = _keys[field]?.currentContext;
        if (!mounted || target == null || draft.opened != field) return;
        _focus.requestFocus();
        Scrollable.ensureVisible(
          target,
          alignment: .15,
          duration: AppMotion.of(context, AppMotion.slow),
          curve: AppMotion.ease,
        );
      });
      return;
    }
  }

  /// Saves the changes or gives them up. False when the user goes on editing.
  Future<bool> _settle() async {
    if (!await leaveThemeDraft(context, _draft) || !mounted) return false;
    if (_draft.dirty) _draft.discard();
    return true;
  }

  Future<void> _switchTheme() async {
    if (!await _settle() || !mounted) return;
    await showAppDialog<void>(
      context,
      large: true,
      fullPage: true,
      builder: (context) => DialogPane(
        title: '主题库',
        actions: [
          AppButton(
            '完成',
            rank: ButtonRank.primary,
            onPress: () => Navigator.pop(context),
          ),
        ],
        child: ThemeLibrarySection(controller: _draft.controller),
      ),
    );
  }

  /// Something with the saved theme, not with the draft.
  Future<void> _act(Future<void> Function() action) async {
    try {
      await action();
    } catch (failure) {
      _draft.fail(failure);
    }
  }

  Future<void> _rename() => _act(() async {
    final id = await _draft.libraryId();
    if (!mounted) return;
    // It was edited by hand and has no file of its own yet.
    if (id.startsWith('keytao.')) throw StateError('内置主题不能重命名');
    await renameTheme(context, _draft.controller, id: id, name: _draft.name);
  });

  /// What is shared is the saved theme.
  Future<void> _share({bool copy = false}) => _act(() async {
    if (!await _settle()) return;
    final id = await _draft.libraryId();
    if (mounted) await shareTheme(context, _draft.controller, id, copy: copy);
  });

  @override
  Widget build(BuildContext context) => LeaveGuard(
    dirty: () => _draft.dirty || _draft.saving,
    ask: () => leaveThemeDraft(context, _draft),
    child: ListenableBuilder(
      listenable: Listenable.merge([_draft, _search]),
      builder: (context, _) => _page(context),
    ),
  );

  Widget _page(BuildContext context) {
    final draft = _draft, wide = WidthClass.of(context) >= WidthClass.expanded;
    final loaded = draft.view != null;
    final failed = !loaded && draft.error != null;
    final empty = !draft.storageReady || failed;
    final notice = draft.error == null
        ? null
        : NoticeBanner(
            tone: Tone.error,
            title: failed ? '主题读取失败' : '修改没有完成',
            description: draft.error,
            actions: [
              if (failed)
                AppButton('重试', icon: AppIcons.refresh, onPress: draft.retry),
            ],
            onDismiss: failed ? null : draft.clearError,
          );
    final fields = [
      AppTextField(
        key: _top,
        label: '搜索设置',
        hideLabel: true,
        placeholder: '搜索设置',
        icon: AppIcons.search,
        controller: _search,
        textInputAction: TextInputAction.search,
        trailing: _search.text.isEmpty
            ? null
            : AppIconButton(
                AppIcons.x,
                label: '清除搜索',
                onPress: _search.clear,
              ),
      ),
      if (loaded)
        _stack(_fields(), AppSpace.s24)
      else
        const Skeleton(lines: 6),
    ];
    return PageScaffold(
      title: '编辑主题',
      onBack: () => Navigator.maybePop(context),
      actions: empty ? const [] : _actions(context),
      banner: empty
          ? null
          : wide
          ? notice
          : _stack([?notice, _bar(draft)], AppSpace.s16),
      form: empty,
      gap: AppSpace.s16,
      sticky: empty || wide ? null : _stage([_categorySelect()]),
      sliver: empty || !wide
          ? null
          : PinnedColumns(
              glass: false,
              columns: [
                (
                  flex: 5,
                  pinned: _stack([
                    _bar(draft),
                    _stage(),
                    _categoryCard(context),
                  ], AppSpace.s16),
                  body: null,
                ),
                (flex: 7, pinned: null, body: _stack(fields, AppSpace.s16)),
              ],
            ),
      children: [
        if (!draft.storageReady)
          StorageMissing(controller: draft.controller)
        else if (failed)
          ?notice
        else if (!empty && !wide)
          _stack(fields, AppSpace.s16),
      ],
    );
  }

  static Widget _stack(List<Widget> children, double spacing) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: spacing,
    children: children,
  );

  List<Widget> _actions(BuildContext context) {
    final draft = _draft, c = draft.controller, ready = draft.enabled;
    return [
      AppMenuButton(
        label: '主题，更多',
        groups: [
          [
            MenuEntry(
              '切换主题',
              icon: AppIcons.palette,
              onPress: ready ? _switchTheme : null,
            ),
            MenuEntry(
              '重命名',
              icon: AppIcons.pencil,
              onPress: ready && !draft.builtIn && c.canSaveTheme
                  ? _rename
                  : null,
            ),
          ],
          [
            MenuEntry(
              '复制分享串',
              icon: AppIcons.copy,
              onPress: ready ? () => _share(copy: true) : null,
            ),
            MenuEntry(
              '导出文件',
              icon: AppIcons.upload,
              onPress: ready ? _share : null,
            ),
          ],
          [
            MenuEntry(
              '放弃修改',
              icon: AppIcons.arrowBackUp,
              onPress: ready && draft.dirty ? draft.discard : null,
            ),
          ],
        ],
      ),
      AppButton(
        '保存',
        rank: ButtonRank.primary,
        busy: draft.saving,
        onPress: draft.canSave ? () => saveThemeDraft(context, draft) : null,
      ),
    ];
  }

  Widget _stage([List<Widget> controls = const []]) => ThemeEditorStage(
    draft: _draft,
    onOpen: _openField,
    toolbar: _category.fields.first.path.startsWith(toolbarPath),
    controls: controls,
  );

  Widget _bar(ThemeDraft draft) => Row(
    spacing: AppSpace.s8,
    children: [
      Expanded(
        child: Segmented(
          label: '平台',
          full: true,
          options: const {false: 'PC', true: '移动端'},
          value: draft.mobile,
          onChanged: (mobile) => draft.showPlatform(mobile: mobile),
        ),
      ),
      Expanded(
        child: Segmented<String>(
          label: '编辑目标',
          full: true,
          options: {
            for (final target in draft.targets)
              target: target == 'dark' ? '深色' : '浅色',
          },
          value: draft.target,
          onChanged: draft.view == null
              ? null
              : (target) => draft.target = target,
        ),
      ),
    ],
  );

  Widget _categorySelect() => AppSelect<ThemeCategory>(
    label: '设置分类',
    options: {
      for (final category in _categories)
        category: switch (_draft.changesIn(category)) {
          0 => category.label,
          final changes => '${category.label}（已改 $changes）',
        },
    },
    value: _category,
    onChanged: _show,
  );

  Widget _categoryCard(BuildContext context) {
    final palette = AppPalette.of(context);
    Widget entry(ThemeCategory category) {
      final current = _query.isEmpty && category == _category;
      final changes = _draft.changesIn(category);
      return Pressable(
        label: changes == 0 ? category.label : '${category.label}，已改 $changes',
        selected: current,
        onPress: () => _show(category),
        builder: (context, state) => Container(
          constraints: BoxConstraints(
            minHeight: AppDensity.of(context).control,
          ),
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
          decoration: AppDecoration(
            gradient: current ? palette.softFill : null,
            color: state == PressState.hovered && !current
                ? palette.hover
                : null,
            radius: AppRadius.sm,
          ),
          child: Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: Text(
                  category.label,
                  style: (current ? AppType.strong : AppType.body).copyWith(
                    color: current ? palette.onAccentSoft : palette.muted,
                  ),
                ),
              ),
              if (changes > 0) StatusBadge('$changes', tone: Tone.accent),
            ],
          ),
        ),
      );
    }

    final categories = _categories;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '设置分类',
      child: Container(
        padding: const EdgeInsets.all(AppSpace.s8),
        decoration: AppDecoration(
          color: palette.surfaceFill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s4,
          children: [
            for (var at = 0; at < categories.length; at += 2)
              Row(
                spacing: AppSpace.s4,
                children: [
                  for (final index in [at, at + 1])
                    Expanded(
                      child: index < categories.length
                          ? entry(categories[index])
                          : const SizedBox.shrink(),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  bool _matches(ThemeCategory category, ThemeField field) {
    if (field.onlyWith case final other?) {
      if ((_draft.value(other) as String? ?? 'none') == 'none') return false;
    }
    return _query.isEmpty
        ? category == _category
        : matchesSearch(_query, themeFieldSearchTexts(category, field));
  }

  int _otherHalfCount() {
    if (_query.isEmpty) return 0;
    var count = 0;
    for (final category in themeCategories(mobile: !_draft.mobile)) {
      for (final field in category.fields) {
        if (field.onlyWith case final other?) {
          if ((_draft.value(other) as String? ?? 'none') == 'none') continue;
        }
        if (matchesSearch(_query, themeFieldSearchTexts(category, field))) {
          count++;
        }
      }
    }
    return count;
  }

  List<Widget> _fields() {
    final groups = [
      for (final category in _categories)
        if ([
              for (final field in category.fields)
                if (_matches(category, field)) field,
            ]
            case final fields when fields.isNotEmpty)
          ThemeFieldGrid(
            draft: _draft,
            category: category,
            title: category.label,
            query: _query,
            trailing: switch (category.tool) {
              PreviewTool.demo => AppButton(
                '试按预览',
                icon: AppIcons.playerPlay,
                onPress: _draft.playDemo,
              ),
              PreviewTool.paging => Segmented(
                label: '翻页预览模式',
                options: const {false: '非内嵌', true: '内嵌'},
                value: _draft.previewEmbedded,
                onChanged: _draft.showEmbedded,
              ),
              null => null,
            },
            fields: fields,
            keyOf: (field) => _keys[field] ??= GlobalKey(),
            focus: _focus,
          ),
    ];
    final otherCount = _otherHalfCount();
    final otherRow = otherCount == 0
        ? null
        : SettingGroup(
            key: const ValueKey('theme-search-other-half'),
            children: [
              SettingTile.action(
                icon: _draft.mobile
                    ? AppIcons.layoutSidebar
                    : AppIcons.deviceMobile,
                label: '${_draft.mobile ? '电脑端' : '移动端'}还有 $otherCount 项',
                accent: true,
                onPress: () {
                  _draft.showPlatform(mobile: !_draft.mobile);
                  _toTop();
                },
              ),
            ],
          );
    if (groups.isNotEmpty) return [...groups, ?otherRow];
    return [
      AppCard(
        children: [
          EmptyState(
            icon: AppIcons.search,
            title: '没有匹配的设置',
            actions: [AppButton('清除搜索', onPress: _search.clear)],
          ),
        ],
      ),
      ?otherRow,
    ];
  }
}
