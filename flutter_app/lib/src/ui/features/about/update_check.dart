import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../notices.dart';

/// Asks for a new version. A message says when there is none, a dialog
/// takes a found one from the download to the installation.
Future<void> checkForUpdates(BuildContext context, AppController c) async {
  final locale = Localizations.localeOf(context);
  final update = await c.checkAppUpdateNow();
  if (!context.mounted) return;
  if (update == null) {
    if (c.appUpdateError case final error?) {
      c.showToast(AppStrings.appUpdateFailure(locale, error));
    }
    return;
  }
  if (!update.hasUpdate) {
    c.showToast(AppStrings.appUpToDate(locale));
    return;
  }
  await showAppUpdateDialog(context, c, update);
}
