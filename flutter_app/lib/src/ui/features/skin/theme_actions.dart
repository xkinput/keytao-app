import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' show MarketKindDto;
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import '../market/market_share_page.dart';
import 'theme_thumbnail.dart';

/// Opens 「分享到在线市场」 pre-selected to this own theme.
Future<void> shareThemeToMarket(
  BuildContext context,
  AppController controller,
  String id,
) => openMarketShare(
  context,
  controller,
  kind: MarketKindDto.theme,
  localId: id,
);

/// Asks for a new name and saves it.
Future<void> renameTheme(
  BuildContext context,
  AppController controller, {
  required String id,
  required String name,
}) async {
  final next = await showAppDialog<String>(
    context,
    builder: (context) => _NameDialog(name: name),
  );
  if (next == null || next == name) return;
  await controller.themeLibraryAction(
    () => core.renameTheme(id: id, name: next),
    libraryChanged: true,
  );
}

/// Shares a theme as a file or, with [copy], as text on the clipboard.
Future<void> shareTheme(
  BuildContext context,
  AppController controller,
  String id, {
  bool copy = false,
}) async {
  final exported = await core.exportTheme(id: id);
  if (!context.mounted) return;
  if (copy && !exported.useFile) {
    await Clipboard.setData(ClipboardData(text: exported.shareString));
    if (context.mounted) showToast(context, '分享串已复制');
    return;
  }
  if (copy &&
      !await confirm(
        context,
        title: '分享串超过 4000 字符',
        text: '请使用文件分享',
        ok: '导出文件',
      )) {
    return;
  }
  await controller.shareThemeFile(exported);
}

/// What to do with an imported theme whose name exists. Null means cancel.
Future<bool?> askThemeOverwrite(
  BuildContext context,
  String name, {
  AppController? controller,
  ThemeSummaryDto? existing,
}) => showAppDialog<bool>(
  context,
  builder: (context) => DialogPane(
    title: '同名主题已存在',
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton('覆盖', onPress: () => Navigator.pop(context, true)),
      AppButton(
        '另存为副本',
        rank: ButtonRank.primary,
        onPress: () => Navigator.pop(context, false),
      ),
    ],
    child: existing == null || controller == null
        ? Text(name)
        : Row(
            spacing: AppSpace.s16,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.md),
                child: SizedBox(
                  width: 160,
                  height: 104,
                  child: ThemeThumbnail(
                    controller: controller,
                    theme: existing,
                  ),
                ),
              ),
              Expanded(child: Text(name, style: AppType.strong)),
            ],
          ),
  ),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.name});
  final String name;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _text = TextEditingController(text: widget.name);

  String get _name => _text.text.trim();
  bool get _valid => _name.isNotEmpty && _name.characters.length <= 64;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    if (_valid) Navigator.pop(context, _name);
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: '重命名',
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton('保存', rank: ButtonRank.primary, onPress: _valid ? _save : null),
    ],
    child: AppTextField(
      label: '主题名',
      controller: _text,
      autofocus: true,
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _save(),
    ),
  );
}
