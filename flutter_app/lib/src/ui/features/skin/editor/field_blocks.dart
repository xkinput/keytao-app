import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../platform/theme_background.dart';
import '../../../app_icons.dart';
import '../../../components/components.dart';
import '../../search/search_match.dart' show highlightedText;
import '../color_picker.dart';
import '../theme_background_preview.dart';
import 'field_tile.dart';
import 'theme_draft.dart';
import 'theme_fields.dart';
import 'theme_view.dart' show themeHex;

/// A field that needs the whole width: its name with a control at the end,
/// and the rest below.
class FieldBlock extends StatelessWidget {
  const FieldBlock({
    super.key,
    required this.draft,
    required this.field,
    this.query = '',
    this.choiceHit,
    this.control,
    this.child,
  });
  final ThemeDraft draft;
  final ThemeField field;
  final String query;
  final String? choiceHit;
  final Widget? control, child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context), density = AppDensity.of(context);
    final supported = draft.supports(field.at);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpace.s16,
        AppSpace.s4,
        AppSpace.s16,
        child == null ? AppSpace.s4 : AppSpace.s12,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: density.control),
            child: Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      highlightedText(
                        field.label,
                        query,
                        style: density.labelStyle.copyWith(
                          color: supported ? palette.ink : palette.unselected,
                        ),
                        highlightColor: palette.accentText,
                      ),
                      if (choiceHit case final hit?)
                        highlightedText(
                          hit,
                          query,
                          style: AppType.caption.copyWith(color: palette.muted),
                          highlightColor: palette.accentText,
                        ),
                      if (!supported) const UnsupportedNote(),
                    ],
                  ),
                ),
                FieldReset(draft: draft, field: field),
                ?control,
              ],
            ),
          ),
          ?child,
        ],
      ),
    );
  }
}

/// 背景图: the pictures of the App and one of the user.
class ImageBlock extends StatefulWidget {
  const ImageBlock({
    super.key,
    required this.draft,
    required this.field,
    this.query = '',
    this.choiceHit,
  });
  final ThemeDraft draft;
  final ThemeField field;
  final String query;
  final String? choiceHit;

  @override
  State<ImageBlock> createState() => _ImageBlockState();
}

class _ImageBlockState extends State<ImageBlock> {
  bool _importing = false;

