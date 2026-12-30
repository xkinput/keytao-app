import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart'
    show
        KeyDownEvent,
        LogicalKeyboardKey,
        MouseTrackerAnnotation,
        PointerEnterEvent,
        PointerEnterEventListener,
        PointerExitEvent,
        PointerExitEventListener;
import 'package:material_ui/material_ui.dart';

import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

bool hasConflict(UserWordComparisonDto comparison) =>
    comparison.status == 'code_taken' || comparison.status == 'word_has_code';

/// Where every line starts its word, with room for the box to tick.
double _start(BuildContext context, bool ticks) => ticks
    ? AppSpace.s4 + AppDensity.of(context).control + AppSpace.s4
    : AppSpace.s16;

double _actionWidth(BuildContext context) =>
    AppDensity.of(context).isTouch ? 72 : 56;

double _height(BuildContext context, bool columns) =>
    columns ? AppDensity.of(context).row : AppDensity.of(context).rowTall;

double _codeWidth(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(120);

class UserWordsHead extends StatelessWidget {
  const UserWordsHead({super.key, required this.ticks});
  final bool ticks;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(
      left: _start(context, ticks),
      right: AppSpace.s12 + _actionWidth(context) + AppSpace.s4,
      top: AppSpace.s8,
      bottom: AppSpace.s8,
    ),
    child: Row(
      spacing: AppSpace.s16,
      children: [
        const Expanded(child: ColumnName('词语')),
        SizedBox(width: _codeWidth(context), child: const ColumnName('编码')),
      ],
    ),
  );
}

/// One word. The line opens it; the box and [action] stand for themselves.
class UserWordRow extends StatelessWidget {
  const UserWordRow({
    super.key,
    required this.entry,
    required this.columns,
    required this.ticks,
    required this.selected,
    required this.onSelect,
    required this.badges,
    required this.onEdit,
    required this.action,
    this.wordTextStyle,
    this.codeTextStyle,
    this.codeWidth,
    this.palette,
    this.density,
    this.topDividerColor,
  });
  final UserWordDto entry;

  /// Word and code side by side.
  final bool columns;

  /// Whether some line of the list has a box to tick.
  final bool ticks;

  /// Null for a word that cannot be ticked.
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  final List<StatusBadge> badges;
  final VoidCallback? onEdit;
  final Widget action;
  final TextStyle? wordTextStyle;
  final TextStyle? codeTextStyle;
  final double? codeWidth;
  final AppPalette? palette;
  final AppDensity? density;
  final Color? topDividerColor;

  @override
  Widget build(BuildContext context) {
    final palette = this.palette ?? AppPalette.of(context);
    final density = this.density ?? AppDensity.of(context);
    final rowHeight = columns ? density.row : density.rowTall;
    final startInset = ticks
        ? AppSpace.s4 + density.control + AppSpace.s4
        : AppSpace.s16;
    final wordText = Text(
      entry.word,
      style:
          wordTextStyle ??
          density.labelStyle.copyWith(fontWeight: FontWeight.w600),
    );
    final word = badges.isEmpty
        ? wordText
        : Wrap(
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [wordText, ...badges],
          );
    final code = Text(
      entry.code,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: codeTextStyle ?? codeStyle(context).copyWith(color: palette.muted),
    );
    final line = Padding(
      padding: EdgeInsets.fromLTRB(
        selected == null ? startInset : AppSpace.s4,
        AppSpace.s4,
        AppSpace.s12,
        AppSpace.s4,
      ),
      child: columns
          ? Row(
              spacing: AppSpace.s16,
              children: [
                Expanded(child: word),
                SizedBox(width: codeWidth ?? _codeWidth(context), child: code),
              ],
            )
          : Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [word, code],
            ),
    );
    final name = badges.isEmpty
        ? '${entry.word}，${entry.code}'
        : [
            entry.word,
            entry.code,
            for (final badge in badges) badge.label,
          ].join('，');
    final Widget actionSlot;
    if (action is RowActionIconButton) {
      final minW = columns ? (density.isTouch ? 72.0 : 56.0) : 0.0;
      final padLeft = math.max(0.0, minW - density.control);
      actionSlot = Padding(
        padding: EdgeInsets.only(left: padLeft, right: AppSpace.s4),
        child: action,
      );
    } else {
      actionSlot = Padding(
        padding: const EdgeInsets.only(right: AppSpace.s4),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: columns ? (density.isTouch ? 72 : 56) : 0,
            minHeight: rowHeight,
            maxHeight: rowHeight,
          ),
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            widthFactor: 1,
            child: action,
          ),
        ),
      );
    }
    final content = Row(
      children: [
        if (selected case final value?)
          Padding(
            padding: const EdgeInsets.only(left: AppSpace.s4),
            child: TickBox(
              label: '选择 ${entry.word}',
              value: value,
              onChanged: onSelect,
            ),
          ),
        Expanded(
          child: onEdit != null
              ? Semantics(
                  container: true,
                  button: true,
                  label: name,
                  excludeSemantics: true,
                  onTap: onEdit,
                  child: _RowLineArea(minHeight: rowHeight, child: line),
                )
              : Semantics(
                  label: name,
                  child: ExcludeSemantics(
                    child: _RowLineArea(minHeight: rowHeight, child: line),
                  ),
                ),
        ),
        actionSlot,
      ],
    );
    return _RowInteractiveSurface(
      minHeight: rowHeight,
      palette: palette,
      topDividerColor: topDividerColor,
      onPress: onEdit,
      child: content,
    );
  }
}

