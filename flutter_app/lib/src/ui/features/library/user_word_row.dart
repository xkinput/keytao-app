import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;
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
    final lineBody = onEdit == null
        ? Semantics(label: name, child: ExcludeSemantics(child: line))
        : ExcludeSemantics(child: line);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: rowHeight),
      child: Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          if (onEdit case final onEdit?)
            Positioned.fill(
              child: _RowPressSurface(
                label: name,
                palette: palette,
                onPress: onEdit,
              ),
            ),
          Row(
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
              Expanded(child: IgnorePointer(child: lineBody)),
              Padding(
                padding: const EdgeInsets.only(right: AppSpace.s4),
                child: SizedBox(
                  height: rowHeight,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minWidth: columns ? (density.isTouch ? 72 : 56) : 0,
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      widthFactor: 1,
                      child: action,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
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

/// Lightweight row press surface without [FTappable] animation controllers,
/// keeping 20,000-row virtualized scrolling under 4 ms per frame while
/// preserving hover, press, keyboard focus ring, and screen-reader semantics.
class _RowPressSurface extends StatefulWidget {
  const _RowPressSurface({
    required this.label,
    required this.palette,
    required this.onPress,
  });
  final String label;
  final AppPalette palette;
  final VoidCallback onPress;

  @override
  State<_RowPressSurface> createState() => _RowPressSurfaceState();
}

class _RowPressSurfaceState extends State<_RowPressSurface> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;
  int? _activePointer;
  Offset? _downPosition;

  void _cancelPointer() {
    _activePointer = null;
    _downPosition = null;
    if (_pressed) setState(() => _pressed = false);
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette;
    final showRing =
        _focused &&
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final fill = _pressed
        ? palette.control
        : _hovered
        ? palette.hover
        : null;
    final Widget surface = showRing
        ? DecoratedBox(
            decoration: BoxDecoration(
              color: fill,
              border: Border.all(color: palette.focus, width: 2),
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
          )
        : fill != null
        ? ColoredBox(color: fill)
        : const SizedBox.expand();
    return Semantics(
      container: true,
      button: true,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onPress,
      child: Focus(
        onFocusChange: (focused) {
          if (_focused != focused) setState(() => _focused = focused);
        },
        onKeyEvent: (_, event) {
          if (_isActivateKey(event)) {
            widget.onPress();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              if (_activePointer != null) return;
              _activePointer = event.pointer;
              _downPosition = event.position;
              if (!_pressed) setState(() => _pressed = true);
            },
            onPointerMove: (event) {
              if (event.pointer != _activePointer || _downPosition == null) {
                return;
              }
              if ((event.position - _downPosition!).distance > kTouchSlop) {
                _cancelPointer();
              }
            },
            onPointerUp: (event) {
              if (event.pointer != _activePointer) return;
              final down = _downPosition;
              _cancelPointer();
              if (down != null &&
                  (event.position - down).distance <= kTouchSlop) {
                widget.onPress();
              }
            },
            onPointerCancel: (event) {
              if (event.pointer == _activePointer) _cancelPointer();
            },
            child: surface,
          ),
        ),
      ),
    );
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
  int? _activePointer;
  Offset? _downPosition;

  void _showTooltip() {
    if (mounted) showToast(context, widget.label);
  }

  void _cancelPointer() {
    _activePointer = null;
    _downPosition = null;
    if (_pressed) setState(() => _pressed = false);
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
    final iconWidget = Center(
      child: Icon(widget.icon, size: AppIconSize.normal, color: ink),
    );
    final Widget box = bg == null && !showRing
        ? SizedBox.square(dimension: size, child: iconWidget)
        : SizedBox.square(
            dimension: size,
            child: DecoratedBox(
              decoration: AppDecoration(
                color: bg,
                border: showRing ? palette.focus : null,
                radius: radius,
              ),
              child: iconWidget,
            ),
          );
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
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: enabled
                ? (event) {
                    if (_activePointer != null) return;
                    _activePointer = event.pointer;
                    _downPosition = event.position;
                    if (!_pressed) setState(() => _pressed = true);
                  }
                : null,
            onPointerMove: enabled
                ? (event) {
                    if (event.pointer != _activePointer ||
                        _downPosition == null) {
                      return;
                    }
                    if ((event.position - _downPosition!).distance >
                        kTouchSlop) {
                      _cancelPointer();
                    }
                  }
                : null,
            onPointerUp: enabled
                ? (event) {
                    if (event.pointer != _activePointer) return;
                    final down = _downPosition;
                    _cancelPointer();
                    if (down != null &&
                        (event.position - down).distance <= kTouchSlop) {
                      widget.onPress?.call();
                    }
                  }
                : null,
            onPointerCancel: enabled
                ? (event) {
                    if (event.pointer == _activePointer) _cancelPointer();
                  }
                : null,
            child: box,
          ),
        ),
      ),
    );
  }
}
