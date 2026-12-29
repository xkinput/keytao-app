import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import '../about/about_page.dart' show openAbout;
import '../skin/skin_page.dart' show SkinTab, openSkin;
import 'display_page.dart';
import 'phone_ime_card.dart';
import 'phone_pages.dart';
import 'tools_page.dart';
import 'voice_section.dart' show controllerVoiceState;

/// The first page of the settings on a phone: the state of the input method,
/// and the way to every group with its values.
class PhoneSettings extends StatelessWidget {
  const PhoneSettings({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.androidSettings;
    String on(bool value) => value ? '开' : '关';
    Widget page(
      IconData icon,
      String title,
      String? values,
      Widget Function() build,
    ) => SettingTile.action(
      key: ValueKey('settings-page-$title'),
      leading: IconTile.icon(icon),
      label: title,
      description: values,
      onPress: () => openSubPage(context, c, (_) => build()),
    );
    Widget skin(IconData icon, String label, String? values, SkinTab tab) =>
        SettingTile.action(
          leading: IconTile.icon(icon),
          label: label,
          description: values,
          onPress: () => openSkin(c, tab),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        PhoneImeCard(controller: c),
        SettingGroup(
          children: [
            page(
              AppIcons.language,
              InputPage.title,
              s == null ? null : InputPage.summary(c),
              () => InputPage(controller: c),
            ),
            page(
              AppIcons.handFinger,
              GesturePage.title,
              s == null
                  ? null
                  : '长按 ${s.longPressDelayMs} ms · '
                        '删除${GesturePage.speeds[s.deleteSpeed] ?? ''}',
              () => GesturePage(controller: c),
            ),
            page(
              AppIcons.keyboard,
              DisplayPage.title,
              s == null
                  ? null
                  : '高度 ${s.keyboardHeightScale}% · '
                        '${c.isIos ? '单手' : '悬浮'}'
                        '${on(s.floatingPortraitEnabled)}',
              () => DisplayPage(controller: c),
            ),
            page(
              AppIcons.clipboard,
              ToolsPage.title,
              s == null
                  ? null
                  : [
                      s.clipboardHistoryEnabled
                          ? '剪贴板 ${s.clipboardHistoryLimit} 条'
                          : '剪贴板关',
                      if (c.isMobile && c.voiceInput != null)
                        '语音${controllerVoiceState(c).$1}',
                    ].join(' · '),
              () => ToolsPage(controller: c),
            ),
            page(
              AppIcons.deviceMobile,
              SystemPage.title,
              c.inputEngineEnabled ? '算法引擎已开启' : '算法引擎已关闭',
              () => SystemPage(controller: c),
            ),
          ],
        ),
        SettingGroup(
          title: '皮肤与键盘',
          children: [
            skin(
              AppIcons.volume,
              '声音与触感',
              s == null
                  ? null
                  : '按键音${on(c.mobileKeySounds?.enabled ?? s.keySoundEnabled)}'
                        ' · 震动${on(s.hapticsEnabled)}',
              SkinTab.feedback,
            ),
            skin(
              AppIcons.adjustmentsHorizontal,
              '键盘开关',
              s == null
                  ? null
                  : '数字行${on(s.numberRowEnabled)}'
                        ' · 按键气泡${on(s.keyPreviewEnabled)}',
              SkinTab.keyboard,
            ),
          ],
        ),
        SettingGroup(
          children: [
            SettingTile.action(
              key: const ValueKey('settings-about'),
              // As high as the rows with a second line.
              leading: const Padding(
                padding: EdgeInsets.symmetric(vertical: AppSpace.s8),
                child: IconTile.icon(AppIcons.infoCircle),
              ),
              label: '关于 KeyTao',
              value: 'v${c.info.appVersion}',
              onPress: () => openAbout(context, c),
            ),
          ],
        ),
      ],
    );
  }
}
