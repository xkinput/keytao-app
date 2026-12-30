import 'package:material_ui/material_ui.dart';

import '../../../app_icons.dart';
import '../../../components/components.dart';
import '../../search/search_match.dart'
    show highlightedText, matchedThemeFieldChoices;
import '../color_picker.dart';
import '../color_popover.dart';
import '../system_font_picker.dart';
import 'field_blocks.dart';
import 'theme_draft.dart';
import 'theme_fields.dart';

/// One setting of the theme with its control.
class ThemeFieldTile extends StatelessWidget {
  const ThemeFieldTile({
    super.key,
    required this.draft,
    required this.field,
    this.category,
    this.query = '',
  });
  final ThemeDraft draft;
  final ThemeField field;
  final ThemeCategory? category;
  final String query;

  bool get _supported => draft.supports(field.at);
  bool get _on => draft.enabled && _supported;
  String? get _choiceHit => category == null || query.isEmpty
      ? null
      : matchedThemeFieldChoices(category!, field, query);

  @override
  Widget build(BuildContext context) => switch (field.kind) {
    FieldKind.color => _ColorCell(draft: draft, field: field, query: query),
    FieldKind.opacity || FieldKind.number => _number(context),
    FieldKind.choice => _choice(),
    FieldKind.toggle => _row(
      AppSwitch(
        label: field.label,
        value: draft.value(field.path) == true,
        onChanged: _on ? (value) => draft.set({field.path: value}) : null,
      ),
    ),
    FieldKind.text => _row(
      _TextCell(
        // A new field for each place, so that its text is the right one.
        key: ValueKey((draft.id, draft.target, field.path)),
        draft: draft,
        field: field,
      ),
    ),
    FieldKind.font => _row(_FontButton(draft: draft, field: field)),
    FieldKind.weight => _row(_weights()),
    FieldKind.image => ImageBlock(
      draft: draft,
      field: field,
      query: query,
      choiceHit: _choiceHit,
    ),
    FieldKind.gradient => GradientBlock(
      draft: draft,
      field: field,
      query: query,
      choiceHit: _choiceHit,
    ),
    FieldKind.padding => PaddingBlock(draft: draft, field: field, query: query),
    FieldKind.tempo => _tempo(),
  };

  Widget _row(Widget control) => Builder(
    builder: (context) {
      final palette = AppPalette.of(context), density = AppDensity.of(context);
      final hasReset =
          draft.supports(field.at) && draft.overrides(field.paths);
      final labelStyle = density.labelStyle.copyWith(
        color: _supported ? palette.ink : palette.unselected,
      );
      final choiceHit = _choiceHit;
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: density.row),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
          child: LayoutBuilder(
            builder: (context, box) => Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      highlightedText(
                        field.label,
                        query,
                        style: labelStyle,
                        highlightColor: palette.accentText,
                      ),
                      if (choiceHit != null)
                        highlightedText(
                          choiceHit,
                          query,
                          style: AppType.caption.copyWith(color: palette.muted),
                          highlightColor: palette.accentText,
                        ),
                      if (!_supported) const UnsupportedNote(),
                    ],
                  ),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: box.maxWidth * .7),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s8,
                    children: [
                      if (hasReset) FieldReset(draft: draft, field: field),
                      Flexible(child: control),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  Widget _number(BuildContext context) {
    final palette = AppPalette.of(context), density = AppDensity.of(context);
    final opacity = field.kind == FieldKind.opacity;
    final factor = field.unit == '%' || opacity ? 100.0 : 1.0;
    final color = opacity ? draft.color(field.path) : '';
    Map<String, Object?> edit(double shown) => {
      field.path: opacity
          ? themeColorWithOpacity(color, shown / factor)
          : shown / factor,
    };
    final slider = AppSlider(
      label: field.label,
      labelWidget: query.isEmpty
          ? null
          : highlightedText(
              field.label,
              query,
              style: density.labelStyle.copyWith(
                color: _on ? palette.ink : palette.unselected,
              ),
              highlightColor: palette.accentText,
            ),
      value:
          factor *
          (opacity
              ? parseAccentColor(color).a
              : draft.number(field.path, field.fallback)),
      min: field.min,
      max: opacity ? 100 : field.max,
      step: field.step,
      format: (value) => field.zeroIsOff && value <= 0
          ? '关闭'
          : '${value.toStringAsFixed(field.step < 1 && value % 1 != 0 ? 1 : 0)}'
                '${opacity ? '%' : field.unit}',
      onChanged: _on ? (value) => draft.show(edit(value)) : null,
      onChangeEnd: (value) => draft.set(edit(value)),
    );
    final hasReset = draft.supports(field.at) && draft.overrides(field.paths);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpace.s16,
        vertical: AppSpace.s4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (opacity)
            // The alpha belongs to the colour next to it.
            slider
          else if (AppDensity.of(context).isTouch)
            Row(
              spacing: AppSpace.s4,
              children: [
                Expanded(child: slider),
                if (hasReset) FieldReset(draft: draft, field: field),
              ],
            )
          else
            Stack(
              children: [
                slider,
                // In front of the number, which is 48 wide at most.
                Positioned(
                  top: 0,
                  right: MediaQuery.textScalerOf(context).scale(AppSpace.s48),
                  child: FieldReset(draft: draft, field: field),
                ),
              ],
            ),
          if (!_supported) const UnsupportedNote(),
        ],
      ),
    );
  }

  Widget _choice() {
    final options = field.options;
    final value =
        draft.value(field.path) as String? ?? options.keys.firstOrNull;
    final onChanged = _on
        ? (String value) => draft.set({field.path: value})
        : null;
    if (options.length <= 3) return _options(options, value, onChanged);
    return _row(
      AppSelect(
        label: field.label,
        options: options,
        value: value,
        onChanged: onChanged,
      ),
    );
  }

  /// Next to the label, or below it where they would get too small as soon as
  /// 恢复默认 shows.
  Widget _options(
    Map<String, String> options,
    String? value,
    ValueChanged<String>? onChanged,
  ) {
    Widget segments({bool full = false}) => Segmented(
      label: field.label,
      full: full,
      options: options,
      value: value,
      onChanged: onChanged,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final reset = draft.overrides(field.paths)
            ? AppDensity.of(context).control + AppSpace.s4
            : 0.0;
        return SettingTile.hasRoom(
              context,
              box.maxWidth,
              field.label,
              options.values,
              beside: reset,
            )
            ? _row(segments())
            : FieldBlock(
                draft: draft,
                field: field,
                query: query,
                choiceHit: _choiceHit,
                child: segments(full: true),
              );
      },
    );
  }

  /// The weights that the font does not have are off.
  Widget _weights() => ThemeFontWeightSelect(
    label: field.label,
    catalog: SystemFontCatalog.forController(draft.controller),
    family: draft.look['font']['effectiveFamily'] as String? ?? '',
    value: draft.value(field.path) as String?,
    onChanged: _on ? (value) => draft.set({field.path: value}) : null,
  );

  Widget _tempo() {
    final usual = tempos['默认']!;
    final now = [
      for (final (index, path) in tempoPaths.indexed)
        draft.number(path, usual[index]),
    ];
    return _options(
      {for (final name in tempos.keys) name: name},
      tempos.entries
          .where(
            (tempo) => tempo.value.indexed.every((it) => now[it.$1] == it.$2),
          )
          .firstOrNull
          ?.key,
      _on
          ? (name) => draft.set(Map.fromIterables(tempoPaths, tempos[name]!))
          : null,
    );
  }
}

