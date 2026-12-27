import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';
import '../../mobile_toolbar_editor.dart';
import 'keyboard_preview.dart' show previewSchemeName, savedPreviewTheme;
import 'phone_pages.dart' show SettingsSubPage;
import 'setting_fields.dart';
import 'voice_section.dart';

class ToolsPage extends StatelessWidget {
  const ToolsPage({super.key, required this.controller});
  final AppController controller;

  static const title = '工具栏、剪贴板与语音';

  @override
  Widget build(BuildContext context) => SettingsSubPage(
    title: title,
    children: [
      _toolbar(context),
      _clipboard(),
      VoiceSection(controller: controller),
    ],
  );

  Widget _toolbar(BuildContext context) {
    final c = controller;
    return SettingGroup(
      title: '候选工具栏',
      children: [
        SettingTile.action(
          key: const ValueKey('mobile-toolbar-editor-button'),
          label: '自定义工具栏',
          description: mobileToolbarSummary(c.mobileToolbarButtons),
          onPress: KeyboardFields(c).enabled
              ? () => showMobileToolbarEditor(
                  context,
                  controller: c,
                  previewTheme: savedPreviewTheme(context, c),
                  schemeName: previewSchemeName(c),
                )
              : null,
        ),
      ],
    );
  }

  Widget _clipboard() {
    final fields = KeyboardFields(controller);
    final s = fields.settings;
    final history = s?.clipboardHistoryEnabled ?? true;
    final hint = s?.clipboardSuggestionEnabled ?? true;
    return SettingGroup(
      title: AppStrings.clipboard,
      children: [
        fields.toggle(
          AppStrings.clipboardHistoryEnabled,
          'clipboardHistoryEnabled',
          history,
        ),
        fields.slider(
          '历史记录上限',
          'clipboardHistoryLimit',
          s?.clipboardHistoryLimit ?? 50,
          min: 10,
          max: 200,
          unit: ' 条',
          available: history,
        ),
        fields.toggle(
          AppStrings.clipboardSuggestionEnabled,
          'clipboardSuggestionEnabled',
          hint,
          available: history,
        ),
        fields.slider(
          '提示超时',
          'clipboardSuggestionTimeoutSec',
          s?.clipboardSuggestionTimeoutSec ?? 30,
          min: 5,
          max: 120,
          unit: ' 秒',
          available: history && hint,
        ),
        fields.toggle(
          AppStrings.clipboardReturnAfterPaste,
          'clipboardReturnAfterPaste',
          s?.clipboardReturnAfterPaste ?? true,
          available: history,
        ),
        fields.toggle(
          AppStrings.clipboardHideSensitive,
          'clipboardHideSensitive',
          s?.clipboardHideSensitive ?? true,
          available: history,
        ),
      ],
    );
  }
}
