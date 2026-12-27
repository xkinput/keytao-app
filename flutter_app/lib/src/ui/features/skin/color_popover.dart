import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FFocusedOutline;
import 'package:material_ui/material_ui.dart';

import '../../../app/options.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show focusRing;
import '../../components/surface.dart' show FloatingSurface;
import 'color_picker.dart';

bool _asSheet(BuildContext context) =>
    AppDensity.of(context).isTouch &&
    WidthClass.of(context) == WidthClass.compact;

/// Opens the colour picker next to the widget of [context], or as a sheet on a
/// phone. The page stays clear: it shows every colour through [onPreview].
///
/// Null means cancelled. [alpha] is off for colours that must be opaque.
Future<String?> pickThemeColor(
  BuildContext context, {
  required String title,
  required String value,
  bool alpha = true,
  ValueChanged<String>? onPreview,
  VoidCallback? onReset,
}) {
  Widget pane(BuildContext context) => PaletteScope(
    // Colours are judged on it, so nothing may shine through.
    palette: AppPalette.of(context).opaque,
    child: FloatingSurface(
      child: _ColorPane(
        key: const ValueKey('theme-color-popup'),
        title: title,
        value: value,
        alpha: alpha,
        onPreview: onPreview,
        onReset: onReset,
      ),
    ),
  );
  const clear = Color(0x00000000);
  if (_asSheet(context)) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      enableDrag: false,
      backgroundColor: clear,
      barrierColor: clear,
      elevation: 0,
      sheetAnimationStyle: AppMotion.reduced(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(duration: AppMotion.slow),
      builder: (context) {
        final media = MediaQuery.of(context);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpace.s8,
            0,
            AppSpace.s8,
            math.max(AppSpace.s8, media.padding.bottom) +
                media.viewInsets.bottom,
          ),
          child: pane(context),
        );
      },
    );
  }
  final box = context.findRenderObject()! as RenderBox;
  final navigator = Navigator.of(context);
  final anchor =
      box.localToGlobal(
        Offset.zero,
        ancestor: navigator.context.findRenderObject(),
      ) &
      box.size;
  return showGeneralDialog<String>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: clear,
    transitionDuration: AppMotion.of(context, AppMotion.fast),
    transitionBuilder: (context, animation, _, child) =>
        FadeTransition(opacity: animation, child: child),
    pageBuilder: (context, _, _) => CustomSingleChildLayout(
      delegate: _BesideAnchor(anchor),
      child: pane(context),
    ),
  );
}

/// Below the anchor, above it, or where there is room.
class _BesideAnchor extends SingleChildLayoutDelegate {
  _BesideAnchor(this.anchor);
  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        minWidth: math.min(304, constraints.maxWidth - 2 * AppSpace.s8),
        maxWidth: math.min(304, constraints.maxWidth - 2 * AppSpace.s8),
        maxHeight: constraints.maxHeight - 2 * AppSpace.s8,
      );

  @override
  Offset getPositionForChild(Size size, Size child) {
    final below = anchor.bottom + AppSpace.s4;
    final above = anchor.top - child.height - AppSpace.s4;
    final lowest = size.height - child.height - AppSpace.s8;
    return Offset(
      (anchor.right - child.width).clamp(
        AppSpace.s8,
        size.width - child.width - AppSpace.s8,
      ),
      below <= lowest
          ? below
          : above >= AppSpace.s8
          ? above
          : lowest,
    );
  }

  @override
  bool shouldRelayout(_BesideAnchor old) => old.anchor != anchor;
}

class _ColorPane extends StatefulWidget {
  const _ColorPane({
    super.key,
    required this.title,
    required this.value,
    required this.alpha,
    this.onPreview,
    this.onReset,
  });
  final String title, value;
  final bool alpha;
  final ValueChanged<String>? onPreview;
  final VoidCallback? onReset;

  @override
  State<_ColorPane> createState() => _ColorPaneState();
}

class _ColorPaneState extends State<_ColorPane> {
  late HSVColor _color = HSVColor.fromColor(parseAccentColor(widget.value));
  late final _text = TextEditingController(text: _hex);
  bool _valid = true;

  String get _hex => themeColorHex(_color.toColor());