const unsupportedText = '本平台不支持';

class UnsupportedNote extends StatelessWidget {
  const UnsupportedNote({super.key});

  @override
  Widget build(BuildContext context) => Text(
    unsupportedText,
    style: AppType.caption.copyWith(color: AppPalette.of(context).muted),
  );
}

/// 恢复默认, for a value that the theme sets itself.
class FieldReset extends StatelessWidget {
  const FieldReset({super.key, required this.draft, required this.field});
  final ThemeDraft draft;
  final ThemeField field;

  @override
  Widget build(BuildContext context) {
    if (!draft.supports(field.at) || !draft.overrides(field.paths)) {
      return const SizedBox.shrink();
    }
    return AppIconButton(
      AppIcons.arrowBackUp,
      label: '${field.label}：恢复默认',
      small: true,
      onPress: draft.enabled
          ? () => draft.set({for (final path in field.paths) path: null})
          : null,
    );
  }
}

/// Opens the colour picker next to [context] and shows what it says.
Future<void> editThemeColor(
  BuildContext context,
  ThemeDraft draft, {
  required String title,
  required String value,
  required Map<String, Object?> Function(String hex) edit,
  VoidCallback? onReset,
}) async {
  var didReset = false;
  final hex = await pickThemeColor(
    context,
    title: title,
    value: value,
    onPreview: (hex) => draft.show(edit(hex)),
    onReset: onReset == null
        ? null
        : () {
            didReset = true;
            onReset();
          },
  );
  if (didReset) return;
  hex == null ? draft.cancel() : draft.set(edit(hex));
}

class _ColorCell extends StatefulWidget {
  const _ColorCell({
    required this.draft,
    required this.field,
    this.query = '',
  });
  final ThemeDraft draft;
  final ThemeField field;
  final String query;

  @override
  State<_ColorCell> createState() => _ColorCellState();
}

class _ColorCellState extends State<_ColorCell> {
  late String _value = widget.draft.color(widget.field.path);

  @override
  void initState() {
    super.initState();
    widget.draft.previewListenable.addListener(_onPreviewChanged);
  }

