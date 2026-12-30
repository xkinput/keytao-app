import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart' show SemanticsRole;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/surface.dart' show FloatingSurface;
import 'search_index.dart';
import 'search_match.dart';
import 'search_reveal.dart';

/// Opens the App search dialog (PC) or full-screen search page (phone).
Future<void> showAppSearch(
  BuildContext context,
  AppController controller, {
  String initialQuery = '',
  SearchCatalogData? catalogData,
}) async {
  final phone = WidthClass.of(context) == WidthClass.compact;
  final reveal = SearchReveal.of(controller);
  final fromSkin =
      controller.activePage == AppPage.skin || reveal.isThemeEditorOpen;
  final hostContext = context;
  final picked = phone
      ? await Navigator.of(context).push<SearchEntry>(
          _PhoneSearchRoute(
            app: controller,
            fromSkin: fromSkin,
            initialQuery: initialQuery,
            initialData: catalogData,
          ),
        )
      : await showGeneralDialog<SearchEntry>(
          context: context,
          useRootNavigator: false,
          barrierDismissible: true,
          barrierLabel: MaterialLocalizations.of(
            context,
          ).modalBarrierDismissLabel,
          barrierColor: AppPalette.of(context).scrim,
          transitionDuration: AppMotion.of(context, AppMotion.mid),
          transitionBuilder: (context, animation, _, child) => child,
          pageBuilder: (context, animation, _) {
            final eased = CurvedAnimation(
              parent: animation,
              curve: AppMotion.ease,
            );
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  AppSpace.s24,
                  64,
                  AppSpace.s24,
                  AppSpace.s24 + MediaQuery.viewInsetsOf(context).bottom,
                ),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: LayoutBuilder(
                    builder: (context, box) => ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: 560,
                        maxHeight: math.min(498, math.max(200, box.maxHeight)),
                      ),
                      child: ScaleTransition(
                        scale: Tween(
                          begin: AppMotion.press,
                          end: 1.0,
                        ).animate(eased),
                        child: FloatingSurface(
                          animation: eased,
                          child: _SearchSurface(
                            controller: controller,
                            phone: false,
                            fromSkin: fromSkin,
                            initialQuery: initialQuery,
                            initialData: catalogData,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
  if (picked == null) return;
  final openContext = reveal.rootContext ?? hostContext;
  if (!openContext.mounted) return;
  await picked.open(openContext, controller);
}

class _PhoneSearchRoute extends PageRoute<SearchEntry>
    with MaterialRouteTransitionMixin<SearchEntry> {
  _PhoneSearchRoute({
    required this.app,
    required this.fromSkin,
    required this.initialQuery,
    this.initialData,
  });

  final AppController app;
  final bool fromSkin;
  final String initialQuery;
  final SearchCatalogData? initialData;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration =>
      AppMotion.reduced(navigator!.context)
      ? Duration.zero
      : AppMotion.fast;

  @override
  Duration get reverseTransitionDuration => transitionDuration;

  @override
  Widget buildContent(BuildContext context) => AmbientGround(
    child: _SearchSurface(
      controller: app,
      phone: true,
      fromSkin: fromSkin,
      initialQuery: initialQuery,
      initialData: initialData,
    ),
  );
}

class _SearchSurface extends StatefulWidget {
  const _SearchSurface({
    required this.controller,
    required this.phone,
    required this.fromSkin,
    required this.initialQuery,
    this.initialData,
  });

  final AppController controller;
  final bool phone;
  final bool fromSkin;
  final String initialQuery;
  final SearchCatalogData? initialData;

  @override
  State<_SearchSurface> createState() => _SearchSurfaceState();
}

class _SearchSurfaceState extends State<_SearchSurface> {
  late final TextEditingController _query = TextEditingController(
    text: widget.initialQuery,
  );
  final FocusNode _inputFocus = FocusNode(debugLabel: 'app search input');
  final ScrollController _scroll = ScrollController();
  final Map<int, GlobalKey> _rowKeys = {};
  late SearchCatalogData _data =
      widget.initialData ?? const SearchCatalogData();
  List<SearchEntry>? _cachedIndex;
  List<({bool isGroup, bool firstGroup, int flatIdx})> _lastRows = const [];
  int _lastFlatCount = 0;
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQueryChanged);
    widget.controller.addListener(_onControllerChanged);
    if (widget.initialData == null) {
      unawaited(_loadCatalog());
    }
  }

  @override
  void didUpdateWidget(covariant _SearchSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _cachedIndex = null;
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() => _cachedIndex = null);
  }

  Future<void> _loadCatalog() async {
    final loaded = await loadSearchCatalogData(widget.controller);
    if (!mounted) return;
    setState(() {
      _data = loaded;
      _cachedIndex = null;
    });
  }

  void _onQueryChanged() {
    setState(() => _selected = 0);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _query.removeListener(_onQueryChanged);
    _query.dispose();
    _inputFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<({SearchGroup? group, List<SearchEntry> entries})> _sections() {
    final all = _cachedIndex ??= buildSearchIndex(
      widget.controller,
      data: _data,
    );
    return filterSearchEntries(
      all,
      _query.text,
      isPhone: widget.phone || widget.controller.isMobile,
      fromSkin: widget.fromSkin,
    );
  }

  double _estimateOffsetForFlatIndex(int targetIndex) {
    if (targetIndex <= 0) return 0.0;
    if (targetIndex >= _lastFlatCount - 1) {
      return _scroll.position.maxScrollExtent;
    }
    final rowH = widget.phone ? 52.0 : 48.0;
    var offset = 0.0;
    for (final row in _lastRows) {
      if (row.flatIdx == targetIndex) break;
      offset += row.isGroup ? (row.firstGroup ? 28.0 : 36.0) : rowH;
    }
    return offset.clamp(0.0, _scroll.position.maxScrollExtent);
  }

  void _ensureVisible(int index, {int remainingAttempts = 2}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _rowKeys[index]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          duration: Duration.zero,
        );
        Scrollable.ensureVisible(
          ctx,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          duration: Duration.zero,
        );
        return;
      }
      if (!_scroll.hasClients || remainingAttempts <= 0) return;
      final target = _estimateOffsetForFlatIndex(index);
      if ((_scroll.position.pixels - target).abs() > 0.5) {
        _scroll.jumpTo(target);
      }
      _ensureVisible(index, remainingAttempts: remainingAttempts - 1);
    });
  }

  KeyEventResult _handleKey(
    KeyEvent event,
    List<SearchEntry> flat,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_query.value.composing.isValid) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      Navigator.pop(context);
      return KeyEventResult.handled;
    }
    if (flat.isEmpty) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = (_selected + 1) % flat.length);
      _ensureVisible(_selected);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = (_selected - 1 + flat.length) % flat.length);
      _ensureVisible(_selected);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final index = _selected.clamp(0, flat.length - 1);
      Navigator.pop(context, flat[index]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final sections = _sections();
    final flat = [
      for (final section in sections) ...section.entries,
    ];
    final selected = flat.isEmpty ? 0 : _selected.clamp(0, flat.length - 1);
    final query = _query.text.trim();

    Widget results() {
      if (query.isNotEmpty && flat.isEmpty) {
        return Padding(
          padding: const EdgeInsets.symmetric(
            vertical: AppSpace.s24,
            horizontal: AppSpace.s12,
          ),
          child: Text(
            '没有匹配的结果',
            key: const ValueKey('app-search-empty'),
            textAlign: TextAlign.center,
            style: AppType.body.copyWith(color: palette.muted),
          ),
        );
      }
      var flatIndex = 0;
      final rows = <({SearchGroup? group, bool firstGroup, SearchEntry? entry, int flatIdx})>[];
      for (final (sectionIndex, section) in sections.indexed) {
        if (section.group case final group?) {
          rows.add((
            group: group,
            firstGroup: sectionIndex == 0,
            entry: null,
            flatIdx: -1,
          ));
        }
        for (final entry in section.entries) {
          rows.add((
            group: null,
            firstGroup: false,
            entry: entry,
            flatIdx: flatIndex++,
          ));
        }
      }
      _lastFlatCount = flatIndex;
      _lastRows = [
        for (final row in rows)
          (
            isGroup: row.group != null,
            firstGroup: row.firstGroup,
            flatIdx: row.flatIdx,
          ),
      ];
      return ListView.builder(
        controller: _scroll,
        shrinkWrap: !widget.phone && rows.length <= 14,
        padding: widget.phone
            ? const EdgeInsets.fromLTRB(
                AppSpace.s4,
                AppSpace.s8,
                AppSpace.s4,
                AppSpace.s16,
              )
            : const EdgeInsets.all(AppSpace.s8),
        itemCount: rows.length,
        itemBuilder: (context, idx) {
          final item = rows[idx];
          if (item.group case final group?) {
            return Padding(
              padding: EdgeInsets.fromLTRB(
                AppSpace.s12,
                item.firstGroup ? AppSpace.s8 : AppSpace.s16,
                AppSpace.s12,
                AppSpace.s4,
              ),
              child: Text(
                group.label,
                style: AppType.label.copyWith(color: palette.muted),
              ),
            );
          }
          final index = item.flatIdx;
          final key = _rowKeys[index] ??= GlobalKey();
          final isSelected = !widget.phone && index == selected;
          return _SearchRow(
            key: key,
            entry: item.entry!,
            query: query,
            phone: widget.phone,
            selected: isSelected,
            onHover: widget.phone
                ? null
                : () {
                    if (_selected != index) setState(() => _selected = index);
                  },
            onPress: () => Navigator.pop(context, item.entry!),
          );
        },
      );
    }

    final body = Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) => _handleKey(event, flat),
      child: widget.phone
          ? _phoneLayout(context, palette, results())
          : _desktopLayout(context, palette, results()),
    );
    return Semantics(
      role: SemanticsRole.dialog,
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: '搜索',
      child: DefaultTextStyle.merge(
        style: AppType.body.copyWith(color: palette.ink),
        child: body,
      ),
    );
  }

  Widget _desktopLayout(
    BuildContext context,
    AppPalette palette,
    Widget results,
  ) => Column(
    key: const ValueKey('app-search-dialog'),
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Container(
        height: 52,
        padding: EdgeInsets.fromLTRB(
          AppSpace.s16,
          0,
          _query.text.isEmpty ? AppSpace.s16 : AppSpace.s8,
          0,
        ),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: palette.line)),
        ),
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Icon(AppIcons.search, size: AppIconSize.normal, color: palette.muted),
            Expanded(
              child: Material(
                type: MaterialType.transparency,
                child: TextField(
                  key: const ValueKey('app-search-input'),
                  controller: _query,
                  focusNode: _inputFocus,
                  autofocus: true,
                  style: AppType.large.copyWith(color: palette.ink),
                  cursorColor: palette.accentUi,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: '搜索页面、设置、主题样式',
                    hintStyle: AppType.large.copyWith(color: palette.muted),
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: const EdgeInsets.fromLTRB(2, 12, 0, 12),
                  ),
                ),
              ),
            ),
            if (_query.text.isNotEmpty)
              AppIconButton(
                AppIcons.x,
                label: '清除搜索',
                onPress: () {
                  _query.clear();
                  _inputFocus.requestFocus();
                },
              ),
          ],
        ),
      ),
      Flexible(child: results),
    ],
  );

  Widget _phoneLayout(
    BuildContext context,
    AppPalette palette,
    Widget results,
  ) {
    final media = MediaQuery.of(context);
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        child: Column(
          key: const ValueKey('app-search-page'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GlassSurface(
              child: Container(
                height: 56,
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.s4,
                  0,
                  AppSpace.s16,
                  0,
                ),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: palette.line)),
                ),
                child: Row(
                  spacing: AppSpace.s8,
                  children: [
                    AppIconButton(
                      AppIcons.arrowLeft,
                      label: '返回',
                      onPress: () => Navigator.pop(context),
                    ),
                    Expanded(
                      child: _PhoneSearchField(
                        controller: _query,
                        focusNode: _inputFocus,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(child: results),
          ],
        ),
      ),
    );
  }
}

