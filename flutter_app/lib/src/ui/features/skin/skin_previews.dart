import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart' show activeVariantOf;
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import '../../schema_logo.dart' show SchemaLogo;
import 'candidate_panel_preview.dart';
import 'skin_values.dart';
import 'system_font_picker.dart';

/// The name on the space bar of the previews.
String previewSchemeName(AppController c) =>
    c.currentSchemaName ??
    c.installedPackageFor(c.activeSchemeKey)?.displayName ??
    schemeDisplayName(c.activeSchemeKey);

/// The resolved input theme with the values that are not saved yet.
Map<String, dynamic> skinTheme(
  BuildContext context,
  SkinValues values, [
  UiColorSchemeDto? scheme,
]) {
  final theme = values.controller.cachedCandidatePanelPreview(
    colorScheme: scheme ?? values.colorScheme,
    accentColor: values.accent,
    cornerRadius: values.radius,
    backgroundColor: values.background,
    fontSize: values.fontSize,
    systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
  );
  final weight = values.fontWeight;
  if (weight == null) return theme;
  final mobile = theme['mobile'] as Map<String, dynamic>;
  final keyboard = mobile['keyboard'] as Map<String, dynamic>;
  final key = keyboard['key'] as Map<String, dynamic>;
  return {
    ...theme,
    'font': {...theme['font'] as Map<String, dynamic>, 'weight': weight},
    'mobile': {
      ...mobile,
      'keyboard': {
        ...keyboard,
        'key': {...key, 'fontWeight': weight},
      },
    },
  };
}

/// The keyboard of a phone in the current theme, for a `PreviewStage`.
class SkinKeyboard extends StatelessWidget {
  const SkinKeyboard({
    super.key,
    required this.values,
    this.scheme,
    this.bubble = false,
  });
  final SkinValues values;

  /// Shows a pressed key with its bubble, when the bubble is on.
  final bool bubble;

  /// Replaces the saved choice of light and dark.
  final UiColorSchemeDto? scheme;

  @override
  Widget build(BuildContext context) {
    final c = values.controller;
    final boards = c.displayedKeyboards;
    final keyboard =
        boards.where((keyboard) => keyboard.current).firstOrNull ??
        boards.firstOrNull;
    final activeVariant = keyboard == null ? null : activeVariantOf(keyboard);
    return CandidatePanelPreview(
      userRoot: c.info.userRoot,
      fontCatalog: SystemFontCatalog.forController(c),
      theme: skinTheme(context, values, scheme),
      orientation: PanelOrientationDto.horizontal,
      showPreedit: false,
      candidateCount: c.candidatePageSize ?? c.candidatePreviewPageSize ?? 6,
      candidates: c.candidatePreviewCandidates,
      keyboard: true,
      showKeyboardCandidates: true,
      editorPreview: true,
      keyboardSettings: c.androidSettings,
      pressedKey: bubble && (c.androidSettings?.keyPreviewEnabled ?? true)
          ? 'g'
          : null,
      keyboardLayoutJsonOverride:
          activeVariant?.previewLayoutJson ?? keyboard?.previewLayoutJson,
      keyboardMnemonicHintsOverride: c.isMobile
          ? null
          : (c.androidSettings?.mnemonicHintsEnabled ?? false) &&
                ((activeVariant?.hasMnemonics ?? keyboard?.hasMnemonics) ==
                    true),
      spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
      keyboardSchemeName: previewSchemeName(c),
      keyboardLogo: SchemaLogo(controller: c, size: 28),
    );
  }
}

/// The candidate box of a desktop in the current theme.
class SkinCandidates extends StatelessWidget {
  const SkinCandidates({super.key, required this.values, this.scheme});
  final SkinValues values;
  final UiColorSchemeDto? scheme;

  @override
  Widget build(BuildContext context) {
    final c = values.controller, settings = c.uiSettings;
    if (settings?.hideCandidatePanel ?? false) {
      return Text(
        '候选框已隐藏',
        style: AppType.body.copyWith(color: AppPalette.of(context).muted),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(AppSpace.s8),
      child: CandidatePanelPreview(
        userRoot: c.info.userRoot,
        fontCatalog: SystemFontCatalog.forController(c),
        theme: skinTheme(context, values, scheme),
        orientation: values.orientation,
        maxPanelWidth: values.maxWidth ?? candidatePanelMaxWidthDefault,
        showPreedit: !(settings?.effectiveEmbeddedComposition ?? false),
        preedit: c.candidatePreviewPreedit,
        candidateCount: c.candidatePageSize ?? c.candidatePreviewPageSize ?? 6,
        candidates: c.candidatePreviewCandidates,
      ),
    );
  }
}

/// What the one preview of a narrow desktop window shows.
enum _See {
  candidates('桌面候选框'),
  keyboard('移动端键盘'),
  both('双端预览');

  const _See(this.label);
  final String label;
}

/// The preview of a desktop window without room for two.
class SkinSwitchedStage extends StatefulWidget {
  const SkinSwitchedStage({
    super.key,
    required this.values,
    required this.loading,
    this.bubble = false,
  });
  final SkinValues values;
  final bool loading, bubble;

  @override
  State<SkinSwitchedStage> createState() => _SkinSwitchedStageState();
}

class _SkinSwitchedStageState extends State<SkinSwitchedStage> {
  var _see = _See.candidates;

  @override
  Widget build(BuildContext context) {
    final options = {for (final see in _See.values) see: see.label};
    void pick(_See see) => setState(() => _see = see);
    return PreviewStage.keyboard(
      label: '实时预览',
      loading: widget.loading,
      controls: [
        // Three names do not fit next to the label of a small window.
        if (WidthClass.of(context) == WidthClass.compact)
          AppSelect(
            label: '预览内容',
            options: options,
            value: _see,
            onChanged: pick,
          )
        else
          Segmented(
            label: '预览内容',
            options: options,
            value: _see,
            onChanged: pick,
          ),
      ],
      child: widget.loading ? null : _content(),
    );
  }

  Widget _content() {
    final values = widget.values;
    const pair = [UiColorSchemeDto.light, UiColorSchemeDto.dark];
    // It fills the width it gets: here that of a phone.
    Widget board([UiColorSchemeDto? scheme]) => SizedBox(
      width: 400,
      child: SkinKeyboard(
        values: values,
        scheme: scheme,
        bubble: widget.bubble,
      ),
    );
    final hidden = values.controller.uiSettings?.hideCandidatePanel ?? false;
    final (axis, children) = switch (_see) {
      _See.candidates when hidden => (
        Axis.vertical,
        [SkinCandidates(values: values)],
      ),
      _See.candidates => (
        values.orientation == PanelOrientationDto.vertical
            ? Axis.horizontal
            : Axis.vertical,
        [
          for (final scheme in pair)
            SkinCandidates(values: values, scheme: scheme),
        ],
      ),
      _See.keyboard => (
        Axis.horizontal,
        [for (final scheme in pair) board(scheme)],
      ),
      _See.both => (Axis.horizontal, [SkinCandidates(values: values), board()]),
    };
    return Center(
      // The stage asks for its own width at least and gives 480 at most.
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Flex(
          direction: axis,
          mainAxisSize: MainAxisSize.min,
          // SkinCandidates carries 8 px padding on each side (8 + 8 + 8 = 24).
          spacing: _see == _See.candidates ? AppSpace.s8 : AppSpace.s16,
          children: children,
        ),
      ),
    );
  }
}
