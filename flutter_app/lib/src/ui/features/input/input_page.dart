import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../learning_page.dart';
import '../../shell_frame.dart';
import '../../shell_page.dart';
import '../../user_words.dart';
import '../about/logs_page.dart';
import 'current_scheme.dart';
import 'schema_switches.dart';
import 'scheme_library.dart';
import 'try_out.dart';

/// 输入工作台: what types right now, the schemes to choose from, and tools.
class InputPage extends StatelessWidget {
  const InputPage({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final wide = WidthClass.of(context) >= WidthClass.expanded;
    // The keyboard of a tablet cannot be read in a narrow card.
    final beside = wide && !c.isMobile;
    final cards = [
      CurrentSchemeCard(controller: c, beside: beside),
      TryOutCard(controller: c, beside: beside),
    ];
    final more = [
      if (SchemaSwitchesSection.shown(c)) SchemaSwitchesSection(controller: c),
      _tools(context),
    ];
    return ShellPage(
      controller: c,
      page: AppPage.input,
      children: [
        if (beside)
          PageColumns(flex: const [7, 5], equal: true, children: cards)
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: cards,
          ),
        if (c.userWordsReport != null || c.userWordsReportError != null)
          UserWordsNotice(controller: c),
        if (c.startupError == null) SchemeLibrarySections(controller: c),
        if (wide) PageColumns(children: more) else ...more,
      ],
    );
  }

  Widget _tools(BuildContext context) {
    final c = controller;
    return SettingGroup(
      title: '输入工具',
      children: [
        SettingTile.action(
          label: '输入设置',
          icon: AppIcons.settings,
          onPress: () => goToPage(c, AppPage.settings),
        ),
        SettingTile.action(
          label: '自造词与词典',
          icon: AppIcons.book,
          onPress: () => goToPage(c, AppPage.library),
        ),
        SettingTile.action(
          key: const ValueKey('open-learning-page'),
          label: '键位学习',
          icon: AppIcons.keyboard,
          onPress: () => showLearningPage(context, controller: c),
        ),
        SettingTile.action(
          label: AppStrings.operationLogCount(c.operationLogCount),
          icon: AppIcons.fileDescription,
          onPress: () => openLogs(context, c, source: LogSource.operation),
        ),
      ],
    );
  }
}
