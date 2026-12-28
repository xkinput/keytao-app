import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart' show UiColorSchemeDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;
import 'color_picker.dart';
import 'editor/theme_view.dart' show hasThemeWeightOverride, jsonAt;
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
  Map<String, bool>? _changedControls;
  bool _hasWeightOverride = false;
  int _snapshotGeneration = 0;
  late int _skinRevision = _controller.skinRevision;
  late int _libraryRevision = _controller.themeLibraryRevision;
  late String? _activeThemeId = _controller.activeThemeId;

  SkinValues get _values => widget.values;
  AppController get _controller => _values.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
    unawaited(_refreshWeightOverride());
  }

  @override
  void didUpdateWidget(SkinStyleGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.values.controller != _controller) {
      oldWidget.values.controller.removeListener(_onControllerChanged);
      _controller.addListener(_onControllerChanged);
      _skinRevision = _controller.skinRevision;
      _libraryRevision = _controller.themeLibraryRevision;
      _activeThemeId = _controller.activeThemeId;
      unawaited(_refreshWeightOverride());
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    final c = _controller;
    if (c.skinRevision == _skinRevision &&
        c.themeLibraryRevision == _libraryRevision &&
        c.activeThemeId == _activeThemeId) {
      return;
    }
    _skinRevision = c.skinRevision;
    _libraryRevision = c.themeLibraryRevision;
    _activeThemeId = c.activeThemeId;
    unawaited(_refreshWeightOverride());
  }

  Future<void> _refreshWeightOverride() async {
    final generation = ++_snapshotGeneration;
    try {
      final snapshot = await _controller.getThemeEditor();
      if (!mounted || generation != _snapshotGeneration) return;
      final rawChanged = snapshot['changedControls'];
      final parsedChanged = rawChanged is Map
          ? {
              for (final entry in rawChanged.entries)
                '${entry.key}': entry.value == true,
            }
          : null;
      final has = parsedChanged?['fontWeight'] ?? hasThemeWeightOverride(snapshot);
      if (has != _hasWeightOverride || !_mapsEqual(parsedChanged, _changedControls)) {
        setState(() {
          _changedControls = parsedChanged;
          _hasWeightOverride = has;
        });
      }
    } catch (_) {}
  }

  static bool _mapsEqual(Map<String, bool>? a, Map<String, bool>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<void> _applyFont(String family) async {
    final c = _controller, fonts = SystemFontCatalog.forController(c);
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
  }

  Future<void> _clearDeletedFont(String deletedFamily) async {
    final c = _controller;
    final theme = await c.getThemeEditor();
    for (final (target, look) in const [
      ('light', 'resolvedLight'),
      ('dark', 'resolvedDark'),
    ]) {
      final current = jsonAt(theme, '$look.font.family') as String? ?? '';
      if (!fontFamilyMatches(current, deletedFamily)) continue;
      await c.updateThemeEditor(
        target: target,
        path: 'common.font',
        value: {
          'family': '',
          'weight': jsonAt(theme, '$look.font.weight') as String? ?? 'regular',
        },
      );
    }
  }

  Future<void> _pickFont(Map<String, dynamic> font) async {
    final c = _controller;
    final inUse = <String>[];
    for (final scheme in const [
      UiColorSchemeDto.light,
      UiColorSchemeDto.dark,
    ]) {
      final used =
          (skinTheme(context, _values, scheme)['font']
                  as Map<String, dynamic>)['family']
              as String?;
      if (used != null && used.isNotEmpty) inUse.add(used);
    }
    final family = await showThemeFontPicker(
      context,
      controller: c,
      selected: font['family'] as String? ?? '',
      inUseFamilies: inUse,
      onDeletedInUse: (deletedFamily) async {
        try {
          await _clearDeletedFont(deletedFamily);
        } catch (failure) {
          if (mounted) setState(() => _error = errorText(failure));
        }
      },
    );
    if (!mounted) return;
    // The list knows the name to show now.
    setState(() => _error = null);
    if (family == null) return;
    try {
      await _applyFont(family);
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
    final effectiveFamily = font['effectiveFamily'] as String?;
    final weightFamily =
        (effectiveFamily != null && effectiveFamily.isNotEmpty)
        ? effectiveFamily
        : family;
    final weight = _values.fontWeight ?? (font['weight'] as String? ?? 'regular');
    final changed = _changedControls ?? c.changedThemeControls;
    final hasAccentOverride =
        changed?['accent'] ?? c.uiSettings!.accentColorOverride != null;
    final hasBackgroundOverride =
        changed?['background'] ?? c.uiSettings!.backgroundColor.isNotEmpty;
    final hasCornerRadiusOverride =
        changed?['cornerRadius'] ?? c.uiSettings!.cornerRadius != null;
    final hasWeightOverride =
        _values.fontWeight != null ||
        (changed?['fontWeight'] ?? _hasWeightOverride);
    final fontCatalog = SystemFontCatalog.forController(c);
    if (weightFamily.isNotEmpty && fontCatalog.families == null) {
      unawaited(
        fontCatalog.list().then<void>((_) {}, onError: (Object _) {}),
      );
    }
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
              hasOverride: hasAccentOverride,
              onPreview: (hex) => hex.isEmpty
                  ? _values.revert(SkinValue.accent)
                  : preview(SkinValue.accent, hex, c.uiSettings!.accentColor),
              onChanged: (hex) =>
                  _values.save(SkinValue.accent, hex.isEmpty ? null : hex),
            ),
            BackgroundPicker(
              controller: c,
              hasOverride: hasBackgroundOverride,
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
              onReset: canSave && hasCornerRadiusOverride
                  ? () => _values.save(SkinValue.radius, null)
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
                  onPress: canSave ? () => _pickFont(font) : null,
                );
              },
            ),
            ListenableBuilder(
              listenable: fontCatalog,
              builder: (context, _) => SearchMark(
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
                          value: weight,
                          onChanged: canSave
                              ? (value) =>
                                    _values.save(SkinValue.fontWeight, value)
                              : null,
                        ),
                        AppIconButton(
                          AppIcons.arrowBackUp,
                          label: '字重：恢复默认',
                          onPress: canSave && hasWeightOverride
                              ? () => _values.save(SkinValue.fontWeight, null)
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
