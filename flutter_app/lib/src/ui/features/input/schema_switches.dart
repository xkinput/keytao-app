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
    void save(int value) => controller.saveSchemaSwitch(entry, value);
    final label = entry.states.join(' / ');
    final options = {
      for (final (index, state) in entry.states.indexed) index: state,
    };
    final onChanged = controller.busy ? null : save;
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
            full: true,
            options: options,
            value: entry.value,
            onChanged: onChanged,
          );
  }
}
