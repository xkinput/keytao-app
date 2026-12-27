import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../about/logs_page.dart';
import '../settings/desktop_settings.dart' show DeployStepTile;
import 'scheme_picker.dart';

String setupStepTitle(SetupStep step) =>
    step == SetupStep.storage ? AppStrings.grantStorage : step.title;

/// What to do in one step, its state and its buttons.
class SetupStepBody extends StatelessWidget {
  const SetupStepBody({
    super.key,
    required this.controller,
    required this.step,
  });
  final AppController controller;
  final SetupStep step;

  bool get _done => step.isComplete(controller);
  bool get _works => step == SetupStep.install || step == SetupStep.deploy;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (step == SetupStep.finish && _done) return const _Ready();
    final messages = [
      if (c.isAndroid) ...[c.imeMessage, c.storage?['message'] as String?],
    ];
    final errors = {
      if (c.isMobile)
        c.error
      else ...[
        if (step == SetupStep.component) c.macosImeError,
        if (step == SetupStep.install) c.installError,
      ],
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s4,
          children: [for (final line in _guide) Text(line)],
        ),
        if (step == SetupStep.component)
          SettingGroup(
            children: [
              SettingTile(
                label: SetupStep.component.title,
                description:
                    (_done ? c.macosIme?.appPath : c.macosIme?.message) ??
                    (_done ? null : '未检测到 KeyTao 输入法组件'),
                control: StatusDot(
                  _done ? '已安装' : '未安装',
                  tone: _done ? Tone.success : Tone.warning,
                ),
              ),
            ],
          ),
        if (step == SetupStep.fullAccess && c.iosKeyboardEnabled && !_done)
          _KeyboardProbe(c),
        if (step == SetupStep.install) SetupSchemePicker(controller: c),
        for (final message in messages)
          if (message?.isNotEmpty == true)
            Text(
              message!,
              style: AppType.body.copyWith(color: AppPalette.of(context).muted),
            ),
        for (final error in errors)
          if (error?.isNotEmpty == true)
            SelectionArea(
              child: NoticeBanner(tone: Tone.error, title: error!),
            ),
        if (c.checkingStorage || _works && c.isInstalling)
          AppProgress(
            label:
                c.installProgress?.message ??
                (c.progress.isEmpty ? c.installButtonTitle : c.progress),
            value: c.installProgress == null
                ? c.installFraction
                : c.installProgress!.percent / 100,
          ),
        if (_works && c.deploySteps.isNotEmpty)
          SettingGroup(
            children: [
              for (final step in c.deploySteps)
                DeployStepTile(
                  step,
                  running:
                      step.state == DeployStepState.neutral &&
                      c.isDeploying &&
                      identical(step, c.deploySteps.last),
                ),
            ],
          ),
        ActionBar(
          children: [
            ?_action,
            AppButton(
              AppStrings.recheck,
              icon: AppIcons.refresh,
              onPress: c.busy ? null : c.refreshState,
            ),
            if (_works && c.operationLogCount > 0)
              AppButton(
                AppStrings.operationLogCount(c.operationLogCount),
                rank: ButtonRank.ghost,
                onPress: () => _openLogs(context),
              ),
          ],
        ),
      ],
    );
  }

  List<String> get _guide => switch (step) {
    SetupStep.enable when controller.isIos => const [
      AppStrings.iosAddKeyboard,
      AppStrings.iosChooseKeyboard,
    ],
    SetupStep.enable => const [AppStrings.enableDescription],
    SetupStep.fullAccess => const [
      AppStrings.iosEnableFullAccess,
      AppStrings.iosFullAccessDescription,
    ],
    SetupStep.select => const [AppStrings.selectDescription],
    SetupStep.storage => [controller.permissionDescription],
    SetupStep.install => const [AppStrings.installDescription],
    SetupStep.deploy => const [AppStrings.deployDescription],
    SetupStep.component => const ['安装 KeyTao 输入法组件后，重新检测安装状态。'],
    SetupStep.finish => const [AppStrings.finishSetupFirst],
  };

  /// The primary button until the step is done. Then 继续 is.
  Widget? get _action {
    final c = controller;
    Widget button(
      String label, {
      IconData? icon,
      bool busy = false,
      required VoidCallback? onPress,
    }) => AppButton(
      label,
      icon: icon,
      busy: busy,
      rank: _done ? ButtonRank.secondary : ButtonRank.primary,
      onPress: onPress,
    );
    return switch (step) {
      SetupStep.enable || SetupStep.fullAccess => button(
        AppStrings.openSystemSettings,
        onPress: c.busy ? null : c.openInputMethodSettings,
      ),
      SetupStep.select => button(
        AppStrings.chooseKeytao,
        onPress: c.busy || c.ime?['canShowPicker'] != true
            ? null
            : c.showInputMethodPicker,
      ),
      SetupStep.storage => button(
        AppStrings.authorizeStorage,
        onPress: c.canOpenStorageSettings
            ? c.openStoragePermissionSettings
            : null,
      ),
      SetupStep.component when !_done => button(
        '下载安装包',
        icon: AppIcons.externalLink,
        onPress: c.busy ? null : () => c.open('$repositoryUrl/releases'),
      ),
      SetupStep.install => button(
        c.installButtonTitle,
        icon: AppIcons.download,
        busy: c.isInstalling,
        onPress: c.canInstallDuringSetup ? c.install : null,
      ),
      SetupStep.deploy => button(
        AppStrings.deployScheme,
        icon: AppIcons.playerPlay,
        busy: c.isDeploying,
        onPress: c.canDeploy ? c.deploy : null,
      ),
      SetupStep.component || SetupStep.finish => null,
    };
  }

  /// The page of the shell, without the navigation that is not there yet.
  void _openLogs(BuildContext context) {
    final c = controller;
    if (c.bridgeReady) c.refreshLogs();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ListenableBuilder(
            listenable: c,
            builder: (_, _) => AmbientGround(
              child: LogsPage(controller: c, source: LogSource.operation),
            ),
          ),
        ),
      ),
    );
  }
}

/// iOS reports the full access of the keyboard only once it is typed with.
class _KeyboardProbe extends StatefulWidget {
  const _KeyboardProbe(this.controller);
  final AppController controller;

  @override
  State<_KeyboardProbe> createState() => _KeyboardProbeState();
}

class _KeyboardProbeState extends State<_KeyboardProbe> {
  final _text = TextEditingController();
  Timer? _timer;
  bool _checking = false;

  void _onFocus(bool focused) {
    _timer?.cancel();
    if (!focused) return;
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) => _check());
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      await widget.controller.refreshIosKeyboardStatus();
    } finally {
      _checking = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      const Text(AppStrings.iosGlobe),
      Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: _onFocus,
        child: AppTextField(
          label: AppStrings.testInput,
          controller: _text,
          onSubmitted: (_) => _check(),
        ),
      ),
    ],
  );
}

class _Ready extends StatelessWidget {
  const _Ready();

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      spacing: AppSpace.s16,
      children: [
        Container(
          width: 64,
          height: 64,
          alignment: Alignment.center,
          decoration: AppDecoration(
            color: palette.successBackground,
            radius: AppRadius.full,
          ),
          child: Icon(
            AppIcons.check,
            size: AppIconSize.large,
            color: palette.successForeground,
          ),
        ),
        const Text(
          '设置已就绪，点击完成开始使用 KeyTao。',
          textAlign: TextAlign.center,
          style: AppType.large,
        ),
      ],
    );
  }
}