class _PhoneSearchField extends StatefulWidget {
  const _PhoneSearchField({
    required this.controller,
    required this.focusNode,
  });

  final TextEditingController controller;
  final FocusNode focusNode;

  @override
  State<_PhoneSearchField> createState() => _PhoneSearchFieldState();
}

class _PhoneSearchFieldState extends State<_PhoneSearchField> {
  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_changed);
    widget.controller.addListener(_changed);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_changed);
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final focused = widget.focusNode.hasFocus;
    final hasText = widget.controller.text.isNotEmpty;
    return Container(
      height: 40,
      padding: EdgeInsets.fromLTRB(
        AppSpace.s12,
        0,
        hasText ? AppSpace.s4 : AppSpace.s12,
        0,
      ),
      decoration: BoxDecoration(
        color: palette.fieldFill,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: focused ? palette.accentUi : palette.controlBorder,
          width: focused ? 2 : 1,
        ),
      ),
      child: Row(
        spacing: AppSpace.s8,
        children: [
          Icon(AppIcons.search, size: 18, color: palette.muted),
          Expanded(
            child: Material(
              type: MaterialType.transparency,
              child: TextField(
                key: const ValueKey('app-search-input'),
                controller: widget.controller,
                focusNode: widget.focusNode,
                autofocus: true,
                textAlignVertical: TextAlignVertical.center,
                style: AppType.large.copyWith(color: palette.ink),
                cursorColor: palette.accentUi,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: '搜索页面、设置、主题样式',
                  hintStyle: AppType.large.copyWith(color: palette.muted),
                  border: InputBorder.none,
                  isCollapsed: true,
                  contentPadding: const EdgeInsets.fromLTRB(2, 7, 0, 7),
                ),
              ),
            ),
          ),
          if (hasText)
            SizedBox(
              width: 32,
              height: 32,
              child: Pressable(
                label: '清除搜索',
                radius: AppRadius.sm,
                onPress: () {
                  widget.controller.clear();
                  widget.focusNode.requestFocus();
                },
                builder: (context, _) => Center(
                  child: Icon(
                    AppIcons.x,
                    size: AppIconSize.normal,
                    color: palette.muted,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SearchRow extends StatelessWidget {
  const _SearchRow({
    super.key,
    required this.entry,
    required this.query,
    required this.phone,
    required this.selected,
    required this.onHover,
    required this.onPress,
  });

  final SearchEntry entry;
  final String query;
  final bool phone;
  final bool selected;
  final VoidCallback? onHover;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final nameStyle = (phone ? AppType.large : AppType.body).copyWith(
      color: palette.ink,
    );
    final pathColor = selected ? palette.onGlass.muted : palette.muted;
    final row = Pressable(
      key: ValueKey('search-row-${entry.id}'),
      label: entry.path == null ? entry.name : '${entry.name}，${entry.path}',
      selected: selected,
      radius: AppRadius.md,
      ringInside: true,
      bounce: false,
      onPress: onPress,
      builder: (context, state) => Container(
        constraints: BoxConstraints(minHeight: phone ? 52 : 44),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s12,
          vertical: AppSpace.s8,
        ),
        decoration: AppDecoration(
          gradient: selected ? palette.softFill : null,
          color: !selected && state == PressState.hovered
              ? palette.hover
              : !selected && state == PressState.pressed
              ? palette.control
              : null,
          radius: AppRadius.md,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Icon(
              entry.icon,
              size: AppIconSize.normal,
              color: selected ? palette.accentUi : palette.muted,
            ),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  highlightedText(
                    entry.name,
                    query,
                    style: nameStyle,
                    highlightColor: palette.accentText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (entry.path case final path?)
                    Text(
                      path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.caption.copyWith(color: pathColor),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (onHover == null) return row;
    return MouseRegion(onHover: (_) => onHover!(), child: row);
  }
}