  @override
  void initState() {
    super.initState();
    if (!widget.alpha) _color = _color.withAlpha(1);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _update(HSVColor color) => setState(() {
    _color = color;
    _valid = true;
    _text.text = _hex;
    widget.onPreview?.call(_hex);
  });

  void _typed(String text) {
    // The field reports what [_update] writes, too.
    if (_valid && text == _hex) return;
    setState(() => _read(text));
  }

  void _read(String text) {
    _valid = RegExp(
      widget.alpha
          ? r'^(transparent|#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8}))$'
          : r'^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$',
    ).hasMatch(text);
    if (!_valid) return;
    if (text == 'transparent') {
      _color = _color.withAlpha(0);
    } else {
      final next = HSVColor.fromColor(parseAccentColor(text));
      _color = text.length == 9 ? next : next.withAlpha(_color.alpha);
    }
    widget.onPreview?.call(_hex);
  }

  void _apply() {
    if (_valid) Navigator.pop(context, _hex);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final opaque = _color.withAlpha(1).toColor();
    final sheet = _asSheet(context);
    final side = sheet ? AppSpace.s16 : AppSpace.s24;
    final buttons = [
      if (widget.onReset case final reset?)
        AppButton(
          '恢复默认',
          rank: ButtonRank.ghost,
          onPress: () {
            Navigator.pop(context);
            reset();
          },
        ),
      AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
      AppButton(
        AppStrings.apply,
        rank: ButtonRank.primary,
        onPress: _valid ? _apply : null,
      ),
    ];
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: widget.title,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (sheet)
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
              sheet ? AppSpace.s12 : AppSpace.s24,
              side,
              AppSpace.s8,
            ),
            child: Semantics(
              header: true,
              child: Text(widget.title, style: AppType.title),
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(side, AppSpace.s4, side, AppSpace.s24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s8,
                children: [
                  _ColorField(color: _color, onChanged: _update),
                  _ColorSlider(
                    label: '色相',
                    value: _color.hue / 360,
                    format: (value) => '${(value * 360).round()}°',
                    colors: [
                      for (var hue = 0; hue <= 360; hue += 60)
                        HSVColor.fromAHSV(1, hue % 360, 1, 1).toColor(),
                    ],
                    onChanged: (value) => _update(_color.withHue(value * 360)),
                  ),
                  if (widget.alpha)
                    _ColorSlider(
                      label: '不透明度',
                      value: _color.alpha,
                      format: (value) => '${(value * 100).round()}%',
                      colors: [opaque.withValues(alpha: 0), opaque],
                      onChanged: (value) => _update(_color.withAlpha(value)),
                    ),
                  AppTextField(
                    label: 'HEX',
                    controller: _text,
                    inputFormatters: [LengthLimitingTextInputFormatter(11)],
                    error: _valid
                        ? null
                        : widget.alpha
                        ? '请输入 #RGB、#RRGGBB 或 #RRGGBBAA'
                        : '请输入 #RGB 或 #RRGGBB',
                    trailing: Padding(
                      padding: const EdgeInsets.only(right: AppSpace.s12),
                      child: ThemeColorSwatch(value: _hex),
                    ),
                    onChanged: _typed,
                    onSubmitted: (_) => _apply(),
                  ),
                ],
              ),
            ),
          ),
          Container(
            padding: sheet
                ? const EdgeInsets.fromLTRB(
                    AppSpace.s16,
                    AppSpace.s12,
                    AppSpace.s16,
                    AppSpace.s16,
                  )
                : const EdgeInsets.symmetric(
                    horizontal: AppSpace.s24,
                    vertical: AppSpace.s16,
                  ),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: palette.line)),
            ),
            child: sheet
                ? Row(
                    spacing: AppSpace.s8,
                    children: [
                      for (final button in buttons) Expanded(child: button),
                    ],
                  )
                : ActionBar(alignment: WrapAlignment.end, children: buttons),
          ),
        ],
      ),
    );
  }
}

/// Saturation from left to right, brightness from bottom to top.
class _ColorField extends StatefulWidget {
  const _ColorField({required this.color, required this.onChanged});
  final HSVColor color;
  final ValueChanged<HSVColor> onChanged;

  @override
  State<_ColorField> createState() => _ColorFieldState();
}

class _ColorFieldState extends State<_ColorField> {
  static const _height = 100.0;
  bool _focused = false;

