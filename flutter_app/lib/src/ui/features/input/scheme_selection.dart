import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'changelog.dart';

/// The 键道 schemes to choose from, for the first start.
class SchemeSelection extends StatelessWidget {
  const SchemeSelection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final locked = _locked(c);
    return LayoutBuilder(
      builder: (context, box) {
        final scale = MediaQuery.textScalerOf(context).scale(1);
        final columns = box.maxWidth >= 560 * scale ? 4 : 2;
        const gap = AppSpace.s8;
        // Rounded down: the row must not wrap for a fraction of a pixel.
        final width = ((box.maxWidth - (columns - 1) * gap) / columns)
            .floorToDouble();
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final MapEntry(:key, value: name) in schemes.entries)
              SizedBox(
                width: width,
                child: _Pick(
                  name: name,
                  caption: c.schemeFamily == key
                      ? c.releaseVersion ?? c.selectedSchemeAsset
                      : schemeAssets[key]!,
                  selected: c.schemeFamily == key,
                  onPress: locked ? null : () => c.selectSchemeFamily(key),
                ),
              ),
          ],
        );
      },
    );
  }
}

bool _locked(AppController c) =>
    c.busyOutsideDeployment || (c.isAndroid && c.releaseLoading);

class _Pick extends StatelessWidget {
  const _Pick({
    required this.name,
    required this.caption,
    required this.selected,
    required this.onPress,
  });
  final String name;
  final String caption;
  final bool selected;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) => Pressable(
    label: '$name，$caption',
    selected: selected,
    radius: AppRadius.lg,
    onPress: onPress,
    builder: (context, state) {
      final palette = AppPalette.of(context);
      final off = state == PressState.disabled && !selected;
      return Container(
        padding: const EdgeInsets.all(AppSpace.s12),
        decoration: AppDecoration(
          color: state == PressState.hovered
              ? palette.hover
              : palette.surfaceFill,
          gradient: selected ? palette.softFill : null,
          border: selected ? palette.accentUi : palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.strong.copyWith(
                color: off ? palette.unselected : palette.ink,
              ),
            ),
            Text(
              caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.caption
                  .merge(AppType.tabular)
                  .copyWith(
                    color: selected ? palette.onTint.muted : palette.muted,
                  ),
            ),
          ],
        ),
      );
    },
  );
}

/// Where the chosen scheme comes from, and in which version.
class VersionPicker extends StatelessWidget {
  const VersionPicker({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final sources = c.scheme == 'keytao'
        ? c.sourceVersions
        : const <String, String>{};
    final version = c.releaseVersion ?? c.latestRelease?.version;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        SettingGroup(
          children: [
            if (sources.isNotEmpty)
              SettingTile.stacked(
                label: '下载来源',
                below: Segmented<String>(
                  label: '下载来源',
                  options: {
                    for (final MapEntry(:key, :value) in sources.entries)
                      key: '${downloadSources[key]} $value',
                  },
                  value: sources.containsKey(c.source) ? c.source : null,
                  full: true,
                  onChanged: c.selectSource,
                ),
              ),
            // 星猫键道 has two packages: 顶功 and 非顶.
            if (c.schemeFamily == 'xmjd')
              SettingTile.stacked(
                label: '具体文件',
                description: '两包词库内容相同，只差顶功开关',
                below: Segmented<String>(
                  label: '具体文件',
                  options: xmjdVariantSchemes,
                  value: c.scheme,
                  full: true,
                  onChanged: _locked(c) ? null : c.selectScheme,
                ),
              ),
            SettingTile(
              label: '最新版本',
              description: c.selectedSchemeAsset,
              value: version ?? '—',
              control: ActionBar(
                children: [
                  AppIconButton(
                    AppIcons.refresh,
                    label: AppStrings.checkUpdate,
                    busy: c.releaseLoading,
                    onPress: c.refreshRelease,
                  ),
                  if (c.changelogBody case final body?)
                    AppButton(
                      AppStrings.changelog,
                      onPress: () => showChangelog(context, c, body),
                    ),
                ],
              ),
            ),
          ],
        ),
        if (c.releaseError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
      ],
    );
  }
}
