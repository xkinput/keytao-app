import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'setup_parts.dart';

/// The scheme that the first launch installs and its version.
class SetupSchemePicker extends StatelessWidget {
  const SetupSchemePicker({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final editable = !c.busyOutsideDeployment;
    // Empty until the release is known.
    final file = c.selectedSchemeAsset;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            final least = MediaQuery.textScalerOf(context).scale(112);
            final columns = math.max(
              1,
              (box.maxWidth + AppSpace.s8) ~/ (least + AppSpace.s8),
            );
            final width =
                (box.maxWidth - (columns - 1) * AppSpace.s8) / columns;
            return Wrap(
              spacing: AppSpace.s8,
              runSpacing: AppSpace.s8,
              children: [
                for (final MapEntry(key: family, value: name)
                    in schemes.entries)
                  SizedBox(
                    // The sum must not pass the edge by a rounding error.
                    width: width - .01,
                    child: _Choice(
                      name: name,
                      detail: _schemeDetail(c, family, file),
                      selected: family == c.schemeFamily,
                      onPress: editable
                          ? () => c.selectSchemeFamily(family)
                          : null,
                    ),
                  ),
              ],
            );
          },
        ),
        SetupBox(
          children: [
            if (c.schemeFamily == 'xmjd')
              _segmentedRow(
                label: '具体文件',
                description: '两包词库内容相同，只差顶功开关',
                options: xmjdVariantSchemes,
                value: c.scheme,
                onChanged: editable ? c.selectScheme : null,
              ),
            _version(context, file, editable: editable),
          ],
        ),
        if (c.releaseError case final error?)
          SelectionArea(
            child: NoticeBanner(
              tone: Tone.error,
              title: error,
              actions: [
                AppButton(
                  '重试',
                  icon: AppIcons.refresh,
                  onPress: c.releaseLoading ? null : c.refreshRelease,
                ),
              ],
            ),
          ),
      ],
    );
  }

  String _schemeDetail(AppController c, String family, String file) {
    final latest = c.latestSchemeVersionFor(family);
    if (family == c.schemeFamily) {
      return c.releaseVersion ?? latest ?? (file.isEmpty ? '—' : file);
    }
    return latest ??
        (family == 'keytao'
            ? c.latestRelease?.version ?? '—'
            : schemeAssets[family]!);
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

  Widget _version(
    BuildContext context,
    String file, {
    required bool editable,
  }) {
    final c = controller;
    final notes = c.changelogBody;
    final versionText =
        c.releaseVersion ??
        c.latestSchemeVersionFor(c.schemeFamily) ??
        c.latestRelease?.version ??
        '—';
    final versionStyle = AppType.body
        .merge(AppType.tabular)
        .copyWith(color: AppPalette.of(context).muted);
    final refresh = AppIconButton(
      AppIcons.refresh,
      label: AppStrings.checkUpdate,
      busy: c.releaseLoading,
      onPress: !editable || c.releaseLoading ? null : c.refreshRelease,
    );
    final changelog = notes == null
        ? null
        : AppButton(
            AppStrings.changelog,
            onPress: !editable
                ? null
                : () => _showChangelog(context, c, versionText, notes),
          );
    return LayoutBuilder(
      builder: (context, box) {
        final density = AppDensity.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        final room = box.maxWidth - 2 * AppSpace.s12;
        final labelWidth = scaler.scale(density.labelStyle.fontSize! * 4);
        final versionWidth = scaler.scale(14) * versionText.length * .65;
        final changelogWidth = changelog == null
            ? 0.0
            : AppSpace.s8 +
                  scaler.scale(14) * AppStrings.changelog.length +
                  (density.isTouch ? 32 : 24);
        final controlWidth =
            versionWidth + AppSpace.s8 + density.control + changelogWidth;
        final fits =
            controlWidth <= room * .7 &&
            controlWidth + AppSpace.s12 + labelWidth <= room;
        if (fits) {
          return SetupRow(
            label: '最新版本',
            description: file.isEmpty ? null : file,
            control: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s8,
              children: [
                Flexible(
                  child: Text(
                    versionText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: versionStyle,
                  ),
                ),
                refresh,
                ?changelog,
              ],
            ),
          );
        }
        return SetupRow(
          label: '最新版本',
          description: file.isEmpty ? null : file,
          below: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s4,
            children: [
              Text(versionText, style: versionStyle),
              refresh,
              ?changelog,
            ],
          ),
        );
      },
    );
  }

  void _showChangelog(
    BuildContext context,
    AppController c,
    String version,
    String notes,
  ) {
    final name = schemes[c.schemeFamily] ?? c.schemeFamily;
    final lines = [
      for (final raw in notes.split('\n'))
        if (raw.trim().isNotEmpty)
          raw.trim().replaceFirst(RegExp(r'^[-*•]\s+'), ''),
    ];
    showAppDialog<void>(
      context,
      builder: (context) => DialogPane(
        title: '$name $version',
        actions: [
          AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
        ],
        child: SelectionArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [for (final line in lines) Text(line)],
          ),
        ),
      ),
    );
  }
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.name,
    required this.detail,
    required this.selected,
    required this.onPress,
  });
  final String name, detail;
  final bool selected;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return PaletteScope(
      palette: selected ? palette.onTint : palette,
      child: Pressable(
        label: '$name，$detail',
        selected: selected,
        radius: AppRadius.md,
        onPress: onPress,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          final off = state == PressState.disabled && !selected;
          return Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpace.s12,
              vertical: AppSpace.s8,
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
            child: DefaultTextStyle.merge(
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              child: Column(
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
                    style: AppType.caption.copyWith(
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
          );
        },
      ),
    );
  }
}
