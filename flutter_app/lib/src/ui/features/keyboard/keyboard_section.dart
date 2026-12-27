import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../candidate_panel_preview.dart';
import '../../keyboard_library.dart';
import '../../theme.dart';
import '../../widgets.dart';

/// 键盘 on the skin page: the keyboards and, on phones and tablets, their
/// switches.
class KeyboardSection extends StatelessWidget {
  const KeyboardSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final previewUi = c.uiSettings;
    final previewAccent =
        previewUi?.accentColor ??
        '#${(ChromeAccent.of(context).toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
    final keyboardPreviewTheme = c.cachedCandidatePanelPreview(
      colorScheme: previewUi?.colorScheme ?? UiColorSchemeDto.auto,
      accentColor: previewAccent,
      cornerRadius: previewUi?.cornerRadius,
      backgroundColor: previewUi?.backgroundColor ?? '',
      fontSize: previewUi?.fontSize ?? 18,
      systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
    );
    final keyboardSchemeName =
        c.currentSchemaName ??
        c.installedPackageFor(c.activeSchemeKey)?.displayName ??
        schemeDisplayName(c.activeSchemeKey);
    final library = HairlineGridCell(
      child: KeyboardLibrarySection(
        controller: c,
        previewTheme: keyboardPreviewTheme,
        schemeName: keyboardSchemeName,
      ),
    );
    if (!c.isMobile) return library;
    return HairlineGridSection(
      columnCount: 1,
      children: [
        library,
        KeyboardSwitches(controller: c),
      ],
    );
  }
}

