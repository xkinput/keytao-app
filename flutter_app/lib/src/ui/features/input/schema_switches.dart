import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// The deployed scheme's own switches.
class SchemaSwitchesSection extends StatelessWidget {
  const SchemaSwitchesSection({super.key, required this.controller});
  final AppController controller;

  /// Whether there is anything to show.
  static bool shown(AppController c) =>
      c.schemaSwitchError != null ||
      (!c.prefersLibjd && c.hasUsableBuild && c.schemaSwitches.isNotEmpty);

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.prefersLibjd && c.schemaSwitchError == null) {
      return const SizedBox.shrink();
    }
    final palette = AppPalette.of(context);
    return SettingGroup(
      title: '方案开关',
      children: [
        if (c.schemaSwitchError case final error?)
          SettingTile(
            label: error,
            leading: Icon(
              AppIcons.alertCircle,
              size: AppIconSize.normal,
              color: palette.error,
            ),
            control: AppButton(
              '重试',
              icon: AppIcons.refresh,
              onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
            ),
          )
        else
          for (final entry in c.schemaSwitches)
            if (entry.options.isEmpty && entry.states.isNotEmpty)
              SettingTile(
                label: entry.states.length >= 2
                    ? entry.states[1]
                    : entry.states[0],
                control: AppSwitch(
                  label: entry.states.length >= 2
                      ? entry.states[1]
                      : entry.states[0],
                  value: entry.value == 1,
                  onChanged: c.busy
                      ? null
                      : (value) => c.saveSchemaSwitch(entry, value ? 1 : 0),
                ),
              )
            else if (entry.states.isNotEmpty)
              SettingTile.stacked(below: _choice(entry)),
      ],
    );
  }

  Widget _choice(SchemaSwitchDto entry) {
    void save(int value) => controller.saveSchemaSwitch(entry, value);
    final label = entry.states.join(' / ');
    final options = {
      for (final (index, state) in entry.states.indexed) index: state,
    };
    final onChanged = controller.busy ? null : save;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (Segmented.widthOf(context, entry.states) <= constraints.maxWidth) {
          return Segmented<int>(
            label: label,
            full: true,
            options: options,
            value: entry.value,
            onChanged: onChanged,
          );
        }
        return Semantics(
          container: true,
          explicitChildNodes: true,
          label: label,
          child: Wrap(
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s8,
            children: [
              for (final (index, state) in entry.states.indexed)
                AppFilterChip(
                  label: state,
                  selected: index == entry.value,
                  onChanged: onChanged == null
                      ? null
                      : (_) {
                          if (index != entry.value) onChanged(index);
                        },
                ),
            ],
          ),
        );
      },
    );
  }
}
