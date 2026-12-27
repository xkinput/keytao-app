import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../theme.dart';
import '../../widgets.dart';

enum _ThemeCategory {
  solid('solid', '纯色'),
  image('image', '图片'),
  diy('diy', 'DIY');

  const _ThemeCategory(this.id, this.label);
  final String id;
  final String label;
}

class ThemeLibrarySection extends StatefulWidget {
  const ThemeLibrarySection({
    super.key,
    required this.controller,
    this.quickSwitch = false,
    this.onEdit,
  });
  final AppController controller;
  final bool quickSwitch;
  final VoidCallback? onEdit;

  @override
  State<ThemeLibrarySection> createState() => _ThemeLibrarySectionState();
}

class _ThemeLibrarySectionState extends State<ThemeLibrarySection> {
  List<ThemeSummaryDto> _themes = [];
  List<ThemeSummaryDto> _hiddenThemes = [];
  _ThemeCategory? _selectedCategory;
  String? _lastCurrentId;
  late int _revision;
  ImeUiSettingsDto? _settings;
  bool _storageReady = false;
  bool _savingTheme = false;
  bool _canSaveTheme = false;
  bool _reloadPending = true;
  bool _loading = false;
  bool _working = false;
  String? _error;
  String? _message;
  Timer? _messageTimer;

  AppController get _controller => widget.controller;
  bool get _ready => !_controller.isAndroid || _controller.storageReady;
  bool get _enabled =>
      _ready && !_controller.savingTheme && !_loading && !_working;
  bool get _canSave => _enabled && _controller.canSaveTheme;
  ThemeSummaryDto? get _current =>
      _themes.where((theme) => theme.current).firstOrNull;

  _ThemeCategory _categoryOf(ThemeSummaryDto theme) => switch (theme.category) {
    'solid' => _ThemeCategory.solid,
    'image' => _ThemeCategory.image,
    'diy' => _ThemeCategory.diy,
    _ => theme.builtIn ? _ThemeCategory.solid : _ThemeCategory.diy,
  };

  _ThemeCategory get _activeCategory => _selectedCategory ?? _ThemeCategory.solid;

