import 'dart:math' as math;

import 'package:flutter/semantics.dart' show SemanticsValidationResult;
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../theme/breakpoints.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'overlays.dart';
import 'surface.dart';

/// A label above a control, and an error or a note below it.
class _Labelled extends StatelessWidget {
  const _Labelled({this.label, this.note, this.error, required this.child});
  final String? label, note, error;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final below = error ?? note;
    if (label == null && below == null) return child;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        // The control itself carries the name.
        if (label case final text?)
          ExcludeSemantics(
            child: Text(
              text,
              style: AppType.label.copyWith(color: palette.mutedControl),
            ),
          ),
        child,
        if (below != null)
          Semantics(
            liveRegion: error != null,
            child: Text(
              below,
              style: AppType.caption.copyWith(
                color: error == null ? palette.mutedControl : palette.error,
              ),
            ),
          ),
      ],
    );
  }
}

/// What the Material field adds before and after its text.
const _fieldGap = 4.0;

/// Lies [slop] inside the field above and below: more to touch than to see,
/// as [touchSlop] does for the buttons.
class _FieldBorder extends OutlineInputBorder {
  const _FieldBorder({
    required this.slop,
    super.borderSide,
    super.borderRadius,
  });
  final double slop;

  Rect _seen(Rect rect) =>
      Rect.fromLTRB(rect.left, rect.top + slop, rect.right, rect.bottom - slop);

  _FieldBorder _with(ShapeBorder? border) => border is OutlineInputBorder
      ? _FieldBorder(
          slop: slop,
          borderSide: border.borderSide,
          borderRadius: border.borderRadius,
        )
      : this;

  @override
  _FieldBorder copyWith({
    BorderSide? borderSide,
    BorderRadius? borderRadius,
    double? gapPadding,
  }) =>
      _with(super.copyWith(borderSide: borderSide, borderRadius: borderRadius));
  @override
  _FieldBorder scale(double t) => _with(super.scale(t));
  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) =>
      _with(super.lerpFrom(a, t));
  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) => _with(super.lerpTo(b, t));

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      super.getInnerPath(_seen(rect), textDirection: textDirection);
  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      super.getOuterPath(_seen(rect), textDirection: textDirection);
  @override
  void paintInterior(
    Canvas canvas,
    Rect rect,
    Paint paint, {
    TextDirection? textDirection,
  }) => super.paintInterior(
    canvas,
    _seen(rect),
    paint,
    textDirection: textDirection,
  );
  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0,
    double gapPercentage = 0,
    TextDirection? textDirection,
  }) => super.paint(
    canvas,
    _seen(rect),
    gapStart: gapStart,
    gapExtent: gapExtent,
    gapPercentage: gapPercentage,
    textDirection: textDirection,
  );
}

/// A text field with one line, or with [lines] lines.
///
/// [onSubmitted] waits for the input method: Enter that only commits a
/// composition does not submit.
class AppTextField extends StatefulWidget {
  const AppTextField({
    super.key,
    required this.label,
    this.hideLabel = false,
    required this.controller,
    this.placeholder,
    this.icon,
    this.note,
    this.error,
    this.trailing,
    this.lines = 1,
    this.expands = false,
    this.enabled = true,
    this.clearWhenDisabled = false,
    this.readOnly = false,
    this.obscure = false,
    this.autocorrect = true,
    this.autofocus = false,
    this.focusNode,
    this.keyboardType,
    this.textInputAction,
    this.autofillHints,
    this.inputFormatters,
    this.onChanged,
    this.onSubmitted,
  });

  final String label;

  /// The label stays the name for screen readers.
  final bool hideLabel;
  final TextEditingController controller;
  final String? placeholder;
  final IconData? icon;
  final String? note;

  /// Takes the place of [note].
  final String? error;

  /// An [AppIconButton], such as one that shows a password.
  final Widget? trailing;
  final int lines;

  /// As high as its parent, whatever is typed. In place of [lines].
  final bool expands;
  final bool enabled, clearWhenDisabled, readOnly, obscure, autofocus;

  /// Whether a phone may correct the text and suggest words. Not for codes.
  final bool autocorrect;
  final FocusNode? focusNode;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final Iterable<String>? autofillHints;
  final List<TextInputFormatter>? inputFormatters;

  /// When the text is another one, not when only the caret moves.
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<AppTextField> createState() => _AppTextFieldState();
}

class _AppTextFieldState extends State<AppTextField> {
  late String _text = widget.controller.text;

