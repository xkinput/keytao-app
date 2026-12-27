import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../settings/setting_fields.dart' show SegmentedTile;

/// The scheme that the first launch installs, where it comes from and its
/// version.
class SetupSchemePicker extends StatelessWidget {
  const SetupSchemePicker({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final editable = !c.busyOutsideDeployment;
    final sources = c.sourceVersions;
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
                      detail: family == c.schemeFamily
                          ? c.releaseVersion ?? (file.isEmpty ? '—' : file)
                          : family == 'keytao'
                          ? sources[c.source] ?? c.latestRelease?.version ?? '—'
                          : schemeAssets[family]!,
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
        SettingGroup(
          children: [
            if (c.schemeFamily == 'xmjd')
              SegmentedTile<String>(
                label: '具体文件',
                description: '两包词库内容相同，只差顶功开关',
                options: xmjdVariantSchemes,
                value: c.scheme,
                onChanged: editable ? c.selectScheme : null,
              ),
            // Gitee is the usual source: it alone leaves nothing to choose.
            if (c.scheme == 'keytao' &&
                (sources.length > 1 || sources.containsKey('github')))
              SegmentedTile<String>(
                label: '下载来源',
                options: {
                  for (final MapEntry(key: id, value: version)
                      in sources.entries)
                    id: '${downloadSources[id]} $version',
                },
                value: c.source,
                onChanged: c.selectSource,
              ),
            _version(context, file),
          ],
        ),
        if (c.releaseError case final error?)
          SelectionArea(
            child: NoticeBanner(tone: Tone.error, title: error),
          ),
      ],
    );
  }

  Widget _version(BuildContext context, String file) {
    final c = controller;
    final notes = c.changelogBody;
    return SettingTile(
      label: '最新版本',
      description: file.isEmpty ? null : file,
      control: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s4,
        children: [
          Flexible(
            child: Text(
              c.releaseVersion ?? c.latestRelease?.version ?? '—',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.body
                  .merge(AppType.tabular)
                  .copyWith(color: AppPalette.of(context).muted),
            ),
          ),
          AppIconButton(
            AppIcons.refresh,
            label: AppStrings.checkUpdate,
            busy: c.releaseLoading,
            onPress: c.releaseLoading ? null : c.refreshRelease,
          ),
          if (notes != null)
            AppButton(
              AppStrings.changelog,
              onPress: () => showAppDialog<void>(
                context,
                large: true,
                builder: (context) => DialogPane(
                  title: c.changelogTitle!,
                  actions: [
                    AppButton(
                      AppStrings.close,
                      onPress: () => Navigator.pop(context),
                    ),
                  ],
                  child: SelectionArea(child: Text(notes)),
                ),
              ),
            ),
        ],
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
                    style: AppType.caption
                        .merge(AppType.tabular)
                        .copyWith(
                          color: off ? palette.unselected : palette.muted,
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
