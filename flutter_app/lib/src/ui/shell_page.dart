import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import 'app_icons.dart';
import 'components/components.dart';
import 'login.dart';
import 'notices.dart';
import 'shell_frame.dart';

/// One of the main pages: heading, star, account on a phone, notices.
class ShellPage extends StatelessWidget {
  const ShellPage({
    super.key,
    required this.controller,
    required this.page,
    this.onBack,
    this.sticky,
    this.form = false,
    this.children = const [],
    this.sliver,
  });
  final AppController controller;
  final AppPage page;

  /// Set where the page lies above another one: 关于 on a phone.
  final VoidCallback? onBack;

  /// The rest as in [PageScaffold].
  final Widget? sticky;
  final bool form;
  final List<Widget> children;
  final Widget? sliver;

  @override
  Widget build(BuildContext context) {
    final updates = onBack == null, quota = updates && page != AppPage.ai;
    return PageScaffold(
      key: PageStorageKey(page.id),
      title: page.heading,
      onBack: onBack,
      actions: onBack != null
          ? const []
          : [
              if (controller.bridgeReady) _star(context),
              if (WidthClass.of(context) == WidthClass.compact)
                AppIconButton(
                  AppIcons.user,
                  label: accountLabel(controller),
                  badge: controller.accountUser == null
                      ? const AccountAiDot()
                      : null,
                  onPress: controller.bridgeReady
                      ? () => showAccountDialog(context, controller)
                      : null,
                ),
            ],
      banner: PageNotices.any(controller, quota: quota, updates: updates)
          ? PageNotices(
              controller: controller,
              quota: quota,
              updates: updates,
            )
          : null,
      sticky: sticky,
      form: form,
      sliver: sliver,
      children: children,
    );
  }

  Widget _star(BuildContext context) {
    const label = '在 GitHub 为 KeyTao App 点 Star';
    final star = AppPalette.of(context).star;
    final phone = WidthClass.of(context) == WidthClass.compact;
    void open() => controller.open(repositoryUrl);
    if (MediaQuery.sizeOf(context).width < 360) {
      return AppIconButton(
        AppIcons.star,
        label: label,
        color: star,
        onPress: open,
      );
    }
    return FTooltip(
      tipBuilder: (context, _) => const Text(label),
      child: AppButton(
        phone ? 'Star' : 'GitHub Star',
        icon: AppIcons.star,
        iconColor: star,
        rank: phone ? ButtonRank.ghost : ButtonRank.secondary,
        semanticsLabel: label,
        onPress: open,
      ),
    );
  }
}
