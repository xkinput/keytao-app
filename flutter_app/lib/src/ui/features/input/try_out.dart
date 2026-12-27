import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../candidate_panel_preview.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../../system_font_picker.dart';
import '../../widgets.dart' show SchemaLogo;

/// 输入试打: a field to type in, and what the input method looks like.
class TryOut extends StatefulWidget {
  const TryOut({super.key, required this.controller});
  final AppController controller;

  @override
  State<TryOut> createState() => _TryOutState();
}

class _TryOutState extends State<TryOut> {
  final _text = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const title = '输入试打';
    final stage = _stage(context);
    // The keyboard of a tablet cannot be read in a narrow column.
    final beside =
        stage != null &&
        !widget.controller.isMobile &&
        WidthClass.of(context) >= WidthClass.expanded;
    // Fields have no room of their own to touch, buttons do.
    final field = GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: _focus.requestFocus,
      child: Padding(
        padding: touchSlop(context),
        child: AppTextField(
          key: const ValueKey('workbench-trial-input'),
          label: title,
          hideLabel: true,
          placeholder: AppStrings.testInput,
          // ponytail: as many lines as the stage is high, which can miss it by
          // less than one. Needs a height for AppTextField.
          lines: beside
              ? (PreviewStage.candidateHeight - 2 * AppSpace.s8 - 2) ~/
                    MediaQuery.textScalerOf(context).scale(20)
              : AppDensity.of(context).isTouch
              ? 1
              : 3,
          controller: _text,
          focusNode: _focus,
        ),
      ),
    );
    return PageSection(
      key: const ValueKey('workbench-trial-card'),
      title: title,
      children: beside
          ? [
              PageColumns(flex: const [5, 7], children: [field, stage]),
            ]
          : [field, ?stage],
    );
  }

  Widget? _stage(BuildContext context) {
    final c = widget.controller;
    final keyboard = c.isMobile;
    if (c.startupError != null) return null;
    final loading = c.startupStatus != null;
    final settings = c.uiSettings;
    if (!loading &&
        (keyboard
            ? c.isAndroid && !c.storageReady
            : c.usesIbusSystemPanel ||
                  settings == null ||
                  settings.hideCandidatePanel)) {
      return null;
    }
    const key = ValueKey('candidate-preview-stage');
    if (keyboard) {
      return PreviewStage.keyboard(
        key: key,
        loading: loading,
        child: loading ? null : _panel(context, settings, keyboard: true),
      );
    }
    if (loading) {
      return const PreviewStage.candidate(key: key, loading: true, child: null);
    }
    final panel = _panel(context, settings!, keyboard: false);
    final palette = AppPalette.of(context).onGlass;
    return PreviewStage.candidate(
      key: key,
      controls: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(right: AppSpace.s8),
            child: Text(
              [
                orientations[settings.orientation]!,
                c.candidatePageSize == null
                    ? '跟随方案'
                    : '${c.candidatePageSize} 个',
                '${settings.fontSize.round()} 号',
              ].join(' · '),
              textAlign: TextAlign.end,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.caption
                  .merge(AppType.tabular)
                  .copyWith(color: palette.muted),
            ),
          ),
        ),
      ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        spacing: AppSpace.s24,
        children: [
          panel,
          ModeHintPreview(
            theme: panel.theme,
            userRoot: c.info.userRoot,
            fontCatalog: panel.fontCatalog,
          ),
        ],
      ),
    );
  }

  CandidatePanelPreview _panel(
    BuildContext context,
    ImeUiSettingsDto? settings, {
    required bool keyboard,
  }) {
    final c = widget.controller;
    final scheme = settings?.colorScheme ?? UiColorSchemeDto.auto;
    final orientation = keyboard
        ? PanelOrientationDto.horizontal
        : settings!.orientation;
    return CandidatePanelPreview(
      key: ValueKey((scheme, orientation)),
      userRoot: c.info.userRoot,
      fontCatalog: SystemFontCatalog.forController(c),
      theme: c.cachedCandidatePanelPreview(
        colorScheme: scheme,
        accentColor:
            settings?.accentColor ??
            '#${(AppPalette.accent.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}',
        cornerRadius: settings?.cornerRadius,
        backgroundColor: settings?.backgroundColor ?? '',
        fontSize: settings?.fontSize ?? 18,
        systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
      ),
      orientation: orientation,
      maxPanelWidth: keyboard
          ? null
          : settings!.candidatePanelMaxWidth ?? candidatePanelMaxWidthDefault,
      showPreedit: !keyboard && !settings!.effectiveEmbeddedComposition,
      preedit: c.candidatePreviewPreedit,
      candidateCount: c.candidatePageSize ?? c.candidatePreviewPageSize ?? 6,
      candidates: c.candidatePreviewCandidates,
      keyboard: keyboard,
      showKeyboardCandidates: keyboard,
      editorPreview: keyboard,
      keyboardSettings: keyboard ? c.androidSettings : null,
      spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
      keyboardSchemeName:
          c.currentSchemaName ??
          c.installedPackageFor(c.activeSchemeKey)?.displayName ??
          schemeDisplayName(c.activeSchemeKey),
      keyboardLogo: SchemaLogo(controller: c, size: 28),
    );
  }
}