/// Stands in the place of a deleted word while it can come back.
class DeletedWordRow extends StatelessWidget {
  const DeletedWordRow({
    super.key,
    required this.word,
    required this.columns,
    required this.onUndo,
  });
  final String word;
  final bool columns;
  final VoidCallback? onUndo;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: true,
    child: ConstrainedBox(
      constraints: BoxConstraints(minHeight: _height(context, columns)),
      child: Padding(
        padding: const EdgeInsets.only(left: AppSpace.s16, right: AppSpace.s4),
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Text(
                '已删除 $word',
                style: AppType.body.copyWith(
                  color: AppPalette.of(context).muted,
                ),
              ),
            ),
            AppButton('撤销', rank: ButtonRank.ghost, onPress: onUndo),
          ],
        ),
      ),
    ),
  );
}

bool _isActivateKey(KeyEvent event) =>
    event is KeyDownEvent &&
    (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter ||
        event.logicalKey == LogicalKeyboardKey.space);

/// Marks the clickable text/code area of a [UserWordRow] with at least
/// [minHeight] so touch targets and semantics fill the row height and
/// [_RenderRowSurface] knows taps here belong to the row edit action rather
/// than a sibling [TickBox] or action button.
class _RowLineArea extends SingleChildRenderObjectWidget {
  const _RowLineArea({required this.minHeight, required super.child});
  final double minHeight;

  @override
  _RenderRowLineArea createRenderObject(BuildContext context) =>
      _RenderRowLineArea(minHeight);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRowLineArea renderObject,
  ) {
    renderObject.minHeight = minHeight;
  }
}

class _RenderRowLineArea extends RenderShiftedBox {
  _RenderRowLineArea(this._minHeight) : super(null);

  double _minHeight;
  set minHeight(double value) {
    if (_minHeight == value) return;
    _minHeight = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.constrain(Size(0, _minHeight));
      return;
    }
    child.layout(constraints.loosen(), parentUsesSize: true);
    final height = math.max(child.size.height, _minHeight);
    size = constraints.constrain(Size(constraints.maxWidth, height));
    (child.parentData! as BoxParentData).offset = Offset(
      0,
      (size.height - child.size.height) / 2,
    );
  }

  @override
  bool hitTestSelf(Offset position) => true;
}

/// Combines row min-height constraint, optional top hairline divider, hover/press
/// fill, focus ring, and background tap handling into one [RenderBox] so
/// scrolling 20,000 rows stays well below 4 ms per frame.
class _RowInteractiveSurface extends StatefulWidget {
  const _RowInteractiveSurface({
    required this.minHeight,
    required this.palette,
    required this.topDividerColor,
    required this.onPress,
    required this.child,
  });

  final double minHeight;
  final AppPalette palette;
  final Color? topDividerColor;
  final VoidCallback? onPress;
  final Widget child;

  @override
  State<_RowInteractiveSurface> createState() => _RowInteractiveSurfaceState();
}

