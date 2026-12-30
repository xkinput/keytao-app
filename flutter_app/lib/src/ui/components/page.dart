import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../features/search/search_reveal.dart' show SearchPageScope;
import '../theme/breakpoints.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'overlays.dart' show AppMenuButton, ToastDock;
import 'preview_stage.dart' show StickySlot;
import 'surface.dart';

/// Shares how far the header of a phone page has scrolled away, from 0 to 1,
/// with the bottom navigation. The shell puts it above both.
class PageChrome extends InheritedNotifier<ValueNotifier<double>> {
  const PageChrome({
    super.key,
    required ValueNotifier<double> collapse,
    required super.child,
  }) : super(notifier: collapse);

  static ValueNotifier<double>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PageChrome>()?.notifier;
}

/// Provides whether the enclosing page is currently visible on screen.
/// Pages inside a multi-page deck use this to defer controller-driven rebuilds
/// while offscreen and flush once when becoming visible again.
class PageVisibilityScope extends InheritedWidget {
  const PageVisibilityScope({
    super.key,
    required this.visible,
    required super.child,
  });

  final ValueListenable<bool> visible;

  static ValueListenable<bool>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PageVisibilityScope>()?.visible;

  @override
  bool updateShouldNotify(PageVisibilityScope oldWidget) =>
      visible != oldWidget.visible;
}

/// Like [ListenableBuilder], but defers rebuilds while the enclosing
/// [PageVisibilityScope] reports `false` and flushes once when visible again.
class SliceListenableBuilder extends StatefulWidget {
  const SliceListenableBuilder({
    super.key,
    required this.listenable,
    required this.builder,
    this.child,
  });

  final Listenable listenable;
  final TransitionBuilder builder;
  final Widget? child;

  @override
  State<SliceListenableBuilder> createState() => _SliceListenableBuilderState();
}

class _SliceListenableBuilderState extends State<SliceListenableBuilder> {
  ValueListenable<bool>? _visibility;
  bool _dirtyWhileHidden = false;

  bool get _isVisible => _visibility?.value ?? true;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_onSliceChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = PageVisibilityScope.maybeOf(context);
    if (!identical(_visibility, next)) {
      _visibility?.removeListener(_onVisibilityChanged);
      _visibility = next;
      _visibility?.addListener(_onVisibilityChanged);
      if (_isVisible && _dirtyWhileHidden) {
        _dirtyWhileHidden = false;
      }
    }
  }

  @override
  void didUpdateWidget(covariant SliceListenableBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.listenable, widget.listenable)) {
      oldWidget.listenable.removeListener(_onSliceChanged);
      widget.listenable.addListener(_onSliceChanged);
    }
  }

  void _onSliceChanged() {
    if (!mounted) return;
    if (_isVisible) {
      _dirtyWhileHidden = false;
      setState(() {});
    } else {
      _dirtyWhileHidden = true;
    }
  }

  void _onVisibilityChanged() {
    if (!mounted) return;
    if (_isVisible && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_onSliceChanged);
    _visibility?.removeListener(_onVisibilityChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, widget.child);
}

/// A page: header, optional banner, optional pinned preview, content.
///
/// The header is transparent until content lies below it, then glass. Content
/// scrolls under it and ends above `MediaQuery.padding.bottom`, where the
/// shell counts its bottom navigation.
class PageScaffold extends StatefulWidget {
  const PageScaffold({
    super.key,
    required this.title,
    this.onBack,
    this.actions = const [],
    this.banner,
    this.sticky,
    this.form = false,
    this.gap = AppSpace.s32,
    this.children = const [],
    this.sliver,
    this.onRefresh,
  });

  final String title;

  /// Set on sub-pages: shows the back button.
  final VoidCallback? onBack;
  final List<Widget> actions;

  /// A `NoticeBanner` for the whole page.
  final Widget? banner;

  /// A `PreviewStage` that stays below the header while the page scrolls.
  final Widget? sticky;

  /// Keeps the content at 720 wide, for pages with settings only.
  final bool form;

  /// Between the sections of the page.
  final double gap;
  final List<Widget> children;

  /// A long list that is built while it scrolls, below [children].
  final Widget? sliver;

  /// Pull-to-refresh callback for touch pages.
  final Future<void> Function()? onRefresh;

  @override
  State<PageScaffold> createState() => _PageScaffoldState();
}

class _PageScaffoldState extends State<PageScaffold> {
  final _scrolled = ValueNotifier(false);
  final _ownCollapse = ValueNotifier(0.0);
  final _sticky = GlobalKey();
  late ValueNotifier<double> _collapse;
  (String, TextStyle, TextDirection, TextScaler)? _titleMeasureKey;
  Size _titleSize = Size.zero;