  Future<void> _import() async {
    final draft = widget.draft, path = widget.field.path;
    final target = draft.target;
    setState(() => _importing = true);
    try {
      final id = await _pickImage(draft.controller.info.userRoot);
      // The picture was chosen for the appearance that was open then.
      if (id != null && draft.target == target) draft.set({path: id});
    } catch (failure) {
      draft.fail(failure);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  static Future<String?> _pickImage(String userRoot) async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '图片',
          extensions: ['png', 'jpg', 'jpeg', 'webp'],
          mimeTypes: ['image/png', 'image/jpeg', 'image/webp'],
          uniformTypeIdentifiers: [
            'public.png',
            'public.jpeg',
            'org.webmproject.webp',
          ],
        ),
      ],
    );
    if (file == null) return null;
    const tooLarge = FormatException('请选择 24 MiB 以内的图片');
    final size = await file.length();
    if (size > maxThemeBackgroundBytes) throw tooLarge;
    final bytes = BytesBuilder(copy: false);
    await for (final part in file.openRead(0, size)) {
      if (part.length > maxThemeBackgroundBytes - bytes.length) throw tooLarge;
      bytes.add(part);
    }
    return importThemeBackground(userRoot, bytes.takeBytes());
  }

  @override
  Widget build(BuildContext context) {
    final draft = widget.draft, path = widget.field.path;
    final on = draft.enabled && draft.supports(path) && !_importing;
    final chosen = draft.value(path) as String? ?? '';
    final pictures = {
      '': '无',
      ...themeBackgroundPresets,
      if (chosen.isNotEmpty && !themeBackgroundPresets.containsKey(chosen))
        chosen: '自选图片',
    };
    const columns = 4;
    return FieldBlock(
      draft: draft,
      field: widget.field,
      query: widget.query,
      choiceHit: widget.choiceHit,
      control: AppButton(
        '导入图片',
        icon: AppIcons.photo,
        busy: _importing,
        onPress: on ? _import : null,
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final tileWidth =
              ((box.maxWidth - (columns - 1) * AppSpace.s8) / columns)
                  .floorToDouble();
          final dpr = MediaQuery.devicePixelRatioOf(context);
          final cacheWidth = themeBackgroundCacheWidth(tileWidth, dpr);
          final cacheHeight = themeBackgroundCacheHeight(48.0, dpr);
          return Wrap(
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s8,
            children: [
              for (final MapEntry(key: id, value: name) in pictures.entries)
                SizedBox(
                  width: tileWidth,
                  child: _Picture(
                    name: name,
                    image: themeBackgroundImage(
                      draft.controller.info.userRoot,
                      id,
                    ),
                    cacheWidth: cacheWidth,
                    cacheHeight: cacheHeight,
                    chosen: id == chosen,
                    onPress: on ? () => draft.set({path: id}) : null,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _Picture extends StatelessWidget {
  const _Picture({
    required this.name,
    required this.image,
    required this.cacheWidth,
    required this.cacheHeight,
    required this.chosen,
    required this.onPress,
  });
  final String name;
  final ImageProvider? image;
  final int? cacheWidth;
  final int? cacheHeight;
  final bool chosen;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final corner = BorderRadius.circular(AppRadius.sm);
    return Pressable(
      label: '背景图：$name',
      checked: chosen,
      exclusive: true,
      onPress: onPress,
      builder: (context, state) => Column(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s4,
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                height: 48,
                decoration: BoxDecoration(
                  color: palette.control,
                  borderRadius: corner,
                  border: image == null
                      ? Border.all(
                          color: state == PressState.hovered
                              ? palette.controlBorder
                              : palette.line,
                        )
                      : null,
                ),
                foregroundDecoration: image == null
                    ? null
                    : BoxDecoration(
                        borderRadius: corner,
                        border: Border.all(
                          color: state == PressState.hovered
                              ? palette.controlBorder
                              : palette.line,
                        ),
                      ),
                clipBehavior: Clip.antiAlias,
                width: double.infinity,
                child: switch (image) {
                  null => Icon(
                    AppIcons.x,
                    size: AppIconSize.small,
                    color: palette.ink,
                  ),
                  final image => Image(
                    // A tile does not need the whole picture in memory.
                    image: themeBackgroundPreviewProvider(
                      image,
                      cacheWidth: cacheWidth,
                      cacheHeight: cacheHeight,
                    ),
                    fit: BoxFit.cover,
                    excludeFromSemantics: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                },
              ),
              if (chosen)
                Positioned(
                  left: -3,
                  right: -3,
                  top: -3,
                  bottom: -3,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(AppRadius.sm + 3),
                        border: Border.all(color: palette.accentUi, width: 2),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.caption.copyWith(
              color: chosen ? palette.ink : palette.muted,
            ),
          ),
        ],
      ),
    );
  }
}

/// 渐变: none, two or three colours and the direction.
class GradientBlock extends StatelessWidget {
  const GradientBlock({
    super.key,
    required this.draft,
    required this.field,
    this.query = '',
    this.choiceHit,
  });
  final ThemeDraft draft;
  final ThemeField field;
  final String query;
  final String? choiceHit;

  String get _stopsPath => field.paths.first;
  String get _anglePath => field.paths.last;

  List<String> get _stops => [
    for (final stop in draft.value(_stopsPath) as List) themeHex(stop),
  ];

  /// New stops come from the present ones, or from background and accent.
  List<String> _seeded(int count) {
    final from = _stops.isNotEmpty
        ? _stops
        : [
            draft.color('${field.path}.background'),
            draft.color('common.accentColor'),
          ].where((color) => color.isNotEmpty).toList();
    return [from.first, if (count == 3) from[from.length ~/ 2], from.last];
  }

  @override
  Widget build(BuildContext context) {
    final stops = _stops;
    // A picture lies above the gradient of the keyboard.
    final covered =
        field.path == 'mobile.keyboard' &&
        (draft.value('mobile.keyboard.backgroundImage') as String? ?? '')
            .isNotEmpty;
    final on = draft.enabled && draft.supports(_stopsPath) && !covered;
    final angle = '${field.label}方向';
    return FieldBlock(
      draft: draft,
      field: field,
      query: query,
      choiceHit: choiceHit,
      control: Segmented<int>(
        label: field.label,
        options: const {0: '无', 2: '双色', 3: '三色'},
        value: stops.length,
        onChanged: on
            ? (count) => draft.set({
                _stopsPath: count == 0 ? <String>[] : _seeded(count),
              })
            : null,
      ),
      child: covered
          ? Text(
              '移除背景图后可调整渐变色',
              style: AppType.caption.copyWith(
                color: AppPalette.of(context).muted,
              ),
            )
          : stops.isEmpty
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                Row(
                  spacing: AppSpace.s8,
                  children: [
                    for (final (index, stop) in stops.indexed)
                      _stop(index, stop, on: on),
                  ],
                ),
                AppSlider(
                  label: angle,
                  value: draft.number(_anglePath, 180),
                  min: 0,
                  max: 360,
                  step: 5,
                  format: (value) => '${value.round()}°',
                  onChanged: on
                      ? (value) => draft.show({_anglePath: value})
                      : null,
                  onChangeEnd: (value) => draft.set({_anglePath: value}),
                ),
              ],
            ),
    );
  }

  Widget _stop(int index, String stop, {required bool on}) {
    final title = '${field.label} ${index + 1}';
    return Builder(
      builder: (context) => Pressable(
        label: '$title，$stop',
        radius: AppRadius.full,
        onPress: on
            ? () => editThemeColor(
                context,
                draft,
                title: title,
                value: stop,
                edit: (hex) => {
                  _stopsPath: [..._stops]..[index] = hex,
                },
              )
            : null,
        builder: (context, _) => SizedBox.square(
          dimension: AppDensity.of(context).control,
          child: Center(child: ThemeColorSwatch(value: stop)),
        ),
      ),
    );
  }
}

/// 面板内边距: sides that are linked share one slider.
class PaddingBlock extends StatefulWidget {
  const PaddingBlock({
    super.key,
    required this.draft,
    required this.field,
    this.query = '',
  });
  final ThemeDraft draft;
  final ThemeField field;
  final String query;

  @override
  State<PaddingBlock> createState() => _PaddingBlockState();
}

class _PaddingBlockState extends State<PaddingBlock> {
  bool _vertical = true, _horizontal = true, _all = false;

  @override
  Widget build(BuildContext context) {
    final draft = widget.draft;
    final [top, bottom, left, right] = widget.field.paths;
    final on = draft.enabled && draft.supports(top);
    final groups = {
      if (_all)
        '四边': [top, bottom, left, right]
      else ...{
        if (_vertical)
          '上下': [top, bottom]
        else ...{
          '上': [top],
          '下': [bottom],
        },
        if (_horizontal)
          '左右': [left, right]
        else ...{
          '左': [left],
          '右': [right],
        },
      },
    };
    Widget link(String label, bool value, void Function(bool) change) =>
        AppFilterChip(
          label: label,
          selected: value,
          onChanged: on && (label == '四边联动' || !_all)
              ? (value) => setState(() => change(value))
              : null,
        );
    final sliders = [
      for (final MapEntry(key: name, value: paths) in groups.entries)
        AppSlider(
          key: ValueKey(name),
          label: name,
          value: draft.number(paths.first),
          min: 0,
          max: _all || paths.first == top || paths.first == bottom ? 28 : 32,
          onChanged: on
              ? (value) => draft.show({for (final path in paths) path: value})
              : null,
          onChangeEnd: (value) =>
              draft.set({for (final path in paths) path: value}),
        ),
    ];
    return FieldBlock(
      draft: draft,
      field: widget.field,
      query: widget.query,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          Wrap(
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s8,
            children: [
              link('上下联动', _vertical, (value) => _vertical = value),
              link('左右联动', _horizontal, (value) => _horizontal = value),
              link('四边联动', _all, (value) => _all = value),
            ],
          ),
          LayoutBuilder(
            builder: (context, box) {
              final columns = box.maxWidth >= 480 ? 2 : 1;
              return Wrap(
                spacing: AppSpace.s32,
                runSpacing: AppSpace.s8,
                children: [
                  for (final slider in sliders)
                    SizedBox(
                      width:
                          (box.maxWidth - (columns - 1) * AppSpace.s32) /
                          columns,
                      child: slider,
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
