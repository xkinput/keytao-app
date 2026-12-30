import 'package:flutter/widgets.dart';

import '../../../app/controller.dart';
import '../../shell_frame.dart' show openSubPage;
import 'editor/theme_editor_page.dart';

/// Opens 编辑主题 for the current theme. Ends when it is left.
Future<void> showThemeEditorDialog(
  BuildContext context, {
  required AppController controller,
}) => openSubPage(
  context,
  controller,
  (_) => ThemeEditorPage(controller: controller),
  listenable: const AlwaysStoppedAnimation(null),
);
