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
        Text(
          AppStrings.title,
          style: stacked ? AppType.page : AppType.pagePhone,
        ),
        Text(
          c.isIos
              ? AppStrings.iosOnboarding
              : c.isAndroid
              ? AppStrings.androidOnboarding
              : 'KeyTao ${c.info.appVersion}',
          style: AppType.body.copyWith(color: AppPalette.of(context).muted),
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
          ? AppDecoration(
              gradient: AppPalette.accentFill,
              highlight: palette.highlight,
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

/// Surface box for onboarding step details (radius 12, rows with 12 side padding).
class SetupBox extends StatelessWidget {
  const SetupBox({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.md,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          AppRadius.md - AppDecoration.borderWidth,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, child) in children.indexed)
              index == 0
                  ? child
                  : Stack(
                      children: [
                        child,
                        Positioned(
                          left: AppSpace.s16,
                          right: AppSpace.s16,
                          top: 0,
                          height: 1,
                          child: ColoredBox(color: palette.line),
                        ),
                      ],
                    ),
          ],
        ),
      ),
    );
  }
}

/// One row inside [SetupBox], matching `.onb-box .k-row` (12 px horizontal padding).
class SetupRow extends StatelessWidget {
  const SetupRow({
    super.key,
    required this.label,
    this.description,
    this.leading,
    this.control,
    this.below,
  });

  final String label;
  final String? description;
  final Widget? leading;
  final Widget? control;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: density.labelStyle.copyWith(color: palette.ink)),
        if (description case final desc? when desc.isNotEmpty)
          Text(
            desc,
            style: AppType.caption.copyWith(color: palette.mutedControl),
          ),
      ],
    );
    if (below case final below?) {
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s12,
          vertical: AppSpace.s8,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [text, below],
        ),
      );
    }
    final tall = description != null && description!.isNotEmpty;
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: tall ? density.rowTall : density.row,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s12,
          vertical: tall ? AppSpace.s8 : AppSpace.s4,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            spacing: AppSpace.s12,
            children: [
              ?leading,
              Expanded(child: text),
              if (control case final control?)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * .7,
                  ),
                  child: control,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