  @override
  void didUpdateWidget(AppTextField old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) _text = widget.controller.text;
  }

  void _changed(TextEditingValue value) {
    if (value.text == _text) return;
    _text = value.text;
    widget.onChanged?.call(value.text);
  }

  @override
  Widget build(BuildContext context) {
    final AppTextField(
      :label,
      :controller,
      :icon,
      :error,
      :trailing,
      :lines,
      :expands,
      :textInputAction,
      :onSubmitted,
    ) = widget;
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final multiline = lines > 1 || expands;
    final slop = multiline ? 0.0 : touchSlop(context).top;
    final height = density.control + 2 * slop;
    final text = DefaultTextStyle.of(context).style.merge(density.labelStyle);
    _FieldBorder border(Color color, [double width = 1]) => _FieldBorder(
      slop: slop,
      borderSide: BorderSide(color: color, width: width),
      borderRadius: BorderRadius.circular(density.controlRadius),
    );
    final line = error == null ? palette.controlBorder : palette.error;
    final lineHeight = text.fontSize! * text.height!;
    const edge = AppSpace.s8 + 1;
    return _Labelled(
      label: widget.hideLabel ? null : label,
      note: widget.note,
      error: error,
      child: Semantics(
        container: true,
        label: label,
        validationResult: error == null
            ? SemanticsValidationResult.none
            : SemanticsValidationResult.invalid,
        child: FTextField(
          control: FTextFieldControl.managed(
            controller: controller,
            onChange: _changed,
          ),
          style: FTextFieldStyleDelta.delta(
            color: FVariants.all(
              !widget.enabled && widget.clearWhenDisabled
                  ? const Color(0x00000000)
                  : palette.fieldFill,
            ),
            contentTextStyle: FVariants(
              text.copyWith(color: palette.ink),
              variants: {
                [FTextFieldVariant.disabled]: text.copyWith(
                  color: palette.unselected,
                ),
              },
            ),
            hintTextStyle: FVariants.all(
              text.copyWith(color: palette.mutedControl),
            ),
            border: FVariants(
              border(line),
              variants: {
                [FTextFieldVariant.focused]: border(palette.accentUi, 2),
                [FTextFieldVariant.disabled]: border(palette.line),
              },
            ),
            cursorColor: palette.accentUi,
            constraints: BoxConstraints(minHeight: multiline ? 80 : height),
            contentPadding: EdgeInsetsGeometryDelta.value(
              EdgeInsets.fromLTRB(
                AppSpace.s12 + 1 - _fieldGap,
                multiline ? edge : (height - lineHeight) / 2,
                AppSpace.s12 + 1 - _fieldGap,
                multiline
                    ? math.max(edge, 80 - edge - lines * lineHeight)
                    : (height - lineHeight) / 2,
              ),
            ),
          ),
          hint: widget.placeholder,
          prefixBuilder: icon == null
              ? null
              : (context, _, _) => Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: AppSpace.s12 + 1,
                    end: AppSpace.s8 - _fieldGap,
                  ),
                  child: Icon(
                    icon,
                    size: density.icon,
                    color: palette.mutedControl,
                  ),
                ),
          suffixBuilder: trailing == null ? null : (_, _, _) => trailing,
          expands: expands,
          textAlignVertical: multiline ? TextAlignVertical.top : null,
          minLines: multiline && !expands ? lines : null,
          maxLines: expands
              ? null
              : multiline
              ? lines * 2
              : 1,
          enabled: widget.enabled,
          readOnly: widget.readOnly,
          obscureText: widget.obscure,
          autocorrect: widget.autocorrect,
          // Android asks for both, iOS only for the first one.
          enableSuggestions: widget.autocorrect,
          autofocus: widget.autofocus,
          focusNode: widget.focusNode,
          keyboardType:
              widget.keyboardType ??
              (multiline ? TextInputType.multiline : TextInputType.text),
          textInputAction: textInputAction,
          autofillHints: widget.enabled ? widget.autofillHints : null,
          inputFormatters: widget.inputFormatters,
          // Not onSubmit: the field drops the composition before it.
          onEditingComplete: onSubmitted == null
              ? null
              : () {
                  if (controller.value.composing.isValid) return;
                  if (textInputAction == TextInputAction.next) {
                    FocusScope.of(context).nextFocus();
                  } else {
                    FocusManager.instance.primaryFocus?.unfocus();
                  }
                  onSubmitted(controller.text);
                },
        ),
      ),
    );
  }
}

/// A field that filters as you type, with a button that empties it.
class AppSearchField extends StatelessWidget {
  const AppSearchField({
    super.key,
    required this.label,
    required this.controller,
    this.enabled = true,
    this.onChanged,
    this.onSubmitted,
  });

  /// The placeholder and the name, such as 搜索词条.
  final String label;
  final TextEditingController controller;
  final bool enabled;
  final ValueChanged<String>? onChanged;

