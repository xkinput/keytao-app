import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'library_widgets.dart';
import 'sortable_lines.dart';

/// 常用短语 of the phone keyboard. The settings of the phone must be loaded.
Future<void> showPhrasesDialog(
  BuildContext context,
  AppController controller,
) => showAppDialog<void>(
  context,
  dismissible: false,
  builder: (_) => _PhrasesForm(controller: controller),
);

class _PhrasesForm extends StatefulWidget {
  const _PhrasesForm({required this.controller});
  final AppController controller;

  @override
  State<_PhrasesForm> createState() => _PhrasesFormState();
}

class _PhrasesFormState extends State<_PhrasesForm> {
  late final _saved = [...widget.controller.androidSettings!.phrases];
  late final _phrases = [..._saved];
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _take() {
    final phrase = _text.text.trim();
    if (phrase.isNotEmpty) _phrases.add(phrase);
    _text.clear();
  }

  void _add() {
    setState(_take);
    _focus.requestFocus();
  }

  Future<void> _save() async {
    setState(() {
      // Also the phrase that is typed but not added yet.
      _take();
      _saving = true;
      _error = null;
    });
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
  Widget build(BuildContext context) => EditGuard(
    dirty: _text.text.trim().isNotEmpty || !listEquals(_phrases, _saved),
    locked: _saving,
    child: DialogPane(
      title: AppStrings.phrases,
      actions: [
        AppButton(
          AppStrings.cancel,
          onPress: _saving ? null : () => EditGuard.close(context),
        ),
        AppButton(
          '保存',
          rank: ButtonRank.primary,
          busy: _saving,
          onPress: _saving ? null : _save,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          if (_error case final error?)
            NoticeBanner(tone: Tone.error, title: error),
          if (_phrases.isNotEmpty)
            SortableLines(
              names: _phrases,
              onMove: _saving
                  ? null
                  : (from, to) => setState(
                      () => _phrases.insert(to, _phrases.removeAt(from)),
                    ),
              line: (context, index) => Row(
                spacing: AppSpace.s8,
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpace.s8,
                      ),
                      child: Text(_phrases[index], style: AppType.body),
                    ),
                  ),
                  AppIconButton(
                    AppIcons.trash,
                    label: '移除短语，${_phrases[index]}',
                    onPress: _saving
                        ? null
                        : () => setState(() => _phrases.removeAt(index)),
                  ),
                ],
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: AppTextField(
                  label: '添加短语',
                  controller: _text,
                  focusNode: _focus,
                  enabled: !_saving,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _add(),
                ),
              ),
              AppButton('添加', onPress: _saving ? null : _add),
            ],
          ),
        ],
      ),
    ),
  );
}
