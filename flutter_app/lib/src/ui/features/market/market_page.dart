import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show openSubPage;
import '../account/login.dart' show showAccountDialog;
import 'market_card.dart';
import 'market_detail.dart';
import 'market_mine_page.dart';
import 'market_share_page.dart';
import 'market_state.dart';

/// Opens the 在线市场 browse page above 皮肤与键盘.
Future<void> openMarket(
  BuildContext context,
  AppController controller,
) => openSubPage(
  context,
  controller,
  (_) => MarketPage(controller: controller),
);

/// Lively 「在线市场」 entry button on 皮肤与键盘: gradient tint, border,
/// shadow, gradient store icon with a 1 px awning lift on hover (none with
/// reduced motion), and full-width row variant for narrow windows.
class MarketEntryButton extends StatelessWidget {
  const MarketEntryButton({
    super.key,
    required this.controller,
    this.fullRow = false,
    this.onPress,
  });

  final AppController controller;
  final bool fullRow;

  /// Optional override (defaults to [openMarket]).
  final VoidCallback? onPress;

  static const _lightStops = (
    Color(0xFF2563EB),
    Color(0xFF7C5CF6),
    Color(0xFFF05E82),
  );
  static const _darkStops = (
    Color(0xFF60A5FA),
    Color(0xFFA78BFA),
    Color(0xFFFB8570),
  );

