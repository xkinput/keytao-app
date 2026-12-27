import 'dart:io' show exit;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../app/uninstaller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

void _quit() => exit(0);

/// Removes KeyTao from this Mac, after one question, or after two when the
/// data goes too.
///
/// Tests must replace [uninstall] and [quit]: the real ones remove the App
/// that is installed on the machine.
Future<void> uninstallKeyTao(
  BuildContext context,
  AppController controller, {
  Future<void> Function({required bool clearUserData}) uninstall =
      KeyTaoUninstaller.uninstall,
  VoidCallback quit = _quit,
}) async {
  bool busy() => controller.busy || controller.syncingDictionary;
  if (busy()) return;
  bool? clear;
  while (true) {
    clear = await _askRemove(context);
    if (clear == null || !context.mounted) return;
    if (!clear) break;
    // 返回 leads to the first question.
    if (await _askClear(context)) break;
    if (!context.mounted) return;
  }
  if (busy()) {
    controller.showToast('请等待当前操作完成后再卸载');
    return;
  }
  await controller.run(() async {
    try {
      await uninstall(clearUserData: clear!);
      quit();
    } on KeyTaoUninstallCancelled {
      controller.showToast('已取消卸载');
    }
  });
}

/// Whether to remove the data too, or null to keep everything.
Future<bool?> _askRemove(BuildContext context) {
  var clear = false;
  return showAppDialog<bool>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => DialogPane(
        title: '卸载 KeyTao',
        actions: [
          AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
          AppButton(
            '继续',
            icon: AppIcons.trash,
            rank: ButtonRank.danger,
            onPress: () => Navigator.pop(context, clear),
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [
            const Text('将从 Mac 移除 KeyTao 主应用和系统输入法组件。'),
            AppCheckbox(
              key: const ValueKey('uninstall-clear-user-data'),
              label: '同时清除本机方案、词库、学习记录、应用设置和缓存',
              description: '自定义 Rime 数据目录不会删除',
              value: clear,
              onChanged: (value) => setState(() => clear = value),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<bool> _askClear(BuildContext context) async {
  var sure = false;
  return await showAppDialog<bool>(
        context,
        dismissible: false,
        builder: (context) => StatefulBuilder(
          builder: (context, setState) => DialogPane(
            title: '永久删除 KeyTao 个人资料？',
            actions: [
              AppButton('返回', onPress: () => Navigator.pop(context, false)),
              AppButton(
                '永久删除并卸载',
                icon: AppIcons.trash,
                rank: ButtonRank.danger,
                onPress: sure ? () => Navigator.pop(context, true) : null,
              ),
            ],
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                const Text('将删除 ~/Library/keytao、KeyTao 应用状态、缓存和偏好设置。此操作无法撤销。'),
                AppCheckbox(
                  key: const ValueKey('uninstall-confirm-clear-data'),
                  label: '我了解这些本机数据将被永久删除',
                  value: sure,
                  onChanged: (value) => setState(() => sure = value),
                ),
              ],
            ),
          ),
        ),
      ) ??
      false;
}
