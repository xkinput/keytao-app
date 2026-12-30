import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../theme/breakpoints.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'surface.dart';

/// One line of an [AppMenu].
@immutable
class MenuEntry {
  const MenuEntry(
    this.label, {
    this.subtitle,
    this.tooltip,
    this.semanticsLabel,
    this.icon,
    this.leading,
    this.danger = false,
    this.checked,
    required this.onPress,
  });

  final String label;

  /// A second line, such as why the entry is off.
  final String? subtitle;

  /// Shown on hover or long press, such as why a disabled entry is off.
  final String? tooltip;

  /// In place of [label] for screen readers.
  final String? semanticsLabel;
  final IconData? icon;

  /// Optional leading widget (for example a scheme logo) before [label].
  final Widget? leading;
  final bool danger;

  /// Set for entries that exclude each other.
  final bool? checked;

  /// Null means disabled. Runs while the menu closes; a dialog opened here
  /// gets the focus.
  final VoidCallback? onPress;
}

typedef MenuTrigger = Widget Function(
  BuildContext context, {
  required bool open,
  required VoidCallback toggle,
  required FocusNode focusNode,
});

/// A menu below the widget that [trigger] builds. [groups] are separated by a
/// line; put danger last.
class AppMenu extends StatefulWidget {
  const AppMenu({super.key, required this.groups, required this.trigger});

  final List<List<MenuEntry>> groups;
  final MenuTrigger trigger;

  @override
  State<AppMenu> createState() => _AppMenuState();
}

class _AppMenuState extends State<AppMenu> with TickerProviderStateMixin {
  late final _popover = FPopoverController(vsync: this);
  final _trigger = FocusNode(debugLabel: 'AppMenu trigger');
  final _scope = FocusScopeNode(
    debugLabel: 'AppMenu',
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );
  final _start = FocusNode(debugLabel: 'AppMenu first entry');
  double _width = 0, _room = double.infinity;
  static const _place = _MenuPlace();

  @override
  void dispose() {
    _popover.dispose();
    _trigger.dispose();
    _scope.dispose();
    _start.dispose();
    super.dispose();
  }

  void _toggle() {
    final trigger = _trigger.rect;
    _width = trigger.width;
    // Of the window: the page around the button has taken its padding.
    final window = MediaQueryData.fromView(View.of(context));
    final bars = EdgeInsets.fromLTRB(
      math.max(window.viewPadding.left, window.viewInsets.left),
      math.max(window.viewPadding.top, window.viewInsets.top),
      math.max(window.viewPadding.right, window.viewInsets.right),
      math.max(window.viewPadding.bottom, window.viewInsets.bottom),
    );
    _room = math.max(
      _MenuPlace.above(trigger, bars),
      _MenuPlace.below(MediaQuery.sizeOf(context), trigger, bars),
    );
    unawaited(_popover.toggle());
    if (!_popover.status.isForwardOrCompleted) return;
    // Opened by keyboard: start on an entry. By pointer: only the arrow keys
    // are ready, and no ring shows.
    final next = _trigger.hasPrimaryFocus ? _start : _scope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) next.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context).onGlass;
    final groups = [
      for (final group in widget.groups)
        if (group.isNotEmpty) group,
    ];
    return FPopoverMenu(
      control: FPopoverControl.managed(
        controller: _popover,
        onChange: (_) => setState(() {}),
      ),
      style: FPopoverMenuStyleDelta.delta(
        popoverPadding: const EdgeInsetsGeometryDelta.value(EdgeInsets.zero),
        itemGroupStyle: const FItemGroupStyleDelta.delta(
          decoration: DecorationDelta.value(BoxDecoration()),
        ),
        decoration: DecorationDelta.value(FloatingSurface.decoration(palette)),
        backgroundFilter: () => palette.glass
            ? (context, value) => ui.ImageFilter.blur(
                sigmaX: FloatingSurface.blur * value,
                sigmaY: FloatingSurface.blur * value,
              )
            : null,
        minWidth: math.max(176, _width),
        maxWidth: math.max(320, _width),
      ),
      menuAnchor: AlignmentDirectional.topStart,
      childAnchor: AlignmentDirectional.bottomStart,
      maxHeight: _room,
      overflow: _place,
      focusNode: _scope,
      childFocusNode: _trigger,
      divider: FItemDivider.none,
      menu: [
        _MenuList(
          groups: groups,
          palette: palette,
          start: _start,
          onPick: _pick,
        ),
      ],
      builder: (context, _, _) => widget.trigger(
        context,
        open: _popover.status.isForwardOrCompleted,
        toggle: _toggle,
        focusNode: _trigger,
      ),
    );
  }

  void _pick(MenuEntry entry) {
    unawaited(_popover.hide());
    entry.onPress!();
  }
}

