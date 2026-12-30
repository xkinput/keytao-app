import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart'
    show activeVariantOf, keyboardBaseId;
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../mobile_keyboard_preview.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/theme_background_preview.dart'
    show themeBackgroundCacheHeight, themeBackgroundCacheWidth;

/// The saved input theme for pictures of a keyboard. [dark] picks a side of
/// it, otherwise the setting decides.
Map<String, dynamic> keyboardPreviewTheme(
  BuildContext context,
  AppController controller, {
  bool? dark,
}) {
  final ui = controller.uiSettings;
  final accent = AppPalette.accent.toARGB32() & 0xFFFFFF;
  return controller.cachedCandidatePanelPreview(
    colorScheme: switch (dark) {
      null => ui?.colorScheme ?? UiColorSchemeDto.auto,
      true => UiColorSchemeDto.dark,
      false => UiColorSchemeDto.light,
    },
    accentColor:
        ui?.accentColor ?? '#${accent.toRadixString(16).padLeft(6, '0')}',
    cornerRadius: ui?.cornerRadius,
    backgroundColor: ui?.backgroundColor ?? '',
    fontSize: ui?.fontSize ?? 18,
    systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
  );
}

/// The name on the space bar.
String keyboardSchemeName(AppController controller) =>
    controller.currentSchemaName ??
    controller.installedPackageFor(controller.activeSchemeKey)?.displayName ??
    schemeDisplayName(controller.activeSchemeKey);

/// Whether a picture of [keyboard] (or its [variant]) shows its mnemonics:
/// only on the two keyboards that are made for them.
bool showsMnemonics(
  KeyboardSummaryDto keyboard, {
  KeyboardVariantSummaryDto? variant,
}) {
  final has = variant?.hasMnemonics ?? keyboard.hasMnemonics;
  final base = keyboardBaseId(keyboard.id);
  return has && (base == 'keytao.keytao26' || base == 'keytao.keydo30');
}

/// The keys of a layout as wide as on a phone, for a `PreviewStage` or a
/// thumbnail. It keeps what it has drawn until something in it changes.
class KeyboardPicture extends StatefulWidget {
  const KeyboardPicture({
    super.key,
    required this.controller,
    required this.theme,
    required this.schemeName,
    required this.layoutJson,
    required this.mnemonics,
    this.radius = AppRadius.md,
    this.backgroundCacheWidth,
    this.backgroundCacheHeight,
    this.repaintBoundary = true,
  });

  final AppController controller;
  final Map<String, dynamic> theme;
  final String schemeName, layoutJson;
  final bool mnemonics;
  final double radius;
  final int? backgroundCacheWidth;
  final int? backgroundCacheHeight;
  final bool repaintBoundary;

  @override
  State<KeyboardPicture> createState() => _KeyboardPictureState();
}

class _KeyboardPictureState extends State<KeyboardPicture> {
  Widget? _drawn;

  @override
  void didUpdateWidget(KeyboardPicture old) {
    super.didUpdateWidget(old);
    if (!identical(old.theme, widget.theme) ||
        old.schemeName != widget.schemeName ||
        old.layoutJson != widget.layoutJson ||
        old.mnemonics != widget.mnemonics ||
        old.radius != widget.radius ||
        old.backgroundCacheWidth != widget.backgroundCacheWidth ||
        old.backgroundCacheHeight != widget.backgroundCacheHeight ||
        old.repaintBoundary != widget.repaintBoundary) {
      _drawn = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_drawn case final cached?) return cached;
    final preview = MobileKeyboardPreview(
      theme: widget.theme,
      userRoot: widget.controller.info.userRoot,
      schemeName: widget.schemeName,
      layoutJsonOverride: widget.layoutJson,
      spaceVoiceAvailable: widget.controller.previewSpaceVoiceAvailable,
      mnemonicHintsOverride: widget.mnemonics,
      showToolbar: false,
      fullHeight: true,
      backgroundCacheWidth: widget.backgroundCacheWidth,
      backgroundCacheHeight: widget.backgroundCacheHeight,
      staticPaint: !widget.repaintBoundary,
    );
    return _drawn = PhoneFrame(
      radius: widget.radius,
      child: widget.repaintBoundary ? RepaintBoundary(child: preview) : preview,
    );
  }
}

/// Draws a keyboard at phone width. With [deviceHeight], Android and iOS keep
/// this device's screen height so live previews match the docked keyboard;
/// thumbnails, dialogs and desktop keep the layout's own height.
class PhoneFrame extends StatelessWidget {
  const PhoneFrame({
    super.key,
    required this.child,
    this.radius = AppRadius.md,
    this.deviceHeight = false,
  });
  final Widget child;
  final double radius;
  final bool deviceHeight;

  // Height 0 keeps MobileKeyboardPreview on the layout's own height (e.g.
  // 238 dp for 4-row boards, 300 dp for 5-row layouts) rather than clamping
  // adaptive layouts down to a docked screen height.
  static const _phone = Size(390, 0);

