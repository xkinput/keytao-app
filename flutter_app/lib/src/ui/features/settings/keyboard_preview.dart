import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../../settings/android_settings.dart';
import '../../components/components.dart';
import '../skin/candidate_panel_preview.dart';

/// The saved input theme, as the previews draw it.
Map<String, dynamic> savedPreviewTheme(BuildContext context, AppController c) {
  final s = c.uiSettings;
  final accent = (AppPalette.accent.toARGB32() & 0xFFFFFF)
      .toRadixString(16)
      .padLeft(6, '0');
  return c.cachedCandidatePanelPreview(
    colorScheme: s?.colorScheme ?? UiColorSchemeDto.auto,
    accentColor: s?.accentColor ?? '#$accent',
    cornerRadius: s?.cornerRadius,
    backgroundColor: s?.backgroundColor ?? '',
    fontSize: s?.fontSize ?? 18,
    systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
  );
}

String previewSchemeName(AppController c) =>
    c.currentSchemaName ??
    c.installedPackageFor(c.activeSchemeKey)?.displayName ??
    schemeDisplayName(c.activeSchemeKey);

/// A phone with the keyboard on it, upright or on its side. The phone keeps
/// its size: only the keyboard follows the settings.
class PhoneKeyboardPreview extends StatelessWidget {
  const PhoneKeyboardPreview({
    super.key,
    required this.controller,
    required this.settings,
    required this.landscape,
  });
  final AppController controller;
  final AndroidImeInputSettingsDto settings;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final s = settings;
    final on = landscape
        ? s.floatingLandscapeEnabled
        : s.floatingPortraitEnabled;
    final scale = !on
        ? 1.0
        : (landscape ? s.floatingLandscapeScale : s.floatingPortraitScale) /
              100;
    final phone = landscape ? const Size(844, 390) : const Size(390, 844);
    final split = on && landscape && c.isIos ? _splitLayout(s) : null;
    final theme = savedPreviewTheme(context, c);
    final floats = on && c.isAndroid;
    final flush = c.isAndroid && c.ime?['keyboardFlushBottom'] == true;

    // A split keyboard keeps to the edges: the scale makes it lower only.
    final width = split == null ? phone.width : phone.width / scale;
    // The keyboard sizes itself for the device it is on.
    Widget keyboard = MediaQuery(
      data: MediaQuery.of(context).copyWith(
        size: Size(width, phone.height),
        padding: EdgeInsets.zero,
        viewPadding: EdgeInsets.zero,
        viewInsets: EdgeInsets.zero,
        textScaler: TextScaler.noScaling,
      ),
      child: CandidatePanelPreview(
        theme: split == null ? theme : _withoutGapKeys(theme),
        userRoot: c.info.userRoot,
        keyboard: true,
        showPreedit: false,
        showKeyboardCandidates: true,
        candidates: c.candidatePreviewCandidates,
        keyboardSettings: s,
        pressedKey: s.keyPreviewEnabled ? 'g' : null,
        keyboardLayoutJsonOverride: split,
        keyboardSchemeName: previewSchemeName(c),
        spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
      ),
    );
    keyboard = SizedBox(width: width, child: keyboard);
    if (floats) {
      keyboard = DecoratedBox(
        decoration: AppDecoration(
          shadows: palette.shadowFloat,
          radius: AppRadius.lg,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: keyboard,
        ),
      );
    }

