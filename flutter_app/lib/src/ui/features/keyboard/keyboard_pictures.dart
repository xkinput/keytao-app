import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart'
    show activeVariantOf, keyboardBaseId;
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import '../../mobile_keyboard_preview.dart';
import '../skin/candidate_panel_preview.dart';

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
  });

  final AppController controller;
  final Map<String, dynamic> theme;
  final String schemeName, layoutJson;
  final bool mnemonics;
  final double radius;
  final int? backgroundCacheWidth;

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
        old.backgroundCacheWidth != widget.backgroundCacheWidth) {
      _drawn = null;
    }
  }

  @override
  Widget build(BuildContext context) => _drawn ??= PhoneFrame(
    radius: widget.radius,
    child: RepaintBoundary(
      child: MobileKeyboardPreview(
        theme: widget.theme,
        userRoot: widget.controller.info.userRoot,
        schemeName: widget.schemeName,
        layoutJsonOverride: widget.layoutJson,
        spaceVoiceAvailable: widget.controller.previewSpaceVoiceAvailable,
        mnemonicHintsOverride: widget.mnemonics,
        showToolbar: false,
        fullHeight: true,
        backgroundCacheWidth: widget.backgroundCacheWidth,
      ),
    ),
  );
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
    return ExcludeSemantics(
      child: CachedPreviewPicture(
        cacheKey: (
          'keyboard-thumb',
          theme,
          schemeName,
          layoutJson,
          mnemonics,
          controller.previewSpaceVoiceAvailable,
          controller.info.userRoot,
          dots,
        ),
        builder: (_) => CustomPaint(
          painter: StageDots(dots),
          child: FittedBox(
            child: KeyboardPicture(
              controller: controller,
              theme: theme,
              schemeName: schemeName,
              layoutJson: layoutJson,
              mnemonics: mnemonics,
              radius: 24,
              backgroundCacheWidth: PreviewRasterCache.enabled ? 640 : null,
            ),
          ),
        ),
      ),
    );
  }
}