/// Below its button and level with its left edge. Above it where only that has
/// the room, and level with the right edge near the side of the window.
/// `FPopoverMenu` already removes the system bars from `view`.
class _MenuPlace implements FPortalOverflow {
  const _MenuPlace();

  static const _gap = AppSpace.s4, _edge = AppSpace.s8;

  static double above(Rect button, [EdgeInsets bars = EdgeInsets.zero]) =>
      button.top - bars.top - _gap - _edge;
  static double below(
    Size view,
    Rect button, [
    EdgeInsets bars = EdgeInsets.zero,
  ]) => view.height - bars.bottom - button.bottom - _gap - _edge;

  @override
  Offset call(Size view, FPortalChildRect child, FPortalRect portal) {
    final button = child.offset & child.size;
    final Size(:width, :height) = portal.size;
    final room = below(view, button);
    final up = height > room && above(button) > room;
    final left = button.left + width > view.width - _edge
        ? button.right - width
        : button.left;
    return Offset(
          left.clamp(_edge, math.max(_edge, view.width - width - _edge)),
          up ? button.top - _gap - height : button.bottom + _gap,
        ) -
        child.offset;
  }
}

class _MenuList extends StatelessWidget with FItemGroupMixin {
  const _MenuList({
    required this.groups,
    required this.palette,
    required this.start,
    required this.onPick,
  });
  final List<List<MenuEntry>> groups;
  final AppPalette palette;
  final FocusNode start;
  final ValueChanged<MenuEntry> onPick;

