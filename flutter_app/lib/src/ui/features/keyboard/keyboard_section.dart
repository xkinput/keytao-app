import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'keyboard_editor.dart';
import 'keyboard_library_page.dart';
import 'keyboard_pictures.dart';

export 'feedback_section.dart';

/// 键盘 on the skin page: the keyboards and, on phones and tablets, their
/// switches.
class KeyboardSection extends StatelessWidget {
  const KeyboardSection({
    super.key,
    required this.controller,
    this.boardsOnly = false,
  });
  final AppController controller;
  final bool boardsOnly;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: [
      _Keyboards(controller: controller),
      if (!boardsOnly && controller.isMobile) ...[
        _Switches(controller: controller),
        _Reset(controller: controller),
      ],
    ],
  );
}

bool _settingsReady(AppController c) =>
    c.androidSettings != null && !c.busyOutsideDeployment;

class _Switches extends StatelessWidget {
  const _Switches({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final settings = controller.androidSettings;
    final ready = _settingsReady(controller);
    Widget toggle(String label, String field, bool value) => SettingTile(
      label: label,
      enabled: ready,
      control: AppSwitch(
        key: ValueKey('mobile-toggle-$field'),
        label: label,
        value: value,
        onChanged: ready
            ? (value) => controller.saveAndroid({field: value})
            : null,
      ),
    );
    return SettingGroup(
      title: '键盘开关',
      children: [
        toggle('键角提示', 'keyHintVisible', settings?.keyHintVisible ?? true),
        if (controller.currentKeyboardHasMnemonics)
          toggle(
            '开启键盘助记',
            'mnemonicHintsEnabled',
            settings?.mnemonicHintsEnabled ?? false,
          ),
        toggle(
          '常驻数字行',
          'numberRowEnabled',
          settings?.numberRowEnabled ?? false,
        ),
        toggle(
          '按键预览气泡',
          'keyPreviewEnabled',
          settings?.keyPreviewEnabled ?? true,
        ),
      ],
    );
  }
}

/// Progress, failure-with-retry, and missing-model banner for the on-demand
/// handwriting model on Android and iPhone. Renders nothing on desktop.
class HandwritingModelBanner extends StatelessWidget {
  const HandwritingModelBanner({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    if (!controller.supportsHandwritingModel) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([controller, controller.progressListenable]),
      builder: (context, _) {
        if (controller.isDownloadingHandwritingModel) {
          return NoticeBanner(
            key: const ValueKey('handwriting-model-downloading-banner'),
            tone: Tone.accent,
            icon: AppIcons.download,
            title: '正在下载手写模型',
            actions: [
              AppButton(
                AppStrings.cancel,
                key: const ValueKey('handwriting-model-cancel-button'),
                icon: AppIcons.x,
                onPress: controller.cancelHandwritingModelDownload,
              ),
            ],
            child: Padding(
              padding: const EdgeInsets.only(top: AppSpace.s8),
              child: AppProgress(
                label: controller.handwritingModelProgressLabel,
                value: controller.handwritingModelProgressFraction,
              ),
            ),
          );
        }
        if (controller.handwritingModelError case final error?) {
          return NoticeBanner(
            key: const ValueKey('handwriting-model-error-banner'),
            tone: Tone.error,
            title: '手写模型下载失败',
            description: error,
            actions: [
              AppButton(
                '重试',
                key: const ValueKey('handwriting-model-retry-button'),
                rank: ButtonRank.primary,
                onPress: controller.downloadHandwritingModel,
              ),
            ],
            onDismiss: controller.clearHandwritingModelError,
          );
        }
        if (controller.currentKeyboardHasHandwriting &&
            controller.handwritingModel?.state == 'missing') {
          return NoticeBanner(
            key: const ValueKey('handwriting-model-missing-banner'),
            tone: Tone.warning,
            title: '手写模型尚未下载',
            actions: [
              AppButton(
                AppStrings.download,
                key: const ValueKey('handwriting-model-download-button'),
                rank: ButtonRank.primary,
                onPress: controller.downloadHandwritingModel,
              ),
            ],
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

/// 恢复移动端键盘默认设置, also at the end of the phone settings.
Future<void> resetMobileKeyboard(
  BuildContext context,
  AppController controller,
) async {
  if (await confirm(
    context,
    title: '恢复移动端键盘默认设置？',
    text:
        '键盘会换回标准 26 键，键盘开关、尺寸、手势、标点与换行、英文模式、剪贴板、震动、'
        '按键音的开关和音量会恢复默认。候选工具栏、按键音效、自制键盘和常用短语会保留。',
    ok: '恢复默认',
    danger: true,
  )) {
    await controller.resetAndroidSettings();
  }
}

class _Reset extends StatelessWidget {
  const _Reset({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: AppButton(
      AppStrings.resetMobileKeyboard,
      key: const ValueKey('mobile-keyboard-reset'),
      icon: AppIcons.refresh,
      onPress: _settingsReady(controller)
          ? () => resetMobileKeyboard(context, controller)
          : null,
    ),
  );
}

/// 键盘方案: a picture of each keyboard to switch with one press.
class _Keyboards extends StatefulWidget {
  const _Keyboards({required this.controller});
  final AppController controller;

  @override
  State<_Keyboards> createState() => _KeyboardsState();
}

class _KeyboardsState extends State<_Keyboards> {
  /// The keyboard that is being switched to.
  String? _applying;

  Future<void> _apply(
    KeyboardSummaryDto keyboard, {
    KeyboardVariantSummaryDto? variant,
  }) async {
    final targetId = variant?.id ?? keyboard.id;
    final label = variant == null
        ? keyboard.name
        : keyboardVariantDisplayName(keyboard.name, variant.name);
    setState(() => _applying = keyboard.id);
    // The page shows the error of the controller when this fails.
    final done = await widget.controller.applyKeyboardProfile(targetId);
    if (!mounted) return;
    setState(() => _applying = null);
    if (done) showToast(context, '已切换为 $label');
  }

  Future<void> _reapply(String targetId) async {
    setState(() => _applying = keyboardBaseId(targetId));
    final done = await widget.controller.applyKeyboardProfile(targetId);
    if (!mounted) return;
    setState(() => _applying = null);
    if (done) showToast(context, '已重新应用键盘');
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final free = !c.busy && _applying == null;
    final recommended = {
      for (final board in c.recommendedKeyboards) keyboardBaseId(board.id),
    };
    final boards = c.displayedKeyboards;
    final fallbackProblem = c.activeKeyboardFallbackProblem;
    final iosAccessHint =
        c.iosKeyboardCannotReadSharedData &&
        c.keyboards.any((k) => k.current && k.id != 'keytao.qwerty26');
    final theme = keyboardPreviewTheme(context, c);
    final schemeName = keyboardSchemeName(c);
    final reapplyTarget = fallbackProblem?.requestedId == null
        ? null
        : fallbackProblem!.requestedVariant?.isNotEmpty == true
        ? '${fallbackProblem.requestedId}#${fallbackProblem.requestedVariant}'
        : fallbackProblem.requestedId;
    return PageSection(
      key: const ValueKey('mobile-keyboard-library'),
      title: '键盘方案',
      trailing: [
        AppButton(
          '更多键盘',
          key: const ValueKey('keyboard-library-more-button'),
          onPress: free ? () => openKeyboardLibrary(context, c) : null,
        ),
      ],
      children: [
        if (fallbackProblem != null)
          NoticeBanner(
            key: const ValueKey('keyboard-fallback-notice'),
            tone: Tone.warning,
            title: fallbackProblem.message,
            actions: [
              if (fallbackProblem.canReapply && reapplyTarget != null)
                AppButton(
                  '重新应用',
                  key: const ValueKey('keyboard-fallback-reapply'),
                  onPress: free ? () => _reapply(reapplyTarget) : null,
                ),
            ],
          ),
        if (iosAccessHint)
          NoticeBanner(
            key: const ValueKey('ios-keyboard-access-notice'),
            tone: Tone.warning,
            title: '开启「允许完全访问」后，键盘才能使用自定义键盘与主题',
            actions: [
              AppButton(
                AppStrings.openSystemSettings,
                onPress: free ? c.openInputMethodSettings : null,
              ),
            ],
          ),
        if (c.showHandwritingModelBanner)
          HandwritingModelBanner(controller: c),
        if (boards.isEmpty)
          // The list also stays empty when it could not be read, and then an
          // endless animation would keep the App busy.
          const TickerMode(
            enabled: false,
            child: AppCard(children: [Skeleton(label: '正在加载键盘方案…')]),
          )
        else
          _CardRow(
            key: const ValueKey('keyboard-profile-grid'),
            current: boards.indexWhere((board) => board.current),
            children: [
              for (final board in boards)
                (width) {
                  final shown = c.shownKeyboardVariant(board);
                  return _PictureCard(
                    key: ValueKey('keyboard-card-${board.id}'),
                    width: width,
                    name: board.name,
                    recommended: recommended.contains(board.id),
                    current: board.current,
                    busy: _applying == board.id,
                    onPress: !free
                        ? null
                        : board.current
                        ? () {}
                        : () => _apply(board, variant: shown),
                    onEdit: free
                        ? () => openKeyboardEditor(
                            context,
                            c,
                            id: shown?.id ?? board.id,
                          )
                        : null,
                    variantPill: KeyboardVariantPill.forKeyboard(
                      controller: c,
                      keyboard: board,
                      current: shown,
                      enabled: free,
                      onApply: (next) => _apply(board, variant: next),
                    ),
                    picture: ExcludeSemantics(
                      child: Container(
                        decoration: BoxDecoration(
                          color: AppPalette.of(context).stageFill,
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(AppRadius.md),
                          ),
                        ),
                        child: FittedBox(
                          child: KeyboardPicture(
                            controller: c,
                            theme: theme,
                            schemeName: schemeName,
                            layoutJson:
                                shown?.previewLayoutJson ??
                                board.previewLayoutJson,
                            mnemonics: showsMnemonics(board, variant: shown),
                          ),
                        ),
                      ),
                    ),
                  );
                },
            ],
          ),
      ],
    );
  }
}

/// One row to swipe on a phone, a grid from there on.
class _CardRow extends StatefulWidget {
  const _CardRow({super.key, required this.children, this.current = -1});

  /// Each takes its width: the cards of a row are measured to be equally high.
  final List<Widget Function(double width)> children;

  /// The current keyboard, scrolled into view on a phone.
  final int current;

  @override
  State<_CardRow> createState() => _CardRowState();
}

class _CardRowState extends State<_CardRow> {
  static const _phoneWidth = 152.0;

  late final _scroll = ScrollController(
    initialScrollOffset:
        math.max(0, widget.current) * (_phoneWidth + AppSpace.s12),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final children = widget.children;
    if (WidthClass.of(context) == WidthClass.compact) {
      return ScrollConfiguration(
        // A mouse has to reach the end of the row in a narrow window too.
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: PointerDeviceKind.values.toSet(),
          scrollbars: false,
        ),
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [for (final child in children) child(_phoneWidth)],
            ),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        const gap = AppSpace.s12;
        final least = MediaQuery.textScalerOf(context).scale(120);
        final columns = ((box.maxWidth + gap) / (least + gap)).floor().clamp(
          2,
          4,
        );
        final width = ((box.maxWidth + gap) / columns - gap).floorToDouble();
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: gap,
          children: [
            for (var start = 0; start < children.length; start += columns)
              IntrinsicHeight(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [
                    for (final child in children.skip(start).take(columns))
                      child(width),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _PictureCard extends StatelessWidget {
  const _PictureCard({
    super.key,
    required this.width,
    required this.name,
    required this.recommended,
    required this.current,
    required this.busy,
    required this.onPress,
    required this.onEdit,
    required this.picture,
    this.variantPill,
  });
  final double width;
  final String name;
  final bool recommended, current, busy;
  final VoidCallback? onPress, onEdit;
  final Widget picture;
  final Widget? variantPill;

  static double _nameHeight(BuildContext context) {
    final density = AppDensity.of(context);
    const style = AppType.body;
    final line = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    return math.max(
      density.isTouch ? 56 : 48,
      line * style.height! * 2 + AppSpace.s4,
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context), touch = AppDensity.of(context).isTouch;
    const corner = Radius.circular(AppRadius.md);
    return SizedBox(
      width: width,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Pressable(
            label: recommended ? '$name，推荐' : name,
            radius: AppRadius.md,
            selected: current,
            exclusive: true,
            checked: current,
            onPress: onPress,
            builder: (context, state) => Container(
              decoration: AppDecoration(
                color: palette.surfaceFill,
                gradient: current ? palette.softFill : null,
                border: palette.line,
                highlight: palette.highlight,
                radius: AppRadius.md,
              ),
              foregroundDecoration:
                  !current &&
                      (state == PressState.hovered ||
                          state == PressState.pressed)
                  ? BoxDecoration(
                      borderRadius: const BorderRadius.all(corner),
                      border: Border.all(color: palette.controlBorder),
                    )
                  : null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AspectRatio(
                    aspectRatio: KeyboardThumb.ratio,
                    child: ClipRRect(
                      borderRadius: const BorderRadius.vertical(top: corner),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          picture,
                          if (recommended)
                            const PositionedDirectional(
                              start: AppSpace.s8,
                              top: AppSpace.s8,
                              child: _Solid(
                                radius: AppRadius.xs,
                                child: StatusBadge('推荐', tone: Tone.accent),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  Container(
                    height: _nameHeight(context),
                    alignment: AlignmentDirectional.centerStart,
                    padding: EdgeInsets.symmetric(
                      horizontal: touch ? AppSpace.s12 : AppSpace.s8,
                    ),
                    child: Text(
                      name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.body.copyWith(
                        color: current ? palette.onAccentSoft : palette.ink,
                        fontWeight: current ? FontWeight.w600 : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (busy || current)
            Positioned(
              right: AppSpace.s8,
              bottom:
                  _nameHeight(context) + AppSpace.s8 + AppDecoration.borderWidth,
              child: IgnorePointer(child: _Mark(busy: busy)),
            ),
          if (variantPill case final pill?)
            PositionedDirectional(
              start: 0,
              bottom: _nameHeight(context) + AppDecoration.borderWidth,
              end: 36,
              child: Align(
                alignment: AlignmentDirectional.bottomStart,
                child: pill,
              ),
            ),
          Positioned(
            right: touch ? 1 : 5,
            top: touch ? 1 : 5,
            child: _EditButton(name: name, onPress: onEdit),
          ),
          if (current)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: const BorderRadius.all(corner),
                    border: Border.all(color: palette.accentUi, width: 2),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Keeps what lies on a picture readable.
class _Solid extends StatelessWidget {
  const _Solid({required this.radius, this.child});
  final double radius;
  final Widget? child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: AppDecoration(
      color: AppPalette.of(context).surface,
      radius: radius,
    ),
    child: child,
  );
}

/// The pencil on a card: 24/28 to see, 44 to touch.
class _EditButton extends StatelessWidget {
  const _EditButton({required this.name, required this.onPress});
  final String name;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final label = '$name，详情与编辑';
    final touch = AppDensity.of(context).isTouch;
    return FTooltip(
      tipBuilder: (_, _) => Text(label),
      child: Pressable(
        label: label,
        radius: AppRadius.full,
        onPress: onPress,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          final circle = touch ? 28.0 : 24.0;
          return SizedBox.square(
            dimension: touch ? 44 : 24,
            child: Center(
              child: Container(
                width: circle,
                height: circle,
                alignment: Alignment.center,
                decoration: AppDecoration(
                  color: palette.opaque.surfaceFill,
                  border: palette.line,
                  radius: AppRadius.full,
                ),
                child: Icon(
                  AppIcons.pencil,
                  size: AppIconSize.small,
                  color: switch (state) {
                    PressState.disabled => palette.unselected,
                    PressState.idle => palette.muted,
                    _ => palette.ink,
                  },
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// The round check on the keyboard in use, or the spinner while it changes.
class _Mark extends StatelessWidget {
  const _Mark({required this.busy});
  final bool busy;

  @override
  Widget build(BuildContext context) => Container(
    width: 20,
    height: 20,
    alignment: Alignment.center,
    decoration: AppDecoration(
      gradient: AppPalette.accentFill,
      shadows: AppPalette.of(context).shadowThumb,
      radius: AppRadius.full,
    ),
    child: busy
        ? const Spinner(size: 14, color: AppPalette.onAccent)
        : const Icon(
            AppIcons.check,
            size: AppIconSize.small,
            color: AppPalette.onAccent,
          ),
  );
}
