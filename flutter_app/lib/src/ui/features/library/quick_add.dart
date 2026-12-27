import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'word_editor.dart';
import 'word_window.dart';

Widget quickAddForm(
  AppController controller, {
  required String package,
  String? schema,
  String? initialWord,
  String? initialCode,
  bool standalone = false,
  Future<UserWordComparisonDto> Function(String word, String code)? lookup,
}) {
  final resolvedScheme = package.startsWith('builtin/')
      ? package.substring('builtin/'.length)
      : package;
  return WordEditor(
    controller: controller,
    schemeKey: resolvedScheme,
    sourcePackage: package,
    schemaId: schema,
    initialWord: initialWord,
    initialCode: initialCode,
    quickAdd: true,
    standalone: standalone,
    lookup:
        lookup ??
        (word, code) => core.lookupUserWord(
          schemeKey: resolvedScheme,
          word: word,
          code: code,
        ),
    onChanged: () {
      if (!standalone) {
        controller.markUserWordsChanged(resolvedScheme, autoDeploy: false);
      }
    },
  );
}

Future<void> showQuickAddUserWordDialog(
  BuildContext context,
  AppController controller, {
  String? packageKey,
  String? schemaId,
  String? initialWord,
  String? initialCode,
  Future<UserWordComparisonDto> Function(String word, String code)? lookup,
}) async {
  final active =
      controller.activeIsolatedPackageKey ?? controller.activeSchemeKey;
  final package = packageKey ?? active;
  final schema = schemaId?.isNotEmpty == true
      ? schemaId
      : (package == active ? controller.currentSchemaId : null);
  if (await openWordActionWindow(
    controller,
    package: package,
    schema: schema,
    word: initialWord,
    code: initialCode,
  )) {
    return;
  }
  if (!context.mounted) return;
  await showAppDialog<bool>(
    context,
    dismissible: false,
    builder: (_) => quickAddForm(
      controller,
      package: package,
      schema: schema,
      initialWord: initialWord,
      initialCode: initialCode,
      lookup: lookup,
    ),
  );
}