  void _move(double saturation, double value) => widget.onChanged(
    widget.color
        .withSaturation((widget.color.saturation + saturation).clamp(0, 1))
        .withValue((widget.color.value + value).clamp(0, 1)),
  );

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    final step = HardwareKeyboard.instance.isShiftPressed ? .1 : .02;
    final move = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => (-step, 0.0),
      LogicalKeyboardKey.arrowRight => (step, 0.0),
      LogicalKeyboardKey.arrowUp => (0.0, step),
      LogicalKeyboardKey.arrowDown => (0.0, -step),
      _ => null,
    };
    if (move == null || event is KeyUpEvent) return KeyEventResult.ignored;
    _move(move.$1, move.$2);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    String percent(double value) => '${(value * 100).round()}%';
    return Semantics(
      slider: true,
      label: '饱和度与亮度',
      value: '饱和度 ${percent(color.saturation)}，亮度 ${percent(color.value)}',
      increasedValue: '饱和度 ${percent(math.min(1, color.saturation + .1))}',
      decreasedValue: '饱和度 ${percent(math.max(0, color.saturation - .1))}',
      onIncrease: () => _move(.1, 0),
      onDecrease: () => _move(-.1, 0),
      child: Focus(
        onKeyEvent: _key,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: FFocusedOutline(
          focused: _focused,
          style: focusRing(context, AppRadius.sm),
          child: LayoutBuilder(
            builder: (context, box) {
              void pick(Offset at) => widget.onChanged(
                color
                    .withSaturation((at.dx / box.maxWidth).clamp(0, 1))
                    .withValue((1 - at.dy / _height).clamp(0, 1)),
              );
              return RawGestureDetector(
                // A sheet or a scroll view around it must not take the drag.
                gestures: {
                  EagerGestureRecognizer:
                      GestureRecognizerFactoryWithHandlers<
                        EagerGestureRecognizer
                      >(EagerGestureRecognizer.new, (_) {}),
                },
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) => pick(event.localPosition),
                  onPointerMove: (event) => pick(event.localPosition),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      CustomPaint(
                        size: Size(box.maxWidth, _height),
                        painter: _FieldPainter(color),
                      ),
                      Positioned(
                        left: color.saturation * box.maxWidth - 10,
                        top: (1 - color.value) * _height - 10,
                        child: IgnorePointer(
                          child: Container(
                            width: 20,
                            height: 20,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: color.withAlpha(1).toColor(),
                              border: Border.all(color: _white, width: 2),
                              boxShadow: [
                                BoxShadow(
                                  color: _black.withValues(alpha: .5),
                                  spreadRadius: 1,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

const _white = Color(0xFFFFFFFF), _black = Color(0xFF000000);

class _FieldPainter extends CustomPainter {
  _FieldPainter(this.color);
  final HSVColor color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final shape = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(AppRadius.sm),
    );
    for (final gradient in [
      LinearGradient(
        colors: [_white, HSVColor.fromAHSV(1, color.hue, 1, 1).toColor()],
      ),
      LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [_black.withValues(alpha: 0), _black],
      ),
    ]) {
      canvas.drawRRect(shape, Paint()..shader = gradient.createShader(rect));
    }
  }

  @override
  bool shouldRepaint(_FieldPainter old) => old.color != color;
}

/// As `AppSlider`, with the colours of the choice on its track.
class _ColorSlider extends StatefulWidget {
  const _ColorSlider({
    required this.label,
    required this.value,
    required this.format,
    required this.colors,
    required this.onChanged,
  });
  final String label;
  final double value;
  final String Function(double value) format;
  final List<Color> colors;
  final ValueChanged<double> onChanged;

  @override
  State<_ColorSlider> createState() => _ColorSliderState();
}

class _ColorSliderState extends State<_ColorSlider> {
  late final _focus = FocusNode(debugLabel: 'color slider')
    ..addListener(() => setState(() {}));

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(
          child: Row(
            children: [
              Expanded(child: Text(widget.label, style: density.labelStyle)),
              Text(
                widget.format(widget.value),
                style: AppType.body
                    .merge(AppType.tabular)
                    .copyWith(color: palette.muted),
              ),
            ],
          ),
        ),
        MergeSemantics(
          child: Semantics(
            label: widget.label,
            child: FFocusedOutline(
              focused: _focus.hasFocus,
              style: focusRing(context, AppRadius.sm),
              child: SizedBox(
                height: density.isTouch ? 44 : 32,
                child: SliderTheme(
                  data: SliderThemeData(
                    trackHeight: 4,
                    trackShape: _ColorTrack(widget.colors, palette.trackSolid),
                    thumbShape: _ColorThumb(palette),
                    overlayShape: SliderComponentShape.noOverlay,
                    padding: EdgeInsets.zero,
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Slider(
                      focusNode: _focus,
                      value: widget.value,
                      semanticFormatterCallback: widget.format,
                      onChanged: widget.onChanged,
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

class _ColorTrack extends SliderTrackShape {
  _ColorTrack(this.colors, this.line);
  final List<Color> colors;
  final Color line;

  static const _thumb = 20.0;

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) => Rect.fromLTWH(
    offset.dx + _thumb / 2,
    offset.dy + (parentBox.size.height - sliderTheme.trackHeight!) / 2,
    parentBox.size.width - _thumb,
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
    final thumb = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
    );
    final rect = Rect.fromLTRB(
      offset.dx,
      thumb.top,
      offset.dx + parentBox.size.width,
      thumb.bottom,
    );
    final shape = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(AppRadius.full),
    );
    if (colors.any((color) => color.a < 1)) {
      context.canvas.drawRRect(shape, Paint()..color = line);
    }
    context.canvas.drawRRect(
      shape,
      Paint()..shader = LinearGradient(colors: colors).createShader(rect),
    );
  }
}

class _ColorThumb extends SliderComponentShape {
  const _ColorThumb(this.palette);
  final AppPalette palette;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      const Size.square(20);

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
    final core = 20.0 - 2 * (5 - activationAnimation.value);
    for (final (size, look) in [
      (
        20.0,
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
