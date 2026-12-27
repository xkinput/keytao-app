import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import 'candidate_panel_preview.dart';
import '../../app_icons.dart';
import '../../theme.dart';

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

String _hex(Color color) {
  final value = color.toARGB32();
  final rgb = (value & 0xFFFFFF).toRadixString(16).padLeft(6, '0');
  final alpha = value >> 24;
  return '#$rgb${alpha == 255 ? '' : alpha.toRadixString(16).padLeft(2, '0')}'
      .toUpperCase();
}

String themeColorWithOpacity(String value, double opacity) =>
    _hex(parseAccentColor(value).withValues(alpha: opacity));

class ThemeColorSwatch extends StatelessWidget {
  const ThemeColorSwatch({
    super.key,
    required this.value,
    this.size = 22,
    this.child,
  });

  final String value;
  final double size;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      border: Border.all(color: AppPalette.of(context).hairline),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        Column(
          children: [
            for (var row = 0; row < 4; row++)
              Expanded(
                child: Row(
                  children: [
                    for (var column = 0; column < 4; column++)
                      Expanded(
                        child: ColoredBox(
                          color: (row + column).isEven
                              ? Colors.white
                              : const Color(0xFFBDBDBD),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
        ColoredBox(color: parseAccentColor(value)),
        if (child case final overlay?) Center(child: overlay),
      ],
    ),
  );
}

class ThemeColorPicker extends StatelessWidget {
  const ThemeColorPicker({
    super.key,
    required this.initial,
    required this.title,
    required this.builder,
    required this.onApply,
    this.onPreview,
    this.onCancel,
  });

  final String initial;
  final String title;
  final Widget Function(VoidCallback open) builder;
  final ValueChanged<String> onApply;
  final ValueChanged<String>? onPreview;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) => FPopover(
    style: const FPopoverStyleDelta.delta(barrierFilter: null),
    constraints: const FPortalConstraints(maxWidth: 300),
    childAnchor: Alignment.bottomRight,
    popoverAnchor: Alignment.topRight,
    spacing: const FPortalSpacing.spacing(6),
    autofocus: true,
    semanticsLabel: title,
    onTapHide: onCancel,
    builder: (_, controller, _) => builder(() {
      if (controller.status.isForwardOrCompleted) {
        controller.hide(animated: false);
        onCancel?.call();
      } else {
        controller.show();
      }
    }),
    popoverBuilder: (_, controller) => _ColorPopover(
      key: const ValueKey('theme-color-popup'),
      initial: initial,
      title: title,
      onPreview: onPreview,
      onCancel: () {
        controller.hide(animated: false);
        onCancel?.call();
      },
      onApply: (value) {
        controller.hide(animated: false);
        onApply(value);
      },
    ),
  );
}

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
        : controller.saveUi(accentColor: value));
    if (!saved) onPreview?.call(_selected);
  }

