import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import '../../shell_page.dart';
import 'licences.dart';
import 'logs_page.dart';
import 'uninstall.dart';
import 'update_check.dart';

/// Opens 关于 on a phone, where it has no place in the navigation.
void openAbout(BuildContext context, AppController controller) {
  controller.refreshLogs();
  openSubPage(
    context,
    controller,
    (context) =>
        AboutPage(controller: controller, onBack: () => Navigator.pop(context)),
    listenable: const AlwaysStoppedAnimation(null),
  );
}

class AboutPage extends StatelessWidget {
  const AboutPage({super.key, required this.controller, this.onBack});
  final AppController controller;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => VisibleListenableBuilder(
    listenable: controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final columns = WidthClass.of(context) >= WidthClass.expanded;
    final uninstall = controller.info.platform == BridgePlatform.macOs;
    return ShellPage(
      controller: controller,
      page: AppPage.about,
      onBack: onBack,
      form: !columns,
      children: [
        _groups([
          _Hero(controller),
          if (columns)
            PageColumns(
              children: [
                _groups([_update(context), _versions(), _licences(context)]),
                _groups([
                  _feedback(),
                  _projects(),
                  _logs(context),
                  if (uninstall) _uninstall(context),
                ]),
              ],
            )
          else ...[
            _update(context),
            _versions(),
            _feedback(),
            _projects(),
            _licences(context),
            _logs(context),
            if (uninstall) _uninstall(context),
          ],
        ]),
      ],
    );
  }

  Widget _groups(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: children,
  );

  Widget _update(BuildContext context) {
    final c = controller;
    // Another line or channel means another package.
    ValueChanged<T>? change<T>(Future<bool> Function(T) save) =>
        c.canChangeAppUpdateChannel
        ? (value) async {
            if (await save(value) && context.mounted) {
              await checkForUpdates(context, c);
            }
          }
        : null;
    return SettingGroup(
      title: '更新',
      children: [
        SettingTile(
          label: '更新频道',
          control: _Airy(
            Segmented(
              key: const ValueKey('app-update-channel'),
              label: '更新频道',
              options: const {false: '正式版', true: '测试版'},
              value: c.appUpdatePrereleases,
              onChanged: change(c.setAppUpdatePrereleases),
            ),
          ),
        ),
        SettingTile(
          label: '客户端版本线',
          control: _Airy(
            Segmented(
              key: const ValueKey('app-update-runtime'),
              label: '客户端版本线',
              options: const {'flutter': 'Flutter', 'exact': 'Exact'},
              value: c.appUpdateRuntime,
              onChanged: change(c.setAppUpdateRuntime),
            ),
          ),
        ),
      ],
    );
  }

  Widget _versions() {
    final versions = controller.versions;
    return SettingGroup(
      title: '组件版本',
      children: [
        _link(
          'librime',
          versions?.librimeVersion ?? '—',
          'https://github.com/rime/librime',
        ),
        if (controller.libjd?.installedVersion case final version?)
          _link('libjd-engine', version, AppController.libjdRepositoryUrl),
        _value('OpenCC', versions?.openccVersion ?? '—'),
        _value('Flutter', controller.aboutValues['Flutter']!),
        _value(AppStrings.platform, controller.aboutValues['平台']!),
      ],
    );
  }

  Widget _feedback() => SettingGroup(
    title: '反馈与参与',
    children: [
      _link('问题反馈', 'GitHub Issues', '$repositoryUrl/issues'),
      _link(
        '键道加词平台',
        Uri.parse(keytaoWordPlatformUrl).host,
        keytaoWordPlatformUrl,
        key: const ValueKey('about-word-platform'),
      ),
      _link(
        '开发者',
        'Rea',
        'https://github.com/reaink',
        icon: AppIcons.brandGithub,
      ),
    ],
  );

  Widget _projects() => SettingGroup(
    title: 'xkinput 的其他项目',
    children: [
      for (final name in const [
        'KeyTao',
        'keytao-app',
        'keytao-next',
        'keytao-bot',
      ])
        _link(
          name,
          null,
          'https://github.com/xkinput/$name',
          icon: AppIcons.brandGithub,
        ),
    ],
  );

  Widget _licences(BuildContext context) => SettingGroup(
    title: '开源许可',
    children: [
      for (final (name, licence, load) in bundledLicences)
        SettingTile.action(
          label: name,
          value: licence,
          onPress: () => showLicence(context, name, load()),
        ),
      SettingTile.action(
        label: '全部开源许可',
        onPress: () =>
            openSubPage(context, controller, (context) => const LicencesPage()),
      ),
    ],
  );

