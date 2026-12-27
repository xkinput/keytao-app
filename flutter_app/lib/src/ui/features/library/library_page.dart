import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../dictionary_editor.dart';
import '../../user_words.dart';
import '../../widgets.dart';
import 'account_card.dart';

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return AppPageBody(
      controller: c,
      page: AppPage.library,
      fullWidth: true,
      spacing: 0,
      children: [
        HairlineGridSection(
          children: [
            HairlineGridCell(
              child: Section(
                title: '自造词',
                trailing: ActionButton(
                  '查看自造词',
                  icon: AppIcons.book,
                  onPress:
                      c.busyOutsideDeployment ||
                          (c.installedPackages.isEmpty &&
                              c.local?.installed != true)
                      ? null
                      : () => openUserWords(context, c),
                ),
                children: [],
              ),
            ),
            if (c.isMobile)
              HairlineGridCell(
                child: Section(
                  title: '自定义短语',
                  children: [
                    SettingRow(
                      AppStrings.phrases,
                      child: ActionButton(
                        '编辑',
                        onPress: !c.busyOutsideDeployment && c.androidSettings != null
                            ? () => showFDialog<void>(
                                context: context,
                                barrierDismissible: false,
                                builder: (_, _, animation) => _PhrasesEditor(
                                  controller: c,
                                  animation: animation,
                                ),
                              )
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            HairlineGridCell(
              child: Section(
                title: 'Rime 词库',
                trailing: ActionButton(
                  '浏览与编辑',
                  icon: AppIcons.book,
                  onPress: c.busyOutsideDeployment || (c.installedPackages.isEmpty && c.local?.installed != true)
                      ? null
                      : () => openDictionaryEditor(context, c),
                ),
                children: [
                  if (!c.isMobile)
                    Text(
                      '右键点击候选词可置顶、隐藏、修改或插入词条。键道6等已接入的 Rime 方案也支持选中候选词后按 Ctrl+Shift+E 编辑。',
                      style: context.theme.typography.body.sm.copyWith(
                        color: context.theme.colors.mutedForeground,
                      ),
                    ),
                ],
              ),
            ),
            HairlineGridCell(child: AccountCard(controller: c)),
            if (c.userWordsReport != null || c.userWordsReportError != null)
              UserWordsNotice(controller: c),
          ],
        ),
      ],
    );
  }
}

class _PhrasesEditor extends StatefulWidget {
  const _PhrasesEditor({required this.controller, required this.animation});
  final AppController controller;
  final Animation<double> animation;

  @override
  State<_PhrasesEditor> createState() => _PhrasesEditorState();
}

class _PhrasesEditorState extends State<_PhrasesEditor> {
  late final _phrases = [...widget.controller.androidSettings!.phrases];
  final _text = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _add() {
    final phrase = _text.text.trim();
    if (phrase.isEmpty) return;
    setState(() => _phrases.add(phrase));
    _text.clear();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final saved = await widget.controller.saveAndroid({'phrases': _phrases});
    if (!mounted) return;
    if (saved) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _error = widget.controller.error ?? '保存失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AppDialog(
      title: AppStrings.phrases,
      animation: widget.animation,
      actions: [
        ActionButton(
          AppStrings.cancel,
          onPress: _saving ? null : () => Navigator.pop(context),
        ),
        ActionButton('保存', primary: true, onPress: _saving ? null : _save),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          SizedBox(
            height: 220,
            child: ReorderableListView.builder(
              itemCount: _phrases.length,
              onReorderItem: (from, to) {
                if (_saving) return;
                setState(() {
                  _phrases.insert(to, _phrases.removeAt(from));
                });
              },
              itemBuilder: (context, index) => Padding(
                key: ValueKey('$index:${_phrases[index]}'),
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  spacing: 8,
                  children: [
                    const Icon(
                      AppIcons.gripVertical,
                      size: 18,
                      semanticLabel: '拖动排序',
                    ),
                    Expanded(child: Text(_phrases[index])),
                    FButton.icon(
                      variant: FButtonVariant.ghost,
                      onPress: _saving
                          ? null
                          : () => setState(() => _phrases.removeAt(index)),
                      child: const Icon(
                        AppIcons.trash,
                        size: 18,
                        semanticLabel: '移除短语',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          FTextField(
            label: const Text('添加短语'),
            control: FTextFieldControl.managed(controller: _text),
            enabled: !_saving,
            onSubmit: (_) => _add(),
          ),
          ActionButton('添加', onPress: _saving ? null : _add),
          if (_error case final error?) ErrorMessage(error),
        ],
      ),
    ),
  );
}
