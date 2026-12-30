import 'package:material_ui/material_ui.dart';

import '../../../app_icons.dart';
import '../../../components/components.dart';
import '../../../mobile_keyboard_preview.dart' show themePreviewOutline;
import '../../../schema_logo.dart' show SchemaLogo;
import '../candidate_panel_preview.dart';
import '../skin_previews.dart' show previewSchemeName;
import '../system_font_picker.dart';
import 'theme_draft.dart';
import 'theme_fields.dart' show toolbarPath;
import 'theme_view.dart';

/// The theme with its draft. A part that is pressed opens its setting.
class ThemeEditorStage extends StatelessWidget {
  const ThemeEditorStage({
    super.key,
    required this.draft,
    required this.onOpen,
    required this.toolbar,
    this.controls = const [],
  });
  final ThemeDraft draft;

  /// Shows the bar above the keys without candidates.
  final bool toolbar;

  /// Takes the path of the setting.
  final ValueChanged<String> onOpen;
  final List<Widget> controls;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: draft.previewListenable,
    builder: (context, _) {
      final look = draft.view?.look;
      // As high for both platforms: switching moves nothing.
      return PreviewStage.keyboard(
        label: draft.name,
        loading: look == null,
        controls: [
          if (draft.mobile)
            AppIconButton(
              AppIcons.playerPlay,
              label: '试按',
              onPress: look == null ? null : draft.playDemo,
            ),
          ...controls,
        ],
        child: look == null
            ? null
            : RepaintBoundary(
                child: draft.mobile ? _keyboard(look) : _candidates(look),
              ),
      );
    },
  );

  Widget _keyboard(Json look) {
    final c = draft.controller;
    // Match the 390 px phone keyboard proportion and 12 px rounded shell
    // inside PreviewStage.keyboard (`skin-theme-editor.css`, `ime.css`).
    return SizedBox(
      width: 390,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: CandidatePanelPreview(
          userRoot: c.info.userRoot,
          editorPreview: true,
          highlightPath: draft.marked,
          onEditField: onOpen,
          pressFxDemoNonce: draft.demo,
          focusedPreviewKey: draft.pressedKey,
          onFocusPreviewKey: (row, col) => draft.press((row, col)),
          theme: look,
          fontCatalog: SystemFontCatalog.forController(c),
          keyboard: true,
          showKeyboardCandidates:
              !toolbar && !(draft.marked?.startsWith(toolbarPath) ?? false),
          keyboardSettings: c.androidSettings,
          spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
          showPreedit: false,
          keyboardSchemeName: previewSchemeName(c),
          candidates: c.candidatePreviewCandidates,
          keyboardLogo: SchemaLogo(controller: c, size: 28),
        ),
      ),
    );
  }

  Widget _candidates(Json look) {
    final c = draft.controller, fonts = SystemFontCatalog.forController(c);
    // Keep the PC preview at the stage's own width (`box.minWidth`) so
    // `PreviewStage.keyboard`'s 480 px ceiling does not scale it down to 75%.
    return LayoutBuilder(
      builder: (context, box) => ConstrainedBox(
        constraints: BoxConstraints(maxWidth: box.minWidth),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          // Matches `.p-skin-theme-editor .e-pc { gap: 28px }`.
          spacing: 28,
          children: [
            CandidatePanelPreview(
              userRoot: c.info.userRoot,
              editorPreview: true,
              highlightPath: draft.marked,
              onEditField: onOpen,
              theme: look,
              fontCatalog: fonts,
              showPreedit: !draft.previewEmbedded,
              preedit: c.candidatePreviewPreedit,
              candidateCount: 3,
              candidates: c.candidatePreviewCandidates,
            ),
            Semantics(
              label: '模式提示预览',
              child: themePreviewOutline(
                themePreviewEditTarget(
                  ModeHintBadge(
                    theme: look,
                    userRoot: c.info.userRoot,
                    fontCatalog: fonts,
                    onEditField: onOpen,
                  ),
                  'pc.modeHint.background',
                  onOpen,
                ),
                draft.marked?.startsWith('pc.modeHint.') ?? false,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
