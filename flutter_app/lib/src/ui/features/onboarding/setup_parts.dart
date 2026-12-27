import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// The logo and the name of the app, with what is set up here.
class SetupBrand extends StatelessWidget {
  const SetupBrand(this.controller, {super.key, this.stacked = false});
  final AppController controller;

  /// The name below the logo.
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final size = stacked ? 64.0 : 48.0;
    final logo = Image.asset(
      logoAsset,
      width: size,
      height: size,
      filterQuality: FilterQuality.medium,
      excludeFromSemantics: true,
    );
    final name = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(AppStrings.title, style: stacked ? AppType.page : AppType.title),
        Text(
          c.isIos
              ? AppStrings.iosOnboarding
              : c.isAndroid
              ? AppStrings.androidOnboarding
              : 'KeyTao ${c.info.appVersion}',
          style: (stacked ? AppType.body : AppType.caption).copyWith(
            color: AppPalette.of(context).muted,
          ),
        ),
      ],
    );
    final badge = c.isAndroid
        ? StatusBadge(
            c.setupReady ? AppStrings.ready : AppStrings.needsSetup,
            tone: c.setupReady ? Tone.success : Tone.warning,
          )
        : null;
    return stacked
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s12,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [logo, ?badge],
              ),
              name,
            ],
          )
        : Row(
            spacing: AppSpace.s12,
            children: [
              logo,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s4,
                  children: [name, ?badge],
                ),
              ),
            ],
          );
  }
}

/// The number of a step, or the mark that it is done.
class SetupDot extends StatelessWidget {
  const SetupDot(
    this.number, {
    super.key,
    required this.done,
    required this.current,
  });
  final int number;
  final bool done, current;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      constraints: const BoxConstraints(
        minWidth: 32,
        maxWidth: 32,
        minHeight: 32,
      ),
      alignment: Alignment.center,
      decoration: done
          ? AppDecoration(color: palette.successBackground, radius: 16)
          : current
          ? const AppDecoration(
              gradient: AppPalette.accentFill,
              highlight: AppPalette.accentLight,
              radius: 16,
            )
          : AppDecoration(
              color: palette.tint,
              border: palette.controlBorder,
              radius: 16,
            ),
      child: done
          ? Icon(
              AppIcons.check,
              size: AppIconSize.small,
              color: palette.successForeground,
            )
          : Text(
              '$number',
              textScaler: TextScaler.noScaling,
              style: AppType.strong.copyWith(
                color: current ? AppPalette.onAccent : palette.ink,
              ),
            ),
    );
  }
}

/// How many of the steps are behind.
class SetupProgress extends StatelessWidget {
  const SetupProgress(this.at, this.count, {super.key});
  final int at, count;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Semantics(
      container: true,
      label: '进度',
      value: '$at / $count',
      excludeSemantics: true,
      child: Row(
        spacing: AppSpace.s12,
        children: [
          Text('$at / $count', style: AppType.label.merge(AppType.tabular)),
          Expanded(
            child: Row(
              spacing: AppSpace.s4,
              children: [
                for (var i = 0; i < count; i++)
                  Expanded(
                    child: Container(
                      height: 4,
                      decoration: i < at
                          ? const AppDecoration(
                              gradient: AppPalette.accentFill,
                              radius: AppRadius.full,
                            )
                          : AppDecoration(
                              color: palette.track,
                              radius: AppRadius.full,
                            ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