  /// For a search that takes longer than a filter: do it now.
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => AppTextField(
      label: label,
      hideLabel: true,
      placeholder: label,
      icon: AppIcons.search,
      controller: controller,
      enabled: enabled,
      textInputAction: TextInputAction.search,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      trailing: controller.text.isEmpty || !enabled
          ? null
          : AppIconButton(AppIcons.x, label: '清除搜索', onPress: controller.clear),
    ),
  );
}

/// One of many: a menu with a pointer, a bottom sheet on a phone.
class AppSelect<T extends Object> extends StatelessWidget
    implements SlopControl {
  const AppSelect({
    super.key,
    required this.label,
    this.showLabel = false,
    required this.options,
    required this.value,
    this.placeholder = '',
    required this.onChanged,
  });

  final String label;

  /// Above the control, as in a form. The control is then as wide as its
  /// parent. In a row the row shows the label.
  final bool showLabel;
  final Map<T, String> options;
  final T? value;
  final String placeholder;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;

  @override
  bool get horizontalSlop => false;

  List<MenuEntry> _entries(void Function(T) onPick) => [
    for (final MapEntry(:key, value: text) in options.entries)
      MenuEntry(text, checked: key == value, onPress: () => onPick(key)),
  ];

  @override
  Widget build(BuildContext context) {
    final sheet =
        AppDensity.of(context).isTouch &&
        WidthClass.of(context) == WidthClass.compact;
    final select = sheet
        ? _trigger(
            context,
            open: false,
            onPress: () async {
              final picked = await showAppDialog<T>(
                context,
                builder: (context) => DialogPane(
                  title: label,
                  child: MenuLines(
                    entries: _entries((key) => Navigator.pop(context, key)),
                  ),
                ),
              );
              if (picked != null) onChanged?.call(picked);
            },
          )
        : AppMenu(
            groups: [_entries((key) => onChanged?.call(key))],
            trigger:
                (
                  context, {
                  required open,
                  required toggle,
                  required focusNode,
                }) => _trigger(
                  context,
                  open: open,
                  onPress: toggle,
                  focusNode: focusNode,
                ),
          );
    return _Labelled(label: showLabel ? label : null, child: select);
  }

  Widget _trigger(
    BuildContext context, {
    required bool open,
    required VoidCallback onPress,
    FocusNode? focusNode,
  }) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final text = options[value] ?? placeholder;
    return Pressable(
      label: text.isEmpty ? label : '$label：$text',
      radius: density.controlRadius,
      expanded: open,
      focusNode: focusNode,
      onPress: onChanged == null ? null : onPress,
      builder: (context, state) {
        final off = state == PressState.disabled;
        final active = open || state == PressState.hovered;
        return Padding(
          padding: EdgeInsets.symmetric(vertical: touchSlop(context).top),
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.fast),
            curve: AppMotion.ease,
            constraints: BoxConstraints(
              minHeight: density.control,
              minWidth: 96,
              maxWidth: showLabel ? double.infinity : 200,
            ),
            padding: const EdgeInsets.only(
              left: AppSpace.s12,
              right: AppSpace.s8,
            ),
            decoration: AppDecoration(
              color: palette.tinted
                  ? palette.tint
                  : active || state == PressState.pressed
                  ? palette.controlHover
                  : palette.control,
              radius: density.controlRadius,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              spacing: AppSpace.s8,
              children: [
                Flexible(
                  child: Text(
                    text,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.body.copyWith(
                      color: off ? palette.unselected : palette.ink,
                    ),
                  ),
                ),
                Icon(
                  AppIcons.chevronDown,
                  size: AppIconSize.small,
                  color: off ? palette.unselected : palette.mutedControl,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// A number on a line: label left, value right, track below.
class AppSlider extends StatefulWidget {
  const AppSlider({
    super.key,
    required this.label,
    this.semanticsLabel,
    required this.value,
    required this.min,
    required this.max,
    this.step = 1,
    this.format = _plain,
    required this.onChanged,
    this.onChangeEnd,
  });

  final String label;

  /// When [label] alone does not say what the slider changes.
  final String? semanticsLabel;
  final double value, min, max, step;

  /// The value as text with its unit, such as `18 号`.
  final String Function(double value) format;

  /// Null means disabled.
  final ValueChanged<double>? onChanged;

  /// When the finger leaves the thumb: save here.
  final ValueChanged<double>? onChangeEnd;

  static String _plain(double value) => value.toStringAsFixed(0);

  @override
  State<AppSlider> createState() => _AppSliderState();
}

class _AppSliderState extends State<AppSlider> {
  late final _focus = FocusNode(debugLabel: 'AppSlider')
    ..addListener(() => setState(() {}));

  /// Where the finger is. The page may take over the value later or never.
  double? _dragged;

  @override
  void didUpdateWidget(AppSlider old) {
    super.didUpdateWidget(old);
    if (widget.onChanged == null) _dragged = null;
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final value = (_dragged ?? widget.value).clamp(widget.min, widget.max);
    final off = widget.onChanged == null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(
          child: Row(
            spacing: AppSpace.s16,
            children: [
              Expanded(
                child: Text(
                  widget.label,
                  style: density.labelStyle.copyWith(
                    color: off ? palette.unselected : palette.ink,
                  ),
                ),
              ),
              Text(
                widget.format(value),
                style: AppType.body
                    .merge(AppType.tabular)
                    .copyWith(
                      color: off ? palette.unselected : palette.mutedControl,
                    ),
              ),
            ],
          ),
        ),
        MergeSemantics(
          child: Semantics(
            label: widget.semanticsLabel ?? widget.label,
            child: FFocusedOutline(
              focused: _focus.hasFocus,
              style: focusRing(context, AppRadius.sm),
              child: Opacity(
                opacity: off ? .4 : 1,
                child: SizedBox(
                  height: density.control + touchSlop(context).vertical,
                  child: SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 4,
                      trackShape: _SliderTrack(palette, touchSlop(context).top),
                      thumbShape: _SliderThumb(palette),
                      overlayShape: SliderComponentShape.noOverlay,
                      tickMarkShape: SliderTickMarkShape.noTickMark,
                      showValueIndicator: ShowValueIndicator.never,
                      padding: EdgeInsets.zero,
                    ),
                    // Material finds no ripple host above it otherwise.
                    child: Material(
                      type: MaterialType.transparency,
                      child: Slider(
                        focusNode: _focus,
                        value: value,
                        min: widget.min,
                        max: widget.max,
                        divisions: ((widget.max - widget.min) / widget.step)
                            .round(),
                        semanticFormatterCallback: widget.format,
                        onChanged: off
                            ? null
                            : (value) {
                                setState(() => _dragged = value);
                                widget.onChanged!(value);
                              },
                        onChangeEnd: (value) {
                          setState(() => _dragged = null);
                          widget.onChangeEnd?.call(value);
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

const _thumbSize = 20.0;

class _SliderTrack extends SliderTrackShape {
  const _SliderTrack(this.palette, this.slop);
  final AppPalette palette;

  /// The touch area reaches this much further down than up, so that the track
  /// keeps its distance to the label.
  final double slop;

  /// Where the centre of the thumb can go.
  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) => Rect.fromLTWH(
    offset.dx + _thumbSize / 2,
    offset.dy + (parentBox.size.height - sliderTheme.trackHeight!) / 2 - slop,
    parentBox.size.width - _thumbSize,
    sliderTheme.trackHeight!,
  );

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isEnabled = false,
    bool isDiscrete = false,
    required TextDirection textDirection,
  }) {
    final rect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
    );
    final track = Rect.fromLTRB(
      rect.left - _thumbSize / 2,
      rect.top,
      rect.right + _thumbSize / 2,
      rect.bottom,
    );
    // From end to end, although the thumb stops half its size earlier.
    final end =
        track.left + (thumbCenter.dx - rect.left) / rect.width * track.width;
    final fill = textDirection == TextDirection.ltr
        ? Rect.fromLTRB(track.left, track.top, end, track.bottom)
        : Rect.fromLTRB(end, track.top, track.right, track.bottom);
    paintBar(context.canvas, track, fill, palette.trackSolid);
  }
}

/// The bar of a slider and of a progress line.
void paintBar(Canvas canvas, Rect track, Rect fill, Color ground) {
  for (final (rect, look) in [
    (track, AppDecoration(color: ground, radius: AppRadius.full)),
    (
      fill,
      const AppDecoration(
        gradient: AppPalette.accentFill,
        radius: AppRadius.full,
      ),
    ),
  ]) {
    look.createBoxPainter()
      ..paint(canvas, rect.topLeft, ImageConfiguration(size: rect.size))
      ..dispose();
  }
}

class _SliderThumb extends SliderComponentShape {
  const _SliderThumb(this.palette);
  final AppPalette palette;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      const Size.square(_thumbSize);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final core = _thumbSize - 2 * (5 - activationAnimation.value);
    for (final (size, look) in [
      (
        _thumbSize,
        AppDecoration(
          color: AppPalette.onAccent,
          shadows: [
            ...palette.shadowThumb,
            BoxShadow(color: palette.line, spreadRadius: 1),
          ],
          radius: AppRadius.full,
        ),
      ),
      (
        core,
        const AppDecoration(
          gradient: AppPalette.accentFill,
          radius: AppRadius.full,
        ),
      ),
    ]) {
      look.createBoxPainter()
        ..paint(
          context.canvas,
          center - Offset(size / 2, size / 2),
          ImageConfiguration(size: Size.square(size)),
        )
        ..dispose();
    }
  }
}