  static ({
    AppDecoration box,
    (Color, Color, Color) gradient,
    Color? pressShade,
  })
  _look(AppPalette palette, PressState state, double radius) {
    final dark = palette.isDark;
    final hovered = state == PressState.hovered;
    final pressed = state == PressState.pressed;
    final (c1, c2, c3) = dark
        ? pressed
            ? (
                const Color(0x614076E0),
                const Color(0x66725CE8),
                const Color(0x3DFB8570),
              )
            : hovered
            ? (
                const Color(0x57548EFA),
                const Color(0x5C8A72FA),
                const Color(0x38FB8570),
              )
            : (
                const Color(0x424A82F0),
                const Color(0x477E66F4),
                const Color(0x29FB8570),
              )
        : pressed
        ? (
            const Color(0x453B73D9),
            const Color(0x4A7C5CF6),
            const Color(0x30F05E82),
          )
        : hovered
        ? (
            const Color(0x363B73D9),
            const Color(0x3B7C5CF6),
            const Color(0x26F05E82),
          )
        : (
            const Color(0x243B73D9),
            const Color(0x297C5CF6),
            const Color(0x1AF05E82),
          );
    final border = dark
        ? (hovered || pressed
            ? const Color(0x94A4C0FF)
            : const Color(0x6686AEFF))
        : (hovered || pressed
            ? const Color(0x855558DC)
            : const Color(0x5C3B73D9));
    final highlight = pressed
        ? null
        : dark
        ? (hovered ? const Color(0x42E2ECFF) : const Color(0x2ED2E0FF))
        : (hovered ? const Color(0xE6FFFFFF) : const Color(0xD1FFFFFF));
    final pressShade = pressed
        ? (dark ? const Color(0x5C020612) : const Color(0x241F3F86))
        : null;
    final shadows = dark
        ? pressed
            ? const [
                BoxShadow(
                  color: Color(0x4D020612),
                  offset: Offset(0, 1),
                  blurRadius: 3,
                ),
              ]
            : hovered
            ? const [
                BoxShadow(
                  color: Color(0x6B020612),
                  offset: Offset(0, 3),
                  blurRadius: 8,
                ),
                BoxShadow(
                  color: Color(0x4D7C70FA),
                  offset: Offset(0, 6),
                  blurRadius: 18,
                ),
              ]
            : const [
                BoxShadow(
                  color: Color(0x5C020612),
                  offset: Offset(0, 2),
                  blurRadius: 6,
                ),
                BoxShadow(
                  color: Color(0x386080F6),
                  offset: Offset(0, 4),
                  blurRadius: 14,
                ),
              ]
        : pressed
        ? const [
            BoxShadow(
              color: Color(0x1F4A5CD2),
              offset: Offset(0, 1),
              blurRadius: 2,
            ),
          ]
        : hovered
        ? const [
            BoxShadow(
              color: Color(0x2E4A5CD2),
              offset: Offset(0, 2),
              blurRadius: 4,
            ),
            BoxShadow(
              color: Color(0x386C5CE7),
              offset: Offset(0, 6),
              blurRadius: 16,
            ),
          ]
        : const [
            BoxShadow(
              color: Color(0x244A5CD2),
              offset: Offset(0, 1),
              blurRadius: 2,
            ),
            BoxShadow(
              color: Color(0x263B73D9),
              offset: Offset(0, 4),
              blurRadius: 12,
            ),
          ];

    return (
      box: AppDecoration(
        color: palette.surfaceFill,
        border: border,
        highlight: highlight,
        shadows: shadows,
        radius: radius,
      ),
      gradient: (c1, c2, c3),
      pressShade: pressShade,
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final reduced = AppMotion.reduced(context);
    final radius = density.controlRadius;
    final stops = palette.isDark ? _darkStops : _lightStops;

    return Pressable(
      key: ValueKey(fullRow ? 'market-entry-row' : 'market-entry-top'),
      label: '在线市场',
      radius: radius,
      onPress: onPress ?? () => unawaited(openMarket(context, controller)),
      builder: (context, state) {
        final lifted = !reduced && state == PressState.hovered;
        final look = _look(palette, state, radius);
        final icon = lifted
            ? _MarketStoreIcon(
                size: density.icon,
                stops: stops,
                lifted: true,
              )
            : ShaderMask(
                blendMode: BlendMode.srcIn,
                shaderCallback: (bounds) => LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  stops: const [0.0, 0.52, 1.0],
                  colors: [stops.$1, stops.$2, stops.$3],
                ).createShader(bounds),
                child: Icon(
                  AppIcons.buildingStore,
                  size: density.icon,
                  color: palette.onAccentSoft,
                ),
              );
        final label = Text(
          '在线市场',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: AppType.strong.copyWith(color: palette.onAccentSoft),
        );
        return AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.fast),
          curve: AppMotion.ease,
          constraints: BoxConstraints(minHeight: density.control),
          decoration: look.box,
          child: CustomPaint(
            painter: _EntryTintPainter(
              gradient: look.gradient,
              pressShade: look.pressShade,
              radius: radius - AppDecoration.borderWidth,
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: fullRow
                    ? AppSpace.s16
                    : density.isTouch
                    ? AppSpace.s16
                    : AppSpace.s12,
              ),
              child: fullRow
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      spacing: AppSpace.s8,
                      children: [
                        Flexible(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: AppSpace.s8,
                            children: [
                              icon,
                              Flexible(child: label),
                            ],
                          ),
                        ),
                        Icon(
                          AppIcons.chevronRight,
                          size: AppIconSize.small,
                          color: palette.onAccentSoft.withValues(alpha: 0.75),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: AppSpace.s8,
                      children: [
                        icon,
                        Flexible(child: label),
                      ],
                    ),
            ),
          ),
        );
      },
    );
  }
}

/// Tabler 3.55.0 `building-store` drawn with a 3-stop gradient and a 1 px
/// vertical lift of the awning path on hover (disabled under reduced motion).
class _MarketStoreIcon extends StatelessWidget {
  const _MarketStoreIcon({
    required this.size,
    required this.stops,
    required this.lifted,
  });

  final double size;
  final (Color, Color, Color) stops;
  final bool lifted;

  @override
  Widget build(BuildContext context) {
    final duration = AppMotion.of(context, AppMotion.mid);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: lifted ? -1.0 : 0.0),
      duration: duration,
      curve: AppMotion.ease,
      builder: (context, liftPx, _) => CustomPaint(
        key: lifted && liftPx <= -0.99
            ? const ValueKey('market-store-awning-lifted')
            : null,
        size: Size.square(size),
        painter: _StoreIconPainter(stops: stops, liftPx: liftPx),
      ),
    );
  }
}

class _StoreIconPainter extends CustomPainter {
  const _StoreIconPainter({required this.stops, required this.liftPx});

