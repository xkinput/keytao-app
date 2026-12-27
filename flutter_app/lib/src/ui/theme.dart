import 'dart:async';

import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:material_ui/material_ui.dart';
import 'package:forui/forui.dart';

import '../platform/window_actions.dart';
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'components/overlays.dart' show ToastHost;
import 'theme/palette.dart';
import 'theme_reveal.dart';

export 'theme/breakpoints.dart';
export 'theme/palette.dart';
export 'theme/tokens.dart';

/// Colour helpers of the pages from before the redesign.
abstract final class ChromeAccent {
  static double _contrast(Color a, Color b) {
    final x = a.computeLuminance() + .05;
    final y = b.computeLuminance() + .05;
    return x >= y ? x / y : y / x;
  }

  static Color readableOn(Color accent, Color background) {
    if (_contrast(accent, background) >= 4.5) return accent;
    final ink = foreground(background);
    final tinted = Color.lerp(accent, ink, .65)!;
    return _contrast(tinted, background) >= 4.5 ? tinted : ink;
  }

  static Color foreground(Color accent) =>
      1.05 / (accent.computeLuminance() + .05) >= 4.5
      ? Colors.white
      : Colors.black;

  /// The App accent. It does not follow the input theme.
  static Color of(BuildContext context) => AppPalette.accent;
}

const windowsEmojiFontFamily = 'Segoe UI Emoji';

List<String> platformFontFallback(BridgePlatform platform) => switch (platform) {
  BridgePlatform.windows => const [
    windowsEmojiFontFamily,
    'Microsoft YaHei',
    'Segoe UI',
    'Segoe UI Symbol',
  ],
  BridgePlatform.macOs || BridgePlatform.ios => const [
    'PingFang SC',
    'Apple Color Emoji',
  ],
  BridgePlatform.linux => const [
    'Noto Sans CJK SC',
    'Noto Color Emoji',
    'EmojiOne Color',
    'Twemoji Mozilla',
    'Noto Sans Symbols 2',
  ],
  BridgePlatform.android => const ['Noto Color Emoji'],
};

List<String> platformFontFallbackFor(TargetPlatform platform) => switch (platform) {
  TargetPlatform.windows => platformFontFallback(BridgePlatform.windows),
  TargetPlatform.macOS => platformFontFallback(BridgePlatform.macOs),
  TargetPlatform.iOS => platformFontFallback(BridgePlatform.ios),
  TargetPlatform.linux ||
  TargetPlatform.fuchsia => platformFontFallback(BridgePlatform.linux),
  TargetPlatform.android => platformFontFallback(BridgePlatform.android),
};

List<String> appFontFallback(BuildContext context) {
  final inherited = Theme.of(context).textTheme.bodyMedium?.fontFamilyFallback;
  if (inherited != null && inherited.isNotEmpty) return inherited;
  return platformFontFallbackFor(Theme.of(context).platform);
}

/// The fixed App theme: light or dark after [scheme]. The input theme has no
/// part in it.
class KeyTaoTheme extends StatelessWidget {
  const KeyTaoTheme({
    super.key,
    required this.platform,
    required this.home,
    this.scheme = UiColorSchemeDto.auto,
    this.glass = true,
  });
  final BridgePlatform platform;
  final Widget home;
  final UiColorSchemeDto scheme;

  /// The one switch for translucency and blur in the whole App. High contrast
  /// turns it off too.
  final bool glass;

  static final _themes =
      <(BridgePlatform, Brightness), (FThemeData, ThemeData)>{};

  /// The system font where it has one for this look, Inter elsewhere.
  String get _fontFamily => switch (platform) {
    BridgePlatform.windows => 'Microsoft YaHei UI',
    BridgePlatform.macOs => '.AppleSystemUIFont',
    BridgePlatform.ios => 'CupertinoSystemText',
    _ => FTypeface.defaultFontFamily,
  };

  bool get _touch =>
      platform == BridgePlatform.android || platform == BridgePlatform.ios;

