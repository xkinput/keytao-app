import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';
import '../skin/skin_page.dart' show SkinTab, openSkin;
import 'keyboard_preview.dart';
import 'phone_pages.dart' show SettingsSubPage;
import 'setting_fields.dart';

/// 键盘尺寸与布局, with a phone above it that shows the result.
class DisplayPage extends StatefulWidget {
  const DisplayPage({super.key, required this.controller});
  final AppController controller;

  static const title = '键盘尺寸与布局';

  @override
  State<DisplayPage> createState() => _DisplayPageState();
}

class _DisplayPageState extends State<DisplayPage> {
  final _draft = <String, double>{};

  /// The phone lies on its side while the settings for that are changed.
  bool _landscape = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final fields = KeyboardFields(c);
    final s = fields.settings;
    final waiting = s == null || c.startupStatus != null;
    void turn(bool landscape) => setState(() => _landscape = landscape);
    ValueChanged<double?> draft(String field, {bool? landscape}) =>
        (value) => setState(() {
          _landscape = landscape ?? _landscape;
          value == null ? _draft.remove(field) : _draft[field] = value;
        });

    List<Widget> placed({required bool landscape}) {
      final label = switch ((landscape, c.isIos)) {
        (false, true) => AppStrings.oneHandedPortrait,
        (false, false) => AppStrings.floatingPortrait,
        (true, true) => AppStrings.splitLandscape,
        (true, false) => AppStrings.floatingLandscape,
      };
      final name = landscape ? 'floatingLandscape' : 'floatingPortrait';
      final on = landscape
          ? s?.floatingLandscapeEnabled ?? true
          : s?.floatingPortraitEnabled ?? false;
      return [
        fields.toggle(
          label,
          '${name}Enabled',
          on,
          onTouched: () => turn(landscape),
        ),
        fields.slider(
          AppStrings.scale,
          '${name}Scale',
          landscape
              ? s?.floatingLandscapeScale ?? 72
              : s?.floatingPortraitScale ?? 88,
          min: landscape ? 45 : 70,
          max: 100,
          unit: '%',
          available: on,
          group: AppStrings.floatingScale(label),
          onDraft: draft('${name}Scale', landscape: landscape),
        ),
      ];
    }

    return SettingsSubPage(
      title: DisplayPage.title,
      sticky: PreviewStage.keyboard(
        loading: waiting,
        child: waiting
            ? null
            : PhoneKeyboardPreview(
                controller: c,
                settings: withDraft(s, _draft),
                landscape: _landscape,
              ),
      ),
      children: [
        SettingGroup(
          title: '尺寸',
          children: [
            fields.slider(
              AppStrings.keyboardHeight,
              'keyboardHeightScale',
              s?.keyboardHeightScale ?? 100,
              min: 85,
              max: 130,
              step: 5,
              unit: '%',
              onDraft: draft('keyboardHeightScale'),
            ),
            if (c.isAndroid)
              SettingTile(
                label: AppStrings.keyboardFlushBottom,
                description: AppStrings.keyboardFlushBottomHint,
                enabled: !c.busyOutsideDeployment && c.ime != null,
                control: AppSwitch(
                  label: AppStrings.keyboardFlushBottom,
                  value: c.ime?['keyboardFlushBottom'] == true,
                  onChanged: c.busyOutsideDeployment || c.ime == null
                      ? null
                      : (value) {
                          turn(false);
                          c.setKeyboardFlushBottom(value);
                        },
                ),
              ),
          ],
        ),
        SettingGroup(title: '竖屏', children: placed(landscape: false)),
        SettingGroup(title: '横屏', children: placed(landscape: true)),
        SettingGroup(
          children: [
            SettingTile.action(
              label: '键盘方案与键盘开关',
              value: '皮肤与键盘',
              onPress: () => openSkin(c, SkinTab.keyboard),
            ),
          ],
        ),
      ],
    );
  }
}
