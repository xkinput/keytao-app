import 'dart:ui' show PointerDeviceKind;

import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show Spinner;
import 'editor_parts.dart' show StillWhenCovered;
import 'keyboard_editor.dart';
import 'keyboard_library_page.dart';
import 'keyboard_pictures.dart';
import 'toolbar_buttons.dart';
import 'toolbar_editor.dart';

export 'feedback_section.dart';

/// 键盘 on the skin page: the keyboards and, on phones and tablets, their
/// switches and the toolbar.
class KeyboardSection extends StatelessWidget {
  const KeyboardSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => StillWhenCovered(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        _Keyboards(controller: controller),
        if (controller.isMobile) ...[
          _Switches(controller: controller),
          SettingGroup(
            children: [
              SettingTile.action(
                key: const ValueKey('mobile-toolbar-editor-button'),
                icon: AppIcons.gridDots,
                label: '候选工具栏',
                description: mobileToolbarSummary(
                  controller.mobileToolbarButtons,
                ),
                onPress: _settingsReady(controller)
                    ? () => showMobileToolbarEditor(
                        context,
                        controller: controller,
                      )
                    : null,
              ),
            ],
          ),
          _Reset(controller: controller),
        ],
      ],
    ),
  );
}

/// The switches and the reset for the old settings card, which goes when all
/// pages are rebuilt.
class KeyboardSwitches extends StatelessWidget {
  const KeyboardSwitches({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: [
      _Switches(controller: controller),
      _Reset(controller: controller),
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

  Future<void> _apply(KeyboardSummaryDto keyboard) async {
    setState(() => _applying = keyboard.id);
    // The page shows the error of the controller when this fails.
    final done = await widget.controller.applyKeyboardProfile(keyboard.id);
    if (!mounted) return;
    setState(() => _applying = null);
    if (done) showToast(context, '已切换为 ${keyboard.name}');
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final free = !c.busy && _applying == null;
    final recommended = {for (final board in c.recommendedKeyboards) board.id};
    final boards = [
      ...c.keyboards.where((board) => recommended.contains(board.id)),
      ...c.keyboards.where((board) => !recommended.contains(board.id)),
    ];
    final theme = keyboardPreviewTheme(context, c);
    final schemeName = keyboardSchemeName(c);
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
            children: [
              for (final board in boards)
                (width) => _PictureCard(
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
                      : () => _apply(board),
                  onEdit: free
                      ? () => openKeyboardEditor(context, c, id: board.id)
                      : null,
                  picture: KeyboardThumb(
                    controller: c,
                    theme: theme,
                    schemeName: schemeName,
                    keyboard: board,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// One row to swipe on a phone, a grid from there on.
class _CardRow extends StatelessWidget {
  const _CardRow({super.key, required this.children});

  /// Each takes its width: the cards of a row are measured to be equally high.
  final List<Widget Function(double width)> children;

  @override
  Widget build(BuildContext context) {
    if (WidthClass.of(context) == WidthClass.compact) {
      return ScrollConfiguration(
        // A mouse has to reach the end of the row in a narrow window too.
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: PointerDeviceKind.values.toSet(),
          scrollbars: false,
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [for (final child in children) child(152)],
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
  });
  final double width;
  final String name;
  final bool recommended, current, busy;
  final VoidCallback? onPress, onEdit;
  final Widget picture;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox(
      width: width,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Pressable(
            label: recommended ? '$name，推荐' : name,
            radius: AppRadius.lg,
            selected: current,
            exclusive: true,
            checked: current,
            onPress: onPress,
            builder: (context, state) => Container(
              decoration: AppDecoration(
                color: palette.surfaceFill,
                gradient: current ? palette.softFill : null,
                border: state == PressState.hovered
                    ? palette.controlBorder
                    : palette.line,
                radius: AppRadius.lg,
              ),
              foregroundDecoration: current
                  ? BoxDecoration(
                      border: Border.all(color: palette.accentUi, width: 2),
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                    )
                  : null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(AppRadius.lg - 1),
                    ),
                    child: SizedBox(
                      height: width * 104 / 160,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          picture,
                          if (busy || current)
                            Positioned(
                              right: AppSpace.s8,
                              bottom: AppSpace.s8,
                              child: _Mark(busy: busy),
                            ),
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
                  Padding(
                    padding: const EdgeInsets.all(AppSpace.s12),
                    child: Text(
                      name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.strong.copyWith(
                        color: current ? palette.onAccentSoft : palette.ink,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            right: AppSpace.s8,
            top: AppSpace.s8,
            child: _EditButton(name: name, onPress: onEdit),
          ),
        ],
      ),
    );
  }
}

/// Keeps what lies on a picture readable.
class _Solid extends StatelessWidget {
  const _Solid({required this.radius, this.shadows = const [], this.child});
  final double radius;
  final List<BoxShadow> shadows;
  final Widget? child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: AppDecoration(
      color: AppPalette.of(context).surface,
      shadows: shadows,
      radius: radius,
    ),
    child: child,
  );
}

/// The pencil on a card: 28 to see, 44 to touch.
class _EditButton extends StatelessWidget {
  const _EditButton({required this.name, required this.onPress});
  final String name;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final label = '$name，详情与编辑';
    return FTooltip(
      tipBuilder: (_, _) => Text(label),
      child: Pressable(
        label: label,
        radius: AppRadius.full,
        onPress: onPress,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          return SizedBox.square(
            dimension: AppDensity.of(context).isTouch ? 44 : 28,
            child: Align(
              alignment: AlignmentDirectional.topEnd,
              child: SizedBox.square(
                dimension: 28,
                child: _Solid(
                  radius: AppRadius.full,
                  shadows: palette.shadowThumb,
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
    width: 24,
    height: 24,
    alignment: Alignment.center,
    decoration: const AppDecoration(
      gradient: AppPalette.accentFill,
      radius: AppRadius.full,
    ),
    child: busy
        ? const Spinner(size: AppIconSize.small, color: AppPalette.onAccent)
        : const Icon(
            AppIcons.check,
            size: AppIconSize.small,
            color: AppPalette.onAccent,
          ),
  );
}