  FThemeData _platformTheme(AppPalette palette, Brightness brightness) {
    const primary = AppPalette.accent;
    final touch = _touch;
    final fallback = platformFontFallback(platform);
    final colors =
        (brightness == Brightness.dark
                ? FColors.neutralDark
                : FColors.neutralLight)
            .copyWith(
              background: palette.ground,
              foreground: palette.ink,
              primary: primary,
              primaryForeground: ChromeAccent.foreground(primary),
              secondary: palette.controlSurface,
              secondaryForeground: palette.ink,
              muted: palette.controlSurface,
              mutedForeground: palette.muted,
              destructive: palette.error,
              destructiveForeground: ChromeAccent.foreground(palette.error),
              error: palette.error,
              errorForeground: ChromeAccent.foreground(palette.error),
              card: palette.surface,
              border: palette.hairline,
            );
    final defaults = FTypeface.inherit(
      colors: colors,
      touch: touch,
      fontFamily: _fontFamily,
      fontFamilyFallback: fallback,
    );
    final typeface = defaults
        .scale(sizeScalar: .875)
        .copyWith(
          sm: defaults.sm.copyWith(fontSize: touch ? 14 : 13),
          xs: defaults.xs.copyWith(fontSize: 12),
        );
    final typography = FTypography(display: typeface, body: typeface);
    // Rebuild component styles too: they capture the typeface at creation.
    return FThemeData(
      colors: colors,
      touch: touch,
      typography: typography,
      icons: const FIcons(
        arrowLeft: FIcon(AppIcons.arrowLeft),
        calendar: FIcon(AppIcons.calendar),
        check: FIcon(AppIcons.check),
        chevronDown: FIcon(AppIcons.chevronDown),
        chevronLeft: FIcon(AppIcons.chevronLeft),
        chevronRight: FIcon(AppIcons.chevronRight),
        chevronUp: FIcon(AppIcons.chevronUp),
        chevronsUpDown: FIcon(AppIcons.selector),
        circleAlert: FIcon(AppIcons.alertCircle),
        clock4: FIcon(AppIcons.clockHour4),
        ellipsis: FIcon(AppIcons.dots),
        error: FIcon(AppIcons.alertCircle),
        eye: FIcon(AppIcons.eye),
        eyeClosed: FIcon(AppIcons.eyeClosed),
        gripHorizontal: FIcon(AppIcons.gripHorizontal),
        gripVertical: FIcon(AppIcons.gripVertical),
        loader: FIcon(AppIcons.loader),
        loaderCircle: FIcon(AppIcons.loader2),
        loaderPinwheel: FIcon(AppIcons.loader3),
        search: FIcon(AppIcons.search),
        userRound: FIcon(AppIcons.userCircle),
        x: FIcon(AppIcons.x),
      ),
      style:
          FStyle.inherit(
            colors: colors,
            typography: typography,
            touch: touch,
          ).copyWith(
            iconStyle: const IconThemeDataDelta.delta(size: 20),
            pagePadding: const EdgeInsetsDelta.value(
              EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            ),
          ),
    );
  }

