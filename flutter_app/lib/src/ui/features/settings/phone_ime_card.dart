import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// The system input method of a phone. Until it is ready the next step is the
/// only primary button.
class PhoneImeCard extends StatelessWidget {
  const PhoneImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => controller.isIos
      ? IosImeCard(controller: controller)
      : AndroidImeCard(controller: controller);
}

class IosImeCard extends StatelessWidget {
  const IosImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.iosKeyboardEnabled && c.iosKeyboardFullAccess == true) {
      return AppCard(
        leading: const _Tick(),
        title: AppStrings.iosKeyboardReady,
        children: [
          Text(
            AppStrings.iosGlobe,
            style: AppType.body.copyWith(color: AppPalette.of(context).muted),
          ),
        ],
      );
    }
    return AppCard(
      look: CardLook.hero,
      leading: const IconTile.icon(AppIcons.keyboard),
      title: AppStrings.iosOnboarding,
      trailing: [
        StatusDot(c.iosKeyboardEnabled ? '未完全访问' : '未启用', tone: Tone.warning),
      ],
      actions: [
        AppButton(
          AppStrings.openSystemSettings,
          icon: AppIcons.settings,
          rank: ButtonRank.primary,
          onPress: c.busyOutsideDeployment ? null : c.openInputMethodSettings,
        ),
      ],
      children: [
        NumberedSteps(
          c.iosKeyboardEnabled
              ? const [
                  (
                    AppStrings.iosEnableFullAccess,
                    AppStrings.iosFullAccessDescription,
                  ),
                  (AppStrings.iosKeyboardStatusRefresh, null),
                ]
              : const [
                  (AppStrings.iosAddKeyboard, null),
                  (AppStrings.iosChooseKeyboard, null),
                ],
        ),
      ],
    );
  }
}

/// What to do in the system settings, in order.
class NumberedSteps extends StatelessWidget {
  const NumberedSteps(this.steps, {super.key});
  final List<(String, String?)> steps;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        for (final (index, (text, reason)) in steps.indexed)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s12,
            children: [
              Container(
                constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
                decoration: AppDecoration(
                  color: palette.tinted ? palette.tint : palette.control,
                  radius: AppRadius.full,
                ),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text('${index + 1}', style: AppType.label),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(text, style: AppType.body),
                    if (reason case final reason?)
                      Text(
                        reason,
                        style: AppType.body.copyWith(color: palette.muted),
                      ),
                  ],
                ),
              ),
            ],
          ),
      ],
    );
  }
}

class AndroidImeCard extends StatefulWidget {
  const AndroidImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  State<AndroidImeCard> createState() => _AndroidImeCardState();
}

class _AndroidImeCardState extends State<AndroidImeCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    if (c.setupReady) {
      return AppCard(
        children: [
          Pressable(
            label: _ready,
            expanded: _open,
            bounce: false,
            radius: AppRadius.md,
            onPress: () => setState(() => _open = !_open),
            builder: (context, _) => ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                spacing: AppSpace.s12,
                children: [
                  const _Tick(),
                  Expanded(child: Text(_ready, style: AppType.title)),
                  Icon(
                    _open ? AppIcons.chevronUp : AppIcons.chevronDown,
                    size: AppIconSize.normal,
                    color: AppPalette.of(context).muted,
                  ),
                ],
              ),
            ),
          ),
          if (_open) ..._body(c),
        ],
      );
    }
    return AppCard(
      look: CardLook.hero,
      leading: const IconTile.icon(AppIcons.keyboard),
      title: AppStrings.imeSettings,
      trailing: [
        c.ime == null
            ? const StatusDot(AppStrings.checking)
            : const StatusDot(AppStrings.needsSetup, tone: Tone.warning),
        _recheck(c),
      ],
      children: _body(c),
    );
  }

  static const _ready = 'KeyTao 已就绪';

  Widget _recheck(AppController c) => AppIconButton(
    AppIcons.refresh,
    label: AppStrings.recheck,
    onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
  );

  List<Widget> _body(AppController c) {
    final enabled = c.ime?['enabled'] == true;
    final selected = c.ime?['selected'] == true;
    final storage = c.storageReady;
    final next = c.ime == null
        ? null
        : !enabled
        ? SetupStep.enable
        : !selected
        ? SetupStep.select
        : !storage
        ? SetupStep.storage
        : null;
    ButtonRank rank(SetupStep step) =>
        step == next ? ButtonRank.primary : ButtonRank.secondary;
    final buttons = {
      SetupStep.enable: AppButton(
        AppStrings.openSystemSettings,
        rank: rank(SetupStep.enable),
        onPress: c.busyOutsideDeployment ? null : c.openInputMethodSettings,
      ),
      SetupStep.select: AppButton(
        AppStrings.chooseKeytao,
        rank: rank(SetupStep.select),
        onPress: c.busyOutsideDeployment || c.ime?['canShowPicker'] != true
            ? null
            : c.showInputMethodPicker,
      ),
      if (c.storage != null && !storage)
        SetupStep.storage: AppButton(
          AppStrings.openStoragePermission,
          rank: rank(SetupStep.storage),
          onPress: c.canOpenStorageSettings
              ? c.openStoragePermissionSettings
              : null,
        ),
    };
    return [
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s12,
        children: [
          _Step(AppStrings.enableKeytao, done: enabled),
          _Step(AppStrings.selectKeytao, done: selected),
          _Step(SetupStep.storage.title, done: storage),
        ],
      ),
      if (c.imeMessage case final message? when message.isNotEmpty)
        Builder(
          builder: (context) => Text(
            message,
            style: AppType.body.copyWith(color: AppPalette.of(context).muted),
          ),
        ),
      ActionBar(
        children: [
          ?buttons[next],
          for (final MapEntry(key: step, value: button) in buttons.entries)
            if (step != next) button,
          if (c.setupReady) _recheck(c),
        ],
      ),
    ];
  }
}

class _Step extends StatelessWidget {
  const _Step(this.label, {required this.done});
  final String label;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return MergeSemantics(
      child: Row(
        spacing: AppSpace.s12,
        children: [
          Icon(
            done ? AppIcons.circleCheck : AppIcons.circle,
            size: AppIconSize.normal,
            color: done ? palette.success : palette.muted,
          ),
          Expanded(child: Text(label, style: AppType.body)),
          Text(
            done ? '已完成' : '待完成',
            style: AppType.caption.copyWith(color: palette.muted),
          ),
        ],
      ),
    );
  }
}

/// The tile of a system card that has nothing left to do.
class _Tick extends StatelessWidget {
  const _Tick();

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: AppDecoration(
        color: palette.successBackground,
        radius: AppRadius.md,
      ),
      child: Icon(
        AppIcons.check,
        size: AppIconSize.normal,
        color: palette.successForeground,
      ),
    );
  }
}
