import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../skin/skin_page.dart' show SkinTab, openSkin;
import 'desktop_ime_card.dart' show engineHint;
import 'desktop_settings.dart' show ReduceMotionTile;
import 'setting_fields.dart';

/// A page of the phone settings: groups below each other.
class SettingsSubPage extends StatelessWidget {
  const SettingsSubPage({
    super.key,
    required this.title,
    this.sticky,
    required this.children,
  });
  final String title;
  final Widget? sticky;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => PageScaffold(
    title: title,
    onBack: () => Navigator.pop(context),
    form: true,
    gap: AppSpace.s24,
    sticky: sticky,
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s24,
        children: children,
      ),
    ],
  );
}

class InputPage extends StatelessWidget {
  const InputPage({super.key, required this.controller});
  final AppController controller;

  static const title = '输入与候选';

  static String summary(AppController c) {
    final size = c.candidatePageSize ?? 0;
    return '${_english(c) == 'ascii' ? 'ASCII' : AppStrings.englishSchema}'
        ' · 候选${size == 0 ? '跟随方案' : ' $size 个'}';
  }

  static String _english(AppController c) =>
      c.englishReady ? c.androidSettings?.englishMode ?? 'schema' : 'ascii';

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final fields = KeyboardFields(c);
    final s = fields.settings;
    final countable = !c.busy && (!c.isAndroid || c.storageReady);
    return SettingsSubPage(
      title: title,
      children: [
        SettingGroup(
          title: '候选',
          children: [
            _englishTile(context, c, fields),
            SettingTile(
              label: '候选个数',
              enabled: countable,
              control: AppSelect<int>(
                label: '候选个数',
                value: c.candidatePageSize ?? 0,
                options: {
                  0: '跟随方案',
                  for (var size = 1; size <= 10; size++) size: '$size',
                },
                onChanged: countable
                    ? (size) => c.saveCandidatePageSize(size == 0 ? null : size)
                    : null,
              ),
            ),
          ],
        ),
        SettingGroup(
          title: '标点与换行',
          children: [
            fields.toggle(
              AppStrings.doubleSpacePeriod,
              'doubleSpacePeriodEnabled',
              s?.doubleSpacePeriodEnabled ?? true,
            ),
            fields.toggle(
              AppStrings.symbolAutoReturn,
              'symbolAutoReturn',
              s?.symbolAutoReturn ?? false,
            ),
            fields.choice(
              AppStrings.enterKey,
              'enterKeyBehavior',
              s?.enterKeyBehavior ?? 'system',
              const {
                'system': AppStrings.smartEnter,
                'newline': AppStrings.newline,
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _englishTile(
    BuildContext context,
    AppController c,
    KeyboardFields fields,
  ) {
    const options = {'ascii': 'ASCII', 'schema': AppStrings.englishSchema};
    if (c.englishReady) {
      return SegmentedTile<String>(
        key: const ValueKey('mobile-choice-englishMode'),
        label: AppStrings.englishMode,
        value: _english(c),
        options: options,
        onChanged: fields.enabled
            ? (value) => c.saveAndroid({'englishMode': value})
            : null,
      );
    }
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final slop = touchSlop(context).top;
    return SettingTile.stacked(
      key: const ValueKey('mobile-choice-englishMode'),
      below: Padding(
        padding: EdgeInsets.fromLTRB(0, AppSpace.s4, 0, AppSpace.s4 + slop),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8 - slop,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppStrings.englishMode,
                  style: density.labelStyle.copyWith(color: palette.ink),
                ),
                if (c.englishModeHint case final hint?)
                  Text(
                    hint,
                    style: AppType.caption.copyWith(
                      color: palette.mutedControl,
                    ),
                  ),
              ],
            ),
            Segmented<String>(
              label: AppStrings.englishMode,
              full: true,
              options: options,
              value: _english(c),
              disabled: const {'schema'},
              onChanged: fields.enabled ? (_) {} : null,
            ),
          ],
        ),
      ),
    );
  }
}

class GesturePage extends StatelessWidget {
  const GesturePage({super.key, required this.controller});
  final AppController controller;