    final underColor = floats ? null : _keyboardBottomColor(theme);
    final homePillColor =
        (floats ? null : _toolbarForegroundColor(theme)) ?? palette.ink;
    final screenHeight = landscape
        ? phone.height
        : (s.numberRowEnabled ? 424.0 : 349.0) + 24.0;
    final screen = Container(
      width: phone.width,
      height: screenHeight,
      clipBehavior: Clip.antiAlias,
      decoration: AppDecoration(
        color: palette.surface,
        border: palette.line,
        radius: AppRadius.xl,
      ),
      child: OverflowBox(
        alignment: Alignment.bottomCenter,
        minWidth: phone.width,
        maxWidth: phone.width,
        minHeight: screenHeight,
        maxHeight: double.infinity,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Messages(palette),
            ColoredBox(
              color: underColor ?? const Color(0x00000000),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.only(bottom: floats ? AppSpace.s8 : 0),
                    child: Align(
                      alignment: on && !landscape && c.isIos
                          ? Alignment.bottomRight
                          : Alignment.bottomCenter,
                      heightFactor: 1,
                      child: SizedBox(
                        width: width * scale,
                        child: FittedBox(fit: BoxFit.fitWidth, child: keyboard),
                      ),
                    ),
                  ),
                  if (!flush) _HomeBar(homePillColor.withValues(alpha: 0.75)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return IgnorePointer(
      child: ExcludeSemantics(
        child: Align(
          widthFactor: 1,
          heightFactor: 1,
          // The stage gives at most 480.
          child: landscape
              ? SizedBox(
                  width: 480,
                  height: 480 * phone.height / phone.width,
                  child: FittedBox(child: screen),
                )
              : screen,
        ),
      ),
    );
  }
}

const _gapKey = 'split-gap';

/// The saved layout with room in the middle of its rows, as the split
/// keyboard of iOS has it: rows of seven keys or more, but not the last.
/// Null when the layout stays in one piece.
@visibleForTesting
String? splitKeyboardLayoutForPreview(AndroidImeInputSettingsDto settings) =>
    _splitLayout(settings);

String? _splitLayout(AndroidImeInputSettingsDto settings) {
  final json = settings.keyboardLayoutJson;
  if (json == null || json.isEmpty) return null;
  final layout = jsonDecode(json) as Map<String, dynamic>;
  final rows = [
    for (final row in layout['rows'] as List? ?? const [])
      (row as List).cast<Map<String, dynamic>>(),
  ];
  double keyGap(Map<String, dynamic> key, String field) {
    final raw = key[field];
    if (raw is! num) return 0.0;
    final value = raw.toDouble();
    return value.isFinite && value > 0.0 && value <= 3.0 ? value : 0.0;
  }

  double weight(List<Map<String, dynamic>> row) => row.fold(
    0,
    (sum, key) =>
        sum +
        keyGap(key, 'gapLeft') +
        ((key['weight'] as num?)?.toDouble() ?? 1) +
        keyGap(key, 'gapRight'),
  );
  final whole = rows.expand((row) => row).every((key) {
    return ((key['rowSpan'] as num?) ?? 1) == 1;
  });
  final wide = [
    for (final row in rows.take(rows.length - 1))
      if (row.length >= 7) row,
  ];
  if (!whole || wide.isEmpty) return null;
  // A tenth of the width.
  final full = wide.map(weight).reduce(math.max) * 1.11;
  for (final row in wide) {
    row.insert((row.length + 1) ~/ 2, {
      'label': '',
      'value': _gapKey,
      'weight': full - weight(row),
    });
  }
  return jsonEncode({
    ...layout,
    'rows': rows,
    // The size comes from the settings, which an override leaves out.
    'height': settings.keyboardHeightDp,
    'candidateBarHeight': settings.candidateBarHeightDp,
  });
}

/// [theme] with nothing to see where the gap is.
Map<String, dynamic> _withoutGapKeys(Map<String, dynamic> theme) {
  const clear = {'alpha': 0, 'red': 0, 'green': 0, 'blue': 0};
  final mobile = theme['mobile'] as Map<String, dynamic>;
  final keyboard = mobile['keyboard'] as Map<String, dynamic>;
  return {
    ...theme,
    'mobile': {
      ...mobile,
      'keyboard': {
        ...keyboard,
        'keyIds': {
          ...?keyboard['keyIds'] as Map<String, dynamic>?,
          _gapKey: const <String, dynamic>{
            'background': clear,
            'backgroundGradient': null,
            'borderColor': clear,
            'shadowColor': clear,
            'highlightColor': null,
          },
        },
      },
    },
  };
}

/// Text of an App above the keyboard.
class _Messages extends StatelessWidget {
  const _Messages(this.palette);
  final AppPalette palette;

  @override
  Widget build(BuildContext context) {
    Widget bubble(double width, AlignmentGeometry side, double height) => Align(
      alignment: side,
      child: FractionallySizedBox(
        widthFactor: width,
        child: Container(
          height: height,
          decoration: AppDecoration(
            color: palette.control,
            radius: AppRadius.full,
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.s12,
        0,
        AppSpace.s12,
        AppSpace.s8,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s8,
        children: [
          bubble(.56, Alignment.centerLeft, 32),
          bubble(.4, Alignment.centerRight, 32),
          bubble(1, Alignment.center, 40),
        ],
      ),
    );
  }
}

class _HomeBar extends StatelessWidget {
  const _HomeBar(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 24,
    child: Center(
      child: Container(
        width: 112,
        height: 4,
        decoration: AppDecoration(color: color, radius: AppRadius.full),
      ),
    ),
  );
}

Color? _rgba(Object? raw) {
  if (raw is! Map) return null;
  final a = raw['alpha'], r = raw['red'], g = raw['green'], b = raw['blue'];
  if (a is! num || r is! num || g is! num || b is! num) return null;
  return Color.fromARGB(a.round(), r.round(), g.round(), b.round());
}

Color? _keyboardBottomColor(Map<String, dynamic> theme) {
  final keyboard = (theme['mobile'] as Map?)?['keyboard'] as Map?;
  if (keyboard == null) return null;
  final stops = keyboard['backgroundGradient'];
  if (stops is List && stops.isNotEmpty) {
    final last = _rgba(stops.last);
    if (last != null) return last;
  }
  return _rgba(keyboard['background']);
}

Color? _toolbarForegroundColor(Map<String, dynamic> theme) {
  final toolbar =
      ((theme['mobile'] as Map?)?['keyboard'] as Map?)?['toolbar'] as Map?;
  return _rgba(toolbar?['foreground']);
}

/// [settings] with a value that is still under the finger.
AndroidImeInputSettingsDto withDraft(
  AndroidImeInputSettingsDto settings,
  Map<String, double> draft,
) => draft.isEmpty ? settings : patchAndroidSettings(settings, draft);
