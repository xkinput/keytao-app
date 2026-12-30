import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/market.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../notices.dart';
import '../../shell_frame.dart' show PageIcon;
import '../account/login.dart' show showAccountDialog;
import '../input/schema_selection.dart' show showPackageSchemaSelection;
import 'market_card.dart';
import 'market_detail.dart';
import 'market_mine_page.dart';
import 'market_share_page.dart';
import 'market_share_support.dart' show marketKindLabel;
import 'market_state.dart';

/// 在线市场 browse page: 主题 / 方案 / 键盘, debounced search, responsive card
/// grid, infinite scroll, phone pull-to-refresh, skeleton, empty, no-result,
/// offline with 重试, and failed-page recovery.
class MarketPage extends StatefulWidget {
  const MarketPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<MarketPage> createState() => _MarketPageState();
}

class _MarketPageState extends State<MarketPage> {
  MarketState? _state;
  late final TextEditingController _search = TextEditingController();
  bool _inFront = false;
  bool _wasActive = false;

  bool get _active {
    final standalone =
        context.getElementForInheritedWidgetOfExactType<PageChrome>() == null;
    return standalone ||
        (_inFront && widget.controller.activePage == AppPage.market);
  }

  void _syncActivation() {
    final active = _active;
    if (_state == null) {
      if (!active) return;
      final state = MarketState.of(widget.controller);
      _state = state;
      _search.text = state.query;
      state.addListener(_syncSearchText);
      _wasActive = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_state, state)) {
          unawaited(state.ensureLoaded());
        }
      });
      return;
    }
    if (active && !_wasActive) {
      _wasActive = true;
      final state = _state!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_state, state)) {
          unawaited(state.ensureLoaded());
        }
      });
    } else if (!active && _wasActive) {
      _wasActive = false;
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.actionsListenable.addListener(_onControllerChanged);
    widget.controller.navigationListenable.addListener(_syncActivation);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inFront = ModalRoute.isCurrentOf(context) ?? true;
    _syncActivation();
  }

  @override
  void didUpdateWidget(MarketPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.actionsListenable.removeListener(
        _onControllerChanged,
      );
      oldWidget.controller.navigationListenable.removeListener(
        _syncActivation,
      );
      widget.controller.actionsListenable.addListener(_onControllerChanged);
      widget.controller.navigationListenable.addListener(_syncActivation);
      _state?.removeListener(_syncSearchText);
      _state = null;
      _wasActive = false;
    }
    _syncActivation();
  }

  @override
  void dispose() {
    widget.controller.actionsListenable.removeListener(_onControllerChanged);
    widget.controller.navigationListenable.removeListener(_syncActivation);
    _state?.removeListener(_syncSearchText);
    _search.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted || !_active || !widget.controller.hasPendingSchemaSelectionPrompt) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_active) return;
      final prompt = widget.controller.takePendingSchemaSelectionPrompt();
      if (prompt == null) return;
      unawaited(
        showPackageSchemaSelection(
          context,
          widget.controller,
          prompt.packageKey,
          activateOnConfirm: prompt.activateOnConfirm,
          convert: prompt.convert,
        ),
      );
    });
  }

  void _syncSearchText() {
    final state = _state;
    if (state == null) return;
    if (_search.text != state.query) {
      _search.value = TextEditingValue(
        text: state.query,
        selection: TextSelection.collapsed(offset: state.query.length),
      );
    }
  }

  bool _onScroll(ScrollNotification note) {
    final state = _state;
    if (state == null || note.metrics.axis != Axis.vertical) return false;
    if (state.hasMore &&
        !state.loading &&
        !state.loadingMore &&
        state.loadMoreError == null &&
        note.metrics.pixels >= note.metrics.maxScrollExtent - 200) {
      unawaited(state.loadMore());
    }
    return false;
  }

  Future<void> _pushShare() async {
    final state = _state;
    await openMarketShare(context, widget.controller, kind: state?.kind);
    if (mounted) unawaited(_state?.refreshIfCatalogChanged());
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
    if (mounted) unawaited(_state?.refreshIfCatalogChanged());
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
      downloadMarketItem(context, _state!, item);

  Future<void> _use(MarketItemDto item) => useMarketItem(context, _state!, item);

  Future<void> _like(MarketItemDto item) =>
      toggleMarketLike(context, widget.controller, _state!, item);

  List<Widget> _headerActions({required bool touch}) => [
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
  ];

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

  static int _columnsFor(MarketKindDto kind, double windowWidth) {
    if (kind == MarketKindDto.scheme) {
      return switch (windowWidth) {
        >= 1360 => 4,
        >= 960 => 3,
        >= 600 => 2,
        _ => 1,
      };
    }
    return switch (windowWidth) {
      >= 1360 => 5,
      >= 1080 => 4,
      >= 600 => 3,
      _ => 2,
    };
  }

  @override
  Widget build(BuildContext context) => SliceListenableBuilder(
    listenable: widget.controller.navigationListenable,
    builder: (context, _) {
      if (_state == null) _syncActivation();
      return _buildBody(context);
    },
  );

  Widget _buildBody(BuildContext context) {
    final touch = AppDensity.of(context).isTouch;
    final state = _state;
    final notices = PageNotices.any(widget.controller, quota: true, updates: true)
        ? PageNotices(controller: widget.controller, quota: true, updates: true)
        : null;
    if (state == null) {
      return PageScaffold(
        key: PageStorageKey(AppPage.market.id),
        title: AppPage.market.heading,
        gap: AppSpace.s16,
        banner: notices,
        actions: _headerActions(touch: touch),
        wrapActions: true,
      );
    }
    final windowWidth = MediaQuery.sizeOf(context).width;

    return SliceListenableBuilder(
      listenable: Listenable.merge([widget.controller.marketPageListenable, state]),
      builder: (context, _) {
        final items = state.visibleItems;
        final kindLabel = marketKindLabel(state.kind);
        final columns = _columnsFor(state.kind, windowWidth);
        final gridGap = state.kind == MarketKindDto.scheme && windowWidth < 600
            ? 10.0
            : windowWidth >= 600
            ? AppSpace.s16
            : AppSpace.s12;
        final query = state.submittedQuery;
        final pageNotices =
            PageNotices.any(widget.controller, quota: true, updates: true)
            ? PageNotices(
                controller: widget.controller,
                quota: true,
                updates: true,
              )
            : null;

        final Widget? banner = state.offline
            ? NoticeBanner(
                tone: Tone.warning,
                icon: AppIcons.cloudOff,
                title: '当前离线，已下载的内容仍可使用',
                actions: [
                  AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    onPress: () => unawaited(state.retry()),
                  ),
                ],
              )
            : state.error != null && items.isEmpty
            ? NoticeBanner(
                tone: Tone.error,
                title: state.error!,
                actions: [
                  AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    onPress: () => unawaited(state.retry()),
                  ),
                ],
              )
            : null;

        final List<Widget> topChildren = [
          _buildTopBar(context, state, touch: touch),
          ?banner,
          if (!state.loading &&
              items.isEmpty &&
              !state.offline &&
              state.error == null)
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
                          state.clearSearch();
                        },
                      ),
                    ],
                  )
                else
                  EmptyState(
                    icon: state.kind == MarketKindDto.theme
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
          if (!state.loading &&
              items.isEmpty &&
              state.blockedAuthors.isNotEmpty)
            _buildBlockedAuthorsButton(context),
        ];

        final Widget? gridSliver = state.loading
            ? _buildSkeletonSliver(
                state,
                columns: columns,
                gap: gridGap,
                count: 8,
              )
            : items.isEmpty
            ? null
            : _buildItemsSliver(
                state,
                items: items,
                columns: columns,
                gap: gridGap,
              );

        return NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: PageScaffold(
            key: PageStorageKey(AppPage.market.id),
            title: AppPage.market.heading,
            gap: AppSpace.s16,
            banner: pageNotices,
            onRefresh: touch || widget.controller.isMobile
                ? state.refresh
                : null,
            actions: _headerActions(touch: touch),
            wrapActions: true,
            sliver: gridSliver,
            children: topChildren,
          ),
        );
      },
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    MarketState state, {
    required bool touch,
  }) {
    final segmented = Segmented<MarketKindDto>(
      key: const ValueKey('market-kind-segmented'),
      label: '浏览类型',
      full: touch,
      options: const {
        MarketKindDto.theme: '主题',
        MarketKindDto.scheme: '方案',
        MarketKindDto.keyboard: '键盘',
      },
      value: state.kind,
      onChanged: state.setKind,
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
      onChanged: state.onSearchChanged,
      onSubmitted: state.submitSearch,
      trailing: state.query.isEmpty
          ? null
          : AppIconButton(
              AppIcons.x,
              key: const ValueKey('market-search-clear'),
              label: '清除搜索',
              onPress: () {
                _search.clear();
                state.clearSearch();
              },
            ),
    );
    final sortMenu = AppMenu(
      groups: [
        [
          for (final (value, label) in _sortOptions)
            MenuEntry(
              label,
              checked: state.sort == value,
              onPress: () => state.setSort(value),
            ),
        ],
      ],
      trigger: (context, {required open, required toggle, required focusNode}) =>
          AppButton(
            _sortLabel(state.sort),
            key: const ValueKey('market-sort-button'),
            rank: ButtonRank.secondary,
            iconEnd: AppIcons.chevronDown,
            expanded: open,
            focusNode: focusNode,
            semanticsLabel: '排序：${_sortLabel(state.sort)}',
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

  Widget _buildSkeletonSliver(
    MarketState state, {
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
                                kind: state.kind,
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

  Widget _buildItemsSliver(
    MarketState state, {
    required List<MarketItemDto> items,
    required int columns,
    required double gap,
  }) {
    final skeletonTail = state.loadingMore ? 4 : 0;
    final totalCells = items.length + skeletonTail;
    final rowCount = (totalCells + columns - 1) ~/ columns;

    return SliverMainAxisGroup(
      slivers: [
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final cellWidth =
                (constraints.crossAxisExtent - gap * (columns - 1)) / columns;
            return SliverList.builder(
              itemCount: rowCount,
              itemBuilder: (context, row) {
                final start = row * columns;
                return Padding(
                  padding: EdgeInsets.only(
                    bottom: row == rowCount - 1 ? 0 : gap,
                  ),
                  child: _EqualMarketRow(
                    gap: gap,
                    children: [
                      for (var col = 0; col < columns; col++)
                        _buildCell(
                          state,
                          items: items,
                          index: start + col,
                          totalCells: totalCells,
                          cellWidth: cellWidth,
                        ),
                    ],
                  ),
                );
              },
            );
          },
        ),
        if (state.loadMoreError case final err?)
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
                    onPress: () => unawaited(state.retryLoadMore()),
                  ),
                ],
              ),
            ),
          )
        else if (state.hasMore && !state.loadingMore)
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
                    onPress: () => unawaited(state.loadMore()),
                  ),
                ),
              ),
            ),
          ),
        if (state.blockedAuthors.isNotEmpty)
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

  Widget _buildCell(
    MarketState state, {
    required List<MarketItemDto> items,
    required int index,
    required int totalCells,
    required double cellWidth,
  }) {
    if (index < items.length) {
      final item = items[index];
      if (item.kind == MarketKindDto.scheme) {
        return MarketSchemeCard(
          key: ValueKey('market-cell-${item.id}'),
          controller: widget.controller,
          state: state,
          item: item,
          cellWidth: cellWidth,
          onOpen: () =>
              unawaited(openMarketDetail(context, widget.controller, item)),
          onDownload: () => unawaited(_download(item)),
          onUse: () => unawaited(_use(item)),
          onLike: () => unawaited(_like(item)),
        );
      }
      return MarketCard(
        key: ValueKey('market-cell-${item.id}'),
        controller: widget.controller,
        state: state,
        item: item,
        cellWidth: cellWidth,
        onOpen: () => unawaited(openMarketDetail(context, widget.controller, item)),
        onDownload: () => unawaited(_download(item)),
        onUse: () => unawaited(_use(item)),
        onLike: () => unawaited(_like(item)),
      );
    }
    if (index < totalCells) {
      return MarketCardSkeleton(
        key: ValueKey('market-more-skeleton-${index - items.length}'),
        kind: state.kind,
      );
    }
    return const SizedBox.shrink();
  }
}

