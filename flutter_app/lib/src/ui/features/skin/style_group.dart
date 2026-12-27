import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../components/components.dart';
import 'color_picker.dart';
import 'editor/theme_view.dart' show jsonAt;
import 'reset_slider.dart';
import 'skin_previews.dart';
import 'skin_values.dart';
import 'system_font_picker.dart';

/// 调整输入主题: colours, radius and font of the input theme. The App itself
/// does not change with them.
class SkinStyleGroup extends StatefulWidget {
  const SkinStyleGroup({super.key, required this.values});
  final SkinValues values;

  @override
  State<SkinStyleGroup> createState() => _SkinStyleGroupState();
}

class _SkinStyleGroupState extends State<SkinStyleGroup> {
  String? _error;

  SkinValues get _values => widget.values;
  AppController get _controller => _values.controller;

  Future<void> _pickFont(Map<String, dynamic> font) async {
    final c = _controller, fonts = SystemFontCatalog.forController(c);
    final family = await showThemeFontPicker(
      context,
      controller: c,
      selected: font['family'] as String? ?? '',
    );
    if (!mounted) return;
    // The list knows the name to show now.
    setState(() => _error = null);
    if (family == null) return;
    try {
      // Each appearance has its own weight.
      final theme = await c.getThemeEditor();
      for (final (target, look) in const [
        ('light', 'resolvedLight'),
        ('dark', 'resolvedDark'),
      ]) {
        await c.updateThemeEditor(
          target: target,
          path: 'common.font',
          value: {
            'family': family,
            'weight': closestThemeFontWeight(
              jsonAt(theme, '$look.font.weight') as String? ?? 'regular',
              fonts.supportedWeights(family) ?? const [],
            ),
          },
        );
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller, canSave = c.canSaveTheme;
    final theme = skinTheme(context, _values);
    final font = theme['font'] as Map<String, dynamic>;
    final radius =
        _values.radius ??
        ((theme['panel'] as Map<String, dynamic>)['cornerRadius'] as num)
            .roundToDouble();
    final family = font['family'] as String? ?? '';
    final fontName =
        SystemFontCatalog.forController(c).families
            ?.where((font) => font.family == family)
            .firstOrNull
            ?.displayName ??
        (family.isEmpty ? '默认' : family);
    void preview(SkinValue value, String hex, String saved) =>
        hex == saved ? _values.revert(value) : _values.show(value, hex);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        if (_error case final error?)
          NoticeBanner(
            tone: Tone.error,
            title: '字体没有保存',
            description: error,
            onDismiss: () => setState(() => _error = null),
          ),
        SettingGroup(
          title: '调整输入主题',
          children: [
            AccentPicker(
              controller: c,
              onPreview: (hex) => hex.isEmpty
                  ? _values.revert(SkinValue.accent)
                  : preview(SkinValue.accent, hex, c.uiSettings!.accentColor),
              onChanged: (hex) =>
                  _values.save(SkinValue.accent, hex.isEmpty ? null : hex),
            ),
            BackgroundPicker(
              controller: c,
              onPreview: (hex) => preview(
                SkinValue.background,
                hex,
                c.uiSettings!.backgroundColor,
              ),
              onChanged: (hex) => _values.save(SkinValue.background, hex),
            ),
            ResetSlider(
              slider: AppSlider(
                label: '圆角',
                value: radius,
                min: 0,
                max: 28,
                onChanged: canSave
                    ? (value) => _values.show(SkinValue.radius, value)
                    : null,
                onChangeEnd: (value) => _values.save(SkinValue.radius, value),
              ),
              onReset: canSave && c.uiSettings!.cornerRadius != null
                  ? () => _values.save(SkinValue.radius, null)
                  : null,
            ),
            SettingTile.action(
              label: '字体',
              value: fontName,
              onPress: canSave ? () => _pickFont(font) : null,
            ),
          ],
        ),
      ],
    );
  }
}
