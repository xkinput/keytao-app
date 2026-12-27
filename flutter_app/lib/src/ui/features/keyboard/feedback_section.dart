import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

const _builtInSounds = {
  'mechanical_blue': '机械青轴',
  'mechanical_brown': '机械茶轴',
  'mahjong_thock': '麻将石子音',
  'typewriter': '复古打字机',
  'waterdrop': '清脆水滴',
};

const _slots = {
  'standard': '常规按键',
  'delete': '退格键',
  'space': '空格键',
  'return': '回车键',
};

/// 声音与触感 on the skin page. Phones and tablets only.
class FeedbackSection extends StatelessWidget {
  const FeedbackSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final settings = c.androidSettings, sounds = c.mobileKeySounds;
    final settingsReady = settings != null && !c.busyOutsideDeployment;
    final ready = !c.busyOutsideDeployment && !c.mobileKeySoundBusy;
    final on = sounds?.enabled ?? settings?.keySoundEnabled ?? false;
    final volume = sounds?.volume ?? settings?.keySoundVolume ?? 100;
    final profile = sounds?.profile ?? 'system';
    final library = sounds?.library_ ?? const <KeySoundLibraryItemDto>[];
    final chosen = {
      'standard': sounds?.customStandard ?? '',
      'delete': sounds?.customDelete ?? '',
      'space': sounds?.customSpace ?? '',
      'return': sounds?.customReturn ?? '',
    };

