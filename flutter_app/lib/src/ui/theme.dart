import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:forui/forui.dart';

import '../platform/window_actions.dart';
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'theme_reveal.dart';

@immutable
class AppPalette {
  const AppPalette._({
    required this.ground,
    required this.surface,
    required this.hairline,
    required this.ink,
    required this.muted,
    required this.mutedSecondary,
    required this.unselected,
    required this.success,
    required this.successBackground,
    required this.successForeground,
    required this.error,
    required this.controlSurface,
  });

  final Color ground;
  final Color surface;
  final Color hairline;
  final Color ink;
  final Color muted;
  final Color mutedSecondary;
  final Color unselected;
  final Color success;
  final Color successBackground;
  final Color successForeground;
  final Color error;
  final Color controlSurface;

  static const light = AppPalette._(
    ground: Color(0xFFF4F5F7),
    surface: Color(0xFFFBFBFC),
    hairline: Color(0xFFDCDEE2),
    ink: Color(0xFF17181B),
    muted: Color(0xFF5A5C63),
    mutedSecondary: Color(0xFF6A6C73),
    unselected: Color(0xFF85878E),
    success: Color(0xFF1F8A4C),
    successBackground: Color(0xFFDCEFE3),
    successForeground: Color(0xFF145C33),
    error: Color(0xFFB3412F),
    controlSurface: Color(0xFFE8E9ED),
  );

  static const dark = AppPalette._(
    ground: Color(0xFF111214),
    surface: Color(0xFF19191C),
    hairline: Color(0xFF2B2C30),
    ink: Color(0xFFF1F2F4),
    muted: Color(0xFFA2A4AA),
    mutedSecondary: Color(0xFF8C8E94),
    unselected: Color(0xFF6E7076),
    success: Color(0xFF58B67C),
    successBackground: Color(0xFF163A26),
    successForeground: Color(0xFFA4DFBA),
    error: Color(0xFFE08573),
    controlSurface: Color(0xFF232428),
  );

  static AppPalette of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChromeAccent>()?.palette ??
      forAccent(Theme.of(context).brightness, ChromeAccent.of(context));