class _RowInteractiveSurfaceState extends State<_RowInteractiveSurface> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final showRing =
        _focused &&
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final box = _RowSurfaceRenderWidget(
      minHeight: widget.minHeight,
      hoverColor: widget.palette.hover,
      pressColor: widget.palette.control,
      focusColor: showRing ? widget.palette.focus : null,
      topDividerColor: widget.topDividerColor,
      onPress: widget.onPress,
      child: widget.child,
    );
    if (widget.onPress == null) return box;
    return Focus(
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      onKeyEvent: (_, event) {
        if (_isActivateKey(event)) {
          widget.onPress?.call();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: box,
    );
  }
}

class _RowSurfaceRenderWidget extends SingleChildRenderObjectWidget {
  const _RowSurfaceRenderWidget({
    required this.minHeight,
    required this.hoverColor,
    required this.pressColor,
    required this.focusColor,
    required this.topDividerColor,
    required this.onPress,
    required super.child,
  });

  final double minHeight;
  final Color hoverColor;
  final Color pressColor;
  final Color? focusColor;
  final Color? topDividerColor;
  final VoidCallback? onPress;

  @override
  _RenderRowSurface createRenderObject(BuildContext context) =>
      _RenderRowSurface(
        minHeight,
        hoverColor,
        pressColor,
        focusColor,
        topDividerColor,
        onPress,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRowSurface renderObject,
  ) {
    renderObject
      ..minHeight = minHeight
      ..hoverColor = hoverColor
      ..pressColor = pressColor
      ..focusColor = focusColor
      ..topDividerColor = topDividerColor
      ..onPress = onPress;
  }
}

class _RenderRowSurface extends RenderProxyBox implements MouseTrackerAnnotation {
  _RenderRowSurface(
    this._minHeight,
    this._hoverColor,
    this._pressColor,
    this._focusColor,
    this._topDividerColor,
    this._onPress,
  );

  double _minHeight;
  set minHeight(double value) {
    if (_minHeight == value) return;
    _minHeight = value;
    markNeedsLayout();
  }

  Color _hoverColor;
  set hoverColor(Color value) {
    if (_hoverColor == value) return;
    _hoverColor = value;
    if (_hovered) markNeedsPaint();
  }

  Color _pressColor;
  set pressColor(Color value) {
    if (_pressColor == value) return;
    _pressColor = value;
    if (_pressed) markNeedsPaint();
  }

  Color? _focusColor;
  set focusColor(Color? value) {
    if (_focusColor == value) return;
    _focusColor = value;
    markNeedsPaint();
  }

  Color? _topDividerColor;
  set topDividerColor(Color? value) {
    if (_topDividerColor == value) return;
    _topDividerColor = value;
    markNeedsPaint();
  }

  VoidCallback? _onPress;
  set onPress(VoidCallback? value) {
    if (_onPress == value) return;
    _onPress = value;
    if (value == null && (_hovered || _pressed)) {
      _hovered = false;
      _pressed = false;
      _activePointer = null;
      _downPosition = null;
      markNeedsPaint();
    }
  }

  bool _hovered = false;
  bool _pressed = false;
  int? _activePointer;
  Offset? _downPosition;

  @override
  bool get validForMouseTracker => attached && _onPress != null;

  @override
  MouseCursor get cursor =>
      _onPress != null ? SystemMouseCursors.click : MouseCursor.defer;

  @override
  PointerEnterEventListener? get onEnter => _handleEnter;

  @override
  PointerExitEventListener? get onExit => _handleExit;

  void _handleEnter(PointerEnterEvent _) {
    if (_onPress != null && !_hovered) {
      _hovered = true;
      markNeedsPaint();
    }
  }

  void _handleExit(PointerExitEvent _) {
    if (_hovered) {
      _hovered = false;
      markNeedsPaint();
    }
  }