  @override
  Widget build(BuildContext context) {
    final mobile =
        deviceHeight &&
        switch (Theme.of(context).platform) {
          TargetPlatform.android || TargetPlatform.iOS => true,
          _ => false,
        };
    final size = mobile
        ? Size(_phone.width, MediaQuery.sizeOf(context).height)
        : _phone;
    return Center(
      widthFactor: 1,
      heightFactor: 1,
      child: SizedBox(
        width: _phone.width,
        child: MediaQuery(
          data: MediaQuery.of(context).copyWith(size: size),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// A small picture of [keyboard] that fills the box it gets.
class KeyboardThumb extends StatelessWidget {
  const KeyboardThumb({
    super.key,
    required this.controller,
    required this.theme,
    required this.schemeName,
    required this.keyboard,
    this.variant,
  });

  /// Aspect ratio of a keyboard-only thumbnail (160 : 104).
  static const ratio = 160 / 104;

  final AppController controller;
  final Map<String, dynamic> theme;
  final String schemeName;
  final KeyboardSummaryDto keyboard;
  final KeyboardVariantSummaryDto? variant;

  @override
  Widget build(BuildContext context) {
    final shown = variant ?? activeVariantOf(keyboard);
    final layoutJson = shown?.previewLayoutJson ?? keyboard.previewLayoutJson;
    final mnemonics = showsMnemonics(keyboard, variant: shown);
    final dots = AppPalette.of(context).dots;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (context, box) => CustomPaint(
            painter: StageDots(dots),
            child: FittedBox(
              child: KeyboardPicture(
                controller: controller,
                theme: theme,
                schemeName: schemeName,
                layoutJson: layoutJson,
                mnemonics: mnemonics,
                radius: 24,
                repaintBoundary: false,
                backgroundCacheWidth: themeBackgroundCacheWidth(
                  box.maxWidth,
                  dpr,
                ),
                backgroundCacheHeight: themeBackgroundCacheHeight(
                  box.maxHeight.isFinite
                      ? box.maxHeight
                      : box.maxWidth / KeyboardThumb.ratio,
                  dpr,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Variant switcher pill overlaid at the bottom-left of a keyboard picture.
///
/// With two variants, a tap toggles directly to the other one. With three or
/// more, a tap opens a menu with a tick on the shown variant.
class KeyboardVariantPill extends StatelessWidget {
  const KeyboardVariantPill({
    super.key,
    required this.keyboardName,
    required this.variants,
    required this.current,
    required this.enabled,
    required this.onSelected,
  });

  final String keyboardName;
  final List<KeyboardVariantSummaryDto> variants;
  final KeyboardVariantSummaryDto current;
  final bool enabled;
  final ValueChanged<KeyboardVariantSummaryDto> onSelected;

  /// Variant pill for a keyboard card (section or library), switching
  /// immediately when [keyboard] is active and updating the shared preview
  /// variant otherwise.
  static Widget? forKeyboard({
    required AppController controller,
    required KeyboardSummaryDto keyboard,
    required KeyboardVariantSummaryDto? current,
    required bool enabled,
    required ValueChanged<KeyboardVariantSummaryDto> onApply,
  }) {
    if (current == null || keyboard.variants.length < 2) return null;
    return KeyboardVariantPill(
      key: ValueKey('keyboard-variant-pill-${keyboard.id}'),
      keyboardName: keyboard.name,
      variants: keyboard.variants,
      current: current,
      enabled: enabled,
      onSelected: (next) {
        if (keyboard.current) {
          onApply(next);
        } else {
          controller.setPreviewKeyboardVariant(keyboard.id, next.id);
        }
      },
    );
  }

  Widget _buildPill(
    BuildContext context, {
    required String label,
    required VoidCallback? onPress,
    bool? expanded,
    FocusNode? focusNode,
  }) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onTap: onPress,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpace.s8,
          6,
          0,
          AppSpace.s8,
        ),
        child: Align(
          alignment: AlignmentDirectional.bottomStart,
          widthFactor: 1,
          heightFactor: 1,
          child: Pressable(
            label: label,
            radius: AppRadius.full,
            expanded: expanded,
            focusNode: focusNode,
            onPress: onPress,
            builder: (context, state) {
              final palette = AppPalette.of(context);
              final off = state == PressState.disabled;
              final active =
                  (expanded ?? false) ||
                  state == PressState.hovered ||
                  state == PressState.pressed;
              final baseFill = palette.opaque.surfaceFill;
              final fill = off
                  ? baseFill
                  : state == PressState.pressed
                  ? Color.alphaBlend(palette.controlPress, baseFill)
                  : active
                  ? (palette.isDark
                        ? Color.alphaBlend(palette.controlHover, baseFill)
                        : palette.accentSoft)
                  : baseFill;
              final ink = off ? palette.unselected : palette.onAccentSoft;
              return AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.fast),
                curve: AppMotion.ease,
                constraints: const BoxConstraints(minHeight: 26),
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: AppDecoration(
                  color: fill,
                  border: palette.line,
                  shadows: palette.shadowThumb,
                  radius: AppRadius.full,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 5,
                  children: [
                    Flexible(
                      child: Text(
                        current.name,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.label.copyWith(color: ink),
                      ),
                    ),
                    Icon(AppIcons.arrowsExchange, size: 13, color: ink),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (variants.length < 2) return const SizedBox.shrink();
    if (variants.length == 2) {
      final other = variants.firstWhere(
        (v) => v.id != current.id,
        orElse: () => variants.last,
      );
      return _buildPill(
        context,
        label: '$keyboardName，变体：${current.name}，切换为${other.name}',
        onPress: enabled ? () => onSelected(other) : null,
      );
    }
    return AppMenu(
      groups: [
        [
          for (final variant in variants)
            MenuEntry(
              variant.name,
              checked: variant.id == current.id,
              onPress: () {
                if (variant.id != current.id) onSelected(variant);
              },
            ),
        ],
      ],
      trigger: (context, {required open, required toggle, required focusNode}) =>
          _buildPill(
            context,
            label: '$keyboardName，变体：${current.name}',
            expanded: open,
            focusNode: focusNode,
            onPress: enabled ? toggle : null,
          ),
    );
  }
}