  Size _measureTitle(
    String title,
    TextStyle style,
    TextDirection direction,
    TextScaler scaler,
  ) {
    final key = (title, style, direction, scaler);
    if (_titleMeasureKey == key) return _titleSize;
    final painter = TextPainter(
      text: TextSpan(text: title, style: style),
      maxLines: 1,
      textDirection: direction,
      textScaler: scaler,
    )..layout();
    _titleSize = painter.size;
    painter.dispose();
    _titleMeasureKey = key;
    return _titleSize;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _collapse = PageChrome.maybeOf(context) ?? _ownCollapse;
    // The page before this one may have scrolled the header away.
    if (_collapse.value > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _collapse.value = 0;
      });
    }
  }

  @override
  void dispose() {
    _scrolled.dispose();
    _ownCollapse.dispose();
    super.dispose();
  }

  bool _sync(ScrollMetrics metrics, [double delta = 0]) {
    if (metrics.axis != Axis.vertical) return false;
    final top = metrics.pixels;
    _scrolled.value = top > 4;
    if (WidthClass.of(context) != WidthClass.compact || top <= 0) {
      _collapse.value = 0;
    } else if (top <= metrics.maxScrollExtent) {
      _collapse.value = (_collapse.value + delta / 96).clamp(0, 1);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final phone = width == WidthClass.compact;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    var inset = MediaQuery.paddingOf(context);
    // The keyboard covers the bottom navigation.
    if (keyboard > 0) inset = inset.copyWith(bottom: 0);
    return SearchPageScope(
      page: widget.title,
      child: _SilentBelow(
      child: SafeArea(
        top: false,
        bottom: false,
        // The page ends above the keyboard of a phone.
        child: Padding(
          padding: EdgeInsets.only(bottom: keyboard),
          child: LayoutBuilder(
            builder: (context, box) {
              // Next to a keyboard in landscape the field matters more.
              final squeezed = keyboard > 0 && box.maxHeight < 160;
              final side = math.max(
                width.margin,
                (box.maxWidth - AppWidth.page) / 2,
              );
              final scaler = MediaQuery.textScalerOf(context);
              final titleStyle = phone ? AppType.pagePhone : AppType.page;
              final titleSize = _measureTitle(
                widget.title,
                titleStyle,
                Directionality.of(context),
                scaler,
              );
              final innerWidth = math.max(0.0, box.maxWidth - side * 2);
              final backWidth = widget.onBack == null ? 0.0 : 44.0 + AppSpace.s8;
              final actionsNeed = widget.actions.isEmpty
                  ? 0.0
                  : widget.actions.fold<double>(
                          0.0,
                          (sum, action) =>
                              sum +
                              ((action is AppIconButton ||
                                      action is AppMenuButton)
                                  ? 44.0
                                  : scaler.scale(72.0)),
                        ) +
                        AppSpace.s8 * widget.actions.length;
              final hasNonIconAction = widget.actions.any(
                (action) =>
                    action is! AppIconButton && action is! AppMenuButton,
              );
              // At narrow widths + large text scale (e.g. 320 px @ 200%),
              // wrapping text actions below the title keeps the title legible
              // without altering normal sizes.
              final wrapActions =
                  hasNonIconAction &&
                  innerWidth - backWidth - titleSize.width < actionsNeed;
              final bar = squeezed
                  ? 0.0
                  : math.max(
                      phone ? 56.0 : 72.0,
                      titleSize.height + AppSpace.s12,
                    );
              // A pinned stage would leave a low window no room for the page.
              final pinned = widget.sticky != null && box.maxHeight >= 600;
              final scroll = NotificationListener<ScrollMetricsNotification>(
                onNotification: (note) =>
                    note.depth == 0 && _sync(note.metrics),
                child: NotificationListener<ScrollUpdateNotification>(
                  onNotification: (note) =>
                      note.depth == 0 &&
                      _sync(note.metrics, note.scrollDelta ?? 0),
                  child: CustomScrollView(
                    physics: widget.onRefresh == null
                        ? null
                        : const AlwaysScrollableScrollPhysics(),
                    slivers: _slivers(
                      bar: bar,
                      side: side,
                      inset: inset,
                      pinned: pinned,
                      wrapActions: wrapActions,
                      end: phone ? AppSpace.s32 : AppSpace.s48,
                    ),
                  ),
                ),
              );
              return Stack(
                fit: StackFit.expand,
                children: [
                  if (widget.onRefresh case final onRefresh?)
                    RefreshIndicator(
                      edgeOffset: inset.top + bar,
                      onRefresh: onRefresh,
                      child: scroll,
                    )
                  else
                    scroll,
                  if (!squeezed)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: ListenableBuilder(
                        listenable: Listenable.merge([_scrolled, _collapse]),
                        builder: (context, _) => _header(
                          context,
                          bar: bar,
                          side: side,
                          top: inset.top,
                          phone: phone,
                          wrapActions: wrapActions,
                          // Closes the gap above a pinned stage.
                          foot: pinned ? AppSpace.s8 : 0,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    ),
    );
  }

  List<Widget> _slivers({
    required double bar,
    required double side,
    required EdgeInsets inset,
    required bool pinned,
    required bool wrapActions,
    required double end,
  }) {
    final banner = widget.banner, sticky = widget.sticky;
    final stage = sticky == null
        ? null
        : Padding(
            key: _sticky,
            padding: EdgeInsets.fromLTRB(side, AppSpace.s8, side, 0),
            child: ValueListenableBuilder(
              valueListenable: _scrolled,
              builder: (context, scrolled, child) =>
                  StickySlot(scrolled: scrolled && pinned, child: child!),
              child: ToastDock(stage: true, child: sticky),
            ),
          );
    return [
      _HeaderSpace(bar: bar, top: inset.top, collapse: _collapse),
      if (wrapActions && widget.actions.isNotEmpty)
        SliverPadding(
          padding: EdgeInsets.fromLTRB(side, AppSpace.s4, side, AppSpace.s8),
          sliver: SliverToBoxAdapter(
            child: Wrap(
              key: const ValueKey('page-wrapped-actions'),
              spacing: AppSpace.s8,
              runSpacing: AppSpace.s8,
              children: widget.actions,
            ),
          ),
        ),
      if (banner != null)
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            side,
            AppSpace.s8,
            side,
            stage == null
                ? AppSpace.s24
                : math.max(
                    0.0,
                    math.min(widget.gap, AppSpace.s24) - AppSpace.s8,
                  ),
          ),
          sliver: SliverToBoxAdapter(child: banner),
        ),
      if (stage != null)
        pinned
            ? PinnedHeaderSliver(child: stage)
            : SliverToBoxAdapter(child: stage),
      SliverPadding(
        // A banner that comes or goes must not build the page anew.
        key: const ValueKey('page-content'),
        padding: EdgeInsets.fromLTRB(
          side,
          stage != null
              ? widget.gap
              : banner != null
              ? 0
              : AppSpace.s8,
          side,
          end + inset.bottom,
        ),
        sliver: SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: widget.form ? AppWidth.form : double.infinity,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: widget.gap,
                    children: widget.children,
                  ),
                ),
              ),
            ),
            if (widget.sliver case final sliver?)
              SliverPadding(
                padding: EdgeInsets.only(
                  top: widget.children.isEmpty ? 0 : widget.gap,
                ),
                sliver: sliver,
              ),
          ],
        ),
      ),
    ];
  }

  Widget _header(
    BuildContext context, {
    required double bar,
    required double side,
    required double top,
    required bool phone,
    required bool wrapActions,
    required double foot,
  }) {
    final shown = 1 - _collapse.value;
    final palette = AppPalette.of(context), scrolled = _scrolled.value;
    final visibleActions = wrapActions ? const <Widget>[] : widget.actions;
    final last = visibleActions.lastOrNull;
    final tail = last is Row ? last.children.lastOrNull : last;
    final icon = tail is AppIconButton || tail is AppMenuButton;
    return SizedBox(
      height: top + bar * shown + foot,
      child: GlassSurface(
        active: scrolled,
        idleColor: const Color(0x00000000),
        child: PaletteScope(
          // On the bare ground until something scrolls below it.
          palette: scrolled ? palette.onGlass : palette,
          child: Stack(
            children: [
              Positioned(
                left: side - (widget.onBack == null ? 0 : AppSpace.s12),
                right: side - (icon && phone ? AppSpace.s12 : 0),
                bottom: foot,
                height: bar,
                child: Opacity(
                  // Behind the clock of a phone it must not be seen.
                  opacity: top > 0 ? shown : 1,
                  child: Row(
                    spacing: AppSpace.s8,
                    children: [
                      if (widget.onBack case final onBack?)
                        AppIconButton(
                          AppIcons.arrowLeft,
                          label: '返回',
                          onPress: onBack,
                        ),
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: phone ? AppType.pagePhone : AppType.page,
                          ),
                        ),
                      ),
                      ...visibleActions,
                    ],
                  ),
                ),
              ),
              if (scrolled)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 1,
                  child: ColoredBox(color: palette.line),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Takes a page below a dialog out of what screen readers get. The barrier of
/// the dialog hides it from them too, but then Flutter 3.50 keeps half of its
/// nodes, and a change of the page crashes on a control outside the view.
class _SilentBelow extends SingleChildRenderObjectWidget {
  const _SilentBelow({required super.child});

  static bool _silent(BuildContext context) =>
      ModalRoute.isCurrentOf(context) == false;

  @override
  _RenderSilentBelow createRenderObject(BuildContext context) =>
      _RenderSilentBelow(_silent(context));

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSilentBelow renderObject,
  ) => renderObject.silent = _silent(context);
}

class _RenderSilentBelow extends RenderProxyBox {
  _RenderSilentBelow(this._silent);

  bool _silent;
  set silent(bool value) {
    if (value == _silent) return;
    _silent = value;
    if (value) child?.clearSemantics();
    markNeedsSemanticsUpdate();
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (!_silent) super.visitChildrenForSemantics(visitor);
  }
}

/// Keeps the place of the header, which is painted above the scroll view, and
/// tells pinned slivers and `ensureVisible` how much of the top it covers.
class _HeaderSpace extends LeafRenderObjectWidget {
  const _HeaderSpace({
    required this.bar,
    required this.top,
    required this.collapse,
  });
  final double bar, top;
  final ValueNotifier<double> collapse;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHeaderSpace(this);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeaderSpace renderObject,
  ) => renderObject.space = this;
}

class _RenderHeaderSpace extends RenderSliver {
  _RenderHeaderSpace(this._space);

  _HeaderSpace _space;
  set space(_HeaderSpace value) {
    if (attached && value.collapse != _space.collapse) {
      _space.collapse.removeListener(markNeedsLayout);
      value.collapse.addListener(markNeedsLayout);
    }
    _space = value;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _space.collapse.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _space.collapse.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void performLayout() {
    final full = _space.top + _space.bar;
    final room = constraints.remainingPaintExtent;
    final layout = (full - constraints.scrollOffset).clamp(0.0, room);
    final covered = _space.top + _space.bar * (1 - _space.collapse.value);
    geometry = SliverGeometry(
      scrollExtent: full,
      paintOrigin: constraints.overlap,
      paintExtent: math.max(layout, math.min(covered, room)),
      layoutExtent: layout,
      maxPaintExtent: full,
      maxScrollObstructionExtent: full,
    );
  }
}

/// Parts of a page side by side from 840 on, below each other before that.
class PageColumns extends StatelessWidget {
  const PageColumns({
    super.key,
    this.flex = const [1, 1],
    this.equal = false,
    required this.children,
  });

  /// Shares of the width, such as `[7, 5]`.
  final List<int> flex;

  /// Cards next to each other end on one line.
  final bool equal;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    if (!(width >= WidthClass.expanded)) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: width.gutter,
        children: children,
      );
    }
    final gap = width.gutter;
    final parts = flex.fold(0, (sum, part) => sum + part);
    return LayoutBuilder(
      builder: (context, box) => _ColumnsRow(
        equal: equal,
        spacing: gap,
        children: [
          for (final (index, child) in children.indexed)
            Expanded(
              // On the grid of the page: a share spans its own gaps too.
              flex: (((box.maxWidth + gap) * flex[index] / parts - gap) * 100)
                  .round(),
              child: child,
            ),
        ],
      ),
    );
  }
}

