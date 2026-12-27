import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import 'scheme_picker.dart';
import 'setup_parts.dart';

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
    final slop = c.isMobile ? touchSlop(context).top : 0.0;
    final deployRows = _deployRows(context, c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s4,
              children: [for (final line in _guide) Text(line)],
            ),
            if (step == SetupStep.component)
              SetupBox(
                children: [
                  SetupRow(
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
            if (step == SetupStep.install) SetupSchemePicker(controller: c),
            for (final message in messages)
              if (message?.isNotEmpty == true)
                Text(
                  message!,
                  style: AppType.body.copyWith(
                    color: AppPalette.of(context).muted,
                  ),
                ),
            for (final error in errors)
              if (error?.isNotEmpty == true)
                SelectionArea(
                  child: NoticeBanner(
                    tone: Tone.error,
                    title: error!,
                    actions: [
                      if (step == SetupStep.install && !c.canInstallDuringSetup)
                        AppButton(
                          '重试',
                          icon: AppIcons.refresh,
                          onPress: c.releaseLoading ? null : c.refreshRelease,
                        ),
                    ],
                  ),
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
            if (deployRows.isNotEmpty) SetupBox(children: deployRows),
          ],
        ),
        if (_hasActions) ...[
          SizedBox(height: AppSpace.s16 - slop),
          ActionBar(
            children: [
              ?_action,
              if (c.isMobile || step == SetupStep.component)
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
      ],
    );
  }

  bool get _hasActions =>
      _action != null ||
      controller.isMobile ||
      step == SetupStep.component ||
      (_works && controller.operationLogCount > 0);

  List<Widget> _deployRows(BuildContext context, AppController c) {
    if (!_works) return const [];
    final palette = AppPalette.of(context);
    if (c.deploySteps.isNotEmpty) {
      return [
        for (final item in c.deploySteps)
          SetupRow(
            label: item.message,
            leading:
                item.state == DeployStepState.neutral &&
                    c.isDeploying &&
                    identical(item, c.deploySteps.last)
                ? const Spinner(size: AppIconSize.normal)
                : Icon(
                    switch (item.state) {
                      DeployStepState.ok => AppIcons.circleCheck,
                      DeployStepState.failed => AppIcons.circleX,
                      DeployStepState.neutral => AppIcons.circle,
                    },
                    size: AppIconSize.normal,
                    color: switch (item.state) {
                      DeployStepState.ok => palette.success,
                      DeployStepState.failed => palette.error,
                      DeployStepState.neutral => palette.muted,
                    },
                  ),
          ),
      ];
    }
    if (step != SetupStep.deploy) return const [];
    final names = <String>[
      if (c.installedPackages.isNotEmpty)
        for (final pkg in c.installedPackages) schemeDisplayName(pkg.schemeKey)
      else if (c.local?.schemas.isNotEmpty == true)
        schemes[c.schemeFamily] ?? schemeDisplayName(c.local!.schemas.first),
      if (c.addon?.installed == true) 'Easy English',
    ];
    final seen = <String>{};
    return [
      for (final name in names)
        if (seen.add(name))
          SetupRow(
            label: name,
            leading: Icon(
              _done ? AppIcons.circleCheck : AppIcons.circle,
              size: AppIconSize.normal,
              color: _done ? palette.success : palette.muted,
            ),
          ),
    ];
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
        c.isInstalling && c.installProgress?.stage == 'download'
            ? '下载中…'
            : c.installButtonTitle,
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

  /// Opens the operation logs dialog above onboarding.
  void _openLogs(BuildContext context) {
    final c = controller;
    unawaited(
      showAppDialog<void>(
        context,
        builder: (context) {
          final palette = AppPalette.of(context);
          final entries = c.operationLogs;
          return DialogPane(
            title: AppStrings.operationLogs,
            actions: [
              AppButton(
                AppStrings.close,
                onPress: () => Navigator.pop(context),
              ),
            ],
            child: entries.isEmpty
                ? Text(
                    AppStrings.noLogs,
                    style: AppType.body.copyWith(color: palette.muted),
                  )
                : SelectionArea(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: AppSpace.s8,
                      children: [
                        for (final line in entries)
                          Text(
                            line,
                            style: AppType.body
                                .merge(AppType.tabular)
                                .copyWith(
                                  color:
                                      line.contains('ERROR') ||
                                          line.contains('失败')
                                      ? palette.error
                                      : line.contains('部署完成')
                                      ? palette.success
                                      : palette.ink,
                                ),
                          ),
                      ],
                    ),
                  ),
          );
        },
      ),
    );
  }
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
