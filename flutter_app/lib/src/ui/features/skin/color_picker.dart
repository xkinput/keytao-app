import 'dart:math' as math;

import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'candidate_panel_preview.dart';
import 'color_popover.dart';

Color parseAccentColor(String hex) {
  if (hex == 'transparent') return Colors.transparent;
  final digits = hex.startsWith('#') ? hex.substring(1) : '';
  final expanded = digits.length == 3
      ? digits.split('').map((digit) => '$digit$digit').join()
      : digits;
  final value = int.tryParse(expanded, radix: 16);
  if (value == null) return const Color(0xFF3B73D9);
  return expanded.length == 8
      ? Color(((value & 0xff) << 24) | (value >> 8))
      : Color(0xFF000000 | value);
}

/// `#RRGGBB`, with the opacity at the end when there is one.
String themeColorHex(Color color) {
  final value = color.toARGB32();
  final rgb = (value & 0xFFFFFF).toRadixString(16).padLeft(6, '0');
  final alpha = value >> 24;
  return '#$rgb${alpha == 255 ? '' : alpha.toRadixString(16).padLeft(2, '0')}'
      .toUpperCase();
}

String themeColorWithOpacity(String value, double opacity) =>
    themeColorHex(parseAccentColor(value).withValues(alpha: opacity));

/// A colour of the input theme as a dot. An empty [value] is no colour: a line
/// goes through the dot then.
class ThemeColorSwatch extends StatelessWidget {
  const ThemeColorSwatch({
    super.key,
    required this.value,
    this.size = 24,
    this.selected = false,
    this.icon,
  });

  final String value;
  final double size;

  /// A ring around it.
  final bool selected;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = value.isEmpty ? null : parseAccentColor(value);
    return CustomPaint(
      size: Size.square(size),
      painter: _SwatchPainter(
        color: color,
        line: palette.controlBorder,
        ring: selected ? palette.accentUi : null,
      ),
      child: SizedBox.square(
        dimension: size,
        child: icon == null || color == null
            ? null
            : Icon(
                icon,
                size: AppIconSize.small,
                // Matches KT.color.foreground (4.5:1 against white).
                color: 1.05 / (color.computeLuminance() + 0.05) >= 4.5
                    ? const Color(0xFFFFFFFF)
                    : const Color(0xFF000000),
              ),
      ),
    );
  }
}

class _SwatchPainter extends CustomPainter {
  _SwatchPainter({required this.color, required this.line, this.ring});
  final Color? color;
  final Color line;
  final Color? ring;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero), radius = size.width / 2;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..color = line;
    canvas
      ..save()
      ..clipPath(Path()..addOval(Offset.zero & size));
    if (color case final color?) {
      if (color.a > 0 && color.a < 1) {
        // What shows through a translucent colour.
        const cell = 4.0;
        canvas.drawColor(const Color(0xFFFFFFFF), BlendMode.srcOver);
        for (var y = 0; y * cell < size.height; y++) {
          for (var x = y % 2; x * cell < size.width; x += 2) {
            canvas.drawRect(
              Rect.fromLTWH(x * cell, y * cell, cell, cell),
              Paint()..color = const Color(0xFFBDBDBD),
            );
          }
        }
      }
      if (color.a > 0) canvas.drawColor(color, BlendMode.srcOver);
    } else {
      canvas.drawLine(
        size.bottomLeft(Offset.zero),
        size.topRight(Offset.zero),
        stroke..strokeWidth = 2,
      );
    }
    canvas
      ..restore()
      ..drawCircle(center, radius - .5, stroke..strokeWidth = 1);
    if (ring case final ring?) {
      canvas.drawCircle(
        center,
        radius + 2,
        stroke
          ..strokeWidth = 2
          ..color = ring,
      );
    }
  }

  @override
  bool shouldRepaint(_SwatchPainter old) =>
      old.color != color || old.line != line || old.ring != ring;
}

/// 主题色 of the input theme: ten colours and one of your own.
class AccentPicker extends StatelessWidget {
  const AccentPicker({
    super.key,
    required this.controller,
    this.onPreview,
    this.background = false,
    this.onChanged,
  });
  final AppController controller;
  final ValueChanged<String>? onPreview;
  final bool background;
  final Future<void> Function(String)? onChanged;

  String get _selected => background
      ? controller.uiSettings!.backgroundColor
      : controller.uiSettings!.accentColor;
  String get _name => background ? '背景色' : AppStrings.accentColor;
  String get _chooseLabel =>
      background ? '选择背景色' : AppStrings.chooseAccentColor;

  Future<void> _save(String value) async {
    onPreview?.call(value);
    if (onChanged case final change?) {
      await change(value);
      return;
    }
    final saved = await (background
        ? controller.saveUi(backgroundColor: value)
        : value.isEmpty
        ? controller.saveUi(resetAccentColor: true)
        : controller.saveUi(accentColor: value));
    if (!saved) onPreview?.call(_selected);
  }

