import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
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
  await showAppDialog<void>(
    context,
    builder: (context) => ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final view = AppUpdateView(context, c, c.appUpdate ?? update);
        return DialogPane(
          title: AppStrings.checkAppUpdate(locale),
          actions: [
            AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
            ...view.actions(dialog: true).reversed,
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              Row(
                spacing: AppSpace.s12,
                children: [
                  const IconTile.icon(AppIcons.circleArrowUp),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(AppStrings.appUpdate, style: AppType.strong),
                        Text(
                          view.version,
                          style: AppType.body
                              .merge(AppType.tabular)
                              .copyWith(color: AppPalette.of(context).muted),
                        ),
                      ],
                    ),
                  ),
                  StatusBadge(view.runtime),
                ],
              ),
              ?view.details(),
            ],
          ),
        );
      },
    ),
  );
}
