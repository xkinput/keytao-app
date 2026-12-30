import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';
import '../../shell_page.dart';
import 'desktop_settings.dart';
import 'phone_settings.dart';

export 'desktop_ime_card.dart' show LinuxImeCard, MacosImeCard, WindowsImeCard;
export 'phone_ime_card.dart' show AndroidImeCard, IosImeCard;

/// 输入设置: on a desktop everything on one page, on a phone or tablet a list
/// of sub-pages.
class InputSettingsPage extends StatelessWidget {
  const InputSettingsPage({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => SliceListenableBuilder(
    listenable: controller.settingsPageListenable,
    builder: (context, _) => ShellPage(
      controller: controller,
      page: AppPage.settings,
      form:
          controller.isMobile ||
          !(WidthClass.of(context) >= WidthClass.expanded),
      children: [
        controller.isMobile
            ? PhoneSettings(controller: controller)
            : DesktopSettings(controller: controller),
      ],
    ),
  );
}
