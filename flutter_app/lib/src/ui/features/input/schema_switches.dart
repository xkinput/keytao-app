import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../theme.dart';
import '../../widgets.dart';

/// The deployed scheme's own switches.
class SchemaSwitchesSection extends StatelessWidget {
  const SchemaSwitchesSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.usesLibjd(c.activeSchemeKey)) return const SizedBox.shrink();
    if (c.schemaSwitchError case final error?) {
      return Section(
        title: '方案开关',
        icon: AppIcons.adjustmentsHorizontal,
        children: [
          ErrorMessage(error),
          ActionRow(
            children: [
              ActionButton(
                '重试',
                onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
              ),
            ],
          ),
        ],
      );
    }
    final switches = [
      for (final entry in c.schemaSwitches)
        if (entry.options.isEmpty)
          SwitchSetting(
            entry.states[1],
            compact: true,
            value: entry.value == 1,
            onChanged: c.busy
                ? null
                : (value) => c.saveSchemaSwitch(entry, value ? 1 : 0),
          )
        else
          ChoiceSetting<int>(
            label: entry.states.join(' / '),
            value: entry.value,
            options: {
              for (var index = 0; index < entry.states.length; index++)
                index: entry.states[index],
            },
            onChanged: c.busy
                ? null
                : (value) => c.saveSchemaSwitch(entry, value),
          ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final columnInset = ((constraints.maxWidth - 240) / 16).clamp(
          0.0,
          c.isMobile ? 8.0 : 16.0,
        );
        return Section(
          title: '方案开关',
          icon: AppIcons.adjustmentsHorizontal,
          children: [
            for (var index = 0; index < switches.length; index += 2)
              Table(
                border: index + 1 < switches.length
                    ? TableBorder(
                        verticalInside: BorderSide(
                          color: AppPalette.of(context).hairline,
                        ),
                      )
                    : null,
                children: [
                  TableRow(
                    children: [
                      HairlineGridCell(
                        padding: EdgeInsets.only(right: columnInset),
                        child: switches[index],
                      ),
                      if (index + 1 < switches.length)
                        HairlineGridCell(
                          padding: EdgeInsets.only(left: columnInset),
                          child: switches[index + 1],
                        )
                      else
                        const SizedBox.shrink(),
                    ],
                  ),
                ],
              ),
          ],
        );
      },
    );
  }
}
