import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'keyboard_pictures.dart';

/// Offers the keyboards that suit the current scheme. Returns the id to
/// switch to.
Future<String?> showRecommendedKeyboardDialog(
  BuildContext context,
  AppController controller,
  List<KeyboardSummaryDto> choices,
) {
  final theme = keyboardPreviewTheme(context, controller);
  final schemeName = keyboardSchemeName(controller);
  var selected = choices.first;
  return showAppDialog<String>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => DialogPane(
        title: '切换推荐键盘',
        actions: [
          AppButton('暂不切换', onPress: () => Navigator.pop(context)),
          AppButton(
            '切换为 ${selected.name}',
            rank: ButtonRank.primary,
            onPress: () => Navigator.pop(context, selected.id),
          ),
        ],
        child: Column(
          key: const ValueKey('recommended-keyboard-dialog'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            if (choices.length == 1)
              Text('当前方案推荐使用「${selected.name}」，是否立即切换？')
            else if (choices.length <= 3)
              Segmented<String>(
                label: '推荐键盘',
                full: true,
                options: {for (final board in choices) board.id: board.name},
                value: selected.id,
                onChanged: (id) => setState(
                  () => selected = choices.firstWhere((b) => b.id == id),
                ),
              )
            else
              AppSelect<String>(
                label: '推荐键盘',
                showLabel: true,
                options: {for (final board in choices) board.id: board.name},
                value: selected.id,
                onChanged: (id) => setState(
                  () => selected = choices.firstWhere((b) => b.id == id),
                ),
              ),
            PreviewStage.keyboard(
              showLabel: false,
              child: KeyboardPicture(
                controller: controller,
                theme: theme,
                schemeName: schemeName,
                layoutJson: selected.previewLayoutJson,
                mnemonics: showsMnemonics(selected),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