  static ({Color accent, AppPalette palette}) fromSkin(
    Map<String, dynamic> skin,
    Brightness brightness, {
    required bool mobile,
  }) {
    Color color(dynamic rgba) => Color.fromARGB(
      rgba['alpha'] as int,
      rgba['red'] as int,
      rgba['green'] as int,
      rgba['blue'] as int,
    );
    Color ensureContrast(
      Color candidate,
      List<Color> backgrounds,
      double minContrast,
      Color toward,
    ) {
      bool passes(Color value) => backgrounds.every(
        (bg) => ChromeAccent._contrast(value, bg) >= minContrast,
      );
      if (passes(candidate)) return candidate;
      for (var step = 1; step <= 20; step++) {
        final mixed = Color.lerp(candidate, toward, step / 20)!;
        if (passes(mixed)) return mixed;
      }
      return toward;
    }

    final darkMode = brightness == Brightness.dark;
    final base = darkMode ? dark : light;
    final ui = skin['ui'] as Map<String, dynamic>? ?? const {};
    final panel = skin['panel'] as Map<String, dynamic>;
    final candidate = skin['candidate'] as Map<String, dynamic>;
    final keyboard = skin['mobile']['keyboard'] as Map<String, dynamic>;
    final toolbar = keyboard['toolbar'] as Map<String, dynamic>?;

    final skinAccent = ui['accentColor'];
    final rawAccent = skinAccent != null
        ? color(skinAccent)
        : color(candidate['selectedLabelColor']);

    final rawBg = ui['backgroundColor'] != null
        ? Color.alphaBlend(color(ui['backgroundColor']), base.ground)
        : Color.alphaBlend(
            color(mobile ? keyboard['background'] : panel['background']),
            base.ground,
          );
    final rawLum = rawBg.computeLuminance();
    final polarityMatches = darkMode ? rawLum <= 0.22 : rawLum >= 0.45;
    var ground = polarityMatches
        ? rawBg
        : Color.lerp(base.ground, rawBg, darkMode ? .12 : .08)!;

    if (darkMode) {
      if (ground.computeLuminance() > 0.055) {
        ground = Color.lerp(ground, const Color(0xFF0E1014), .32)!;
      }
    } else {
      final hsl = HSLColor.fromColor(ground);
      if (hsl.saturation > 0.55) {
        ground = hsl.withSaturation(0.42).toColor();
      }
      if (ground.computeLuminance() > 0.90) {
        final tint = Color.lerp(
          const Color(0xFF1A1D24),
          rawAccent.withValues(alpha: 1),
          .22,
        )!;
        ground = Color.lerp(ground, tint, .048)!;
      }
    }

    final accentBase = Color.alphaBlend(rawAccent, ground);
    Color surface;
    if (darkMode) {
      surface = Color.lerp(ground, Colors.white, .078)!;
      surface = Color.lerp(surface, accentBase, .025)!;
    } else {
      surface = Color.lerp(ground, Colors.white, .66)!;
      if (surface.computeLuminance() < ground.computeLuminance() + 0.045) {
        surface = Color.lerp(ground, Colors.white, .85)!;
      }
    }

    Color controlSurface;
    if (darkMode) {
      controlSurface = Color.lerp(surface, Colors.white, .065)!;
      controlSurface = Color.lerp(controlSurface, accentBase, .035)!;
    } else {
      final anchor = Color.lerp(const Color(0xFF1C2029), accentBase, .28)!;
      controlSurface = Color.lerp(ground, anchor, .065)!;
    }

    final surfaces = [ground, surface, controlSurface];
    final accent = skinAccent != null
        ? accentBase
        : ensureContrast(
            accentBase,
            [ground, surface],
            3.0,
            darkMode ? const Color(0xFFF3F6FF) : const Color(0xFF171920),
          );

    final rawInk = Color.alphaBlend(
      color(
        mobile && toolbar != null && toolbar['foreground'] != null
            ? toolbar['foreground']
            : candidate['foreground'],
      ),
      surface,
    );
    final inkPolarityOk = darkMode
        ? rawInk.computeLuminance() > 0.35
        : rawInk.computeLuminance() < 0.35;
    final inkFallback = darkMode
        ? const Color(0xFFF2F3F6)
        : const Color(0xFF171920);
    final ink = ensureContrast(
      inkPolarityOk ? rawInk : inkFallback,
      surfaces,
      7.2,
      darkMode ? const Color(0xFFF5F6FA) : const Color(0xFF121418),
    );

    Color secondaryInk(dynamic rawRgba, double lerpFallback, double minContrast) {
      final sample = Color.alphaBlend(color(rawRgba), surface);
      final sampleLum = sample.computeLuminance();
      final polarityOk = darkMode ? sampleLum > 0.16 : sampleLum < 0.62;
      final distinct = (sampleLum - ink.computeLuminance()).abs() >= 0.04;
      final seed = polarityOk && distinct
          ? sample
          : Color.lerp(ink, surface, lerpFallback)!;
      return ensureContrast(seed, surfaces, minContrast, ink);
    }

    final muted = secondaryInk(
      candidate['commentColor'],
      darkMode ? .34 : .36,
      4.6,
    );
    final mutedSecondary = secondaryInk(
      candidate['labelColor'],
      darkMode ? .42 : .42,
      4.5,
    );
    final unselected = ensureContrast(
      Color.lerp(ink, surface, darkMode ? .50 : .48)!,
      [ground, surface],
      3.4,
      ink,
    );

    final hairline = darkMode
        ? Color.lerp(surface, Color.lerp(Colors.white, accent, .20)!, .14)!
        : Color.lerp(ground, Color.lerp(ink, accent, .22)!, .15)!;

    final success = ensureContrast(
      base.success,
      [ground, surface],
      4.5,
      darkMode ? const Color(0xFF9DE8BA) : const Color(0xFF115E32),
    );
    final error = ensureContrast(
      base.error,
      [ground, surface],
      4.5,
      darkMode ? const Color(0xFFFFB2A3) : const Color(0xFF8C2618),
    );

    return (
      accent: accent,
      palette: AppPalette._(
        ground: ground,
        surface: surface,
        controlSurface: controlSurface,
        hairline: hairline,
        ink: ink,
        muted: muted,
        mutedSecondary: mutedSecondary,
        unselected: unselected,
        success: success,
        successBackground: base.successBackground,
        successForeground: base.successForeground,
        error: error,
      ),
    );
  }

  static AppPalette forAccent(Brightness brightness, Color accent) {
    final night = brightness == Brightness.dark;
    final base = night ? dark : light;
    Color tint(Color color, double amount) =>
        Color.alphaBlend(accent.withValues(alpha: accent.a * amount), color);

    return AppPalette._(
      ground: tint(base.ground, .07),
      surface: tint(base.surface, night ? .03 : .02),
      hairline: tint(base.hairline, .04),
      ink: base.ink,
      muted: base.muted,
      mutedSecondary: base.mutedSecondary,
      unselected: base.unselected,
      success: base.success,
      successBackground: base.successBackground,
      successForeground: base.successForeground,
      error: base.error,
      controlSurface: tint(base.controlSurface, night ? .04 : .05),
    );
  }
}

