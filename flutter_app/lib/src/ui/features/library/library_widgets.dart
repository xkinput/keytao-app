import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../../theme.dart' show appFontFallback;

/// [style] for the keys of an input code.
TextStyle codeStyle(BuildContext context, [TextStyle style = AppType.body]) =>
    style.copyWith(
      fontFamily: 'Menlo',
      fontFamilyFallback: [
        'Consolas',
        'monospace',
        ...appFontFallback(context),
      ],
    );

/// Text so large that parts side by side go below each other.
bool largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(1) > 1.2;

/// Keeps a form open until its changes are saved or given up: the back button
/// of a phone, Escape and [close] ask first.
class EditGuard extends StatelessWidget {
  const EditGuard({
    super.key,
    required this.dirty,
    this.locked = false,
    this.onLeave,
    required this.child,
  });
  final bool dirty;

  /// While something is being written.
  final bool locked;

  /// In place of closing the dialog, for a form that has a window of its own.
  final VoidCallback? onLeave;
  final Widget child;

  static void close(BuildContext context) => Navigator.maybePop(context);

  Future<void> _leave(BuildContext context) async {
    if (locked) return;
    if (dirty) {
      final leave = await confirm(
        context,
        title: '放弃未保存的修改？',
        ok: '放弃',
        danger: true,
      );
      if (!leave || !context.mounted) return;
    }
    if (onLeave case final leave?) return leave();
    if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !dirty && !locked && onLeave == null,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) _leave(context);
    },
    child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => close(context),
      },
      // Escape is heard here also while no field or button has the focus.
      child: FocusScope(autofocus: true, child: child),
    ),
  );
}

/// A form in a dialog of the App, or alone in a small window of its own.
class EditorPane extends StatelessWidget {
  const EditorPane({
    super.key,
    this.window = false,
    this.fullPage = false,
    this.onBack,
    required this.title,
    this.actions = const [],
    required this.child,
  });
  final bool window;

  /// Renders a full-page phone header with a back arrow (enabled while
  /// [onBack] is non-null, disabled while null).
  final bool fullPage;