/// Lays out equal-width cards in one row and stretches shorter cards to the
/// tallest card without calling [IntrinsicHeight]'s extra dry intrinsic pass.
class _EqualMarketRow extends MultiChildRenderObjectWidget {
  const _EqualMarketRow({required this.gap, required super.children});
  final double gap;

  @override
  _RenderEqualMarketRow createRenderObject(BuildContext context) =>
      _RenderEqualMarketRow(gap);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderEqualMarketRow renderObject,
  ) => renderObject.gap = gap;
}

class _EqualMarketRowParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderEqualMarketRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _EqualMarketRowParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _EqualMarketRowParentData> {
  _RenderEqualMarketRow(this._gap);

  double _gap;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _EqualMarketRowParentData) {
      child.parentData = _EqualMarketRowParentData();
    }
  }

  @override
  void performLayout() {
    final children = getChildrenAsList();
    if (children.isEmpty) {
      size = constraints.constrain(Size.zero);
      return;
    }
    final width = constraints.maxWidth;
    final columns = children.length;
    final cellWidth = math.max(0.0, (width - _gap * (columns - 1)) / columns);
    var maxHeight = 0.0;
    for (final child in children) {
      child.layout(
        BoxConstraints.tightFor(width: cellWidth),
        parentUsesSize: true,
      );
      if (child.size.height > maxHeight) maxHeight = child.size.height;
    }
    for (var i = 0; i < columns; i++) {
      final child = children[i];
      if (child.size.height < maxHeight) {
        child.layout(
          BoxConstraints.tight(Size(cellWidth, maxHeight)),
          parentUsesSize: true,
        );
      }
      (child.parentData! as _EqualMarketRowParentData).offset = Offset(
        i * (cellWidth + _gap),
        0,
      );
    }
    size = constraints.constrain(Size(width, maxHeight));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