  @override
  Widget build(BuildContext context) {
    final entries = groups.expand((group) => group);
    final first =
        entries.where((e) => e.checked == true).firstOrNull ??
        entries.where((e) => e.onPress != null).firstOrNull;
    return FloatingLayer(
      child: PaletteScope(
        palette: palette,
        child: Padding(
          padding: const EdgeInsets.all(
            AppSpace.s4 + AppDecoration.borderWidth,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, group) in groups.indexed) ...[
                if (index > 0)
                  Container(
                    height: 1,
                    margin: const EdgeInsets.symmetric(vertical: AppSpace.s4),
                    color: palette.line,
                  ),
                for (final entry in group)
                  _MenuLine(
                    entry: entry,
                    focusNode: entry == first ? start : null,
                    onPick: onPick,
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The lines of a menu without its surface, for the sheet of a select. Their
/// text lines up with the title of the [DialogPane].
class MenuLines extends StatelessWidget {
  const MenuLines({super.key, required this.entries});
  final List<MenuEntry> entries;

  @override
  Widget build(BuildContext context) => Semantics(
    role: SemanticsRole.menu,
    container: true,
    explicitChildNodes: true,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in entries)
          _MenuLine(
            entry: entry,
            side: AppSpace.s8,
            onPick: (entry) => entry.onPress!(),
          ),
      ],
    ),
  );
}

class _MenuLine extends StatelessWidget {
  const _MenuLine({
    required this.entry,
    this.focusNode,
    this.side,
    required this.onPick,
  });
  final double? side;
  final MenuEntry entry;
  final FocusNode? focusNode;
  final ValueChanged<MenuEntry> onPick;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final touch = density.isTouch;
    final radius = side == null ? AppRadius.sm : density.controlRadius;
    final iconSize = touch ? AppIconSize.normal : AppIconSize.small;
    final line = Pressable(
      label:
          entry.semanticsLabel ??
          [
            entry.label,
            ?entry.subtitle,
            if (entry.onPress == null && entry.subtitle == null) ?entry.tooltip,
          ].join('，'),
      role: entry.checked == null
          ? SemanticsRole.menuItem
          : SemanticsRole.menuItemRadio,
      button: false,
      checked: entry.checked,
      exclusive: entry.checked == null ? null : true,
      bounce: false,
      ringInside: true,
      radius: radius,
      focusNode: focusNode,
      onPress: entry.onPress == null ? null : () => onPick(entry),
      builder: (context, state) {
        final ink = state == PressState.disabled
            ? palette.unselected
            : entry.danger
            ? palette.error
            : palette.ink;
        final iconInk = state == PressState.disabled
            ? palette.unselected
            : entry.danger
            ? palette.error
            : palette.muted;
        return Container(
          constraints: BoxConstraints(minHeight: touch ? 48 : 32),
          padding: EdgeInsets.symmetric(
            horizontal: side ?? (touch ? AppSpace.s12 : AppSpace.s8),
            vertical: AppSpace.s4,
          ),
          decoration: AppDecoration(
            color: state == PressState.hovered || state == PressState.pressed
                ? palette.control
                : null,
            radius: radius,
          ),
          child: Row(
            spacing: touch ? AppSpace.s12 : AppSpace.s8,
            children: [
              if (entry.leading case final leading?)
                leading
              else if (entry.icon case final icon?)
                Icon(icon, size: iconSize, color: iconInk),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.label,
                      style: density.labelStyle.copyWith(
                        color: ink,
                        fontWeight: entry.checked == true
                            ? FontWeight.w600
                            : null,
                      ),
                    ),
                    if (entry.subtitle case final text?)
                      Text(
                        text,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                  ],
                ),
              ),
              if (entry.checked == true)
                Icon(AppIcons.check, size: iconSize, color: iconInk),
            ],
          ),
        );
      },
    );
    if (entry.tooltip case final tooltip?) {
      return FTooltip(
        tipBuilder: (context, _) => ExcludeSemantics(child: Text(tooltip)),
        child: line,
      );
    }
    return line;
  }
}

/// The "…" button with a menu.
class AppMenuButton extends StatelessWidget {
  const AppMenuButton({
    super.key,
    required this.label,
    required this.groups,
    this.icon = AppIcons.dots,
    this.rank = ButtonRank.ghost,
    this.small = false,
  });

  final String label;
  final List<List<MenuEntry>> groups;
  final IconData icon;
  final ButtonRank rank;
  final bool small;

  @override
  Widget build(BuildContext context) => AppMenu(
    groups: groups,
    trigger: (context, {required open, required toggle, required focusNode}) =>
        AppIconButton(
          icon,
          label: label,
          rank: rank,
          small: small,
          expanded: open,
          focusNode: focusNode,
          onPress: toggle,
        ),
  );
}

enum _PaneKind { dialog, sheet, page }

class _PaneScope extends InheritedWidget {
  const _PaneScope({
    required this.kind,
    required this.alert,
    required super.child,
  });
  final _PaneKind kind;
  final bool alert;

  static _PaneScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_PaneScope>()!;

  @override
  bool updateShouldNotify(_PaneScope oldWidget) => kind != oldWidget.kind;
}