  static const title = '手势与删除';
  static const speeds = {
    'slow': AppStrings.slow,
    'standard': AppStrings.standard,
    'fast': AppStrings.fast,
  };

  @override
  Widget build(BuildContext context) {
    final fields = KeyboardFields(controller);
    final s = fields.settings;
    return SettingsSubPage(
      title: title,
      children: [
        SettingGroup(
          title: '长按与滑动',
          children: [
            fields.slider(
              AppStrings.longPressDelay,
              'longPressDelayMs',
              s?.longPressDelayMs ?? 300,
              min: 100,
              max: 700,
              step: 10,
              unit: ' ms',
            ),
            fields.slider(
              AppStrings.swipeThreshold,
              'swipeThresholdDp',
              s?.swipeThresholdDp ?? 34,
              min: 12,
              max: 96,
              unit: ' dp',
            ),
            fields.toggle(
              AppStrings.flickKeys,
              'flickKeysEnabled',
              s?.flickKeysEnabled ?? true,
            ),
          ],
        ),
        SettingGroup(
          title: '退格',
          children: [
            fields.choice(
              AppStrings.deleteSpeed,
              'deleteSpeed',
              s?.deleteSpeed ?? 'standard',
              speeds,
            ),
            fields.choice(
              AppStrings.backspaceGesture,
              'backspaceGestureMode',
              s?.backspaceGestureMode ?? 'immediate',
              const {
                'immediate': AppStrings.immediateDelete,
                'selectThenDelete': AppStrings.selectThenDelete,
              },
            ),
          ],
        ),
      ],
    );
  }
}

class SystemPage extends StatelessWidget {
  const SystemPage({super.key, required this.controller});
  final AppController controller;

  static const title = '系统与应用';

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final config = c.androidSettings?.configPath;
    final paths = {
      if (c.isAndroid && c.defaultDir.isNotEmpty)
        AppStrings.directory: c.defaultDir,
      if (config != null && config.isNotEmpty) AppStrings.config: config,
    };
    return SettingsSubPage(
      title: title,
      children: [
        SettingGroup(
          title: '应用',
          children: [
            SettingTile(
              label: AppStrings.algorithmEngine,
              description: engineHint(c),
              control: AppSwitch(
                label: AppStrings.algorithmEngine,
                value: c.inputEngineEnabled,
                onChanged: c.busy ? null : c.setInputEngineEnabled,
              ),
            ),
            ReduceMotionTile(controller: c),
            SettingTile.action(
              label: '外观',
              value: '皮肤与键盘',
              onPress: () => openSkin(c, SkinTab.theme),
            ),
          ],
        ),
        if (paths.isNotEmpty)
          SelectionArea(
            child: SettingGroup(
              title: '文件位置',
              children: [
                for (final MapEntry(:key, :value) in paths.entries)
                  SettingTile(label: key, description: value),
              ],
            ),
          ),
        SettingGroup(
          title: '重置',
          children: [
            SettingTile.action(
              key: const ValueKey('settings-reset-keyboard'),
              icon: AppIcons.refresh,
              label: AppStrings.resetMobileKeyboard,
              danger: true,
              chevron: false,
              onPress: KeyboardFields(c).enabled
                  ? () => _resetKeyboard(context, c)
                  : null,
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _resetKeyboard(
    BuildContext context,
    AppController controller,
  ) async {
    if (await confirm(
      context,
      title: '恢复键盘默认设置？',
      text: '手势、尺寸、声音、剪贴板、工具栏和键盘布局都会恢复为默认值，常用短语会保留。',
      ok: '恢复默认',
      danger: true,
    )) {
      await controller.resetAndroidSettings();
    }
  }
}