  @override
  void didUpdateWidget(covariant _ColorCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.draft != widget.draft) {
      oldWidget.draft.previewListenable.removeListener(_onPreviewChanged);
      widget.draft.previewListenable.addListener(_onPreviewChanged);
    }
    _value = widget.draft.color(widget.field.path);
  }

  @override
  void dispose() {
    widget.draft.previewListenable.removeListener(_onPreviewChanged);
    super.dispose();
  }

  void _onPreviewChanged() {
    if (!mounted || widget.draft.view == null) return;
    final next = widget.draft.color(widget.field.path);
    if (next != _value) {
      setState(() => _value = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final draft = widget.draft, field = widget.field, query = widget.query;
    final palette = AppPalette.of(context), density = AppDensity.of(context);
    final supported = draft.supports(field.at);
    final hasReset = supported && draft.overrides(field.paths);
    final value = _value;
    final text = value.isEmpty
        ? '默认'
        : value.endsWith('FF')
        ? value.substring(0, 7)
        : value;
    return Padding(
      padding: EdgeInsets.only(
        left: AppSpace.s8,
        right: hasReset && density.isTouch ? AppSpace.s4 : AppSpace.s8,
      ),
      child: Row(
        children: [
          Expanded(
            child: Builder(
              builder: (buttonContext) => Pressable(
                label: '${field.label}，${supported ? text : unsupportedText}',
                onPress: draft.enabled && supported
                    ? () => editThemeColor(
                        buttonContext,
                        draft,
                        title: field.label,
                        value: value,
                        edit: (hex) => {field.path: hex},
                        onReset: hasReset
                            ? () => draft.set({
                                for (final path in field.paths) path: null,
                              })
                            : null,
                      )
                    : null,
                builder: (context, state) => Container(
                  constraints: BoxConstraints(minHeight: density.row),
                  padding: EdgeInsets.only(
                    left: AppSpace.s8,
                    right: hasReset && density.isTouch ? 0 : AppSpace.s8,
                  ),
                  decoration: BoxDecoration(
                    color: state == PressState.hovered ? palette.hover : null,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Row(
                    spacing: AppSpace.s8,
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            highlightedText(
                              field.label,
                              query,
                              style: density.labelStyle.copyWith(
                                color: state == PressState.disabled
                                    ? palette.unselected
                                    : palette.ink,
                              ),
                              highlightColor: palette.accentText,
                            ),
                            if (!supported) const UnsupportedNote(),
                          ],
                        ),
                      ),
                      if (supported &&
                          WidthClass.of(context) >= WidthClass.large)
                        Text(
                          text,
                          style: AppType.caption
                              .merge(AppType.tabular)
                              .copyWith(color: palette.muted),
                        ),
                      Opacity(
                        opacity: supported ? 1 : .4,
                        child: ThemeColorSwatch(value: value),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          FieldReset(draft: draft, field: field),
        ],
      ),
    );
  }
}

class _TextCell extends StatefulWidget {
  const _TextCell({super.key, required this.draft, required this.field});
  final ThemeDraft draft;
  final ThemeField field;

  @override
  State<_TextCell> createState() => _TextCellState();
}

class _TextCellState extends State<_TextCell> {
  late final _text = TextEditingController(text: _value);
  String get _value => widget.draft.value(widget.field.path) as String? ?? '';

  @override
  void didUpdateWidget(_TextCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Changed by something else than typing, such as 恢复默认.
    if (_value != _text.text) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _value != _text.text) _text.text = _value;
      });
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 96,
    child: AppTextField(
      label: widget.field.label,
      hideLabel: true,
      controller: _text,
      enabled: widget.draft.enabled && widget.draft.supports(widget.field.path),
      onChanged: (text) {
        if (text != _value) widget.draft.set({widget.field.path: text});
      },
    ),
  );
}

/// 字体族 opens the list of fonts. A weight that the new font lacks changes
/// with it.
class _FontButton extends StatefulWidget {
  const _FontButton({required this.draft, required this.field});
  final ThemeDraft draft;
  final ThemeField field;

  @override
  State<_FontButton> createState() => _FontButtonState();
}

class _FontButtonState extends State<_FontButton> {
  Future<void> _pick() async {
    final draft = widget.draft, path = widget.field.path;
    final fonts = SystemFontCatalog.forController(draft.controller);
    final family = await showThemeFontPicker(
      context,
      controller: draft.controller,
      selected: draft.value(path) as String? ?? '',
      inUseFamilies: draft.fontFamiliesInUse(),
      onDeletedInUse: (deletedFamily) async {
        draft.clearDeletedFont(deletedFamily);
      },
    );
    // The list knows the name to show now.
    if (mounted) setState(() {});
    if (family == null) return;
    draft.set({path: family});
    const weights = 'common.font.weight';
    final weight = draft.value(weights) as String;
    final has = fonts.supportedWeights(
      draft.look['font']['effectiveFamily'] as String? ?? '',
    );
    if (has != null) draft.set({weights: closestThemeFontWeight(weight, has)});
  }

  @override
  Widget build(BuildContext context) {
    final draft = widget.draft, path = widget.field.path;
    final family = draft.value(path) as String? ?? '';
    final name = SystemFontCatalog.forController(draft.controller).families
        ?.where((font) => font.family.toLowerCase() == family.toLowerCase())
        .firstOrNull
        ?.displayName;
    return AppButton(
      family.isEmpty ? '默认' : name ?? family,
      iconEnd: AppIcons.chevronDown,
      onPress: draft.enabled && draft.supports(path) ? _pick : null,
    );
  }
}