/// Opens a dialog, or a bottom sheet on a phone. [builder] returns a
/// [DialogPane], directly or from a widget with its own state.
///
/// With [fullPage] a phone shows it as a whole page. Close it with
/// `Navigator.pop(context, result)`.
Future<T?> showAppDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool large = false,
  bool dismissible = true,
  bool fullPage = false,
  bool alert = false,
}) {
  final palette = AppPalette.of(context);
  final phone =
      AppDensity.of(context).isTouch &&
      WidthClass.of(context) == WidthClass.compact;
  if (phone) {
    // The sheet route takes the top inset away.
    final top = MediaQuery.paddingOf(context).top;
    final kind = fullPage ? _PaneKind.page : _PaneKind.sheet;
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      isDismissible: dismissible,
      enableDrag: dismissible,
      showDragHandle: false,
      backgroundColor: const Color(0x00000000),
      barrierColor: palette.scrim,
      elevation: 0,
      constraints: const BoxConstraints(),
      sheetAnimationStyle: AppMotion.reduced(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: AppMotion.slow,
              reverseDuration: AppMotion.mid,
              curve: AppMotion.ease,
            ),
      builder: (context) {
        final media = MediaQuery.of(context);
        final pane = _PaneScope(
          kind: kind,
          alert: alert,
          child: Builder(builder: builder),
        );
        if (fullPage) {
          return SizedBox(
            height: media.size.height,
            child: FloatingSurface(
              fullPage: true,
              child: Padding(
                padding: EdgeInsets.only(
                  top: top,
                  bottom: math.max(
                    media.padding.bottom,
                    media.viewInsets.bottom,
                  ),
                ),
                child: pane,
              ),
            ),
          );
        }
        return Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpace.s8,
            0,
            AppSpace.s8,
            math.max(AppSpace.s8, media.padding.bottom) +
                media.viewInsets.bottom,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: (media.size.height - 2 * AppSpace.s8) * .9,
            ),
            child: FloatingSurface(child: pane),
          ),
        );
      },
    );
  }
  return showGeneralDialog<T>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: dismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: palette.scrim,
    transitionDuration: AppMotion.of(context, AppMotion.mid),
    // The surface fades itself: a fade around it would switch its blur off.
    transitionBuilder: (context, animation, _, child) => child,
    pageBuilder: (context, animation, _) {
      final eased = CurvedAnimation(parent: animation, curve: AppMotion.ease);
      return SafeArea(
        child: Padding(
          padding:
              const EdgeInsets.all(AppSpace.s24) +
              EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: large ? 640 : 480),
              child: ScaleTransition(
                scale: Tween(begin: AppMotion.press, end: 1.0).animate(eased),
                child: FloatingSurface(
                  animation: eased,
                  child: _PaneScope(
                    kind: _PaneKind.dialog,
                    alert: alert,
                    child: Builder(builder: builder),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Title, optional subtitle, scrolling content and actions of a dialog or sheet.
class DialogPane extends StatelessWidget {
  const DialogPane({
    super.key,
    required this.title,
    this.subtitle,
    this.onClose,
    this.actions = const [],
    required this.child,
  });

  final String title;

  /// Shown 4 px below [title] at the top of the scrolling body.
  final String? subtitle;

  /// Shows a close button at the top right when set.
  ///
  /// When the enclosing route blocks popping (such as a [PopScope] with
  /// `canPop: false` for unsaved work), pressing the button asks through
  /// [Navigator.maybePop] instead of calling [onClose], matching Escape and
  /// the modal barrier.
  final VoidCallback? onClose;

  /// Cancel first, the main action last.
  final List<Widget> actions;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final scope = _PaneScope.of(context);
    final kind = scope.kind, alert = scope.alert;
    final dialog = kind == _PaneKind.dialog;
    final side = dialog ? AppSpace.s24 : AppSpace.s16;
    final headerTop = dialog ? AppSpace.s24 : AppSpace.s12;
    Widget titleWidget = Semantics(
      header: true,
      child: Text(title, style: AppType.title),
    );
    if (onClose != null) {
      titleWidget = Padding(
        padding: const EdgeInsets.only(
          right: AppIconSize.normal + AppSpace.s12,
        ),
        child: titleWidget,
      );
    }
    Widget content = Column(
      mainAxisSize: kind == _PaneKind.page
          ? MainAxisSize.max
          : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (kind == _PaneKind.sheet)
          Center(
            child: Container(
              width: 32,
              height: 4,
              margin: const EdgeInsets.only(top: AppSpace.s8),
              decoration: AppDecoration(
                color: palette.controlBorder,
                radius: AppRadius.full,
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            side,
            headerTop,
            side,
            subtitle == null ? AppSpace.s8 : AppSpace.s4,
          ),
          child: titleWidget,
        ),
        Flexible(
          fit: kind == _PaneKind.page ? FlexFit.tight : FlexFit.loose,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              side - (subtitle == null && child is MenuLines ? AppSpace.s8 : 0),
              subtitle == null ? AppSpace.s4 : 0,
              side - (subtitle == null && child is MenuLines ? AppSpace.s8 : 0),
              alert && dialog ? AppSpace.s8 : AppSpace.s24,
            ),
            child: subtitle == null
                ? child
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpace.s16,
                    children: [
                      Text(
                        subtitle!,
                        style: AppType.body.copyWith(color: palette.muted),
                      ),
                      child,
                    ],
                  ),
          ),
        ),
        if (actions.isNotEmpty)
          ToastDock(
            child: Container(
              padding: dialog
                  ? const EdgeInsets.symmetric(
                      horizontal: AppSpace.s24,
                      vertical: AppSpace.s16,
                    )
                  : const EdgeInsets.fromLTRB(
                      AppSpace.s16,
                      AppSpace.s12,
                      AppSpace.s16,
                      AppSpace.s16,
                    ),
              decoration: BoxDecoration(
                border: alert
                    ? null
                    : Border(top: BorderSide(color: palette.line)),
              ),
              child: dialog
                  ? ActionBar(alignment: WrapAlignment.end, children: actions)
                  : _SheetActions(children: actions),
            ),
          ),
      ],
    );
    if (onClose case final close?) {
      final titleCenter =
          (kind == _PaneKind.sheet ? AppSpace.s8 + 4 : 0) + headerTop + 12;
      content = Stack(
        children: [
          content,
          Positioned(
            top: titleCenter - density.control / 2,
            right: side - (density.control - AppIconSize.normal) / 2,
            child: AppIconButton(
              AppIcons.x,
              label: '关闭',
              onPress: () {
                final route = ModalRoute.of(context);
                if (route != null &&
                    route.popDisposition != RoutePopDisposition.pop) {
                  unawaited(Navigator.maybePop(context));
                  return;
                }
                close();
              },
            ),
          ),
        ],
      );
    }
    return Semantics(
      role: alert ? SemanticsRole.alertDialog : SemanticsRole.dialog,
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: title,
      child: DefaultTextStyle.merge(
        style: AppType.body.copyWith(color: palette.ink),
        child: content,
      ),
    );
  }
}

/// The actions of a sheet: a new line starts when the next one has no room,
/// and every line is filled. They are equally wide unless one needs more for
/// its text.
class _SheetActions extends Wrap {
  const _SheetActions({required super.children})
    : super(spacing: AppSpace.s8, runSpacing: AppSpace.s8);

  @override
  RenderWrap createRenderObject(BuildContext context) => _RenderSheetActions(
    spacing: spacing,
    runSpacing: runSpacing,
    textDirection: Directionality.of(context),
  );
}

class _RenderSheetActions extends RenderWrap {
  _RenderSheetActions({super.spacing, super.runSpacing, super.textDirection});

  @override
  void performLayout() {
    super.performLayout();
    final lines = <double, List<RenderBox>>{};
    for (final child in getChildrenAsList()) {
      final place = child.parentData! as WrapParentData;
      (lines[place.offset.dy] ??= []).add(child);
    }
    for (final MapEntry(key: top, value: line) in lines.entries) {
      var room = constraints.maxWidth - spacing * (line.length - 1);
      var left = line.length;
      final widths = <RenderBox, double>{};
      // The widest first: the others share what it leaves.
      for (final child in [
        ...line,
      ]..sort((a, b) => b.size.width.compareTo(a.size.width))) {
        final width = math.max(child.size.width, room / left--);
        widths[child] = width;
        room -= width;
      }
      var x = 0.0;
      for (final child in line) {
        child.layout(
          BoxConstraints.tightFor(width: widths[child]),
          parentUsesSize: true,
        );
        (child.parentData! as WrapParentData).offset = Offset(x, top);
        x += widths[child]! + spacing;
      }
    }
  }
}

/// Asks before work that cannot be undone. True only for the ok button.
Future<bool> confirm(
  BuildContext context, {
  required String title,
  String? text,
  String ok = '确定',
  String cancel = '取消',
  bool danger = false,
}) async =>
    await showAppDialog<bool>(
      context,
      alert: true,
      builder: (context) => DialogPane(
        title: title,
        actions: [
          AppButton(
            cancel,
            autofocus: danger,
            onPress: () => Navigator.pop(context, false),
          ),
          AppButton(
            ok,
            rank: danger ? ButtonRank.danger : ButtonRank.primary,
            autofocus: !danger,
            onPress: () => Navigator.pop(context, true),
          ),
        ],
        child: text == null ? const SizedBox.shrink() : Text(text),
      ),
    ) ??
    false;

/// Shows a short message for four seconds. The same message starts again
/// instead of piling up. Without an action it never takes a tap from what is
/// below it; with [actionLabel] and [onAction] only the toast itself accepts
/// taps.
void showToast(
  BuildContext context,
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
}) => context.findAncestorStateOfType<_ToastHostState>()?._show(
  message,
  actionLabel: actionLabel,
  onAction: onAction,
);