/// [IntrinsicHeight] cannot be used here: a [LayoutBuilder] has no intrinsic
/// size. The columns are laid out a second time instead.
class _ColumnsRow extends Row {
  const _ColumnsRow({
    required this.equal,
    required super.spacing,
    required super.children,
  }) : super(crossAxisAlignment: CrossAxisAlignment.start);
  final bool equal;

  @override
  RenderFlex createRenderObject(BuildContext context) => _RenderColumns(
    equal,
    textDirection: getEffectiveTextDirection(context),
    crossAxisAlignment: crossAxisAlignment,
    spacing: spacing,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderColumns renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.equal = equal;
  }
}

class _RenderColumns extends RenderFlex {
  _RenderColumns(
    this._equal, {
    super.textDirection,
    super.crossAxisAlignment,
    super.spacing,
  });

  bool _equal;
  set equal(bool value) {
    if (value == _equal) return;
    _equal = value;
    markNeedsLayout();
  }

  /// Loose enough that Flutter does not turn a column into a relayout boundary
  /// (tight constraints stop `markNeedsLayout` from reaching this row when a
  /// column grows or shrinks), yet bounded so height-filling content inside a
  /// column still expands to match the tallest column.
  static const _relayoutSlack = 0.01;

  @override
  void performLayout() {
    super.performLayout();
    if (!_equal) return;
    for (final child in getChildrenAsList()) {
      child.layout(
        BoxConstraints(
          minWidth: child.size.width,
          maxWidth: child.size.width,
          minHeight: size.height,
          maxHeight: size.height + _relayoutSlack,
        ),
        parentUsesSize: true,
      );
    }
  }
}