  final (Color, Color, Color) stops;
  final double liftPx;

  static final Path _base = () {
    final p = Path()
      ..moveTo(3, 21)
      ..lineTo(21, 21)
      ..moveTo(5, 21)
      ..lineTo(5, 10.85)
      ..moveTo(19, 21)
      ..lineTo(19, 10.85)
      ..moveTo(9, 21)
      ..lineTo(9, 17)
      ..arcToPoint(const Offset(11, 15), radius: const Radius.circular(2))
      ..lineTo(13, 15)
      ..arcToPoint(const Offset(15, 17), radius: const Radius.circular(2))
      ..lineTo(15, 21);
    return p;
  }();

  static final Path _awning = () {
    final p = Path()
      ..moveTo(3, 7)
      ..lineTo(3, 8)
      ..arcToPoint(
        const Offset(9, 8),
        radius: const Radius.circular(3),
        clockwise: false,
      )
      ..lineTo(9, 7)
      ..moveTo(9, 8)
      ..arcToPoint(
        const Offset(15, 8),
        radius: const Radius.circular(3),
        clockwise: false,
      )
      ..lineTo(15, 7)
      ..moveTo(15, 8)
      ..arcToPoint(
        const Offset(21, 8),
        radius: const Radius.circular(3),
        clockwise: false,
      )
      ..lineTo(21, 7)
      ..lineTo(3, 7)
      ..lineTo(5, 3)
      ..lineTo(19, 3)
      ..lineTo(21, 7);
    return p;
  }();

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24.0;
    canvas.save();
    canvas.scale(scale, scale);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..shader = ui.Gradient.linear(
        const Offset(3, 3),
        const Offset(21, 21),
        [stops.$1, stops.$2, stops.$3],
        const [0.0, 0.52, 1.0],
      );
    canvas.drawPath(_base, paint);
    if (liftPx != 0) {
      canvas.save();
      canvas.translate(0, liftPx / scale);
      canvas.drawPath(_awning, paint);
      canvas.restore();
    } else {
      canvas.drawPath(_awning, paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_StoreIconPainter old) =>
      old.stops != stops || old.liftPx != liftPx;
}

class _EntryTintPainter extends CustomPainter {
  const _EntryTintPainter({
    required this.gradient,
    required this.pressShade,
    required this.radius,
  });

  final (Color, Color, Color) gradient;
  final Color? pressShade;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (rect.isEmpty) return;
    final shape = RRect.fromRectAndRadius(
      rect,
      Radius.circular(radius.clamp(0, rect.shortestSide / 2)),
    );
    final reach = (rect.width + rect.height) / 4;
    final step = Offset(reach, reach);
    final shapePath = Path()..addRRect(shape);
    canvas.drawPath(
      shapePath,
      Paint()
        ..shader = ui.Gradient.linear(
          rect.center - step,
          rect.center + step,
          [gradient.$1, gradient.$2, gradient.$3],
          const [0.0, 0.62, 1.0],
        ),
    );
    if (pressShade case final shade?) {
      canvas
        ..save()
        ..clipRRect(shape)
        ..drawDRRect(
          RRect.fromRectAndRadius(rect.inflate(4), Radius.zero),
          shape.shift(const Offset(0, 1)),
          Paint()
            ..color = shade
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1),
        )
        ..restore();
    }
  }

  @override
  bool shouldRepaint(_EntryTintPainter old) =>
      old.gradient != gradient ||
      old.pressShade != pressShade ||
      old.radius != radius;
}

/// 在线市场 browse page: 主题 / 键盘, debounced search, responsive card grid,
/// infinite scroll, phone pull-to-refresh, skeleton, empty, no-result, offline
/// with 重试, and failed-page recovery.
class MarketPage extends StatefulWidget {
  const MarketPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<MarketPage> createState() => _MarketPageState();
}

