import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart' show MarketKindDto;
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import '../market/market_share_page.dart';
import 'keyboard_pictures.dart';

/// Asks for one short text. [check] returns what is wrong with it.
Future<String?> askText(
  BuildContext context, {
  required String title,
  required String label,
  required String ok,
  String value = '',
  String? placeholder,
  required String? Function(String text) check,
}) => showAppDialog<String>(
  context,
  builder: (_) => _TextPane(
    title: title,
    label: label,
    ok: ok,
    value: value,
    placeholder: placeholder,
    check: check,
  ),
);

class _TextPane extends StatefulWidget {
  const _TextPane({
    required this.title,
    required this.label,
    required this.ok,
    required this.value,
    required this.placeholder,
    required this.check,
  });
  final String title, label, ok, value;
  final String? placeholder;
  final String? Function(String text) check;

  @override
  State<_TextPane> createState() => _TextPaneState();
}

class _TextPaneState extends State<_TextPane> {
  late final _text = TextEditingController(text: widget.value);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit(String text) {
    final error = widget.check(text.trim());
    if (error == null) return Navigator.pop(context, text.trim());
    setState(() => _error = error);
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: widget.title,
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton(
        widget.ok,
        rank: ButtonRank.primary,
        onPress: () => _submit(_text.text),
      ),
    ],
    child: AppTextField(
      label: widget.label,
      placeholder: widget.placeholder,
      controller: _text,
      autofocus: true,
      error: _error,
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: _submit,
    ),
  );
}

/// What the library and the editor do with a whole keyboard: share, copy,
/// rename, delete and import, with one of them at a time.
mixin KeyboardActions<T extends StatefulWidget> on State<T> {
  AppController get controller;

  /// One of the actions runs.
  bool working = false;
  Completer<void>? _workDone;

  /// Waits until any running [perform] finishes.
  Future<void> waitForWork() => _workDone?.future ?? Future.value();

  /// What went wrong, for a banner on the page.
  String? problem;

  Future<void> perform(Future<void> Function() action) async {
    if (working || controller.busy) return;
    final done = Completer<void>();
    _workDone = done;
    setState(() {
      working = true;
      problem = null;
    });
    try {
      await action();
    } catch (failure) {
      if (mounted) setState(() => problem = errorText(failure));
    } finally {
      _workDone = null;
      if (!done.isCompleted) done.complete();
      if (mounted) setState(() => working = false);
    }
  }

  void say(String message) {
    if (mounted) showToast(context, message);
  }

  /// The banner of the page, if there is something to tell.
  Widget? get problemBanner => problem == null
      ? null
      : NoticeBanner(
          tone: Tone.error,
          title: problem!,
          onDismiss: () => setState(() => problem = null),
        );

  /// False when it failed. The controller knows why.
  Future<bool> applyKeyboard(String id) async {
    if (await controller.applyKeyboardProfile(id)) return true;
    throw StateError(controller.error ?? '切换键盘失败');
  }

  /// Opens 「分享到在线市场」 pre-selected to this own keyboard.
  Future<void> shareKeyboardToMarket(String id) => openMarketShare(
    context,
    controller,
    kind: MarketKindDto.keyboard,
    localId: id,
  );

  /// Copies the share string, or writes the file.
  Future<void> exportKeyboard(String id, {bool copy = false}) async {
    final exported = await controller.exportKeyboardProfile(id);
    if (!mounted) return;
    if (copy && !exported.useFile) {
      await Clipboard.setData(ClipboardData(text: exported.shareString));
      return say('键盘分享串已复制');
    }
    if (copy &&
        await showAppDialog<bool>(
              context,
              builder: (context) => DialogPane(
                title: '分享串超过 4000 字符',
                actions: [
                  AppButton('取消', onPress: () => Navigator.pop(context, false)),
                  AppButton(
                    '导出文件',
                    rank: ButtonRank.primary,
                    onPress: () => Navigator.pop(context, true),
                  ),
                ],
                child: const Text('该键盘配置较大，请使用文件分享'),
              ),
            ) !=
            true) {
      return;
    }
    await controller.shareKeyboardFile(exported);
    say('已导出 ${exported.fileName}');
  }

  /// Returns the new name, or null when the user went back.
  Future<String?> renameKeyboard(String id, String name) async {
    final next = await askText(
      context,
      title: '重命名键盘',
      label: '键盘名称',
      ok: '确定',
      value: name,
      check: (text) => text.isEmpty ? '请填写键盘名称' : null,
    );
    if (next == null) return null;
    final renamed = await controller.renameKeyboardProfile(id, next);
    say('已重命名为「${renamed.name}」');
    return renamed.name;
  }

  /// True when the keyboard is gone.
  Future<bool> deleteKeyboard(String id, String name) async {
    if (!await confirm(
      context,
      title: '删除自定义键盘',
      text: '确定删除「$name」吗？此操作无法撤销。',
      ok: '删除',
      danger: true,
    )) {
      return false;
    }
    if (!await controller.deleteKeyboardProfile(id)) {
      throw StateError(controller.error ?? '删除键盘失败');
    }
    say('已删除「$name」');
    return true;
  }

  Future<String?> clipboardText() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.trim().isEmpty) throw StateError('剪贴板为空');
    return text;
  }

  Future<String?> fileText() async {
    final file = await openFile();
    if (file == null) return null;
    if (await file.length() > 384 * 1024) {
      throw StateError('键盘配置文件超过 384 KiB 上限');
    }
    return file.readAsString();
  }

  /// Null when the user went back. A clash with a built-in keyboard makes a
  /// copy without asking. [onBusy] turns off while the conflict question is
  /// open, then back on when the import goes on.
  Future<KeyboardImportResultDto?> importKeyboard(
    String text, {
    ValueChanged<bool>? onBusy,
  }) async {
    onBusy?.call(true);
    final KeyboardImportPreviewDto preview;
    try {
      preview = await controller.previewKeyboardImport(text);
    } catch (_) {
      onBusy?.call(false);
      rethrow;
    }
    if (!mounted) {
      onBusy?.call(false);
      return null;
    }
    var overwrite = false;
    if (preview.conflict && !preview.builtInConflict) {
      onBusy?.call(false);
      final choice = await _askConflict(preview);
      if (choice == null || !mounted) return null;
      overwrite = choice;
      onBusy?.call(true);
    }
    try {
      return await controller.importKeyboardProfile(text, overwrite: overwrite);
    } finally {
      onBusy?.call(false);
    }
  }

  Future<bool?> _askConflict(KeyboardImportPreviewDto preview) =>
      showAppDialog<bool>(
        context,
        builder: (context) => DialogPane(
          title: '同名键盘配置已存在',
          actions: [
            AppButton('取消', onPress: () => Navigator.pop(context)),
            AppButton(
              '覆盖',
              rank: ButtonRank.danger,
              onPress: () => Navigator.pop(context, true),
            ),
            AppButton(
              '另存为副本',
              rank: ButtonRank.primary,
              onPress: () => Navigator.pop(context, false),
            ),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              Text(preview.name),
              PreviewStage.keyboard(
                child: KeyboardPicture(
                  controller: controller,
                  theme: keyboardPreviewTheme(context, controller),
                  schemeName: keyboardSchemeName(controller),
                  layoutJson: preview.previewLayoutJson,
                  mnemonics: false,
                ),
              ),
            ],
          ),
        ),
      );
}