  @override
  void initState() {
    super.initState();
    _settings = _controller.uiSettings;
    _revision = _controller.themeLibraryRevision;
    _storageReady = _ready;
    _savingTheme = _controller.savingTheme;
    _canSaveTheme = _controller.canSaveTheme;
    _controller.addListener(_controllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _controller.removeListener(_controllerChanged);
    _messageTimer?.cancel();
    super.dispose();
  }

  void _controllerChanged() {
    final reloadNeeded =
        _settings != _controller.uiSettings ||
        _storageReady != _ready ||
        _revision != _controller.themeLibraryRevision;
    final uiChanged =
        reloadNeeded ||
        _savingTheme != _controller.savingTheme ||
        _canSaveTheme != _controller.canSaveTheme;
    _settings = _controller.uiSettings;
    _revision = _controller.themeLibraryRevision;
    _storageReady = _ready;
    _savingTheme = _controller.savingTheme;
    _canSaveTheme = _controller.canSaveTheme;
    if (reloadNeeded) _reloadPending = true;
    if (_reloadPending && !_working && !_loading && !_controller.savingTheme) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
    if (uiChanged && mounted) setState(() {});
  }

  Future<void> _load() async {
    if (!mounted || !_ready || _loading || _controller.savingTheme) return;
    _reloadPending = false;
    setState(() => _loading = true);
    try {
      final themes = await core.getThemeLibrary();
      final hidden = _controller.hiddenThemePresets();
      if (mounted) {
        final visible = themes
            .where((theme) => theme.current || !hidden.contains(theme.id))
            .toList();
        final current = visible.where((theme) => theme.current).firstOrNull;
        setState(() {
          _themes = visible;
          _hiddenThemes = themes
              .where((theme) => hidden.contains(theme.id))
              .toList();
          if (_selectedCategory == null ||
              (current != null && current.id != _lastCurrentId)) {
            _selectedCategory = current != null
                ? _categoryOf(current)
                : _ThemeCategory.solid;
          }
          _lastCurrentId = current?.id;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (_reloadPending) unawaited(_load());
      }
    }
  }

  void _notice(String message) {
    _messageTimer?.cancel();
    setState(() => _message = message);
    _messageTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _message = null);
    });
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (!_enabled) return;
    setState(() {
      _working = true;
      _error = null;
      _message = null;
    });
    try {
      await action();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() => _working = false);
        await _load();
      }
    }
  }

  Future<void> _apply(ThemeSummaryDto theme) => _perform(() async {
    await _controller.themeLibraryAction(
      () => core.applyTheme(id: theme.id),
      refresh: true,
      appliedThemeId: theme.id,
    );
  });

  Future<void> _duplicate(ThemeSummaryDto theme) => _perform(() async {
    await _controller.themeLibraryAction(
      () => core.duplicateTheme(id: theme.id),
      libraryChanged: true,
    );
    if (mounted) _notice('已复制 ${theme.name}（已加入 DIY）');
  });

  Future<void> _rename(ThemeSummaryDto theme) => _perform(() async {
    if (theme.builtIn) return;
    var draft = theme.name;
    final name = await showFDialog<String>(
      context: context,
      builder: (context, _, animation) => StatefulBuilder(
        builder: (context, setDialogState) {
          final trimmed = draft.trim();
          final valid = trimmed.isNotEmpty && trimmed.characters.length <= 64;
          void save() {
            if (valid) Navigator.pop(context, trimmed);
          }

          return AppDialog(
            title: '重命名',
            animation: animation,
            actions: [
              ActionButton('取消', onPress: () => Navigator.pop(context)),
              ActionButton('保存', primary: true, onPress: valid ? save : null),
            ],
            child: Semantics(
              label: '主题名',
              child: FTextField(
                autofocus: true,
                hint: '主题名',
                control: FTextFieldControl.managed(
                  initial: TextEditingValue(text: theme.name),
                  onChange: (value) => setDialogState(() => draft = value.text),
                ),
                onSubmit: (_) => save(),
              ),
            ),
          );
        },
      ),
    );
    if (name == null || name == theme.name) return;
    await _controller.themeLibraryAction(
      () => core.renameTheme(id: theme.id, name: name),
      libraryChanged: true,
    );
  });

  Future<void> _delete(ThemeSummaryDto theme) async {
    if (!_enabled) return;
    final remaining = _themes.where((other) => other.id != theme.id);
    final fallback =
        remaining.where((other) => other.id == 'keytao.default').firstOrNull ??
        remaining.firstOrNull;
    if (theme.builtIn && theme.current && fallback == null) return;
    final label = theme.builtIn ? '移出主题库' : '删除';
    final confirmed = await showFDialog<bool>(
      context: context,
      builder: (context, _, animation) => AppDialog(
        title: theme.builtIn ? '移出内置主题' : '删除主题',
        animation: animation,
        actions: [
          ActionButton('取消', onPress: () => Navigator.pop(context, false)),
          ActionButton(
            label,
            primary: true,
            onPress: () => Navigator.pop(context, true),
          ),
        ],
        child: Text(
          [
            theme.name,
            if (theme.current)
              '将切换到${theme.builtIn ? fallback!.name : '默认'}主题。',
            if (theme.builtIn) '之后可在主题库中恢复。',
          ].join('\n'),
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    await _perform(() async {
      await _controller.themeLibraryAction(
        () async {
          if (theme.builtIn) {
            await _controller.setThemePresetHidden(theme.id, hidden: true);
            if (theme.current) {
              try {
                await core.applyTheme(id: fallback!.id);
              } catch (_) {
                await _controller.setThemePresetHidden(theme.id, hidden: false);
                rethrow;
              }
            }
          } else {
            if (theme.current &&
                _hiddenThemes.any((other) => other.id == 'keytao.default')) {
              await _controller.setThemePresetHidden(
                'keytao.default',
                hidden: false,
              );
            }
            await core.deleteTheme(id: theme.id);
          }
        },
        refresh: theme.current,
        libraryChanged: true,
        appliedThemeId: theme.current
            ? (theme.builtIn ? fallback?.id : 'keytao.default')
            : null,
      );
      if (mounted) _notice('${theme.builtIn ? '已移出' : '已删除'} ${theme.name}');
    });
  }

  Future<void> _restore(ThemeSummaryDto theme) => _perform(() async {
    await _controller.themeLibraryAction(
      () => _controller.setThemePresetHidden(theme.id, hidden: false),
      libraryChanged: true,
    );
    if (mounted) _notice('已恢复 ${theme.name}');
  });

  Future<void> _export(String id, {bool copy = false}) => _perform(() async {
    final exported = await core.exportTheme(id: id);
    if (!mounted) return;
    if (copy && exported.useFile) {
      final useFile = await showFDialog<bool>(
        context: context,
        builder: (context, _, animation) => AppDialog(
          title: '分享串超过 4000 字符',
          animation: animation,
          actions: [
            ActionButton('取消', onPress: () => Navigator.pop(context, false)),
            ActionButton(
              '导出文件',
              primary: true,
              onPress: () => Navigator.pop(context, true),
            ),
          ],
          child: const Text('请使用文件分享'),
        ),
      );
      if (useFile != true) return;
    } else if (copy) {
      await Clipboard.setData(ClipboardData(text: exported.shareString));
      if (mounted) _notice('分享串已复制');
      return;
    }
    await _controller.shareThemeFile(exported);
  });

  Future<void> _paste() => _perform(() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      throw StateError('剪贴板为空');
    }
    await _import(text);
  });

  Future<void> _openFile() => _perform(() async {
    final file = await openFile();
    if (file == null) return;
    if (await file.length() > 96 * 1024) {
      throw StateError('主题文件超过大小上限');
    }
    await _import(await file.readAsString());
  });

  Future<void> _import(String text) async {
    final preview = await core.previewThemeImport(text: text);
    if (!mounted) return;
    var overwrite = false;
    if (preview.conflict && preview.canOverwrite) {
      final choice = await showFDialog<bool>(
        context: context,
        builder: (context, _, animation) => AppDialog(
          title: '同名主题已存在',
          animation: animation,
          actions: [
            ActionButton('取消', onPress: () => Navigator.pop(context)),
            ActionButton('覆盖', onPress: () => Navigator.pop(context, true)),
            ActionButton(
              '另存为副本',
              primary: true,
              onPress: () => Navigator.pop(context, false),
            ),
          ],
          child: Text(preview.name),
        ),
      );
      if (choice == null) return;
      overwrite = choice;
    }
    final result = await _controller.themeLibraryAction(
      () => core.importTheme(text: text, overwrite: overwrite),
      refresh: true,
    );
    if (!mounted) return;
    setState(() => _selectedCategory = _ThemeCategory.diy);
    final status = switch (result.disposition) {
      'alreadyInstalled' => '已安装，内容相同，已跳过',
      'copied' => '已另存为副本',
      'overwritten' => '已覆盖',
      _ => '已导入',
    };
    _notice(
      [
        '$status ${result.name}',
        if (result.renamedFrom case final original?)
          '$original → ${result.id}（主题 ID 冲突）',
        ...result.dropped.map((field) => '已丢弃 $field'),
        ...result.clamped.map((field) => '已调整 $field'),
        ...result.unknown.map((field) => '已忽略 $field'),
        ...result.warnings,
      ].join('\n'),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: widget.quickSwitch ? 8 : 4,
    children: [
      Row(
        children: [
          EyebrowLabel(widget.quickSwitch ? '主题' : '主题库'),
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_hiddenThemes.isNotEmpty)
                  FPopoverMenu(
                    menuAnchor: Alignment.topRight,
                    childAnchor: Alignment.bottomRight,
                    menuBuilder: (_, popover, _) => [
                      FItemGroup(
                        children: [
                          for (final theme in _hiddenThemes)
                            FItem(
                              title: Text('恢复 ${theme.name}'),
                              onPress: () {
                                popover.hide();
                                _restore(theme);
                              },
                            ),
                        ],
                      ),
                    ],
                    builder: (_, popover, _) => _action(
                      '恢复内置主题',
                      AppIcons.arrowBackUp,
                      _canSave ? popover.toggle : null,
                    ),
                  ),
                _action(
                  '粘贴导入',
                  AppIcons.clipboard,
                  _canSave ? _paste : null,
                ),
                _action(
                  '复制分享串',
                  AppIcons.copy,
                  _enabled && _current != null
                      ? () => _export(_current!.id, copy: true)
                      : null,
                ),
                _action(
                  '导出文件',
                  AppIcons.upload,
                  _enabled && _current != null
                      ? () => _export(_current!.id)
                      : null,
                ),
                _action(
                  '导入文件',
                  AppIcons.download,
                  _canSave ? _openFile : null,
                ),
                if (widget.onEdit case final onEdit?)
                  FButton(
                    variant: FButtonVariant.ghost,
                    size: context.platformVariant.touch
                        ? FButtonSizeVariant.md
                        : FButtonSizeVariant.xs,
                    mainAxisSize: MainAxisSize.min,
                    onPress: onEdit,
                    child: const Text('编辑主题'),
                  ),
              ],
            ),
          ),
        ],
      ),
      if (!widget.quickSwitch)
        if (_current case final theme?)
          Row(
            children: [
              Expanded(
                child: Text(
                  theme.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (!theme.builtIn)
                _action(
                  '重命名',
                  AppIcons.pencil,
                  _canSave ? () => _rename(theme) : null,
                ),
            ],
          ),
      if (_loading || _working) const FProgress(),
      if (_themes.isNotEmpty) _categoryBar(context),
      ..._buildThemeGrid(context),
      if (_message case final message?)
        Semantics(liveRegion: true, child: Text(message)),
      if (_error case final error?) ErrorMessage(error),
    ],
  );

  Widget _categoryBar(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final activeCategory = _activeCategory;
    return Container(
      key: const ValueKey('theme-category-bar'),
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: palette.controlSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.hairline),
      ),
      child: Row(
        spacing: 3,
        children: [
          for (final category in _ThemeCategory.values)
            Expanded(
              child: _categoryTab(
                context,
                category: category,
                count: _themes
                    .where((theme) => _categoryOf(theme) == category)
                    .length,
                selected: activeCategory == category,
                palette: palette,
                accent: accent,
              ),
            ),
        ],
      ),
    );
  }

  Widget _categoryTab(
    BuildContext context, {
    required _ThemeCategory category,
    required int count,
    required bool selected,
    required AppPalette palette,
    required Color accent,
  }) {
    final textColor = selected
        ? ChromeAccent.readableOn(accent, palette.surface)
        : palette.muted;
    return Semantics(
      button: true,
      selected: selected,
      label: '${category.label}主题（$count）',
      child: FTappable(
        key: ValueKey('theme-category-${category.id}'),
        onPress: () => setState(() => _selectedCategory = category),
        child: AnimatedContainer(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 140),
          curve: Curves.easeOut,
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? palette.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            border: selected
                ? Border.all(color: Color.lerp(palette.hairline, accent, .40)!)
                : Border.all(color: Colors.transparent),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 4,
            children: [
              Text(
                category.label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: textColor,
                ),
              ),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: selected
                      ? textColor.withValues(alpha: .72)
                      : palette.unselected,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildThemeGrid(BuildContext context) {
    if (_themes.isEmpty) return const [];
    final activeCategory = _activeCategory;
    final visible = _themes
        .where((theme) => _categoryOf(theme) == activeCategory)
        .toList();
    if (visible.isEmpty) {
      return [_emptyCategoryState(context, activeCategory)];
    }
    if (widget.quickSwitch) {
      return [
        LayoutBuilder(
          builder: (context, constraints) {
            const gap = 6.0;
            const minChipWidth = 144.0;
            const maxChipWidth = 180.0;
            final availableWidth = constraints.hasBoundedWidth
                ? constraints.maxWidth
                : maxChipWidth;
            final columns = ((availableWidth + gap) / (minChipWidth + gap))
                .floor()
                .clamp(1, visible.length);
            final width = ((availableWidth + gap) / columns - gap)
                .floorToDouble()
                .clamp(0.0, maxChipWidth);
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final theme in visible)
                  SizedBox(width: width, child: _card(context, theme)),
              ],
            );
          },
        ),
      ];
    }
    return [
      SizedBox(
        height: 136,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Wrap(
            direction: Axis.vertical,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final theme in visible)
                SizedBox(
                  width: 172,
                  height: 64,
                  child: _card(context, theme),
                ),
            ],
          ),
        ),
      ),
    ];
  }

  Widget _emptyCategoryState(BuildContext context, _ThemeCategory category) {
    final palette = AppPalette.of(context);
    final isDiy = category == _ThemeCategory.diy;
    final current = _current;
    return Container(
      key: ValueKey('theme-category-empty-${category.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Text(
            isDiy ? '还没有 DIY 主题' : '暂无${category.label}主题',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: palette.ink,
            ),
          ),
          Text(
            isDiy
                ? '复制任意主题或编辑配色后会自动保存为你的 DIY 主题，也可以通过分享串或文件导入。'
                : '被移出的内置主题可以从右上角「恢复内置主题」找回。',
            style: TextStyle(fontSize: 12, color: palette.muted),
          ),
          if (isDiy && (current != null || widget.onEdit != null))
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (current != null)
                  FButton(
                    variant: FButtonVariant.outline,
                    size: FButtonSizeVariant.sm,
                    mainAxisSize: MainAxisSize.min,
                    onPress: _canSave ? () => _duplicate(current) : null,
                    child: const Text('复制当前主题'),
                  ),
                if (widget.onEdit case final onEdit?)
                  FButton(
                    variant: FButtonVariant.primary,
                    size: FButtonSizeVariant.sm,
                    mainAxisSize: MainAxisSize.min,
                    onPress: onEdit,
                    child: const Text('去编辑主题'),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _action(String label, IconData icon, VoidCallback? onPress) =>
      FTooltip(
        tipBuilder: (_, _) => Text(label),
        child: FButton.icon(
          variant: FButtonVariant.ghost,
          onPress: onPress,
          child: Icon(icon, size: 16, semanticLabel: label),
        ),
      );

  Widget _card(BuildContext context, ThemeSummaryDto theme) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final cardColor = theme.current
        ? Color.alphaBlend(accent.withValues(alpha: .07), palette.surface)
        : palette.surface;
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      decoration: BoxDecoration(
        color: cardColor,
        border: Border.all(
          color: theme.current ? accent : palette.hairline,
          width: theme.current ? 1.4 : 1,
        ),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              selected: theme.current,
              child: FTappable(
                semanticsLabel: '应用主题 ${theme.name}',
                onPress: _canSave && !theme.current
                    ? () => _apply(theme)
                    : null,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 5, 0, 5),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 4,
                    children: [
                      Row(
                        spacing: 4,
                        children: [
                          Expanded(child: _colors(context, theme.light, '浅色')),
                          Expanded(child: _colors(context, theme.dark, '深色')),
                        ],
                      ),
                      Row(
                        spacing: 3,
                        children: [
                          Expanded(
                            child: Text(
                              theme.name,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: theme.current
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: palette.ink,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (theme.current)
                            Icon(
                              AppIcons.check,
                              size: 13,
                              color: ChromeAccent.readableOn(accent, cardColor),
                              semanticLabel: '当前主题',
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          FPopoverMenu(
            menuAnchor: Alignment.topRight,
            childAnchor: Alignment.bottomRight,
            menuBuilder: (_, popover, _) => [
              FItemGroup(
                enabled: _enabled,
                children: [
                  FItem(
                    title: const Text('复制'),
                    enabled: _canSave,
                    onPress: () {
                      popover.hide();
                      _duplicate(theme);
                    },
                  ),
                  FItem(
                    title: const Text('导出'),
                    onPress: () {
                      popover.hide();
                      _export(theme.id);
                    },
                  ),
                  FItem(
                    title: Text(theme.builtIn ? '移出主题库' : '删除'),
                    enabled:
                        _canSave &&
                        !(theme.builtIn &&
                            theme.current &&
                            _themes.length == 1),
                    onPress: () {
                      popover.hide();
                      _delete(theme);
                    },
                  ),
                ],
              ),
            ],
            builder: (_, popover, _) => _action(
              '${theme.name} 主题操作',
              AppIcons.dots,
              _enabled ? popover.toggle : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _colors(
    BuildContext context,
    ThemePreviewColorsDto colors,
    String label,
  ) {
    final palette = AppPalette.of(context);
    final rawBg = _color(colors.background);
    final swatchBg = Color.alphaBlend(
      rawBg,
      label == '深色' ? const Color(0xFF14161A) : const Color(0xFFFFFFFF),
    );
    return Semantics(
      label: '$label预览',
      child: Container(
        height: 17,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: swatchBg,
          border: Border.all(color: palette.hairline, width: 0.8),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 4,
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: _color(colors.accent),
                shape: BoxShape.circle,
              ),
            ),
            Text(
              '字',
              style: TextStyle(color: _color(colors.foreground), fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  Color _color(String rgba) {
    final hex = rgba.startsWith('#') ? rgba.substring(1) : rgba;
    final value = int.parse(hex, radix: 16);
    if (hex.length <= 6) {
      return Color(0xFF000000 | value);
    }
    return Color(((value & 0xff) << 24) | (value >> 8));
  }
}