class _MarketPageState extends State<MarketPage> {
  late MarketState _state;
  late final TextEditingController _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    _state = MarketState.of(widget.controller);
    _search.text = _state.query;
    _state.addListener(_syncSearchText);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_state.ensureLoaded());
    });
  }

  @override
  void didUpdateWidget(MarketPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _state.removeListener(_syncSearchText);
      _state = MarketState.of(widget.controller);
      _search.text = _state.query;
      _state.addListener(_syncSearchText);
      unawaited(_state.ensureLoaded());
    }
  }

  @override
  void dispose() {
    _state.removeListener(_syncSearchText);
    _search.dispose();
    super.dispose();
  }

  void _syncSearchText() {
    if (_search.text != _state.query) {
      _search.value = TextEditingValue(
        text: _state.query,
        selection: TextSelection.collapsed(offset: _state.query.length),
      );
    }
  }

  bool _onScroll(ScrollNotification note) {
    if (note.metrics.axis != Axis.vertical) return false;
    if (_state.hasMore &&
        !_state.loading &&
        !_state.loadingMore &&
        _state.loadMoreError == null &&
        note.metrics.pixels >= note.metrics.maxScrollExtent - 200) {
      unawaited(_state.loadMore());
    }
    return false;
  }

  Future<void> _pushShare() async {
    await openMarketShare(context, widget.controller, kind: _state.kind);
    if (mounted) unawaited(_state.refreshIfCatalogChanged());
  }

  void _openShare() {
    if (widget.controller.accountUser == null) {
      unawaited(
        showAccountDialog(
          context,
          widget.controller,
          onSignedIn: () {
            if (mounted) unawaited(_pushShare());
          },
        ),
      );
      return;
    }
    unawaited(_pushShare());
  }

  Future<void> _pushMine() async {
    await openMarketMine(context, widget.controller);
    if (mounted) unawaited(_state.refreshIfCatalogChanged());
  }

  void _openMine() {
    if (widget.controller.accountUser == null) {
      unawaited(
        showAccountDialog(
          context,
          widget.controller,
          onSignedIn: () {
            if (mounted) unawaited(_pushMine());
          },
        ),
      );
      return;
    }
    unawaited(_pushMine());
  }

  Future<void> _download(MarketItemDto item) =>
      downloadMarketItem(context, _state, item);

  Future<void> _use(MarketItemDto item) => useMarketItem(context, _state, item);

  Future<void> _like(MarketItemDto item) =>
      toggleMarketLike(context, widget.controller, _state, item);

  static const _sortOptions = <(MarketSortDto, String)>[
    (MarketSortDto.downloads, '下载最多'),
    (MarketSortDto.newest, '最新'),
    (MarketSortDto.likes, '喜欢最多'),
  ];

  static String _sortLabel(MarketSortDto sort) => switch (sort) {
    MarketSortDto.downloads => '下载最多',
    MarketSortDto.newest => '最新',
    MarketSortDto.likes => '喜欢最多',
  };

  static int _columnsFor(double windowWidth) => switch (windowWidth) {
    >= 1360 => 5,
    >= 1080 => 4,
    >= 600 => 3,
    _ => 2,
  };

  @override
  Widget build(BuildContext context) {
    final touch = AppDensity.of(context).isTouch;
    final windowWidth = MediaQuery.sizeOf(context).width;
    final columns = _columnsFor(windowWidth);
    final gridGap = windowWidth >= 600 ? AppSpace.s16 : AppSpace.s12;

    return ListenableBuilder(
      listenable: Listenable.merge([widget.controller, _state]),
      builder: (context, _) {
        final items = _state.visibleItems;
        final kindLabel = _state.kind == MarketKindDto.theme ? '主题' : '键盘';
        final query = _state.submittedQuery;

        final Widget? banner = _state.offline
            ? NoticeBanner(
                tone: Tone.warning,
                icon: AppIcons.cloudOff,
                title: '当前离线，已下载的内容仍可使用',
                actions: [
                  AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    onPress: () => unawaited(_state.retry()),
                  ),
                ],
              )
            : _state.error != null && items.isEmpty
            ? NoticeBanner(
                tone: Tone.error,
                title: _state.error!,
                actions: [
                  AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    onPress: () => unawaited(_state.retry()),
                  ),
                ],
              )
            : null;

        final List<Widget> topChildren = [
          _buildTopBar(context, touch: touch),
          ?banner,
          if (!_state.loading && items.isEmpty && !_state.offline && _state.error == null)
            AppCard(
              children: [
                if (query.isNotEmpty)
                  EmptyState(
                    icon: AppIcons.search,
                    title: '没有找到与「$query」相关的$kindLabel',
                    actions: [
                      AppButton(
                        '清除搜索',
                        onPress: () {
                          _search.clear();
                          _state.clearSearch();
                        },
                      ),
                    ],
                  )
                else
                  EmptyState(
                    icon: _state.kind == MarketKindDto.theme
                        ? AppIcons.palette
                        : AppIcons.keyboard,
                    title: '还没有分享的$kindLabel',
                    actions: [
                      AppButton(
                        '分享',
                        icon: AppIcons.upload,
                        rank: ButtonRank.primary,
                        onPress: _openShare,
                      ),
                    ],
                  ),
              ],
            ),
          if (!_state.loading &&
              items.isEmpty &&
              _state.blockedAuthors.isNotEmpty)
            _buildBlockedAuthorsButton(context),
        ];

        final Widget? gridSliver = _state.loading
            ? _buildSkeletonSliver(columns: columns, gap: gridGap, count: 8)
            : items.isEmpty
            ? null
            : _buildItemsSliver(
                items: items,
                columns: columns,
                gap: gridGap,
              );

        return NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: PageScaffold(
            key: const ValueKey('market-page'),
            title: '在线市场',
            onBack: () => Navigator.maybePop(context),
            gap: AppSpace.s16,
            onRefresh: touch || widget.controller.isMobile
                ? _state.refresh
                : null,
            actions: [
              AppButton(
                '我的分享',
                rank: ButtonRank.secondary,
                icon: touch ? null : AppIcons.user,
                onPress: _openMine,
              ),
              AppButton(
                '分享',
                rank: ButtonRank.primary,
                icon: touch ? null : AppIcons.upload,
                onPress: _openShare,
              ),
            ],
            sliver: gridSliver,
            children: topChildren,
          ),
        );
      },
    );
  }

  Widget _buildTopBar(BuildContext context, {required bool touch}) {
    final segmented = Segmented<MarketKindDto>(
      key: const ValueKey('market-kind-segmented'),
      label: '浏览类型',
      full: touch,
      options: const {
        MarketKindDto.theme: '主题',
        MarketKindDto.keyboard: '键盘',
      },
      value: _state.kind,
      onChanged: _state.setKind,
    );
    final search = AppTextField(
      key: const ValueKey('market-search-field'),
      label: '按名称搜索',
      hideLabel: true,
      placeholder: '按名称搜索',
      icon: AppIcons.search,
      controller: _search,
      textInputAction: TextInputAction.search,
      inputFormatters: [LengthLimitingTextInputFormatter(64)],
      onChanged: _state.onSearchChanged,
      onSubmitted: _state.submitSearch,
      trailing: _state.query.isEmpty
          ? null
          : AppIconButton(
              AppIcons.x,
              key: const ValueKey('market-search-clear'),
              label: '清除搜索',
              onPress: () {
                _search.clear();
                _state.clearSearch();
              },
            ),
    );
    final sortMenu = AppMenu(
      groups: [
        [
          for (final (value, label) in _sortOptions)
            MenuEntry(
              label,
              checked: _state.sort == value,
              onPress: () => _state.setSort(value),
            ),
        ],
      ],
      trigger: (context, {required open, required toggle, required focusNode}) =>
          AppButton(
            _sortLabel(_state.sort),
            key: const ValueKey('market-sort-button'),
            rank: ButtonRank.secondary,
            iconEnd: AppIcons.chevronDown,
            expanded: open,
            focusNode: focusNode,
            semanticsLabel: '排序：${_sortLabel(_state.sort)}',
            onPress: toggle,
          ),
    );
    return LayoutBuilder(
      builder: (context, box) {
        if (touch || box.maxWidth < 520) {
          final maxSortWidth = box.maxWidth * 0.55;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              segmented,
              Row(
                spacing: AppSpace.s8,
                children: [
                  Expanded(child: search),
                  Flexible(
                    flex: 0,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxSortWidth),
                      child: sortMenu,
                    ),
                  ),
                ],
              ),
            ],
          );
        }
        final searchMax = box.maxWidth < 720 ? 220.0 : 280.0;
        return Row(
          spacing: AppSpace.s8,
          children: [
            segmented,
            const Spacer(),
            sortMenu,
            ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: 180,
                maxWidth: searchMax,
              ),
              child: search,
            ),
          ],
        );
      },
    );
  }

  Widget _buildSkeletonSliver({
    required int columns,
    required double gap,
    required int count,
  }) {
    final rowCount = (count + columns - 1) ~/ columns;
    return SliverMainAxisGroup(
      slivers: [
        SliverList.builder(
          itemCount: rowCount,
          itemBuilder: (context, row) {
            final start = row * columns;
            return Padding(
              padding: EdgeInsets.only(bottom: row == rowCount - 1 ? 0 : gap),
              child: Semantics(
                container: row == 0,
                label: row == 0 ? '加载中' : null,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: gap,
                  children: [
                    for (var col = 0; col < columns; col++)
                      Expanded(
                        child: start + col < count
                            ? MarketCardSkeleton(
                                key: ValueKey('market-skeleton-${start + col}'),
                                kind: _state.kind,
                              )
                            : const SizedBox.shrink(),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildItemsSliver({
    required List<MarketItemDto> items,
    required int columns,
    required double gap,
  }) {
    final skeletonTail = _state.loadingMore ? 4 : 0;
    final totalCells = items.length + skeletonTail;
    final rowCount = (totalCells + columns - 1) ~/ columns;

    return SliverMainAxisGroup(
      slivers: [
        SliverList.builder(
          itemCount: rowCount,
          itemBuilder: (context, row) {
            final start = row * columns;
            return Padding(
              padding: EdgeInsets.only(bottom: row == rowCount - 1 ? 0 : gap),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [
                    for (var col = 0; col < columns; col++)
                      Expanded(
                        child: _buildCell(
                          items: items,
                          index: start + col,
                          totalCells: totalCells,
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
        if (_state.loadMoreError case final err?)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: AppSpace.s16),
              child: NoticeBanner(
                tone: Tone.error,
                title: err,
                actions: [
                  AppButton(
                    '重试',
                    key: const ValueKey('market-load-more-retry'),
                    icon: AppIcons.refresh,
                    onPress: () => unawaited(_state.retryLoadMore()),
                  ),
                ],
              ),
            ),
          )
        else if (_state.hasMore && !_state.loadingMore)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: AppSpace.s16),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpace.s8),
                  child: AppButton(
                    '加载更多',
                    key: const ValueKey('market-load-more'),
                    rank: ButtonRank.ghost,
                    onPress: () => unawaited(_state.loadMore()),
                  ),
                ),
              ),
            ),
          ),
        if (_state.blockedAuthors.isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: AppSpace.s8),
              child: _buildBlockedAuthorsButton(context),
            ),
          ),
      ],
    );
  }

  Widget _buildBlockedAuthorsButton(BuildContext context) => Center(
    child: AppButton(
      '已屏蔽的作者',
      key: const ValueKey('market-blocked-authors-button'),
      rank: ButtonRank.ghost,
      small: true,
      onPress: () => unawaited(
        showBlockedAuthorsDialog(context, widget.controller),
      ),
    ),
  );

  Widget _buildCell({
    required List<MarketItemDto> items,
    required int index,
    required int totalCells,
  }) {
    if (index < items.length) {
      final item = items[index];
      return MarketCard(
        key: ValueKey('market-cell-${item.id}'),
        controller: widget.controller,
        state: _state,
        item: item,
        onOpen: () => unawaited(openMarketDetail(context, widget.controller, item)),
        onDownload: () => unawaited(_download(item)),
        onUse: () => unawaited(_use(item)),
        onLike: () => unawaited(_like(item)),
      );
    }
    if (index < totalCells) {
      return MarketCardSkeleton(
        key: ValueKey('market-more-skeleton-${index - items.length}'),
        kind: _state.kind,
      );
    }
    return const SizedBox.shrink();
  }
}