  @override
  void performLayout() {
    final child = this.child;
    final boxConstraints = constraints.enforce(
      BoxConstraints(minHeight: _minHeight),
    );
    if (child != null) {
      child.layout(boxConstraints, parentUsesSize: true);
      size = child.size;
    } else {
      size = boxConstraints.smallest;
    }
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    final startLen = result.path.length;
    final childHit = hitTestChildren(result, position: position);
    if (_onPress != null) {
      final lineOrEmpty =
          !childHit ||
          result.path
              .skip(startLen)
              .any((entry) => entry.target is _RenderRowLineArea);
      if (lineOrEmpty) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return childHit;
  }

  void _cancelPointer() {
    _activePointer = null;
    _downPosition = null;
    if (_pressed) {
      _pressed = false;
      markNeedsPaint();
    }
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    final onPress = _onPress;
    if (onPress == null) return;
    if (event is PointerDownEvent) {
      if (_activePointer != null) return;
      _activePointer = event.pointer;
      _downPosition = event.position;
      if (!_pressed) {
        _pressed = true;
        markNeedsPaint();
      }
    } else if (event is PointerMoveEvent) {
      if (event.pointer != _activePointer || _downPosition == null) return;
      if ((event.position - _downPosition!).distance > kTouchSlop) {
        _cancelPointer();
      }
    } else if (event is PointerUpEvent) {
      if (event.pointer != _activePointer) return;
      final down = _downPosition;
      _cancelPointer();
      if (down != null && (event.position - down).distance <= kTouchSlop) {
        onPress();
      }
    } else if (event is PointerCancelEvent) {
      if (event.pointer == _activePointer) _cancelPointer();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final rect = offset & size;
    final fill = _onPress == null
        ? null
        : _pressed
        ? _pressColor
        : _hovered
        ? _hoverColor
        : null;
    if (fill != null) {
      canvas.drawRect(rect, Paint()..color = fill);
    }
    if (_focusColor case final focusColor?) {
      final stroke = Paint()
        ..color = focusColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          rect.deflate(1),
          const Radius.circular(AppRadius.sm),
        ),
        stroke,
      );
    }
    super.paint(context, offset);
    if (_topDividerColor case final dividerColor?) {
      context.canvas.drawRect(
        Rect.fromLTWH(offset.dx, offset.dy, size.width, 1.0),
        Paint()..color = dividerColor,
      );
    }
  }
}

