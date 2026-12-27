import 'package:flutter/widgets.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'widgets.dart';

/// Whether [DeploySteps] shows work that still runs.
bool showsActiveDeploySteps(AppController controller) =>
    controller.deploySteps.isNotEmpty &&
    (controller.isDeploying ||
        (controller.busy && controller.hasPackageDeployProgress));

class InstallProgressView extends StatelessWidget {
  const InstallProgressView({
    super.key,
    this.progress,
    this.fraction,
    this.message,
  });
  final InstallProgressDto? progress;
  final double? fraction;
  final String? message;
  @override
  Widget build(BuildContext context) {
    final value = progress == null
        ? fraction
        : progress!.percent.clamp(0, 100) / 100;
    final text = progress?.message ?? message;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (value == null)
          const FProgress()
        else
          FDeterminateProgress(value: value.clamp(0, 1)),
        if (text != null) ...[
          const SizedBox(height: 8),
          Semantics(liveRegion: true, child: Text(text)),
        ],
      ],
    );
  }
}

class DeploySteps extends StatelessWidget {
  const DeploySteps({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final step in controller.deploySteps)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (step.state == DeployStepState.neutral &&
                  controller.isDeploying &&
                  identical(step, controller.deploySteps.last))
                const SizedBox.square(dimension: 18, child: FCircularProgress())
              else
                Icon(
                  switch (step.state) {
                    DeployStepState.ok => AppIcons.circleCheck,
                    DeployStepState.failed => AppIcons.circleX,
                    DeployStepState.neutral => AppIcons.refresh,
                  },
                  size: 18,
                  color: _color(context, step.state),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  step.message,
                  style: TextStyle(color: _color(context, step.state)),
                ),
              ),
            ],
          ),
        ),
    ],
  );
  Color _color(BuildContext context, DeployStepState state) => switch (state) {
    DeployStepState.ok => successColor(context),
    DeployStepState.failed => context.theme.colors.destructive,
    DeployStepState.neutral => context.theme.colors.mutedForeground,
  };
}

class OperationLogButton extends StatelessWidget {
  const OperationLogButton({
    super.key,
    required this.controller,
    this.sidebar = false,
  });
  final AppController controller;
  final bool sidebar;
  @override
  Widget build(BuildContext context) {
    final label = AppStrings.operationLogCount(controller.operationLogCount);
    void openLogs() => showFDialog<void>(
      context: context,
      builder: (context, _, animation) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) => AppDialog(
          title: AppStrings.operationLogs,
          animation: animation,
          scrollable: false,
          actions: [
            ActionButton(
              AppStrings.clearOperationLogs,
              onPress: controller.isAndroid && controller.operationLogs.isEmpty
                  ? null
                  : controller.clearOperationLogs,
            ),
            ActionButton(
              AppStrings.close,
              primary: true,
              onPress: () => Navigator.pop(context),
            ),
          ],
          child: Builder(
            builder: (dialogContext) {
              final mq = MediaQuery.of(dialogContext);
              final logH = (mq.size.height - mq.padding.vertical - mq.viewInsets.bottom - 200)
                  .clamp(140.0, 400.0);
              return SizedBox(
                width: 600,
                child: LogLines(
                  lines: controller.operationLogs,
                  storageKey: 'operationLogs',
                  height: logH,
                  colorCoded: true,
                ),
              );
            },
          ),
        ),
      ),
    );
    if (sidebar) {
      return ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: FButton(
          variant: FButtonVariant.ghost,
          onPress: openLogs,
          prefix: const Icon(AppIcons.fileDescription, size: 18),
          child: Text(label),
        ),
      );
    }
    return ActionButton(
      label,
      icon: AppIcons.fileDescription,
      onPress: openLogs,
    );
  }
}
