import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'status_line.dart';

/// The deployed scheme's own switches.
class SchemaSwitchesSection extends StatelessWidget {
  const SchemaSwitchesSection({super.key, required this.controller});
  final AppController controller;

  /// Whether there is anything to show.
  static bool shown(AppController c) =>
      !c.usesLibjd(c.activeSchemeKey) &&
      c.hasUsableBuild &&
      (c.schemaSwitches.isNotEmpty || c.schemaSwitchError != null);

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.usesLibjd(c.activeSchemeKey)) return const SizedBox.shrink();
    return SettingGroup(
      title: '方案开关',
      children: [
        if (c.schemaSwitchError case final error?)
          SettingTile.stacked(
            below: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s8,
              children: [
                StatusLine.error(error),
                AppButton(
                  '重试',
                  icon: AppIcons.refresh,
                  onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
                ),
              ],
            ),
          )
        else
          for (final entry in c.schemaSwitches)
            if (entry.options.isEmpty)
              SettingTile(
                label: entry.states[1],
                control: AppSwitch(
                  label: entry.states[1],
                  value: entry.value == 1,
                  onChanged: c.busy
                      ? null
                      : (value) => c.saveSchemaSwitch(entry, value ? 1 : 0),
                ),
              )
            else
              SettingTile.stacked(below: _choice(entry)),
      ],
    );
  }

  Widget _choice(SchemaSwitchDto entry) {
    final options = {
      for (final (index, state) in entry.states.indexed) index: state,
    };
    void save(int value) => controller.saveSchemaSwitch(entry, value);
    final onChanged = controller.busy ? null : save;
    final label = entry.states.join(' / ');
    // More than four do not fit next to each other on a phone.
    return options.length > 4
        ? AppSelect(
            label: label,
            showLabel: true,
            options: options,
            value: entry.value,
            onChanged: onChanged,
          )
        : Segmented(
            label: label,
            options: options,
            value: entry.value,
            full: true,
            onChanged: onChanged,
          );
  }
}
