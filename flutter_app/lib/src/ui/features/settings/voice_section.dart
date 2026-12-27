import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// How far the voice input is, as shown on this page and in the list of the
/// settings.
(String, Tone) voiceState(Map<String, dynamic>? status) => status == null
    ? (AppStrings.checking, Tone.neutral)
    : status['enabled'] == false
    ? ('已关闭', Tone.neutral)
    : status['ready'] == true
    ? (AppStrings.ready, Tone.success)
    : (AppStrings.needsSetup, Tone.warning);

/// 语音输入. It has its own busy state: the rest of the settings does not
/// wait for the system.
class VoiceSection extends StatelessWidget {
  const VoiceSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => controller.isIos
      ? const SettingGroup(
          title: AppStrings.voiceInput,
          children: [
            SettingTile(
              icon: AppIcons.microphone,
              label: '请点击系统键盘底部的听写按钮使用语音输入',
              description: 'iOS 第三方输入法暂不支持直接调用系统听写',
            ),
          ],
        )
      : _android(context);

  Widget _android(BuildContext context) {
    final c = controller;
    final status = c.voiceInput;
    final busy = c.voiceInputBusy;
    bool flag(String name) => status?[name] == true;
    final enabled = status?['enabled'] != false;
    final installed = flag('engineInstalled');
    final selected = flag('engineSelected');
    final invalid = flag('selectionInvalid');
    final hasSettings = flag('hasModelSettings');
    final granted = flag('permissionGranted');
    final denied = flag('permissionPermanentlyDenied');
    final name = status?['selectedEngineName'] as String?;

    final engine = status == null
        ? AppStrings.checking
        : !installed
        ? AppStrings.notInstalled
        : invalid
        ? '已失效'
        : !selected
        ? '未选择'
        : name?.isNotEmpty == true
        ? name!
        : flag('usesSystemDefault')
        ? AppStrings.voiceEngineSystemDefault
        : '已选择';

    final pick = busy || status == null || !enabled || !installed
        ? null
        : () => _chooseEngine(context, status);
    final (state, tone) = voiceState(status);
    return PageSection(
      title: AppStrings.voiceInput,
      trailing: [
        StatusDot(state, tone: tone),
        AppIconButton(
          AppIcons.refresh,
          label: AppStrings.recheck,
          busy: busy,
          onPress: busy ? null : c.refreshVoiceInputStatus,
        ),
      ],
      children: [
        if (status != null && enabled)
          if (!installed)
            const NoticeBanner(
              tone: Tone.warning,
              title: AppStrings.voiceEngineNotInstalled,
            )
          else if (invalid || !selected)
            NoticeBanner(
              tone: Tone.warning,
              title: invalid
                  ? AppStrings.voiceEngineSelectionInvalid
                  : AppStrings.voiceEngineNotSelected,
              actions: [
                AppButton(
                  AppStrings.voiceChooseEngine,
                  rank: ButtonRank.primary,
                  onPress: pick,
                ),
              ],
            )
          else if (!granted)
            NoticeBanner(
              tone: Tone.warning,
              title: denied
                  ? AppStrings.voicePermissionDeniedHint
                  : '请先开启录音权限，长按空格键即可进行语音输入。',
              actions: [
                AppButton(
                  denied
                      ? AppStrings.voiceOpenPermissionSettings
                      : AppStrings.voiceRequestPermission,
                  rank: ButtonRank.primary,
                  onPress: busy ? null : c.requestVoicePermission,
                ),
              ],
            ),
        SettingGroup(
          children: [
            SettingTile(
              key: const ValueKey('mobile-toggle-voiceInputEnabled'),
              label: AppStrings.voiceInputEnabled,
              enabled: !busy,
              control: AppSwitch(
                label: AppStrings.voiceInputEnabled,
                value: enabled,
                onChanged: busy ? null : c.setVoiceInputEnabled,
              ),
            ),
            SettingTile.action(
              label: AppStrings.voiceEngine,
              value: engine,
              onPress: pick,
            ),
            // The permission can be granted before the banner asks for it.
            if (status == null || granted)
              SettingTile(
                label: AppStrings.voicePermission,
                enabled: enabled,
                value: status == null
                    ? AppStrings.checking
                    : AppStrings.voicePermissionGranted,
              )
            else
              SettingTile.action(
                label: AppStrings.voicePermission,
                value: AppStrings.voicePermissionMissing,
                chevron: false,
                onPress: busy || !enabled ? null : c.requestVoicePermission,
              ),
            if (installed)
              SettingTile.action(
                label: AppStrings.voiceChooseModel,
                description: selected && !hasSettings
                    ? AppStrings.voiceModelSettingsUnavailable
                    : null,
                endIcon: AppIcons.externalLink,
                onPress: busy || !enabled || !selected || invalid || !hasSettings
                    ? null
                    : c.openVoiceModelSettings,
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _chooseEngine(
    BuildContext context,
    Map<String, dynamic> status,
  ) async {
    final current = status['preferredEngineComponent'] as String? ?? '';
    final picked = await showAppDialog<String>(
      context,
      builder: (context) {
        Widget option(String label, String component) => _EngineOption(
          label: label,
          component: component,
          selected: component == current,
          onPress: () => Navigator.pop(context, component),
        );
        return DialogPane(
          title: AppStrings.voiceChooseEngine,
          actions: [
            AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              option(AppStrings.voiceFollowSystem, ''),
              for (final engine in (status['engines'] as List? ?? const []))
                if (engine case {
                  'label': final String label,
                  'component': final String component,
                })
                  option(label, component),
            ],
          ),
        );
      },
    );
    if (picked != null && context.mounted) {
      await controller.setVoiceEngine(picked.isEmpty ? null : picked);
    }
  }
}

class _EngineOption extends StatelessWidget {
  const _EngineOption({
    required this.label,
    required this.component,
    required this.selected,
    required this.onPress,
  });
  final String label;
  final String component;
  final bool selected;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) => Pressable(
    label: [label, if (component.isNotEmpty) component].join('，'),
    selected: selected,
    radius: AppRadius.sm,
    bounce: false,
    onPress: onPress,
    builder: (context, state) {
      final palette = AppPalette.of(context);
      final label = AppDensity.of(context).labelStyle;
      return Container(
        constraints: const BoxConstraints(minHeight: 48),
        color: switch (state) {
          PressState.hovered => palette.hover,
          PressState.pressed => palette.control,
          _ => null,
        },
        padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    this.label,
                    style: selected
                        ? label.copyWith(fontWeight: FontWeight.w600)
                        : label,
                  ),
                  if (component.isNotEmpty)
                    Text(
                      component,
                      style: AppType.caption.copyWith(color: palette.muted),
                    ),
                ],
              ),
            ),
            if (selected)
              Icon(
                AppIcons.check,
                size: AppIconSize.normal,
                color: palette.accentUi,
              ),
          ],
        ),
      );
    },
  );
}
