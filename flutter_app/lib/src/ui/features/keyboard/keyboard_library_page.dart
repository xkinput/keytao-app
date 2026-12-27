import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../../shell_frame.dart';
import 'keyboard_actions.dart';
import 'keyboard_editor.dart';
import 'keyboard_pictures.dart';

/// 键盘方案: every keyboard with a picture and what can be done with it.
Future<void> openKeyboardLibrary(
  BuildContext context,
  AppController controller,
) => openSubPage(
  context,
  controller,
  (_) => KeyboardLibraryPage(controller: controller),
);

class KeyboardLibraryPage extends StatefulWidget {
  const KeyboardLibraryPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<KeyboardLibraryPage> createState() => _KeyboardLibraryPageState();
}

class _KeyboardLibraryPageState extends State<KeyboardLibraryPage>
    with KeyboardActions {
  bool _importing = false;

  /// The keyboard that is being switched to.
  String? _applying;

  /// An import that worked, but not in full.
  ({String title, String text})? _warning;

  @override
  AppController get controller => widget.controller;

  Future<void> _apply(KeyboardSummaryDto keyboard) => perform(() async {
    setState(() => _applying = keyboard.id);
    try {
      await applyKeyboard(keyboard.id);
      say('已切换为 ${keyboard.name}');
    } finally {
      if (mounted) setState(() => _applying = null);
    }
  });

  Future<void> _import(Future<String?> Function() read) => perform(() async {
    _warning = null;
    final text = await read();
    if (text == null || !mounted) return;
    setState(() => _importing = true);
    try {
      final result = await importKeyboard(text);
      if (result == null || !mounted) return;
      final done = switch (result.disposition) {
        'copied' => '已另存为副本 ${result.name}',
        'overwritten' => '已覆盖 ${result.name}',
        _ => '已导入 ${result.name}',
      };
      if (result.warnings.isEmpty) return say(done);
      setState(
        () => _warning = (title: done, text: result.warnings.join('\n')),
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  });

  Future<void> _duplicate(KeyboardSummaryDto keyboard) => perform(() async {
    final copy = await controller.duplicateKeyboardProfile(keyboard.id);
    say('已创建副本「${copy.name}」');
  });

  @override
  Widget build(BuildContext context) {
    final free = !working && !controller.busy;
    final keyboards = controller.keyboards;
    final recommended = {
      for (final keyboard in controller.recommendedKeyboards) keyboard.id,
    };
    final theme = keyboardPreviewTheme(context, controller);
    final schemeName = keyboardSchemeName(controller);
    return PageScaffold(
      key: const ValueKey('keyboard-library-page'),
      title: '键盘方案',
      onBack: () => Navigator.maybePop(context),
      actions: [
        AppMenu(
          key: const ValueKey('keyboard-import-button'),
          trigger:
              (context, {required open, required toggle, required focusNode}) =>
                  AppButton(
                    '导入',
                    icon: AppIcons.download,
                    focusNode: focusNode,
                    expanded: open,
                    onPress: free ? toggle : null,
                  ),
          groups: [
            [
              MenuEntry(
                '粘贴导入',
                icon: AppIcons.clipboard,
                onPress: () => _import(clipboardText),
              ),
              MenuEntry(
                '导入文件',
                icon: AppIcons.folderOpen,
                onPress: () => _import(fileText),
              ),
            ],
          ],
        ),
      ],
      banner:
          problemBanner ??
          switch (_warning) {
            null => null,
            final warning => NoticeBanner(
              tone: Tone.warning,
              title: warning.title,
              description: warning.text,
              onDismiss: () => setState(() => _warning = null),
            ),
          },
      children: [
        if (_importing) const AppCard(children: [AppProgress(label: '正在导入')]),
        Masonry(
          minColumnWidth: 264,
          maxColumns: 3,
          children: [
            if (keyboards.isEmpty)
              for (var i = 0; i < 6; i++)
                const _KeyboardCard(
                  picture: _BlankPicture(),
                  title: Skeleton(lines: 2, label: '正在加载键盘方案…'),
                ),
            for (final keyboard in keyboards)
              _card(
                keyboard,
                theme: theme,
                schemeName: schemeName,
                recommended: recommended.contains(keyboard.id),
                free: free,
              ),
          ],
        ),
      ],
    );
  }

  Widget _card(
    KeyboardSummaryDto keyboard, {
    required Map<String, dynamic> theme,
    required String schemeName,
    required bool recommended,
    required bool free,
  }) {
    final KeyboardSummaryDto(:id, :name, :current) = keyboard;
    void edit() =>
        openKeyboardEditor(context, controller, id: id, fromLibrary: true);
    return _KeyboardCard(
      key: ValueKey('keyboard-library-card-$id'),
      selected: current,
      picture: KeyboardThumb(
        controller: controller,
        theme: theme,
        schemeName: schemeName,
        keyboard: keyboard,
      ),
      title: Semantics(
        header: true,
        child: Text(
          name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppType.title,
        ),
      ),
      tags: [
        if (current) const StatusBadge('使用中', tone: Tone.accent),
        if (recommended) const StatusBadge('推荐', tone: Tone.accent),
        if (!keyboard.builtIn) const StatusBadge('自定义'),
      ],
      actions: [
        if (!current)
          AppButton(
            '使用',
            key: ValueKey('keyboard-use-$id'),
            semanticsLabel: '使用$name',
            busy: _applying == id,
            onPress: free ? () => _apply(keyboard) : null,
          ),
        if (current || !AppDensity.of(context).isTouch)
          AppButton(
            '编辑',
            key: ValueKey('keyboard-edit-$id'),
            rank: current ? ButtonRank.secondary : ButtonRank.ghost,
            semanticsLabel: '编辑$name',
            onPress: free ? edit : null,
          )
        else
          AppIconButton(
            AppIcons.pencil,
            key: ValueKey('keyboard-edit-$id'),
            label: '编辑$name',
            onPress: free ? edit : null,
          ),
      ],
      more: AppMenuButton(
        key: ValueKey('keyboard-more-$id'),
        label: '$name，更多',
        groups: keyboardMenu(
          free: free,
          builtIn: keyboard.builtIn,
          onDuplicate: () => _duplicate(keyboard),
          onRename: () => perform(() => renameKeyboard(id, name)),
          onCopy: () => perform(() => exportKeyboard(id, copy: true)),
          onExport: () => perform(() => exportKeyboard(id)),
          onDelete: () => perform(() => deleteKeyboard(id, name)),
        ),
      ),
    );
  }
}

/// The "…" menu of a keyboard. Built-in ones keep their name and stay.
List<List<MenuEntry>> keyboardMenu({
  required bool free,
  required bool builtIn,
  required VoidCallback onDuplicate,
  required VoidCallback onRename,
  required VoidCallback onCopy,
  required VoidCallback onExport,
  required VoidCallback onDelete,
  List<MenuEntry> extra = const [],
}) => [
  [
    MenuEntry(
      '复制副本',
      icon: AppIcons.filePlus,
      onPress: free ? onDuplicate : null,
    ),
    if (!builtIn)
      MenuEntry('重命名', icon: AppIcons.pencil, onPress: free ? onRename : null),
  ],
  [
    MenuEntry('复制分享串', icon: AppIcons.copy, onPress: free ? onCopy : null),
    MenuEntry('导出文件', icon: AppIcons.upload, onPress: free ? onExport : null),
  ],
  if (extra.isNotEmpty) extra,
  if (!builtIn)
    [
      MenuEntry(
        '删除',
        icon: AppIcons.trash,
        danger: true,
        onPress: free ? onDelete : null,
      ),
    ],
];

/// Picture above the text, or beside it on a phone when there is room.
class _KeyboardCard extends StatelessWidget {
  const _KeyboardCard({
    super.key,
    this.selected = false,
    required this.picture,
    required this.title,
    this.tags = const [],
    this.actions = const [],
    this.more,
  });
  final bool selected;
  final Widget picture, title;
  final List<Widget> tags, actions;
  final Widget? more;

  @override
  Widget build(BuildContext context) => AppCard(
    look: selected ? CardLook.selected : CardLook.plain,
    children: [
      LayoutBuilder(
        builder: (context, box) {
          final scaler = MediaQuery.textScalerOf(context);
          final beside =
              WidthClass.of(context) == WidthClass.compact &&
              box.maxWidth >= scaler.scale(300);
          final thumb = ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: SizedBox(
              width: beside ? 128 : double.infinity,
              height: beside ? 100 : 176,
              child: picture,
            ),
          );
          final buttons = more == null
              ? null
              : Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: beside ? AppSpace.s4 : AppSpace.s8,
                        runSpacing: AppSpace.s4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: actions,
                      ),
                    ),
                    more!,
                  ],
                );
          final badges = tags.isEmpty
              ? null
              : Wrap(
                  spacing: AppSpace.s4,
                  runSpacing: AppSpace.s4,
                  children: tags,
                );
          if (!beside) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [
                thumb,
                if (box.maxWidth >= scaler.scale(230))
                  Row(
                    spacing: AppSpace.s8,
                    children: [
                      Expanded(child: title),
                      ?badges,
                    ],
                  )
                else ...[
                  title,
                  ?badges,
                ],
                ?buttons,
              ],
            );
          }
          return Row(
            spacing: AppSpace.s12,
            children: [
              thumb,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s4,
                  children: [title, ?badges, ?buttons],
                ),
              ),
            ],
          );
        },
      ),
    ],
  );
}

class _BlankPicture extends StatelessWidget {
  const _BlankPicture();

  @override
  Widget build(BuildContext context) =>
      LoadingPulse(child: ColoredBox(color: AppPalette.of(context).control));
}