  @override
  Widget build(BuildContext context) {
    final raw = _selected.toUpperCase();
    final selected = raw.length == 9 && raw.endsWith('FF')
        ? raw.substring(0, 7)
        : raw;
    var resolvedColor = '#3B73D9';
    if (background) {
      final settings = controller.uiSettings!;
      final theme = controller.cachedCandidatePanelPreview(
        colorScheme: settings.colorScheme,
        accentColor: settings.accentColor,
        cornerRadius: settings.cornerRadius,
        backgroundColor: settings.backgroundColor,
        systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
        fontSize: settings.fontSize,
      );
      final mobileColor = theme['mobile']?['keyboard']?['background'];
      final color =
          (controller.isMobile ? mobileColor : null) ??
          theme['panel']['background'] as Map<String, dynamic>;
      resolvedColor = _hex(
        Color.fromARGB(
          255,
          color['red'] as int,
          color['green'] as int,
          color['blue'] as int,
        ),
      );
    }
    final touch = context.platformVariant.touch;
    final size = touch ? 44.0 : 28.0;
    final presets = background ? themeBackgrounds : themeAccents;
    final current = background && selected.isEmpty ? resolvedColor : selected;
    final canSave = controller.canSaveTheme;
    Widget swatch(String hex, {bool custom = false}) {
      final isSelected =
          current.isNotEmpty &&
          (custom ? !presets.containsKey(current) : current == hex);
      final label = custom
          ? _chooseLabel
          : background
          ? '使用背景色 $hex'
          : AppStrings.useColor(hex);
      final swatchColor = parseAccentColor(hex);
      Widget trigger(VoidCallback? onPress) => FTooltip(
        tipBuilder: (_, _) => Text(label),
        child: Semantics(
          selected: isSelected,
          label: label,
          child: FTappable(
            focusedOutlineStyle: FFocusedOutlineStyleDelta.delta(
              borderRadius: BorderRadius.circular(8),
            ),
            onPress: onPress,
            child: SizedBox(
              width: size,
              height: size,
              child: Center(
                child: AnimatedContainer(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 150),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    boxShadow: isSelected
                        ? [
                            BoxShadow(
                              color: swatchColor.withValues(alpha: .65),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ]
                        : const [],
                  ),
                  child: ThemeColorSwatch(
                    value: hex,
                    size: touch ? 26 : 24,
                    child: custom || isSelected
                        ? Icon(
                            custom
                                ? AppIcons.colorPicker
                                : AppIcons.check,
                            size: 14,
                            color: swatchColor.computeLuminance() > .179
                                ? Colors.black
                                : Colors.white,
                          )
                        : null,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      if (!canSave) return trigger(null);
      if (!custom) return trigger(() => _save(hex));
      return ThemeColorPicker(
        initial: hex,
        title: _chooseLabel,
        builder: trigger,
        onApply: _save,
        onPreview: onPreview,
        onCancel: () => onPreview?.call(_selected),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: touch ? 8 : 0,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: touch ? 0 : 24),
          child: Row(
            spacing: 4,
            children: [
              Text(
                background ? '背景色' : AppStrings.accentColor,
                style: context.theme.typography.body.sm.copyWith(
                  color: context.theme.colors.foreground,
                  fontWeight: FontWeight.w400,
                ),
              ),
              if (background)
                FTooltip(
                  tipBuilder: (_, _) => const Text('恢复默认'),
                  child: FButton.icon(
                    variant: FButtonVariant.ghost,
                    size: touch ? FButtonSizeVariant.md : FButtonSizeVariant.xs,
                    semanticsLabel: '恢复默认',
                    onPress: canSave && selected.isNotEmpty
                        ? () => _save('')
                        : null,
                    child: Icon(
                      AppIcons.arrowBackUp,
                      size: touch ? 16 : 14,
                    ),
                  ),
                ),
            ],
          ),
        ),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            for (final hex in presets.keys) swatch(hex),
            swatch(
              background || current.isEmpty ? resolvedColor : current,
              custom: true,
            ),
          ],
        ),
      ],
    );
  }
}

class BackgroundPicker extends AccentPicker {
  const BackgroundPicker({
    super.key,
    required super.controller,
    super.onPreview,
    super.onChanged,
  }) : super(background: true);
}

class _ColorPopover extends StatefulWidget {
  const _ColorPopover({
    super.key,
    required this.initial,
    required this.title,
    required this.onApply,
    required this.onCancel,
    this.onPreview,
  });
  final String initial;
  final String title;
  final ValueChanged<String> onApply;
  final VoidCallback onCancel;
  final ValueChanged<String>? onPreview;
  @override
  State<_ColorPopover> createState() => _ColorPopoverState();
}

class _ColorPopoverState extends State<_ColorPopover> {
  late HSVColor _color = HSVColor.fromColor(parseAccentColor(widget.initial));
  late final _text = TextEditingController(text: _hex(_color.toColor()));
  bool _valid = true;
  void _update(HSVColor color) => setState(() {
    _color = color;
    _text.text = _hex(color.toColor());
    _valid = true;
    widget.onPreview?.call(_text.text);
  });
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(12),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          spacing: 8,
          children: [
            ThemeColorSwatch(value: _hex(_color.toColor()), size: 18),
            Expanded(
              child: Text(
                widget.title,
                style: context.theme.typography.body.sm,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (context, constraints) {
            const height = 100.0;
            void pick(Offset position) => _update(
              _color
                  .withSaturation(
                    (position.dx / constraints.maxWidth).clamp(0, 1),
                  )
                  .withValue((1 - position.dy / height).clamp(0, 1)),
            );
            return Semantics(
              label: widget.title,
              child: GestureDetector(
                onPanDown: (details) => pick(details.localPosition),
                onPanUpdate: (details) => pick(details.localPosition),
                child: SizedBox(
                  height: height,
                  width: double.infinity,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [
                                  Colors.white,
                                  HSVColor.fromAHSV(
                                    1,
                                    _color.hue,
                                    1,
                                    1,
                                  ).toColor(),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Colors.transparent, Colors.black],
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          left: (_color.saturation * constraints.maxWidth - 6)
                              .clamp(0, constraints.maxWidth - 12),
                          top: ((1 - _color.value) * height - 6).clamp(
                            0,
                            height - 12,
                          ),
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: Text('色相', style: context.theme.typography.body.sm),
        ),
        FSlider(
          control: FSliderControl.liftedContinuous(
            value: FSliderValue(max: _color.hue / 360),
            onChange: (value) => _update(_color.withHue(value.max * 360)),
          ),
          tooltipBuilder: (_, value) => Text('${(value * 360).round()}°'),
          semanticValueFormatterCallback: (value) =>
              '${(value * 360).round()}°',
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('不透明度', style: context.theme.typography.body.sm),
            Text('${(_color.alpha * 100).round()}%'),
          ],
        ),
        FSlider(
          control: FSliderControl.liftedContinuous(
            value: FSliderValue(max: _color.alpha),
            onChange: (value) => _update(_color.withAlpha(value.max)),
          ),
          tooltipBuilder: (_, value) => Text('${(value * 100).round()}%'),
          semanticValueFormatterCallback: (value) =>
              '不透明度 ${(value * 100).round()}%',
        ),
        const SizedBox(height: 8),
        FTextField(
          label: const Text('HEX'),
          size: FTextFieldSizeVariant.sm,
          control: FTextFieldControl.managed(
            controller: _text,
            onChange: (value) => setState(() {
              _valid = RegExp(
                r'^(transparent|#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8}))$',
              ).hasMatch(value.text);
              if (_valid) {
                if (value.text == 'transparent') {
                  _color = _color.withAlpha(0);
                } else {
                  final next = HSVColor.fromColor(parseAccentColor(value.text));
                  _color = value.text.length == 9
                      ? next
                      : next.withAlpha(_color.alpha);
                }
                widget.onPreview?.call(_hex(_color.toColor()));
              }
            }),
          ),
          maxLength: 11,
          onSubmit: (_) {
            if (_valid) widget.onApply(_hex(_color.toColor()));
          },
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8,
          children: [
            FButton(
              variant: FButtonVariant.outline,
              size: FButtonSizeVariant.sm,
              mainAxisSize: MainAxisSize.min,
              onPress: widget.onCancel,
              child: const Text(AppStrings.cancel),
            ),
            FButton(
              size: FButtonSizeVariant.sm,
              mainAxisSize: MainAxisSize.min,
              onPress: _valid
                  ? () => widget.onApply(_hex(_color.toColor()))
                  : null,
              child: const Text(AppStrings.apply),
            ),
          ],
        ),
      ],
    ),
  );
}
