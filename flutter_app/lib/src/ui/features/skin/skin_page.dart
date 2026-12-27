import 'package:flutter/widgets.dart';
import 'package:forui/forui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../settings.dart' show SettingsCard;
import '../../shell_frame.dart';
import '../../widgets.dart';

/// The parts of the page. A phone has no [candidate], a desktop no [feedback].
enum SkinTab { theme, candidate, keyboard, feedback }

/// Goes to the skin page, for links from other pages.
// ponytail: opens the page as it is; honour [tab] when the page has its tabs.
void openSkin(AppController controller, SkinTab tab) =>
    goToPage(controller, AppPage.skin);

class SkinPage extends StatelessWidget {
  const SkinPage({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => AppPageBody(
    controller: controller,
    page: AppPage.skin,
    fullWidth: true,
    spacing: 0,
    children: [
      SettingsCard.skin(controller: controller),
      if (!controller.isMobile &&
          !controller.usesIbusSystemPanel &&
          controller.uiSettings?.themePath != null)
        HairlineGridCell(
          key: const ValueKey('skin-theme-path'),
          child: ValueRow(
            AppStrings.theme,
            controller.uiSettings!.themePath!,
            trailing: FTooltip(
              tipBuilder: (_, _) => const Text(AppStrings.openTheme),
              child: FButton.icon(
                onPress: controller.canOpenTheme ? controller.openTheme : null,
                variant: FButtonVariant.ghost,
                child: const Icon(
                  AppIcons.folderOpen,
                  size: 16,
                  semanticLabel: AppStrings.openTheme,
                ),
              ),
            ),
          ),
        ),
    ],
  );
}