/// Holds the toasts above every page and dialog. KeyTaoTheme has one.
class ToastHost extends StatefulWidget {
  const ToastHost({super.key, required this.child});
  final Widget child;

  @override
  State<ToastHost> createState() => _ToastHostState();
}

typedef _ToastEntry = ({
  Timer timer,
  String? actionLabel,
  VoidCallback? onAction,
});

class _ToastHostState extends State<ToastHost> {
  static const _time = Duration(seconds: 4);
  final _toasts = <String, _ToastEntry>{};
  final _docks = <_ToastDockState>{};
  double _bottom = 0;
  bool _following = false;

  /// A pinned stage, the header and the navigation use the three blurs.
  bool _solid = false;

  void _show(String message, {String? actionLabel, VoidCallback? onAction}) {
    _toasts.remove(message)?.timer.cancel();
    if (MediaQuery.supportsAnnounceOf(context)) {
      unawaited(
        SemanticsService.sendAnnouncement(
          View.of(context),
          message,
          Directionality.of(context),
        ),
      );
    }
    setState(() {
      _solid = _docks.any(
        (dock) =>
            dock.widget.stage &&
            dock.context.findRenderObject()?.attached == true,
      );
      _bottom = _clearOfDocks();
      _toasts[message] = (
        timer: Timer(_time, () {
          if (mounted) setState(() => _toasts.remove(message));
        }),
        actionLabel: actionLabel,
        onAction: onAction,
      );
    });
    if (!_following) WidgetsBinding.instance.addPostFrameCallback(_follow);
    _following = true;
  }