  Widget _logs(BuildContext context) => SettingGroup(
    title: '日志',
    children: [
      SettingTile.action(
        key: const ValueKey('about-logs'),
        label: AppStrings.runtimeLogs,
        value: controller.logStatsText,
        onPress: () => openLogs(context, controller, source: LogSource.runtime),
      ),
    ],
  );

  Widget _uninstall(BuildContext context) => SettingGroup(
    title: '应用卸载',
    children: [
      SettingTile(
        label: '卸载 KeyTao',
        description: '从 Mac 移除主应用和系统输入法组件',
        control: AppButton(
          '卸载应用',
          key: const ValueKey('uninstall-keytao'),
          icon: AppIcons.trash,
          rank: ButtonRank.danger,
          onPress: controller.busy || controller.syncingDictionary
              ? null
              : () => uninstallKeyTao(context, controller),
        ),
      ),
    ],
  );

  Widget _link(
    String label,
    String? value,
    String url, {
    Key? key,
    IconData icon = AppIcons.externalLink,
  }) => SettingTile.action(
    key: key,
    label: label,
    value: value,
    endIcon: icon,
    onPress: () => controller.open(url),
  );

  /// Ends where the values of the links next to it end.
  Widget _value(String label, String value) => SettingTile(
    label: label,
    value: value,
    control: const SizedBox(width: AppIconSize.small),
  );
}

/// Keeps the tray of a segmented control off the lines of its row.
class _Airy extends StatelessWidget {
  const _Airy(this.child);
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.symmetric(
      vertical: AppDensity.of(context).isTouch ? AppSpace.s4 : 0,
    ),
    child: child,
  );
}

/// Text in lines of about the same length.
class _Balanced extends StatelessWidget {
  const _Balanced(this.text, {required this.style});
  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: DefaultTextStyle.of(context).style.merge(style),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      );
      int lines(double width) =>
          (painter..layout(maxWidth: width)).computeLineMetrics().length;
      var low = 0.0, high = box.maxWidth;
      final least = lines(high);
      while (high - low > .5) {
        final middle = (low + high) / 2;
        lines(middle) > least ? low = middle : high = middle;
      }
      painter.dispose();
      return SizedBox(
        width: high.ceilToDouble(),
        child: Text(text, style: style),
      );
    },
  );
}

class _Hero extends StatelessWidget {
  const _Hero(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final phone = WidthClass.of(context) == WidthClass.compact;
    final gap = phone ? AppSpace.s16 : AppSpace.s24;
    const logo = AppLogo(size: 64);
    final name = Builder(
      builder: (context) {
        final muted = AppType.body.copyWith(
          color: AppPalette.of(context).muted,
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                'KeyTao 输入法',
                style: phone ? AppType.pagePhone : AppType.page,
              ),
            ),
            Text(
              'v${controller.info.appVersion}',
              style: muted.merge(AppType.tabular),
            ),
            _Balanced('KeyTao 是支持 librime 与 libjd 的跨平台输入法', style: muted),
          ],
        );
      },
    );
    final actions = ActionBar(
      children: [
        AppButton(
          '检查更新',
          key: const ValueKey('check-app-update'),
          icon: AppIcons.refresh,
          rank: ButtonRank.primary,
          busy: controller.checkingAppUpdate,
          onPress: controller.appUpdateBusy
              ? null
              : () => checkForUpdates(context, controller),
        ),
        AppIconButton(
          AppIcons.world,
          label: '打开 KeyTao 输入法网页',
          rank: ButtonRank.secondary,
          onPress: () => controller.open(installPageUrl),
        ),
        AppIconButton(
          AppIcons.brandGithub,
          label: '打开 KeyTao App 的 GitHub 首页',
          rank: ButtonRank.secondary,
          onPress: () => controller.open(repositoryUrl),
        ),
      ],
    );
    return AppCard(
      look: CardLook.hero,
      children: [
        Padding(
          // The card has 16 of its own.
          padding: EdgeInsets.all(phone ? 0 : AppSpace.s8),
          child: LayoutBuilder(
            builder: (context, box) {
              final head = [logo, Expanded(child: name)];
              return box.maxWidth >= 500
                  ? Row(spacing: gap, children: [...head, actions])
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: gap,
                      children: [
                        Row(spacing: gap, children: head),
                        actions,
                      ],
                    );
            },
          ),
        ),
      ],
    );
  }
}
