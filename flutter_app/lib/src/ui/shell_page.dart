import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import 'app_icons.dart';
import 'components/components.dart';
import 'features/account/login.dart';
import 'features/search/app_search.dart' show showAppSearch;
import 'notices.dart';
import 'shell_frame.dart';

/// One of the main pages: heading, star, account on a phone, notices.
class ShellPage extends StatelessWidget {
  const ShellPage({
    super.key,
    required this.controller,
    required this.page,
    this.onBack,
    this.actions = const [],
    this.top,
    this.sticky,
    this.form = false,
    this.children = const [],
    this.sliver,
  });
  final AppController controller;
  final AppPage page;

  /// Set where the page lies above another one: 关于 on a phone.
  final VoidCallback? onBack;

  /// Extra header actions shown before the star button.
  final List<Widget> actions;

  /// Optional widget shown directly below the header (and above [sticky]).
  final Widget? top;

  /// The rest as in [PageScaffold].
  final Widget? sticky;
  final bool form;
  final List<Widget> children;
  final Widget? sliver;

  @override
  Widget build(BuildContext context) {
    final updates = onBack == null, quota = updates && page != AppPage.ai;
    final notices = PageNotices.any(controller, quota: quota, updates: updates)
        ? PageNotices(controller: controller, quota: quota, updates: updates)
        : null;
    final compact = WidthClass.of(context) == WidthClass.compact;
    final width = MediaQuery.sizeOf(context).width;
    final scaler = MediaQuery.textScalerOf(context);
    final tight = compact && width < scaler.scale(260);
    final star = _star(context, iconOnly: width < scaler.scale(360));
    final phoneIcons = [
      AppIconButton(
        AppIcons.search,
        key: const ValueKey('phone-search-button'),
        label: '搜索',
        onPress: () => showAppSearch(context, controller),
      ),
      AppIconButton(
        AppIcons.user,
        label: accountLabel(controller),
        badge: controller.accountUser == null ? const AccountAiDot() : null,
        onPress: () => showAccountDialog(context, controller),
      ),
    ];
    return PageScaffold(
      key: PageStorageKey(page.id),
      title: page.heading,
      onBack: onBack,
      actions: onBack != null
          ? const []
          : compact && tight
          ? [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [...actions, star, ...phoneIcons],
              ),
            ]
          : [
              ...actions,
              star,
              if (compact) ...phoneIcons,
            ],
      banner: switch ((notices, top)) {
        (null, null) => null,
        (final n?, null) =>
          sticky == null
              ? n
              // Keep `.k-banners` 24 px above a sticky stage when `gap` is 16.
              : Padding(
                  padding: const EdgeInsets.only(bottom: AppSpace.s8),
                  child: n,
                ),
        (null, final t?) => t,
        (final n?, final t?) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [n, t],
        ),
      },
      sticky: sticky,
      form: form,
      gap: sticky != null ? AppSpace.s16 : AppSpace.s32,
      sliver: sliver,
      children: children,
    );
  }

  Widget _star(BuildContext context, {required bool iconOnly}) {
    const label = '在 GitHub 为 KeyTao App 点 Star';
    final star = AppPalette.of(context).star;
    final phone = WidthClass.of(context) == WidthClass.compact;
    void open() => controller.open(repositoryUrl);
    if (iconOnly) {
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
