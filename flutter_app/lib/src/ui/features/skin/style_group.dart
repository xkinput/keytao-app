import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart' show UiColorSchemeDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;
import 'color_picker.dart';
import 'reset_slider.dart';
import 'skin_previews.dart';
import 'skin_values.dart';
import 'system_font_picker.dart';

/// 调整输入主题: colours, radius and font of the input theme. The App itself
/// does not change with them.
class SkinStyleGroup extends StatelessWidget {
  const SkinStyleGroup({super.key, required this.values});
  final SkinValues values;

  AppController get _controller => values.controller;

  Future<void> _pickFont(BuildContext context, Map<String, dynamic> font) async {
    final c = _controller;
    final inUse = <String>[
      if (c.themeAdjustments.fontFamily case final String used
          when used.isNotEmpty)
        used,
    ];
    for (final scheme in const [
      UiColorSchemeDto.light,
      UiColorSchemeDto.dark,
    ]) {
      final used =
          (skinTheme(context, values, scheme)['font']
                  as Map<String, dynamic>)['family']
              as String?;
      if (used != null && used.isNotEmpty && !inUse.contains(used)) {
        inUse.add(used);
      }
    }
    final family = await showThemeFontPicker(
      context,
      controller: c,
      selected: c.themeAdjustments.fontFamily ?? (font['family'] as String? ?? ''),
      inUseFamilies: inUse,
      onDeletedInUse: (deletedFamily) async {
        final current = c.themeAdjustments.fontFamily;
        if (current != null && fontFamilyMatches(current, deletedFamily)) {
          await c.setThemeAdjustment('fontFamily', null);
        }
      },
    );
    if (!context.mounted || family == null) return;
    await c.setThemeAdjustment('fontFamily', family.isEmpty ? null : family);
  }

  @override
  Widget build(BuildContext context) => SliceListenableBuilder(
    listenable: Listenable.merge([_controller.skinPageListenable, values]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final c = _controller, canSave = c.canSaveTheme;
    final adj = c.themeAdjustments;
    final theme = skinTheme(context, values);
    final font = theme['font'] as Map<String, dynamic>;
    final radius =
        values.radius ??
        ((theme['panel'] as Map<String, dynamic>)['cornerRadius'] as num)
            .roundToDouble();
    final family = adj.fontFamily ?? (font['family'] as String? ?? '');
    final effectiveFamily = font['effectiveFamily'] as String?;
    final weightFamily =
        adj.fontFamily ??
        ((effectiveFamily != null && effectiveFamily.isNotEmpty)
            ? effectiveFamily
            : family);
    final rawWeight =
        values.fontWeightOverride ?? (font['weight'] as String? ?? 'regular');
    final fontCatalog = SystemFontCatalog.forController(c);
    if (weightFamily.isNotEmpty && fontCatalog.families == null) {
      unawaited(
        fontCatalog.list().then<void>((_) {}, onError: (Object _) {}),
      );
    }
    void preview(SkinValue value, String hex, String saved) =>
        hex == saved ? values.revert(value) : values.show(value, hex);
    return SettingGroup(
      title: '调整输入主题',
      children: [
        AccentPicker(
          controller: c,
          selected: values.accentOverride,
          hasOverride: values.hasAccentOverride,
          onPreview: (hex) => hex.isEmpty
              ? values.revert(SkinValue.accent)
              : preview(SkinValue.accent, hex, values.accent),
          onChanged: (hex) =>
              values.save(SkinValue.accent, hex.isEmpty ? null : hex),
        ),
        BackgroundPicker(
          controller: c,
          selected: values.backgroundOverride,
          hasOverride: values.hasBackgroundOverride,
          onPreview: (hex) => preview(
            SkinValue.background,
            hex,
            values.background,
          ),
          onChanged: (hex) =>
              values.save(SkinValue.background, hex.isEmpty ? null : hex),
        ),
        ResetSlider(
          slider: AppSlider(
            label: '圆角',
            value: radius,
            min: 0,
            max: 28,
            onChanged: canSave
                ? (value) => values.show(SkinValue.radius, value)
                : null,
            onChangeEnd: (value) => values.save(SkinValue.radius, value),
          ),
          onReset: canSave && values.hasRadiusOverride
              ? () => values.save(SkinValue.radius, null)
              : null,
        ),
        ListenableBuilder(
          listenable: fontCatalog,
          builder: (context, _) {
            final fontName =
                fontCatalog.families
                    ?.where(
                      (item) =>
                          item.family.toLowerCase() == family.toLowerCase(),
                    )
                    .firstOrNull
                    ?.displayName ??
                (family.isEmpty ? '默认' : family);
            return SettingTile.action(
              label: '字体',
              value: fontName,
              onPress: canSave ? () => _pickFont(context, font) : null,
            );
          },
        ),
        ListenableBuilder(
          listenable: fontCatalog,
          builder: (context, _) {
            final supported = fontCatalog.supportedWeights(weightFamily);
            final shownWeight =
                supported != null && supported.isNotEmpty
                    ? closestThemeFontWeight(rawWeight, supported)
                    : rawWeight;
            return SearchMark(
              label: '字重',
              radius: AppRadius.md,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: AppDensity.of(context).row,
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpace.s16,
                    AppSpace.s4,
                    AppSpace.s8,
                    AppSpace.s4,
                  ),
                  child: Row(
                    spacing: AppSpace.s8,
                    children: [
                      Expanded(
                        child: Text(
                          '字重',
                          style: AppDensity.of(context).labelStyle,
                        ),
                      ),
                      ThemeFontWeightSelect(
                        catalog: fontCatalog,
                        family: weightFamily,
                        value: shownWeight,
                        onChanged: canSave
                            ? (value) =>
                                  values.save(SkinValue.fontWeight, value)
                            : null,
                      ),
                      AppIconButton(
                        AppIcons.arrowBackUp,
                        label: '字重：恢复默认',
                        onPress: canSave && values.hasFontWeightOverride
                            ? () => values.save(SkinValue.fontWeight, null)
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