  /// Back callback for the full-page phone header.
  final VoidCallback? onBack;
  final String title;
  final List<Widget> actions;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final phoneHeader = !window && (fullPage || onBack != null);
    if (!window && !phoneHeader) {
      return DialogPane(title: title, actions: actions, child: child);
    }
    final palette = AppPalette.of(context);
    if (phoneHeader) {
      final slop = touchSlop(context);
      return Semantics(
        role: SemanticsRole.dialog,
        scopesRoute: true,
        namesRoute: true,
        explicitChildNodes: true,
        label: title,
        child: DefaultTextStyle.merge(
          style: AppType.body.copyWith(color: palette.ink),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 56,
                child: Padding(
                  padding: EdgeInsets.only(
                    left: AppSpace.s4 - slop.left,
                    right: AppSpace.s16,
                  ),
                  child: Row(
                    spacing: AppSpace.s8 - slop.right,
                    children: [
                      AppIconButton(
                        AppIcons.arrowLeft,
                        label: '返回',
                        onPress: onBack,
                      ),
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.pagePhone,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpace.s16,
                    AppSpace.s4,
                    AppSpace.s16,
                    AppSpace.s24,
                  ),
                  child: child,
                ),
              ),
              if (actions.isNotEmpty)
                ToastDock(
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpace.s16,
                      AppSpace.s12,
                      AppSpace.s16,
                      AppSpace.s16,
                    ),
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: palette.line)),
                    ),
                    child: Row(
                      spacing: AppSpace.s8,
                      children: [for (final a in actions) Expanded(child: a)],
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }
    return SafeArea(
      child: DefaultTextStyle.merge(
        style: AppType.body.copyWith(color: palette.ink),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpace.s16,
                AppSpace.s16,
                AppSpace.s16,
                AppSpace.s8,
              ),
              child: Semantics(
                header: true,
                child: Text(title, style: AppType.title),
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.s16,
                  AppSpace.s4,
                  AppSpace.s16,
                  AppSpace.s24,
                ),
                child: child,
              ),
            ),
            if (actions.isNotEmpty)
              ToastDock(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpace.s16,
                    vertical: AppSpace.s12,
                  ),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: palette.line)),
                  ),
                  child: ActionBar(
                    alignment: WrapAlignment.end,
                    children: actions,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The box of an [AppCheckbox] without its text, for a line that already has
/// one.
class TickBox extends StatelessWidget {
  const TickBox({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// The box itself; the area to press is larger.
  static const box = 20.0;
  static double sizeOf(BuildContext context) =>
      AppDensity.of(context).control + touchSlop(context).horizontal;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Pressable(
      label: label,
      button: false,
      bounce: false,
      checked: value,
      radius: AppRadius.xs,
      onPress: onChanged == null ? null : () => onChanged!(!value),
      builder: (context, state) => SizedBox.square(
        dimension: sizeOf(context),
        child: Center(
          child: Opacity(
            opacity: state == PressState.disabled ? .4 : 1,
            child: Container(
              width: box,
              height: box,
              alignment: Alignment.center,
              padding: EdgeInsets.zero,
              decoration: AppDecoration(
                gradient: value ? AppPalette.accentFill : null,
                color: state == PressState.hovered ? palette.hover : null,
                border: value ? null : palette.controlBorder,
                radius: AppRadius.xs,
              ),
              child: value
                  ? const Icon(
                      AppIcons.check,
                      size: AppIconSize.small,
                      color: AppPalette.onAccent,
                    )
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

/// The surface of an [AppCard] around lines that are built while they scroll.
class SliverCard extends StatelessWidget {
  const SliverCard({super.key, required this.sliver});
  final Widget sliver;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return DecoratedSliver(
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      sliver: SliverPadding(
        padding: const EdgeInsets.all(AppDecoration.borderWidth),
        sliver: sliver,
      ),
    );
  }
}

/// One line of a [SliverCard]: parted from the one before, cut round at the
/// ends of the card.
class SliverCardLine extends StatelessWidget {
  const SliverCardLine({
    super.key,
    required this.first,
    required this.last,
    this.divider,
    required this.child,
  });
  final bool first, last;

  /// Whether to draw a 1 px hairline along the top edge. Defaults to `!first`.
  final bool? divider;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const round = Radius.circular(AppRadius.lg - AppDecoration.borderWidth);
    final showDivider = divider ?? !first;
    final line = Container(
      foregroundDecoration: showDivider
          ? BoxDecoration(
              border: Border(top: BorderSide(color: AppPalette.of(context).line)),
            )
          : null,
      child: child,
    );
    if (!first && !last) return line;
    return ClipRRect(
      borderRadius: BorderRadius.vertical(
        top: first ? round : Radius.zero,
        bottom: last ? round : Radius.zero,
      ),
      child: line,
    );
  }
}

/// Stays in view beside a long list in a [SliverCrossAxisGroup], as far below
/// the header of the page as at first. That group forgets how far a
/// [PinnedHeaderSliver] is moved out of the way of the header.
class SliverBeside extends SingleChildRenderObjectWidget {
  const SliverBeside({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSliverBeside();
}

class _RenderSliverBeside extends RenderSliverSingleBoxAdapter {
  double _top = 0;

  @override
  double childMainAxisPosition(RenderBox child) => _top;

  @override
  void performLayout() {
    final child = this.child!;
    child.layout(constraints.asBoxConstraints(), parentUsesSize: true);
    final height = child.size.height;
    final room = constraints.remainingPaintExtent;
    // How far this part would have moved up without being held.
    final moved =
        constraints.precedingScrollExtent -
        (constraints.viewportMainAxisExtent - room);
    _top = moved.clamp(0.0, constraints.overlap + AppSpace.s8);
    (child.parentData! as SliverPhysicalParentData).paintOffset = Offset(
      0,
      _top,
    );
    geometry = SliverGeometry(
      scrollExtent: height,
      paintExtent: math.min(_top + height, room),
      layoutExtent: (height - constraints.scrollOffset).clamp(0.0, room),
      maxPaintExtent: _top + height,
      hasVisualOverflow: true,
    );
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    // Held in place, it is no part of what scrolls.
    if (_top > 0) config.addTagForChildren(RenderViewport.excludeFromScrolling);
  }
}

/// A sliver with a box footer that sticks to the lower edge of the viewport
/// while the sliver is taller than the screen, and rests at the bottom of the
/// sliver once its end is reached.
class SliverStickyFooter extends StatelessWidget {
  const SliverStickyFooter({
    super.key,
    required this.sliver,
    required this.footer,
    this.topGap = 0,
    this.bottomInset = 0,
  });

  final Widget sliver;
  final Widget? footer;

  /// Extra vertical space between [sliver] and [footer] when resting at the
  /// end of the list.
  final double topGap;

  /// Distance kept above the lower viewport edge while sticky (for example,
  /// the system navigation bar inset).
  final double bottomInset;

  @override
  Widget build(BuildContext context) => _SliverStickyFooter(
    sliver: sliver,
    footer: footer,
    topGap: topGap,
    bottomInset: bottomInset,
  );
}

class _SliverStickyFooter
    extends SlottedMultiChildRenderObjectWidget<_FooterSlot, RenderObject> {
  const _SliverStickyFooter({
    required this.sliver,
    required this.footer,
    required this.topGap,
    required this.bottomInset,
  });

  final Widget sliver;
  final Widget? footer;
  final double topGap;
  final double bottomInset;

  @override
  Iterable<_FooterSlot> get slots => _FooterSlot.values;

  @override
  Widget? childForSlot(_FooterSlot slot) => switch (slot) {
    _FooterSlot.body => sliver,
    _FooterSlot.footer => footer,
  };

  @override
  _RenderSliverStickyFooter createRenderObject(BuildContext context) =>
      _RenderSliverStickyFooter(topGap: topGap, bottomInset: bottomInset);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSliverStickyFooter renderObject,
  ) {
    renderObject
      ..topGap = topGap
      ..bottomInset = bottomInset;
  }
}

enum _FooterSlot { body, footer }

class _RenderSliverStickyFooter extends RenderSliver
    with
        RenderSliverHelpers,
        SlottedContainerRenderObjectMixin<_FooterSlot, RenderObject> {
  _RenderSliverStickyFooter({
    required double topGap,
    required double bottomInset,
  }) : _topGap = topGap,
       _bottomInset = bottomInset;

  double _topGap;
  set topGap(double value) {
    if (value == _topGap) return;
    _topGap = value;
    markNeedsLayout();
  }

  double _bottomInset;
  set bottomInset(double value) {
    if (value == _bottomInset) return;
    _bottomInset = value;
    markNeedsLayout();
  }

  RenderSliver get _body => childForSlot(_FooterSlot.body)! as RenderSliver;
  RenderBox? get _footer => childForSlot(_FooterSlot.footer) as RenderBox?;

  double _footerPosition = 0;

  @override
  void performLayout() {
    _body.layout(constraints, parentUsesSize: true);
    final bodyGeometry = _body.geometry!;
    final footer = _footer;
    if (footer == null) {
      geometry = bodyGeometry;
      return;
    }
    footer.layout(constraints.asBoxConstraints(), parentUsesSize: true);
    final footerExtent = footer.size.height;
    final scrollExtent = bodyGeometry.scrollExtent + _topGap + footerExtent;
    final paintExtent = calculatePaintOffset(
      constraints,
      from: 0,
      to: scrollExtent,
    );
    final cacheExtent = calculateCacheOffset(
      constraints,
      from: 0,
      to: scrollExtent,
    );
    final layoutExtent = math.min(
      paintExtent,
      math.max(0.0, scrollExtent - constraints.scrollOffset),
    );
    final naturalTop =
        bodyGeometry.scrollExtent + _topGap - constraints.scrollOffset;
    final stickyTop =
        constraints.remainingPaintExtent - footerExtent - _bottomInset;
    _footerPosition = math
        .min(naturalTop, stickyTop)
        .clamp(0.0, math.max(0.0, paintExtent - footerExtent));
    geometry = SliverGeometry(
      scrollExtent: scrollExtent,
      paintExtent: paintExtent,
      layoutExtent: layoutExtent,
      maxPaintExtent: scrollExtent,
      cacheExtent: cacheExtent,
      hasVisualOverflow:
          bodyGeometry.hasVisualOverflow || _footerPosition < naturalTop,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_body.geometry!.visible) {
      context.paintChild(_body, offset);
    }
    final footer = _footer;
    if (footer != null && geometry!.visible && geometry!.paintExtent > 0) {
      context.paintChild(footer, offset + Offset(0, _footerPosition));
    }
  }

  @override
  double childMainAxisPosition(RenderObject child) =>
      identical(child, _footer) ? _footerPosition : 0.0;

  @override
  bool hitTestChildren(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) {
    final footer = _footer;
    if (footer != null &&
        geometry!.visible &&
        mainAxisPosition >= _footerPosition &&
        mainAxisPosition <= _footerPosition + footer.size.height) {
      if (hitTestBoxChild(
        BoxHitTestResult.wrap(result),
        footer,
        mainAxisPosition: mainAxisPosition,
        crossAxisPosition: crossAxisPosition,
      )) {
        return true;
      }
    }
    return _body.hitTest(
      result,
      mainAxisPosition: mainAxisPosition,
      crossAxisPosition: crossAxisPosition,
    );
  }

  @override
  void applyPaintTransform(RenderObject child, Matrix4 transform) {
    if (identical(child, _footer)) {
      applyPaintTransformForBoxChild(_footer!, transform);
    }
  }
}

/// The names of the columns above a list.
class ColumnName extends StatelessWidget {
  const ColumnName(this.name, {super.key, this.align});
  final String name;
  final TextAlign? align;

  @override
  Widget build(BuildContext context) => Text(
    name,
    textAlign: align,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: AppType.label.copyWith(color: AppPalette.of(context).muted),
  );
}

/// A page with a floating bar at its lower edge that stays in reach while a
/// long list scrolls.
class PageWithBar extends StatelessWidget {
  const PageWithBar({
    super.key,
    required this.bar,
    this.lines = 1,
    required this.child,
  });
  final Widget? bar;

  /// How many buttons [bar] has below each other.
  final int lines;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // The keyboard needs the room.
    final bar = media.viewInsets.bottom > 0 ? null : this.bar;
    final safe = media.padding.bottom;
    final height =
        (AppDensity.of(context).control + AppSpace.s8) * lines +
        4 +
        AppSpace.s8;
    final margin = WidthClass.of(context).margin;
    return LayoutBuilder(
      builder: (context, box) {
        final side = math.max(margin, (box.maxWidth - AppWidth.page) / 2);
        return Stack(
          fit: StackFit.expand,
          children: [
            MediaQuery(
              data: media.copyWith(
                padding: media.padding.copyWith(
                  bottom: safe + (bar == null ? 0 : height + AppSpace.s12),
                ),
              ),
              child: child,
            ),
            if (bar != null)
              Positioned(
                left: side,
                right: side,
                bottom: safe + AppSpace.s12,
                child: ToastDock(
                  child: GlassSurface(
                    radius: AppRadius.lg,
                    border: AppPalette.of(context).edge,
                    raised: true,
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpace.s8),
                      child: bar,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