  void _dismiss(String message) {
    final removed = _toasts.remove(message);
    if (removed == null) return;
    removed.timer.cancel();
    if (mounted) setState(() {});
  }

  /// The keyboard and the bars come and go while a toast shows. This checks
  /// the place at the end of every frame, but causes none.
  void _follow(Duration _) {
    _following = mounted && _toasts.isNotEmpty;
    if (!_following) return;
    WidgetsBinding.instance.addPostFrameCallback(_follow);
    final bottom = _clearOfDocks();
    if (bottom != _bottom) setState(() => _bottom = bottom);
  }

  /// Above the keyboard and the bars that lie where a toast would appear.
  double _clearOfDocks() {
    final host = context.findRenderObject()! as RenderBox;
    final bars = [
      for (final dock in _docks.where((dock) => !dock.widget.stage))
        if (dock.context.findRenderObject()
                // The bar of a page below another one is no part of the tree.
                case RenderBox(attached: true, hasSize: true, :final size) &&
                final box
            when size.height > 0)
          (
            place: box.localToGlobal(Offset.zero, ancestor: host) & size,
            gap: dock.widget.gap,
          ),
    ]..sort((a, b) => b.place.top.compareTo(a.place.top));
    var bottom =
        math.max(
          MediaQuery.paddingOf(context).bottom,
          MediaQuery.viewInsetsOf(context).bottom,
        ) +
        AppSpace.s16;
    const toast = 44;
    for (final (:place, :gap) in bars) {
      final line = host.size.height - bottom;
      if (place.top < line && place.bottom > line - toast) {
        bottom = host.size.height - place.top + gap;
      }
    }
    return bottom;
  }