    Widget hear(
      String name,
      String sound, {
      String slot = 'standard',
      Key? key,
    }) => AppIconButton(
      AppIcons.playerPlay,
      key: key,
      label: '试听 $name',
      onPress: ready ? () => c.previewMobileKeySound(sound, slot: slot) : null,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        SettingGroup(
          title: '按键反馈',
          children: [
            SettingTile(
              label: '震动',
              enabled: settingsReady,
              control: AppSwitch(
                key: const ValueKey('mobile-toggle-hapticsEnabled'),
                label: '震动',
                value: settings?.hapticsEnabled ?? true,
                onChanged: settingsReady
                    ? (value) => c.saveAndroid({'hapticsEnabled': value})
                    : null,
              ),
            ),
            SettingTile(
              label: '启用按键音',
              enabled: ready,
              control: AppSwitch(
                key: const ValueKey('mobile-sound-enabled'),
                label: '启用按键音',
                value: on,
                onChanged: ready
                    ? (value) => c.saveMobileKeySounds(
                        enabled: value,
                        volume: volume,
                        profile: profile,
                        preview: value,
                      )
                    : null,
              ),
            ),
            SettingTile.stacked(
              below: _VolumeSlider(
                volume: volume,
                onSave: ready && on
                    ? (value) => c.saveMobileKeySounds(
                        enabled: on,
                        volume: value,
                        profile: profile,
                        preview: value > 0,
                      )
                    : null,
              ),
            ),
          ],
        ),
        SettingGroup(
          title: '按键音效',
          children: [
            SettingTile(
              label: '主音效方案',
              enabled: ready,
              control: AppSelect<String>(
                key: const ValueKey('mobile-sound-profile'),
                label: '主音效方案',
                options: const {
                  'system': '系统默认',
                  ..._builtInSounds,
                  'custom': '自定义音频',
                },
                value: profile,
                onChanged: ready
                    ? (value) => c.saveMobileKeySounds(
                        enabled: value == 'system' ? on : true,
                        volume: volume,
                        profile: value,
                        preview: true,
                      )
                    : null,
              ),
            ),
            for (final MapEntry(key: slot, value: name) in _slots.entries)
              SettingTile(
                label: '$name音效',
                description: _soundName(chosen[slot]!, slot, profile, library),
                enabled: ready,
                control: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: AppSpace.s8,
                  children: [
                    hear(
                      '$name音效',
                      'slot:$slot',
                      slot: slot,
                      key: ValueKey('mobile-sound-preview-$slot'),
                    ),
                    Flexible(
                      child: AppButton(
                        '选择声音',
                        key: ValueKey('mobile-sound-pick-$slot'),
                        semanticsLabel: '$name音效，选择声音',
                        onPress: ready
                            ? () => _pick(
                                context,
                                slot,
                                chosen[slot]!.trim(),
                                profile,
                                library,
                              )
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            if (chosen.values.any((sound) => sound.isNotEmpty))
              SettingTile.action(
                key: const ValueKey('mobile-sound-reset-slots'),
                icon: AppIcons.arrowBackUp,
                label: '全部按键恢复跟随主方案',
                chevron: false,
                onPress: ready
                    ? () => c.setMobileKeySoundSlot('all', '')
                    : null,
              ),
          ],
        ),
        SettingGroup(
          title: '自定义音频库（${library.length}）',
          trailing: [
            AppButton(
              '上传音频',
              key: const ValueKey('mobile-sound-upload-library'),
              rank: ButtonRank.primary,
              icon: AppIcons.upload,
              onPress: ready ? c.uploadCustomKeySoundToLibrary : null,
            ),
          ],
          children: [
            if (library.isEmpty)
              const EmptyState(icon: AppIcons.volume, title: '还没有自定义音频'),
            for (final item in library)
              SettingTile(
                label: item.name,
                description: _size(item.sizeBytes),
                enabled: ready,
                control: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: AppSpace.s8,
                  children: [
                    hear(item.name, item.filename),
                    AppIconButton(
                      AppIcons.trash,
                      key: ValueKey('mobile-sound-delete-${item.filename}'),
                      label: '删除 ${item.name}',
                      onPress: ready ? () => _delete(context, item) : null,
                    ),
                  ],
                ),
              ),
            SettingTile(
              label: '支持的格式',
              description:
                  'wav、mp3、m4a、caf、ogg，不超过 2 MB'
                  '${c.isIos ? '。需要开启键盘“完全访问”' : ''}',
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _delete(
    BuildContext context,
    KeySoundLibraryItemDto item,
  ) async {
    if (await confirm(
      context,
      title: '删除自定义音频',
      text: '确定删除「${item.name}」吗？此操作无法撤销。',
      ok: '删除',
      danger: true,
    )) {
      await controller.deleteCustomKeySoundFromLibrary(item.filename);
    }
  }

  Future<void> _pick(
    BuildContext context,
    String slot,
    String current,
    String profile,
    List<KeySoundLibraryItemDto> library,
  ) async {
    final picked = await showAppDialog<String>(
      context,
      builder: (context) {
        Widget option(String label, String sound, {String? note}) => _Option(
          label: label,
          note: note,
          selected: current == sound,
          onPick: () => Navigator.pop(context, sound),
          onHear: () => controller.previewMobileKeySound(
            sound.isEmpty ? 'slot:$slot' : sound,
            slot: slot,
          ),
        );
        return DialogPane(
          title: '选择${_slots[slot]}音效',
          actions: [AppButton('取消', onPress: () => Navigator.pop(context))],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              _Options('基础选项', [
                option('跟随主方案', '', note: _profileName(profile)),
                option('系统默认', 'system'),
              ]),
              _Options('内置音色', [
                for (final MapEntry(:key, :value) in _builtInSounds.entries)
                  option(value, 'builtin:$key:$slot'),
                if (slot != 'return')
                  option('复古打字机 · 回车铃', 'builtin:typewriter:return'),
              ]),
              if (library.isNotEmpty)
                _Options('我的自定义音频（${library.length}）', [
                  for (final item in library)
                    option(
                      item.name,
                      item.filename,
                      note: _size(item.sizeBytes),
                    ),
                ]),
            ],
          ),
        );
      },
    );
    if (picked != null) await controller.setMobileKeySoundSlot(slot, picked);
  }
}

String _profileName(String profile) =>
    _builtInSounds[profile] ?? (profile == 'custom' ? '自定义' : '系统默认');

/// What a key plays, in words.
String _soundName(
  String raw,
  String slot,
  String profile,
  List<KeySoundLibraryItemDto> library,
) {
  final value = raw.trim();
  if (value.isEmpty) return '跟随主方案（${_profileName(profile)}）';
  if (value == 'system') return '系统默认';
  if (value.startsWith('builtin:')) {
    if (value == 'builtin:typewriter:return') return '复古打字机 · 回车铃';
    final parts = value.substring('builtin:'.length).split(':');
    final name = _builtInSounds[parts.first] ?? parts.first;
    if (parts.length >= 2 && parts[1] != slot) {
      return '$name · ${_slots[parts[1]] ?? parts[1]}';
    }
    return '内置：$name';
  }
  for (final item in library) {
    if (item.filename == value) return '自定义：${item.name}';
  }
  return '自定义：$value';
}

String _size(BigInt bytes) {
  final size = bytes.toInt();
  return size >= 1024 * 1024
      ? '${(size / (1024 * 1024)).toStringAsFixed(1)} MB'
      : '${(size / 1024).clamp(1, 9999).round()} KB';
}

/// Saves, and plays a sample, when the thumb is let go.
class _VolumeSlider extends StatefulWidget {
  const _VolumeSlider({required this.volume, required this.onSave});
  final int volume;
  final Future<void> Function(int volume)? onSave;

  @override
  State<_VolumeSlider> createState() => _VolumeSliderState();
}

class _VolumeSliderState extends State<_VolumeSlider> {
  /// While the thumb moves and until it is saved.
  double? _moving;

  @override
  Widget build(BuildContext context) => AppSlider(
    key: const ValueKey('mobile-sound-volume'),
    label: '按键音量',
    value: _moving ?? widget.volume.toDouble(),
    min: 0,
    max: 100,
    format: (value) => '${value.round()}%',
    onChanged: widget.onSave == null
        ? null
        : (value) => setState(() => _moving = value),
    onChangeEnd: (value) async {
      await widget.onSave?.call(value.round());
      if (mounted) setState(() => _moving = null);
    },
  );
}

class _Options extends StatelessWidget {
  const _Options(this.title, this.children);
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      Semantics(
        header: true,
        child: Text(
          title,
          style: AppType.label.copyWith(color: AppPalette.of(context).muted),
        ),
      ),
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ],
  );
}

/// A sound to choose, with a button to hear it first.
class _Option extends StatelessWidget {
  const _Option({
    required this.label,
    required this.note,
    required this.selected,
    required this.onPick,
    required this.onHear,
  });
  final String label;
  final String? note;
  final bool selected;
  final VoidCallback onPick, onHear;

  @override
  Widget build(BuildContext context) => Row(
    spacing: AppSpace.s4,
    children: [
      Expanded(
        child: Pressable(
          label: note == null ? label : '$label，$note',
          radius: AppRadius.sm,
          ringInside: true,
          bounce: false,
          exclusive: true,
          checked: selected,
          onPress: onPick,
          builder: (context, state) {
            final palette = AppPalette.of(context);
            final density = AppDensity.of(context);
            return Container(
              constraints: BoxConstraints(
                minHeight: density.isTouch ? 48 : 40,
              ),
              padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
              decoration: AppDecoration(
                color: state == PressState.idle ? null : palette.hover,
                radius: AppRadius.sm,
              ),
              child: Row(
                spacing: density.isTouch ? AppSpace.s12 : AppSpace.s8,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label, style: density.labelStyle),
                        if (note case final note?)
                          Text(
                            note,
                            style: AppType.caption.copyWith(
                              color: palette.muted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (selected)
                    Icon(
                      AppIcons.check,
                      size: density.icon,
                      color: palette.muted,
                    ),
                ],
              ),
            );
          },
        ),
      ),
      Transform.translate(
        offset: Offset(AppDensity.of(context).isTouch ? 12 : 0, 0),
        child: AppIconButton(
          AppIcons.playerPlay,
          label: '试听 $label',
          onPress: onHear,
        ),
      ),
    ],
  );
}