  /// The background that the theme brings, while none is chosen.
  String _themeBackground(BuildContext context) {
    final settings = controller.uiSettings!;
    final theme = controller.cachedCandidatePanelPreview(
      colorScheme: settings.colorScheme,
      accentColor: settings.accentColor,
      cornerRadius: settings.cornerRadius,
      backgroundColor: settings.backgroundColor,
      systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
      fontSize: settings.fontSize,
    );
    final keyboard = theme['mobile']?['keyboard']?['background'];
    final color =
        (controller.isMobile ? keyboard : null) ??
        theme['panel']['background'] as Map<String, dynamic>;
    return themeColorHex(
      Color.fromARGB(
        255,
        color['red'] as int,
        color['green'] as int,
        color['blue'] as int,
      ),
    );
  }

  Future<void> _choose(BuildContext context, String value) async {
    final picked = await pickThemeColor(
      context,
      title: _name,
      value: value,
      // The setting has no opacity.
      alpha: false,
      onPreview: onPreview,
    );
    if (picked == null) {
      onPreview?.call(_selected);
    } else {
      await _save(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final raw = _selected.toUpperCase();
    final chosen = raw.length == 9 && raw.endsWith('FF')
        ? raw.substring(0, 7)
        : raw;
    final presets = background ? themeBackgrounds : themeAccents;
    final canSave = controller.canSaveTheme;
    final own = chosen.isEmpty ? _themeBackground(context) : chosen;
    final touch = AppDensity.of(context).isTouch;
    final size = touch ? 44.0 : 32.0;
    Widget swatch({
      required String label,
      required String value,
      required bool selected,
      required IconData? icon,
      required VoidCallback? onPress,
      bool radio = true,
    }) => FTooltip(
      tipBuilder: (_, _) => Text(label),
      child: Pressable(
        label: label,
        button: !radio,
        checked: radio ? selected : null,
        exclusive: radio ? true : null,
        selected: !radio && selected,
        radius: AppRadius.full,
        onPress: canSave ? onPress : null,
        builder: (context, state) => SizedBox.square(
          dimension: size,
          child: Center(
            child: Opacity(
              opacity: state == PressState.disabled ? .4 : 1,
              child: ThemeColorSwatch(
                value: value,
                size: touch ? 28 : 24,
                selected: selected,
                icon: icon,
              ),
            ),
          ),
        ),
      ),
    );
    final swatches = Wrap(
      children: [
        for (final MapEntry(key: hex, value: name) in presets.entries)
          swatch(
            label: '$name $hex',
            value: hex,
            selected: chosen == hex,
            icon: chosen == hex ? AppIcons.check : null,
            onPress: () => _save(hex),
          ),
        Builder(
          builder: (context) => swatch(
            label: _chooseLabel,
            value: own,
            selected: chosen.isNotEmpty && !presets.containsKey(chosen),
            icon: AppIcons.colorPicker,
            radio: false,
            onPress: () => _choose(context, own),
          ),
        ),
      ],
    );
    // The dots are smaller than what takes the tap: they line up with the name.
    final inset = (size - (touch ? 28 : 24)) / 2;
    final label = Padding(
      padding: EdgeInsets.only(left: inset),
      child: Text(_name, style: AppDensity.of(context).labelStyle),
    );
    final hasOverride = background
        ? chosen.isNotEmpty
        : controller.uiSettings!.accentColorOverride != null;
    final reset = AppIconButton(
      AppIcons.arrowBackUp,
      label: '$_name：恢复默认',
      onPress: canSave && hasOverride ? () => _save('') : null,
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: _name,
      child: LayoutBuilder(
        builder: (context, box) {
          // All dots next to the name when they fit on one line.
          final oneLine =
              box.maxWidth - (AppSpace.s16 - inset + AppSpace.s8) >=
              size * (presets.length + 2) + 120;
          return Padding(
            padding: EdgeInsets.fromLTRB(
              AppSpace.s16 - inset,
              oneLine ? AppSpace.s4 : AppSpace.s8,
              AppSpace.s8,
              oneLine ? AppSpace.s4 : AppSpace.s8,
            ),
            child: oneLine
                ? Row(
                    children: [
                      Expanded(child: label),
                      swatches,
                      const SizedBox(width: AppSpace.s8),
                      reset,
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: math.max(
                          AppDensity.of(context).control,
                          MediaQuery.textScalerOf(context).scale(24),
                        ),
                        child: Row(
                          children: [
                            Expanded(child: label),
                            reset,
                          ],
                        ),
                      ),
                      swatches,
                    ],
                  ),
          );
        },
      ),
    );
  }
}

/// 背景色 of the input theme, with a way back to that of the theme.
class BackgroundPicker extends AccentPicker {
  const BackgroundPicker({
    super.key,
    required super.controller,
    super.onPreview,
    super.onChanged,
  }) : super(background: true);
}