  @override
  void dispose() {
    for (final entry in _toasts.values) {
      entry.timer.cancel();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      widget.child,
      Positioned(
        left: AppSpace.s16,
        right: AppSpace.s16,
        bottom: _bottom,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: [
            for (final (index, entry) in _toasts.entries.indexed)
              IgnorePointer(
                ignoring:
                    entry.value.actionLabel == null ||
                    entry.value.onAction == null,
                child: _Toast(
                  entry.key,
                  key: ValueKey(entry.key),
                  solid: _solid || index > 0,
                  actionLabel: entry.value.actionLabel,
                  onAction: entry.value.onAction == null
                      ? null
                      : () {
                          _dismiss(entry.key);
                          entry.value.onAction!();
                        },
                ),
              ),
          ],
        ),
      ),
    ],
  );
}

class _Toast extends StatelessWidget {
  const _Toast(
    this.message, {
    super.key,
    required this.solid,
    this.actionLabel,
    this.onAction,
  });
  final String message;
  final bool solid;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final own = AppPalette.of(context), palette = solid ? own.opaque : own;
    final hasAction = actionLabel != null && onAction != null;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AppMotion.of(context, AppMotion.mid),
      curve: AppMotion.ease,
      builder: (context, value, child) => Transform.translate(
        offset: Offset(0, 8 * (1 - value)),
        child: Stack(
          children: [
            // An opacity around it would switch the blur off.
            if (palette.glass)
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.md),
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(
                      sigmaX: FloatingSurface.blur * value,
                      sigmaY: FloatingSurface.blur * value,
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            Opacity(opacity: value, child: child),
          ],
        ),
      ),
      child: Semantics(
        liveRegion: true,
        container: true,
        child: Container(
          constraints: BoxConstraints(
            minHeight: AppDensity.of(context).isTouch ? 44 : 40,
            maxWidth: 480,
          ),
          padding: EdgeInsets.fromLTRB(
            AppSpace.s16,
            AppSpace.s8,
            hasAction ? AppSpace.s8 : AppSpace.s16,
            AppSpace.s8,
          ),
          decoration: FloatingSurface.decoration(palette),
          child: PaletteScope(
            palette: palette,
            child: hasAction
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s8,
                    children: [
                      Flexible(
                        child: Text(
                          message,
                          style: AppType.body.copyWith(color: palette.ink),
                        ),
                      ),
                      AppButton(
                        actionLabel!,
                        rank: ButtonRank.ghost,
                        small: true,
                        onPress: onAction,
                      ),
                    ],
                  )
                : Center(
                    widthFactor: 1,
                    heightFactor: 1,
                    child: Text(
                      message,
                      style: AppType.body.copyWith(color: palette.ink),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

/// Marks a bar at the bottom of the window. Toasts stay above it.
class ToastDock extends StatefulWidget {
  const ToastDock({
    super.key,
    this.gap = AppSpace.s12,
    this.stage = false,
    required this.child,
  });

  /// Between the bar and a toast.
  final double gap;

  /// The pinned preview of a page, not a bar: toasts are solid beside it.
  final bool stage;
  final Widget child;

  @override
  State<ToastDock> createState() => _ToastDockState();
}

class _ToastDockState extends State<ToastDock> {
  _ToastHostState? _host;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _host = context.findAncestorStateOfType<_ToastHostState>()
      ?.._docks.add(this);
  }

  @override
  void dispose() {
    _host?._docks.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
