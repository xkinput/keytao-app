import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart' show t9BundledScheme;
import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';
import '../input/scheme_card.dart' show SchemeLogoTile;
import 'setup_parts.dart';

/// Scheme category switch and selectable scheme cards for first-run setup.
class SetupSchemePicker extends StatefulWidget {
  const SetupSchemePicker({super.key, required this.controller});
  final AppController controller;

  @override
  State<SetupSchemePicker> createState() => _SetupSchemePickerState();
}

class _SetupSchemePickerState extends State<SetupSchemePicker> {
  @override
  void initState() {
    super.initState();
    _loadMetadata();
  }

  @override
  void didUpdateWidget(covariant SetupSchemePicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) _loadMetadata();
  }

  void _loadMetadata() {
    final c = widget.controller;
    if (c.schemeDownloadSizes.isEmpty) {
      unawaited(c.refreshSchemeDownloadSizes());
    }
    _fetchVisibleLogos();
  }

  void _fetchVisibleLogos() {
    final c = widget.controller;
    final keys = [
      ...schemes.keys,
      ...setupPinyinSchemes(isMobile: c.isMobile).keys,
    ];
    for (final key in keys) {
      if (key == t9BundledScheme.packageKey) continue;
      if (c.shouldFetchRemoteSchemeLogo(key)) {
        unawaited(c.ensureRemoteSchemeLogo(key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final compact = WidthClass.of(context) == WidthClass.compact;
    final editable = !c.setupBusy;
    final tab = c.setupSchemeTab;
    final entries = tab == SetupSchemeTab.jiandao
        ? schemes
        : setupPinyinSchemes(isMobile: c.isMobile);
    final selectedFamily = c.setupSelectedFamily;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: compact ? AppSpace.s12 : AppSpace.s16,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Segmented<SetupSchemeTab>(
            key: const ValueKey('setup-scheme-tabs'),
            label: '方案类型',
            full: compact,
            options: const {
              SetupSchemeTab.jiandao: '键道',
              SetupSchemeTab.pinyin: '拼音',
            },
            value: tab,
            onChanged: editable ? c.selectSetupSchemeTab : null,
          ),
        ),
        LayoutBuilder(
          builder: (context, box) {
            final gap = compact ? 10.0 : AppSpace.s12;
            final scale = MediaQuery.textScalerOf(context).scale(1);
            final minWidth = (compact ? 136.0 : 156.0) * scale;
            final maxCols = compact ? 2 : 3;
            final columns = math.min(
              maxCols,
              math.max(1, (box.maxWidth + gap) ~/ (minWidth + gap)),
            );
            final width = (box.maxWidth - (columns - 1) * gap) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final MapEntry(key: family, value: name) in entries.entries)
                  SizedBox(
                    // Keep the row sum inside the edge under floating-point rounding.
                    width: width - .01,
                    child: _Choice(
                      key: ValueKey('setup-scheme-$family'),
                      controller: c,
                      schemeKey: _assetKey(c, family),
                      name: name,
                      detail: _schemeSizeLabel(c, family),
                      selected: family == selectedFamily,
                      compact: compact,
                      onPress: editable
                          ? () => c.selectSetupScheme(family)
                          : null,
                    ),
                  ),
              ],
            );
          },
        ),
        if (tab == SetupSchemeTab.jiandao && selectedFamily == 'xmjd')
          SetupBox(
            children: [
              _segmentedRow(
                label: '具体文件',
                description: '两包词库内容相同，只差顶功开关',
                options: xmjdVariantLabels,
                value: c.setupSelectedScheme,
                onChanged: editable ? c.selectSetupXmjdVariant : null,
              ),
            ],
          ),
      ],
    );
  }

  String _assetKey(AppController c, String family) {
    if (family == 'xmjd' && xmjdVariantSchemes.containsKey(c.setupSelectedScheme)) {
      return c.setupSelectedScheme;
    }
    return family;
  }

  String _schemeSizeLabel(AppController c, String family) {
    if (family == t9BundledScheme.packageKey) return '内置';
    final assetKey = _assetKey(c, family);
    final bytes = c.schemeDownloadSizes[assetKey];
    if (bytes == null || bytes <= BigInt.zero) return '';
    return formatSetupDownloadSize(bytes);
  }

  Widget _segmentedRow({
    required String label,
    String? description,
    required Map<String, String> options,
    required String value,
    required ValueChanged<String>? onChanged,
  }) => LayoutBuilder(
    builder: (context, box) {
      final touch = AppDensity.of(context).isTouch;
      final beside =
          SettingTile.hasRoom(context, box.maxWidth, label, options.values) &&
          (description == null || !touch);
      final control = Segmented<String>(
        label: label,
        full: !beside,
        options: options,
        value: value,
        onChanged: onChanged,
      );
      return beside
          ? SetupRow(label: label, description: description, control: control)
          : SetupRow(label: label, description: description, below: control);
    },
  );
}

class _Choice extends StatelessWidget {
  const _Choice({
    super.key,
    required this.controller,
    required this.schemeKey,
    required this.name,
    required this.detail,
    required this.selected,
    required this.compact,
    required this.onPress,
  });
  final AppController controller;
  final String schemeKey;
  final String name;
  final String detail;
  final bool selected;
  final bool compact;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tileSize = compact ? 32.0 : 34.0;
    return PaletteScope(
      palette: selected ? palette.onTint : palette,
      child: Pressable(
        label: detail.isEmpty ? name : '$name，$detail',
        selected: selected,
        radius: AppRadius.md,
        onPress: onPress,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          final off = state == PressState.disabled && !selected;
          return Container(
            padding: EdgeInsets.symmetric(
              horizontal: AppSpace.s12,
              vertical: compact ? AppSpace.s8 : 10.0,
            ),
            decoration: AppDecoration(
              color: palette.surfaceFill,
              gradient: selected
                  ? palette.softFill
                  : state == PressState.hovered
                  ? (palette.hover, palette.hover)
                  : null,
              border: selected ? palette.accentUi : palette.line,
              highlight: palette.highlight,
              radius: AppRadius.md,
            ),
            child: Row(
              spacing: compact ? AppSpace.s8 : AppSpace.s12,
              children: [
                SchemeLogoTile(
                  controller: controller,
                  schemeKey: schemeKey,
                  name: name,
                  size: tileSize,
                ),
                Expanded(
                  child: DefaultTextStyle.merge(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          style: AppType.strong.copyWith(
                            color: off ? palette.unselected : palette.ink,
                          ),
                        ),
                        Text(
                          detail,
                          style: AppType.caption.merge(AppType.tabular).copyWith(
                            color: off
                                ? palette.unselected
                                : selected
                                ? palette.onAccentSoft
                                : palette.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
