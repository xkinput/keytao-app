import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../components/components.dart';

void showChangelog(BuildContext context, AppController c, String body) {
  showAppDialog<void>(
    context,
    large: true,
    builder: (context) => DialogPane(
      title: c.changelogTitle!,
      actions: [
        AppButton(
          AppStrings.close,
          rank: ButtonRank.primary,
          onPress: () => Navigator.pop(context),
        ),
      ],
      child: SelectableText(
        body,
        style: AppType.body.copyWith(fontFamily: 'monospace'),
      ),
    ),
  );
}