  ThemeData _materialTheme(AppPalette palette, Brightness brightness) {
    const primary = AppPalette.accent;
    final touch = _touch;
    final buttonStyle = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(40, touch ? 44 : 36)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    );
    final theme = ThemeData(
      brightness: brightness,
      platform: switch (platform) {
        BridgePlatform.macOs => TargetPlatform.macOS,
        BridgePlatform.android => TargetPlatform.android,
        BridgePlatform.ios => TargetPlatform.iOS,
        BridgePlatform.windows => TargetPlatform.windows,
        _ => TargetPlatform.linux,
      },
      fontFamily: _fontFamily,
      fontFamilyFallback: platformFontFallback(platform),
      scaffoldBackgroundColor: palette.ground,
      canvasColor: palette.ground,
      dividerColor: palette.hairline,
      disabledColor: palette.unselected,
      colorScheme:
          ColorScheme.fromSeed(
            seedColor: primary,
            brightness: brightness,
          ).copyWith(
            primary: primary,
            onPrimary: ChromeAccent.foreground(primary),
            secondary: palette.controlSurface,
            onSecondary: palette.ink,
            surface: palette.surface,
            onSurface: palette.ink,
            onSurfaceVariant: palette.muted,
            surfaceContainerLowest: palette.ground,
            surfaceContainerLow: palette.surface,
            surfaceContainer: palette.surface,
            surfaceContainerHigh: palette.controlSurface,
            surfaceContainerHighest: palette.controlSurface,
            outline: palette.hairline,
            outlineVariant: palette.hairline,
            error: palette.error,
            onError: ChromeAccent.foreground(palette.error),
          ),
    );
    final textTheme = theme.typography.englishLike.merge(theme.textTheme);
    return theme.copyWith(
      textTheme: textTheme
          .apply(fontSizeFactor: .875)
          .copyWith(
            bodyMedium: textTheme.bodyMedium!.copyWith(fontSize: 13),
            bodySmall: textTheme.bodySmall!.copyWith(fontSize: 12),
            titleMedium: textTheme.titleMedium!.copyWith(fontSize: 15),
          ),
      iconTheme: IconThemeData(size: 20, color: palette.ink),
      visualDensity: touch ? VisualDensity.standard : VisualDensity.compact,
      materialTapTargetSize: touch
          ? MaterialTapTargetSize.padded
          : MaterialTapTargetSize.shrinkWrap,
      listTileTheme: ListTileThemeData(
        dense: true,
        minTileHeight: touch ? 44 : 36,
        minVerticalPadding: 4,
        minLeadingWidth: 24,
        horizontalTitleGap: 12,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        iconColor: palette.muted,
      ),
      cardTheme: const CardThemeData(margin: EdgeInsets.all(6)),
      filledButtonTheme: FilledButtonThemeData(style: buttonStyle),
      outlinedButtonTheme: OutlinedButtonThemeData(style: buttonStyle),
      textButtonTheme: TextButtonThemeData(style: buttonStyle),
      elevatedButtonTheme: ElevatedButtonThemeData(style: buttonStyle),
      iconButtonTheme: IconButtonThemeData(style: buttonStyle),
      inputDecorationTheme: InputDecorationThemeData(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        constraints: BoxConstraints(minHeight: touch ? 44 : 36),
      ),
      chipTheme: const ChipThemeData(
        padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        labelPadding: EdgeInsets.symmetric(horizontal: 4),
      ),
      navigationRailTheme: const NavigationRailThemeData(
        minWidth: 64,
        minExtendedWidth: 160,
        selectedIconTheme: IconThemeData(size: 20),
        unselectedIconTheme: IconThemeData(size: 20),
      ),
      navigationBarTheme: const NavigationBarThemeData(
        height: 64,
        iconTheme: WidgetStatePropertyAll(IconThemeData(size: 20)),
        labelTextStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final brightness = switch (scheme) {
      UiColorSchemeDto.auto => MediaQuery.platformBrightnessOf(context),
      UiColorSchemeDto.light => Brightness.light,
      UiColorSchemeDto.dark => Brightness.dark,
    };
    final palette = AppPalette.resolve(
      brightness,
      glass: glass && !MediaQuery.highContrastOf(context),
    );
    // Both themes use opaque colours only, so glass is not part of the key.
    final (themed, material) = _themes[(platform, brightness)] ??= (
      _platformTheme(palette, brightness),
      _materialTheme(palette, brightness),
    );
    return PaletteScope(
      palette: palette,
      child: MaterialApp(
        title: 'KeyTao',
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: FLocalizations.localizationsDelegates,
        supportedLocales: FLocalizations.supportedLocales,
        theme: material,
        themeAnimationStyle: AnimationStyle.noAnimation,
        builder: (context, child) {
          final host = ToastHost(child: FToaster(child: child!));
          Widget body = ThemeReveal(
            brightness: brightness,
            child: FTheme(
              data: themed,
              motion: const FThemeMotion(duration: Duration.zero),
              platform: switch (platform) {
                BridgePlatform.macOs => FPlatformVariant.macOS,
                BridgePlatform.android => FPlatformVariant.android,
                BridgePlatform.ios => FPlatformVariant.iOS,
                BridgePlatform.windows => FPlatformVariant.windows,
                _ => FPlatformVariant.linux,
              },
              child: FTooltipGroup(
                child: _MotionBridge(child: host),
              ),
            ),
          );
          if (closeWindowShortcutFor(platform) case final shortcut?) {
            body = CallbackShortcuts(
              bindings: {shortcut: () => unawaited(closeCurrentWindow())},
              child: body,
            );
          }
          return body;
        },
        home: home,
      ),
    );
  }
}

/// Forui reads the system features only. This adds the App setting 减少动画,
/// which reaches the App through [MediaQuery].
class _MotionBridge extends StatelessWidget {
  const _MotionBridge({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => FAccessibilityScope(
    data: FAccessibility(
      accessibleNavigation: context.accessibility.accessibleNavigation,
      focusHighlight: context.accessibility.focusHighlight,
      motion: MediaQuery.disableAnimationsOf(context)
          ? FAccessibilityMotion.disabled
          : MediaQuery.reduceMotionOf(context)
          ? FAccessibilityMotion.reduced
          : FAccessibilityMotion.all,
    ),
    child: child,
  );
}

class AppSystemBars extends StatelessWidget {
  const AppSystemBars({super.key, required this.child});
  final Widget child;

  static SystemUiOverlayStyle styleOf(BuildContext context) =>
      (context.theme.colors.brightness == Brightness.dark
              ? SystemUiOverlayStyle.light
              : SystemUiOverlayStyle.dark)
          .copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarContrastEnforced: false,
          );

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: styleOf(context),
    child: child,
  );
}
