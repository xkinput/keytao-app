import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchReveal;
import 'storage_missing.dart';
import 'theme_actions.dart';
import 'theme_cards.dart';
import 'theme_thumbnail.dart';

/// Group name shown in search breadcrumbs (`皮肤与键盘 › <category>`).
String themeGroupLabel(ThemeSummaryDto theme) =>
    theme.category == 'solid' ? '纯色' : '定制';

/// 输入主题: every theme of the input method and the current one.
class ThemeLibrarySection extends StatefulWidget {
  const ThemeLibrarySection({
    super.key,
    required this.controller,
    this.quickSwitch = false,
    this.onEdit,
  });
  final AppController controller;

  /// On the page. Otherwise the section is the content of a dialog.
  final bool quickSwitch;

  /// Adds 编辑主题.
  final VoidCallback? onEdit;

  @override
  State<ThemeLibrarySection> createState() => _ThemeLibrarySectionState();
}

class _ThemeLibraryMemory {
  List<ThemeSummaryDto> themes = const [];
  List<ThemeSummaryDto> hiddenThemes = const [];
  String? lastCurrentId;
  final Map<String, String> forkedFrom = {};
  bool loaded = false;
}

final _themeLibraryMemory = Expando<_ThemeLibraryMemory>();

class _ThemeLibrarySectionState extends State<ThemeLibrarySection> {
  List<ThemeSummaryDto> _themes = [];
  List<ThemeSummaryDto> _hiddenThemes = [];
  String? _lastCurrentId;
  final _forkedFrom = <String, String>{};
  late int _revision;
  ImeUiSettingsDto? _settings;
  bool _storageReady = false;
  bool _savingTheme = false;
  bool _canSaveTheme = false;
  bool _reloadPending = true;
  bool _loading = false;
  bool _loaded = false;
  bool _working = false;
  String? _applyingId;
  String? _error;
  ValueListenable<bool>? _visibility;

  /// What an import changed: the title and one line per change.
  (String, List<String>)? _imported;

  AppController get _controller => widget.controller;
  bool get _ready => !_controller.isAndroid || _controller.storageReady;
  bool get _enabled =>
      _ready && !_controller.savingTheme && !_loading && !_working;
  bool get _canSave => _enabled && _controller.canSaveTheme;
  bool get _isVisible => _visibility?.value ?? true;
  ThemeSummaryDto? get _current =>
      _themes.where((theme) => theme.current).firstOrNull;

  late final SearchReveal _reveal = SearchReveal.of(_controller);

  void _restoreFromMemory() {
    final memory = _themeLibraryMemory[_controller];
    if (memory == null || !memory.loaded) return;
    _themes = List<ThemeSummaryDto>.of(memory.themes);
    _hiddenThemes = List<ThemeSummaryDto>.of(memory.hiddenThemes);
    _lastCurrentId = memory.lastCurrentId;
    _forkedFrom
      ..clear()
      ..addAll(memory.forkedFrom);
    _loaded = true;
  }

  void _saveToMemory() {
    final memory = _themeLibraryMemory[_controller] ??= _ThemeLibraryMemory();
    memory
      ..themes = List<ThemeSummaryDto>.of(_themes)
      ..hiddenThemes = List<ThemeSummaryDto>.of(_hiddenThemes)
      ..lastCurrentId = _lastCurrentId
      ..loaded = _loaded;
    memory.forkedFrom
      ..clear()
      ..addAll(_forkedFrom);
  }