/// 键盘开关.
class KeyboardSwitches extends StatelessWidget {
  const KeyboardSwitches({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final settings = c.androidSettings;
    final enabled = settings != null && !c.busyOutsideDeployment;
    Widget toggle(String label, String field, bool value) => SwitchSetting(
      label,
      key: ValueKey('mobile-toggle-$field'),
      value: value,
      onChanged: enabled ? (value) => c.saveAndroid({field: value}) : null,
    );
    return HairlineGridCell(
      child: Section(
        title: '键盘开关',
        children: [
          toggle('键角提示', 'keyHintVisible', settings?.keyHintVisible ?? true),
          if (c.currentKeyboardHasMnemonics)
            toggle(
              '开启键盘助记',
              'mnemonicHintsEnabled',
              settings?.mnemonicHintsEnabled ?? false,
            ),
          toggle(
            '常驻数字行',
            'numberRowEnabled',
            settings?.numberRowEnabled ?? false,
          ),
          toggle('震动', 'hapticsEnabled', settings?.hapticsEnabled ?? true),
          toggle(
            '按键预览气泡',
            'keyPreviewEnabled',
            settings?.keyPreviewEnabled ?? true,
          ),
          ActionRow(
            children: [
              ActionButton(
                AppStrings.resetMobileKeyboard,
                icon: AppIcons.refresh,
                onPress: enabled ? c.resetAndroidSettings : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 声音与触感 on the skin page. Phones and tablets only.
class FeedbackSection extends StatelessWidget {
  const FeedbackSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final sounds = c.mobileKeySounds;
    final enabled = !c.busyOutsideDeployment && !c.mobileKeySoundBusy;
    final soundOn = sounds?.enabled ?? c.androidSettings?.keySoundEnabled ?? false;
    final volume = sounds?.volume ?? c.androidSettings?.keySoundVolume ?? 100;
    final profile = sounds?.profile ?? 'system';
    final library = sounds?.library_ ?? const <KeySoundLibraryItemDto>[];
    final hasAnySlotOverride = (sounds?.customStandard?.isNotEmpty ?? false) ||
        (sounds?.customDelete?.isNotEmpty ?? false) ||
        (sounds?.customSpace?.isNotEmpty ?? false) ||
        (sounds?.customReturn?.isNotEmpty ?? false);

    const builtinLabels = <String, String>{
      'mechanical_blue': '机械青轴',
      'mechanical_brown': '机械茶轴',
      'mahjong_thock': '麻将石子音',
      'typewriter': '复古打字机',
      'waterdrop': '清脆水滴',
    };
    const slotLabels = <String, String>{
      'standard': '常规按键',
      'delete': '退格键',
      'space': '空格键',
      'return': '回车键',
    };

    String selectionDisplayName(String? raw, String slot) {
      final value = raw?.trim() ?? '';
      if (value.isEmpty) {
        final mainName =
            builtinLabels[profile] ?? (profile == 'custom' ? '自定义' : '系统默认');
        return '跟随主方案（$mainName）';
      }
      if (value == 'system') return '系统默认';
      if (value.startsWith('builtin:')) {
        final parts = value.substring('builtin:'.length).split(':');
        final profName = builtinLabels[parts.first] ?? parts.first;
        if (parts.length >= 2 && parts[1] != slot) {
          final srcLabel = slotLabels[parts[1]] ?? parts[1];
          return '$profName · $srcLabel';
        }
        return '内置：$profName';
      }
      for (final item in library) {
        if (item.filename == value) return '自定义：${item.name}';
      }
      return '自定义：$value';
    }

    String formatAudioSize(BigInt bytes) {
      final n = bytes.toInt();
      if (n >= 1024 * 1024) {
        return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
      }
      return '${(n / 1024).clamp(1, 9999).round()} KB';
    }

    Future<void> openSlotPicker(
      String title,
      String slot,
      String? currentValue,
    ) async {
      final current = currentValue?.trim() ?? '';
      final picked = await showFDialog<String>(
        context: context,
        builder: (dialogContext, _, animation) {
          FTile option(String label, String value, {String? subtitle}) {
            final checked = current == value;
            return FTile(
              title: Text(label),
              subtitle: subtitle != null ? Text(subtitle) : null,
              selected: checked,
              suffix: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FButton.icon(
                    variant: FButtonVariant.ghost,
                    onPress: () => c.previewMobileKeySound(
                      value.isEmpty ? 'slot:$slot' : value,
                      slot: slot,
                    ),
                    child: const Icon(AppIcons.playerPlay, size: 16),
                  ),
                  if (checked) const Icon(AppIcons.check, size: 16),
                ],
              ),
              onPress: () => Navigator.pop(dialogContext, value),
            );
          }

          return AppDialog(
            title: '选择$title',
            animation: animation,
            actions: [
              ActionButton(
                '取消',
                onPress: () => Navigator.pop(dialogContext),
              ),
            ],
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                FTileGroup(
                  label: const Text('基础选项'),
                  children: [
                    option('跟随主方案', '', subtitle: '自动随上方主音效方案切换'),
                    option('系统默认', 'system', subtitle: '使用系统原生按键声'),
                  ],
                ),
                FTileGroup(
                  label: const Text('内置音色'),
                  children: [
                    for (final entry in builtinLabels.entries)
                      option(
                        '${entry.value}（${slotLabels[slot]}）',
                        'builtin:${entry.key}:$slot',
                      ),
                    if (slot != 'return')
                      option('复古打字机 · 回车铃', 'builtin:typewriter:return'),
                  ],
                ),
                if (library.isNotEmpty)
                  FTileGroup(
                    label: Text('我的自定义音频（${library.length}）'),
                    children: [
                      for (final item in library)
                        option(
                          item.name,
                          item.filename,
                          subtitle: formatAudioSize(item.sizeBytes),
                        ),
                    ],
                  ),
              ],
            ),
          );
        },
      );
      if (picked != null && context.mounted) {
        await c.setMobileKeySoundSlot(slot, picked);
      }
    }

    Widget slotRow(String title, String slot, String? currentValue) {
      return SettingRow(
        title,
        description: selectionDisplayName(currentValue, slot),
        child: ActionRow(
          children: [
            ActionButton(
              '试听',
              key: ValueKey('mobile-sound-preview-$slot'),
              icon: AppIcons.playerPlay,
              onPress: enabled
                  ? () => c.previewMobileKeySound('slot:$slot', slot: slot)
                  : null,
            ),
            ActionButton(
              '选择声音',
              key: ValueKey('mobile-sound-pick-$slot'),
              onPress: enabled
                  ? () => openSlotPicker(title, slot, currentValue)
                  : null,
            ),
          ],
        ),
      );
    }

    return HairlineGridCell(
      child: Section(
        title: '按键音效与自定义音频',
        children: [
          SwitchSetting(
            '启用按键音',
            key: const ValueKey('mobile-sound-enabled'),
            value: soundOn,
            hint: c.isIos
                ? '自定义音频需开启键盘“完全访问”，关闭时使用系统按键音'
                : '支持 5 套内置音色与自定义音频库，各按键可从列表自由选择',
            onChanged: enabled
                ? (v) => c.saveMobileKeySounds(
                    enabled: v,
                    volume: volume,
                    profile: profile,
                    preview: v,
                  )
                : null,
          ),
          SliderSetting(
            key: const ValueKey('mobile-sound-volume'),
            label: '按键音量',
            value: volume.toDouble(),
            min: 0,
            max: 100,
            divisions: 100,
            unit: '%',
            onChanged: enabled && soundOn
                ? (v) => c.saveMobileKeySounds(
                    enabled: soundOn,
                    volume: v.round(),
                    profile: profile,
                    preview: v.round() > 0,
                  )
                : null,
          ),
          ChoiceSetting<String>(
            key: const ValueKey('mobile-sound-profile'),
            label: '主音效方案',
            value: profile,
            options: const {
              'system': '系统默认',
              'mechanical_blue': '机械青轴',
              'mechanical_brown': '机械茶轴',
              'mahjong_thock': '麻将石子音',
              'typewriter': '复古打字机',
              'waterdrop': '清脆水滴',
              'custom': '自定义音频',
            },
            onChanged: enabled
                ? (v) => c.saveMobileKeySounds(
                    enabled: v == 'system' ? soundOn : true,
                    volume: volume,
                    profile: v,
                    preview: true,
                  )
                : null,
          ),
          SettingRow(
            '自定义音频库（${library.length}）',
            description: '统一上传 .wav / .mp3 / .m4a / .caf / .ogg（≤ 2 MB），上传后下方各按键可直接从列表选用',
            child: ActionButton(
              '上传音频',
              key: const ValueKey('mobile-sound-upload-library'),
              primary: true,
              icon: AppIcons.upload,
              onPress: enabled ? c.uploadCustomKeySoundToLibrary : null,
            ),
          ),
          if (library.isNotEmpty)
            FTileGroup(
              children: [
                for (final item in library)
                  FTile(
                    title: Text(item.name),
                    subtitle: Text(formatAudioSize(item.sizeBytes)),
                    suffix: ActionRow(
                      children: [
                        ActionButton(
                          '试听',
                          icon: AppIcons.playerPlay,
                          onPress: enabled
                              ? () => c.previewMobileKeySound(item.filename)
                              : null,
                        ),
                        ActionButton(
                          '删除',
                          icon: AppIcons.trash,
                          onPress: enabled
                              ? () => c.deleteCustomKeySoundFromLibrary(
                                  item.filename,
                                )
                              : null,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          slotRow('常规按键音效', 'standard', sounds?.customStandard),
          slotRow('退格键音效', 'delete', sounds?.customDelete),
          slotRow('空格键音效', 'space', sounds?.customSpace),
          slotRow('回车键音效', 'return', sounds?.customReturn),
          if (hasAnySlotOverride)
            ActionRow(
              children: [
                ActionButton(
                  '全部按键恢复跟随主方案',
                  key: const ValueKey('mobile-sound-reset-slots'),
                  icon: AppIcons.refresh,
                  onPress: enabled
                      ? () => c.setMobileKeySoundSlot('all', '')
                      : null,
                ),
              ],
            ),
        ],
      ),
    );
  }
}
