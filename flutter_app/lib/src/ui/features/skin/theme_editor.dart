import 'package:flutter/widgets.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../shell_frame.dart' show goToPage, openSubPage;
import 'editor/theme_draft.dart';
import 'editor/theme_editor_page.dart';

/// Opens 编辑主题 for the current theme. Ends when it is left.
///
/// The draft lives here and not in the page: the navigation may take the page
/// away at any time, and then the changes are still there to be saved.
Future<void> showThemeEditorDialog(
  BuildContext context, {
  required AppController controller,
}) async {
  // Outlives the page below, too.
  final navigator = Navigator.of(context).overlay!.context;
  final draft = ThemeDraft(controller);
  try {
    while (true) {
      if (!navigator.mounted) return;
      await openSubPage(
        navigator,
        controller,
        (_) => ThemeEditorPage(draft: draft),
      );
      if (!navigator.mounted) return;
      if (await leaveThemeDraft(navigator, draft)) return;
      goToPage(controller, AppPage.skin);
    }
  } finally {
    draft.dispose();
  }
}