  @override
  void initState() {
    super.initState();
    _settings = _controller.uiSettings;
    _revision = _controller.themeLibraryRevision;
    _storageReady = _ready;
    _savingTheme = _controller.savingTheme;
    _canSaveTheme = _controller.canSaveTheme;
    _restoreFromMemory();
    _controller.addListener(_controllerChanged);
    _reveal.addListener(_revealChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isVisible) unawaited(_load());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = PageVisibilityScope.maybeOf(context);
    if (!identical(_visibility, next)) {
      _visibility?.removeListener(_onVisibilityChanged);
      _visibility = next;
      _visibility?.addListener(_onVisibilityChanged);
    }
    if (_isVisible && _reloadPending && !_working && !_loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _isVisible) unawaited(_load());
      });
    }
  }

  void _onVisibilityChanged() {
    if (!mounted || !_isVisible) return;
    if (_reloadPending && !_working && !_loading && !_controller.savingTheme) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _visibility?.removeListener(_onVisibilityChanged);
    _reveal.removeListener(_revealChanged);
    _controller.removeListener(_controllerChanged);
    super.dispose();
  }

  void _revealChanged() {
    final targetId = _reveal.revealedThemeId;
    if (targetId == null || !mounted || !_loaded) return;
    if (_themes.any((theme) => theme.id == targetId)) {
      setState(() {});
    }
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
    if (_reloadPending &&
        _isVisible &&
        !_working &&
        !_loading &&
        !_controller.savingTheme) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _isVisible) unawaited(_load());
      });
    }
    if (uiChanged && mounted) setState(() {});
  }

  Future<void> _load() async {
    if (!mounted ||
        !_ready ||
        !_isVisible ||
        _loading ||
        _controller.savingTheme) {
      return;
    }
    _reloadPending = false;
    setState(() => _loading = true);
    try {
      final themes = await core.getThemeLibrary();
      final hidden = _controller.hiddenThemePresets();
      if (!mounted) return;
      final visible = themes
          .where((theme) => theme.current || !hidden.contains(theme.id))
          .toList();
      final current = visible.where((theme) => theme.current).firstOrNull;
      // Every change of a theme or its adjustments leads here.
      ThemePictures.of(_controller).changed([
        ?_lastCurrentId,
        for (final theme in themes)
          if (!theme.builtIn || theme.current) theme.id,
      ]);
      final previous = _lastCurrentId;
      final previousBuiltIn = previous == null
          ? false
          : _themes.any((theme) => theme.id == previous && theme.builtIn);
      final isFreshFork =
          previous != null &&
          previousBuiltIn &&
          current != null &&
          !current.builtIn &&
          !_themes.any((theme) => theme.id == current.id);
      setState(() {
        _themes = visible;
        _hiddenThemes = themes
            .where((theme) => hidden.contains(theme.id))
            .toList();
        if (isFreshFork) {
          _forkedFrom[current.id] = previous;
        }
        _lastCurrentId = current?.id;
        _loaded = true;
      });
      _saveToMemory();
      if (isFreshFork && !_working && _imported == null) {
        _notice('已存为我的主题「${current.name}」');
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
    if (mounted) showToast(context, message);
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (!_enabled) return;
    setState(() {
      _working = true;
      _error = null;
      _imported = null;
    });
    try {
      await action();
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _applyingId = null;
        });
        await _load();
      }
    }
  }

  Future<void> _apply(ThemeSummaryDto theme) => _perform(() async {
    setState(() => _applyingId = theme.id);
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
    _notice('已复制 ${theme.name}（已加入「定制」）');
  });

  Future<void> _rename(ThemeSummaryDto theme) => _perform(
    () => renameTheme(context, _controller, id: theme.id, name: theme.name),
  );

  ThemeSummaryDto? _fallbackTheme(Iterable<ThemeSummaryDto> remaining) {
    final preferred = switch (_controller.info.platform) {
      BridgePlatform.macOs => const ['keytao.macos'],
      BridgePlatform.windows => const ['keytao.windows'],
      BridgePlatform.linux => const ['keytao.gnome'],
      BridgePlatform.ios => const ['keytao.liquid-glass'],
      BridgePlatform.android => const ['keytao.material-you', 'keytao.flow'],
    };
    for (final id in preferred) {
      final found = remaining.where((other) => other.id == id).firstOrNull;
      if (found != null) return found;
    }
    return remaining.firstOrNull;
  }

  Future<void> _delete(ThemeSummaryDto theme) async {
    if (!_enabled) return;
    final remaining = _themes.where((other) => other.id != theme.id);
    final fallback = _fallbackTheme(remaining);
    if (theme.builtIn && theme.current && fallback == null) return;
    final confirmed = await confirm(
      context,
      title: theme.builtIn ? '移出内置主题' : '删除主题',
      text:
          '${theme.name}。'
          '${theme.current ? '将切换到${theme.builtIn ? fallback!.name : '默认'}主题。' : ''}'
          '${theme.builtIn ? '之后可在主题库中恢复。' : '删除后无法恢复。'}',
      ok: theme.builtIn ? '移出主题库' : '删除',
      danger: !theme.builtIn,
    );
    if (!confirmed || !mounted) return;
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
            await core.clearThemeAdjustments(id: theme.id);
          } else {
            await core.deleteTheme(id: theme.id);
            if (theme.current && _hiddenThemes.isNotEmpty) {
              final nextCurrent = (await core.getThemeLibrary())
                  .where((other) => other.current)
                  .firstOrNull;
              if (nextCurrent != null &&
                  _hiddenThemes.any((other) => other.id == nextCurrent.id)) {
                await _controller.setThemePresetHidden(
                  nextCurrent.id,
                  hidden: false,
                );
              }
            }
          }
        },
        refresh: theme.current,
        libraryChanged: true,
        appliedThemeId: theme.current && theme.builtIn ? fallback?.id : null,
      );
      _notice('${theme.builtIn ? '已移出' : '已删除'} ${theme.name}');
    });
  }

  Future<void> _restore(ThemeSummaryDto theme) => _perform(() async {
    await _controller.themeLibraryAction(
      () => _controller.setThemePresetHidden(theme.id, hidden: false),
      libraryChanged: true,
    );
    _notice('已恢复 ${theme.name}');
  });

  Future<void> _export(String id, {bool copy = false}) =>
      _perform(() => shareTheme(context, _controller, id, copy: copy));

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
      final existing = _themes
          .where(
            (theme) => theme.id == preview.id || theme.name == preview.name,
          )
          .firstOrNull;
      final choice = await askThemeOverwrite(
        context,
        preview.name,
        controller: _controller,
        existing: existing,
      );
      if (choice == null) return;
      overwrite = choice;
    }
    final result = await _controller.themeLibraryAction(
      () => core.importTheme(text: text, overwrite: overwrite),
      refresh: true,
    );
    if (!mounted) return;
    final status = switch (result.disposition) {
      'alreadyInstalled' => '已安装，内容相同，已跳过',
      'copied' => '已另存为副本',
      'overwritten' => '已覆盖',
      _ => '已导入',
    };
    final title = '$status ${result.name}';
    final changes = [
      if (result.renamedFrom case final original?)
        '$original → ${result.id}（主题 ID 冲突）',
      ...result.dropped.map((field) => '已丢弃 $field'),
      ...result.clamped.map((field) => '已调整 $field'),
      ...result.unknown.map((field) => '已忽略 $field'),
      ...result.warnings,
    ];
    if (changes.isEmpty) {
      _notice(title);
    } else {
      setState(() => _imported = (title, changes));
    }
  }

  List<List<MenuEntry>> _menu() {
    final current = _current;
    return [
      [
        MenuEntry(
          '粘贴导入',
          icon: AppIcons.clipboard,
          onPress: _canSave ? _paste : null,
        ),
        MenuEntry(
          '导入文件',
          icon: AppIcons.download,
          onPress: _canSave ? _openFile : null,
        ),
      ],
      [
        MenuEntry(
          '复制分享串',
          icon: AppIcons.copy,
          onPress: _enabled && current != null
              ? () => _export(current.id, copy: true)
              : null,
        ),
        MenuEntry(
          '导出文件',
          icon: AppIcons.upload,
          onPress: _enabled && current != null
              ? () => _export(current.id)
              : null,
        ),
      ],
      if (_hiddenThemes.isNotEmpty)
        [
          for (final theme in _hiddenThemes)
            MenuEntry(
              '恢复 ${theme.name}',
              icon: AppIcons.arrowBackUp,
              onPress: _canSave ? () => _restore(theme) : null,
            ),
        ],
    ];
  }

  List<List<MenuEntry>> _cardMenu(ThemeSummaryDto theme) => [
    [
      MenuEntry(
        '复制',
        icon: AppIcons.copy,
        onPress: _canSave ? () => _duplicate(theme) : null,
      ),
      if (!theme.builtIn)
        MenuEntry(
          '重命名',
          icon: AppIcons.pencil,
          onPress: _canSave ? () => _rename(theme) : null,
        ),
    ],
    [
      if (!theme.builtIn)
        MenuEntry(
          '分享到在线市场',
          icon: AppIcons.buildingStore,
          onPress: _enabled
              ? () => shareThemeToMarket(context, _controller, theme.id)
              : null,
        ),
      MenuEntry(
        '复制分享串',
        icon: AppIcons.share,
        onPress: _enabled ? () => _export(theme.id, copy: true) : null,
      ),
      MenuEntry(
        '导出',
        icon: AppIcons.upload,
        onPress: _enabled ? () => _export(theme.id) : null,
      ),
    ],
    [
      MenuEntry(
        theme.builtIn ? '移出主题库' : '删除',
        icon: theme.builtIn ? AppIcons.eyeOff : AppIcons.trash,
        danger: !theme.builtIn,
        onPress:
            _canSave && !(theme.builtIn && theme.current && _themes.length == 1)
            ? () => _delete(theme)
            : null,
      ),
    ],
  ];

  /// As in [PageSection], but a long name of a theme does not make it higher:
  /// the cards below would move when a theme is applied.
  Widget _header(BuildContext context) {
    final name = Text(
      _current?.name ?? ' ',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AppType.caption.copyWith(color: AppPalette.of(context).muted),
    );
    return Row(
      spacing: AppSpace.s8,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: const Text('输入主题', style: AppType.title),
              ),
              name,
            ],
          ),
        ),
        if (widget.onEdit case final onEdit?)
          AppButton(
            '编辑主题',
            icon: AppIcons.pencil,
            onPress: _ready ? onEdit : null,
          ),
        if (!_ready)
          const AppIconButton(
            AppIcons.dots,
            label: '主题库操作',
            onPress: null,
          )
        else
          AppMenuButton(
            label: '主题库操作',
            groups: _menu(),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        _header(context),
        if (_error case final error?)
          NoticeBanner(
            tone: Tone.error,
            title: error,
            actions: [
              if (!_loaded && !_loading)
                AppButton(
                  '重试',
                  onPress: () {
                    setState(() => _error = null);
                    _load();
                  },
                ),
            ],
            onDismiss: _loaded ? () => setState(() => _error = null) : null,
          ),
        if (_imported case (final title, final changes)?)
          NoticeBanner(
            icon: AppIcons.circleCheck,
            title: title,
            description: changes.join('\n'),
            onDismiss: () => setState(() => _imported = null),
          ),
        if (!_ready)
          StorageMissing(controller: _controller)
        else if (!_loaded && _error == null) ...[
          _groupHeading('纯色'),
          _cards(3, (_, _) => const ThemeCardSkeleton(), height: 112),
          _groupHeading('定制', topGap: AppSpace.s8),
          _cards(6, (_, _) => const ThemeCardSkeleton(), height: 112),
        ]
        else if (_loaded)
          ..._library(),
      ],
    );
  }

  Widget _groupHeading(String label, {double topGap = 0}) => Padding(
    padding: EdgeInsets.only(top: topGap),
    child: Semantics(
      header: true,
      child: Text(label, style: AppType.strong),
    ),
  );

  List<Widget> _library() {
    final solid = [
      for (final theme in _themes)
        if (theme.category == 'solid') theme,
    ];
    final custom = [
      for (final theme in _themes)
        if (theme.category != 'solid' && theme.builtIn) theme,
      for (final theme in _themes)
        if (theme.category != 'solid' && !theme.builtIn) theme,
    ];
    final revealId = _reveal.revealedThemeId;

    List<Widget> section(
      String id,
      String label,
      List<ThemeSummaryDto> themes, {
      double topGap = 0,
    }) {
      final revealIndex = revealId == null
          ? -1
          : themes.indexWhere((theme) => theme.id == revealId);
      return [
        _groupHeading(label, topGap: topGap),
        if (themes.isEmpty)
          AppCard(
            children: [
              EmptyState(
                icon: AppIcons.palette,
                title: '暂无$label主题',
                description: '移出的主题可以从右上角菜单恢复。',
              ),
            ],
          )
        else
          KeyedSubtree(
            key: ValueKey('theme-group-$id'),
            child: _cards(
              themes.length,
              (_, index) => ThemeCard(
                key: ValueKey('theme-${themes[index].id}'),
                controller: _controller,
                theme: themes[index],
                working: _applyingId == themes[index].id,
                base: themes[index].id == _forkedFrom[_current?.id],
                menu: _cardMenu(themes[index]),
                onApply: _canSave && !themes[index].current
                    ? () => _apply(themes[index])
                    : null,
              ),
              current: themes.indexWhere((theme) => theme.current),
              revealIndex: revealIndex,
            ),
          ),
      ];
    }

    return [
      ...section('solid', '纯色', solid),
      ...section('custom', '定制', custom, topGap: AppSpace.s8),
    ];
  }

  Widget _cards(
    int count,
    IndexedWidgetBuilder card, {
    int current = -1,
    int revealIndex = -1,
    double? height,
  }) =>
      widget.quickSwitch &&
          AppDensity.of(context).isTouch &&
          WidthClass.of(context) == WidthClass.compact
      ? ThemeStrip(
          count: count,
          current: current,
          revealIndex: revealIndex,
          height: height,
          card: card,
        )
      : ThemeGrid(
          count: count,
          current: current,
          revealIndex: revealIndex,
          whole: !widget.quickSwitch,
          card: card,
        );
}