/// Lightweight ghost icon button for high-count virtualized word rows,
/// avoiding per-row [FTooltip] / [AnimatedContainer] / [FTappable] tickers
/// while matching [AppIconButton] geometry, visuals, and semantics.
class RowActionIconButton extends StatefulWidget {
  const RowActionIconButton(
    this.icon, {
    super.key,
    required this.label,
    required this.onPress,
    this.palette,
    this.density,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPress;
  final AppPalette? palette;
  final AppDensity? density;

  @override
  State<RowActionIconButton> createState() => _RowActionIconButtonState();
}

class _RowActionIconButtonState extends State<RowActionIconButton> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  void _showTooltip() {
    if (mounted) showToast(context, widget.label);
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette ?? AppPalette.of(context);
    final density = widget.density ?? AppDensity.of(context);
    final enabled = widget.onPress != null;
    final size = density.control;
    final radius = density.controlRadius;
    final ink = !enabled
        ? palette.unselected
        : _hovered || _pressed
        ? palette.ink
        : palette.mutedControl;
    final showRing =
        _focused &&
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final bg = !enabled
        ? null
        : _pressed
        ? palette.control
        : _hovered
        ? palette.hover
        : null;
    return Semantics(
      container: true,
      button: true,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onPress,
      onLongPress: _showTooltip,
      child: Focus(
        canRequestFocus: enabled,
        onFocusChange: (focused) {
          if (_focused != focused) setState(() => _focused = focused);
        },
        onKeyEvent: (_, event) {
          if (enabled && _isActivateKey(event)) {
            widget.onPress!();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: _ActionButtonSurface(
          dimension: size,
          radius: radius,
          backgroundColor: bg,
          focusColor: showRing ? palette.focus : null,
          enabled: enabled,
          onHoverChanged: (value) {
            if (_hovered != value) setState(() => _hovered = value);
          },
          onPressedChanged: (value) {
            if (_pressed != value) setState(() => _pressed = value);
          },
          onPress: widget.onPress,
          child: Icon(
            widget.icon,
            size: AppIconSize.normal,
            color: ink,
            textDirection: TextDirection.ltr,
          ),
        ),
      ),
    );
  }
}

class _ActionButtonSurface extends SingleChildRenderObjectWidget {
  const _ActionButtonSurface({
    required this.dimension,
    required this.radius,
    required this.backgroundColor,
    required this.focusColor,
    required this.enabled,
    required this.onHoverChanged,
    required this.onPressedChanged,
    required this.onPress,
    required super.child,
  });

  final double dimension;
  final double radius;
  final Color? backgroundColor;
  final Color? focusColor;
  final bool enabled;
  final ValueChanged<bool> onHoverChanged;
  final ValueChanged<bool> onPressedChanged;
  final VoidCallback? onPress;

  @override
  _RenderActionButtonSurface createRenderObject(BuildContext context) =>
      _RenderActionButtonSurface(
        dimension,
        radius,
        backgroundColor,
        focusColor,
        enabled,
        onHoverChanged: onHoverChanged,
        onPressedChanged: onPressedChanged,
        onPress: onPress,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderActionButtonSurface renderObject,
  ) {
    renderObject
      ..dimension = dimension
      ..radius = radius
      ..backgroundColor = backgroundColor
      ..focusColor = focusColor
      ..enabled = enabled
      ..onHoverChanged = onHoverChanged
      ..onPressedChanged = onPressedChanged
      ..onPress = onPress;
  }
}

class _RenderActionButtonSurface extends RenderShiftedBox
    implements MouseTrackerAnnotation {
  _RenderActionButtonSurface(
    this._dimension,
    this._radius,
    this._backgroundColor,
    this._focusColor,
    this._enabled, {
    required this.onHoverChanged,
    required this.onPressedChanged,
    required this.onPress,
  }) : super(null);

  double _dimension;
  set dimension(double value) {
    if (_dimension == value) return;
    _dimension = value;
    markNeedsLayout();
  }

  double _radius;
  set radius(double value) {
    if (_radius == value) return;
    _radius = value;
    markNeedsPaint();
  }

  Color? _backgroundColor;
  set backgroundColor(Color? value) {
    if (_backgroundColor == value) return;
    _backgroundColor = value;
    markNeedsPaint();
  }

  Color? _focusColor;
  set focusColor(Color? value) {
    if (_focusColor == value) return;
    _focusColor = value;
    markNeedsPaint();
  }

  bool _enabled;
  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) _cancelPointer();
  }

  ValueChanged<bool> onHoverChanged;
  ValueChanged<bool> onPressedChanged;
  VoidCallback? onPress;

  int? _activePointer;
  Offset? _downPosition;

  @override
  bool get validForMouseTracker => attached;

  @override
  MouseCursor get cursor =>
      _enabled ? SystemMouseCursors.click : MouseCursor.defer;

  @override
  PointerEnterEventListener? get onEnter => (_) => onHoverChanged(true);

  @override
  PointerExitEventListener? get onExit => (_) => onHoverChanged(false);

  @override
  void performLayout() {
    size = constraints.constrain(Size.square(_dimension));
    final child = this.child;
    if (child != null) {
      child.layout(BoxConstraints.loose(size), parentUsesSize: true);
      (child.parentData! as BoxParentData).offset = Offset(
        (size.width - child.size.width) / 2,
        (size.height - child.size.height) / 2,
      );
    }
  }

  @override
  bool hitTestSelf(Offset position) => true;

  void _cancelPointer() {
    _activePointer = null;
    _downPosition = null;
    onPressedChanged(false);
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (!_enabled || onPress == null) return;
    if (event is PointerDownEvent) {
      if (_activePointer != null) return;
      _activePointer = event.pointer;
      _downPosition = event.position;
      onPressedChanged(true);
    } else if (event is PointerMoveEvent) {
      if (event.pointer != _activePointer || _downPosition == null) return;
      if ((event.position - _downPosition!).distance > kTouchSlop) {
        _cancelPointer();
      }
    } else if (event is PointerUpEvent) {
      if (event.pointer != _activePointer) return;
      final down = _downPosition;
      _cancelPointer();
      if (down != null && (event.position - down).distance <= kTouchSlop) {
        onPress?.call();
      }
    } else if (event is PointerCancelEvent) {
      if (event.pointer == _activePointer) _cancelPointer();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas;
    final rect = offset & size;
    if (_backgroundColor case final bg?) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(_radius)),
        Paint()..color = bg,
      );
    }
    if (_focusColor case final focusColor?) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(0.5), Radius.circular(_radius)),
        Paint()
          ..color = focusColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
    super.paint(context, offset);
  }
}
