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
    required this.title,
    this.actions = const [],
    required this.child,
  });
  final bool window;
  final String title;
  final List<Widget> actions;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!window) {
      return DialogPane(title: title, actions: actions, child: child);
    }
    final palette = AppPalette.of(context);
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
    required this.child,
  });
  final bool first, last;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const round = Radius.circular(AppRadius.lg - AppDecoration.borderWidth);
    final line = Container(
      foregroundDecoration: first
          ? null
          : BoxDecoration(
              border: Border(top: BorderSide(color: AppPalette.of(context).line)),
            ),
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