class ChromeAccent extends InheritedTheme {
  const ChromeAccent({
    super.key,
    required this.color,
    this.palette,
    this.skinBackgroundImageId,
    required super.child,
  });

  final Color color;
  final AppPalette? palette;
  final String? skinBackgroundImageId;

  static const defaultColor = Color(0xFF3B73D9);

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

  static Color of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChromeAccent>()?.color ??
      defaultColor;

  static String? backgroundImageIdOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<ChromeAccent>()
      ?.skinBackgroundImageId;

  @override
  bool updateShouldNotify(ChromeAccent oldWidget) =>
      color != oldWidget.color ||
      palette != oldWidget.palette ||
      skinBackgroundImageId != oldWidget.skinBackgroundImageId;

  @override
  Widget wrap(BuildContext context, Widget child) => ChromeAccent(
    color: color,
    palette: palette,
    skinBackgroundImageId: skinBackgroundImageId,
    child: child,
  );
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

class KeyTaoTheme extends StatelessWidget {
  const KeyTaoTheme({
    super.key,
    required this.platform,
    required this.home,
    this.accent = ChromeAccent.defaultColor,
    this.skin,
    this.scheme = UiColorSchemeDto.auto,
  });
  final BridgePlatform platform;
  final Widget home;
  final Color accent;
  final Map<String, dynamic>? skin;
  final UiColorSchemeDto scheme;

  static const _windowsFontFamily = 'Microsoft YaHei UI';

  FThemeData _platformTheme(
    AppPalette palette, {
    required Color primary,
    required Brightness brightness,
    required bool touch,
  }) {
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
      fontFamily: platform == BridgePlatform.windows
          ? _windowsFontFamily
          : FTypeface.defaultFontFamily,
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

  ThemeData _materialTheme(
    AppPalette palette,
    Brightness brightness,
    Color primary,
  ) {
    final touch =
        platform == BridgePlatform.android || platform == BridgePlatform.ios;
    final buttonStyle = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(40, touch ? 44 : 36)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    );
    final theme = ThemeData(
      brightness: brightness,
      fontFamily: platform == BridgePlatform.windows
          ? _windowsFontFamily
          : FTypeface.defaultFontFamily,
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
      iconTheme: const IconThemeData(size: 20),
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
    final touch =
        platform == BridgePlatform.android || platform == BridgePlatform.ios;
    final requested = switch (scheme) {
      UiColorSchemeDto.auto => MediaQuery.platformBrightnessOf(context),
      UiColorSchemeDto.light => Brightness.light,
      UiColorSchemeDto.dark => Brightness.dark,
    };
    final variant =
        skin?[requested == Brightness.dark ? 'resolvedDark' : 'resolvedLight']
            as Map<String, dynamic>?;
    final brightness = switch (variant?['ui']['effectiveColorScheme']) {
      'light' => Brightness.light,
      'dark' => Brightness.dark,
      _ => requested,
    };
    final resolved = variant == null
        ? null
        : AppPalette.fromSkin(variant, brightness, mobile: touch);
    final palette =
        resolved?.palette ?? AppPalette.forAccent(brightness, accent);
    final primary = resolved?.accent ?? accent;
    final skinBackground = variant == null
        ? null
        : touch
        ? variant['mobile']['keyboard']
        : variant['panel'];
    final cardBackgroundImageId = skinBackground?['backgroundImage'] as String?;
    final themed = _platformTheme(
      palette,
      primary: primary,
      brightness: brightness,
      touch: touch,
    );
    return ChromeAccent(
      color: primary,
      palette: palette,
      skinBackgroundImageId: cardBackgroundImageId,
      child: MaterialApp(
        title: 'KeyTao',
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: FLocalizations.localizationsDelegates,
        supportedLocales: FLocalizations.supportedLocales,
        theme: _materialTheme(palette, brightness, primary),
        themeAnimationStyle: AnimationStyle.noAnimation,
        builder: (context, child) {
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
                // ai_page.dart and ai_subscription_dialog.dart still import
                // package:flutter/material.dart. Drop the bridge with them.
                // It must stay above FToaster: that holds the root overlay,
                // where the text menus of those fields are built.
                // ignore: deprecated_member_use
                child: MaterialUiCompatibilityBridge(
                  // The bridge resets the icon theme to the Material default.
                  child: IconTheme(
                    data: Theme.of(context).iconTheme,
                    child: FToaster(child: child!),
                  ),
                ),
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
