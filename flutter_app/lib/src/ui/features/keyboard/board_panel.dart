import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import 'editor_parts.dart';
import 'key_panel.dart' show DraftEdit;
import 'keyboard_draft.dart';

/// 几何尺寸 of the whole keyboard. The ranges are those of the file.
class BoardSizes extends StatelessWidget {
  const BoardSizes({super.key, required this.draft, required this.edit});
  final KeyboardDraft draft;
  final DraftEdit edit;

  static const maxHeight = 420.0;

  @override
  Widget build(BuildContext context) {
    double size(String field, double standard) =>
        (draft.layout[field] as num?)?.toDouble() ?? standard;
    final rows = math.max(
      (draft.layout['rows'] as List?)?.length ?? 0,
      (draft.layout['asciiRows'] as List?)?.length ?? 0,
    );
    // The keyboards narrow the gap before a key gets lower than 36.
    final gapRoom = (size('height', 238) / math.max(1, rows) - 36)
        .floorToDouble()
        .clamp(2.0, 20.0);
    return SettingGroup(
      title: '几何尺寸',
      children: [
        for (final (field, label, standard, min, max) in [
          ('height', '键盘高度', 238.0, 160.0, maxHeight),
          ('verticalGap', '行间距', 6.0, 0.0, gapRoom),
          ('horizontalGap', '列间距', 4.0, 0.0, 20.0),
          ('outerInset', '外边距', 6.0, 0.0, 24.0),
        ])
          SettingTile.stacked(
            below: AppSlider(
              key: ValueKey('board-$field'),
              label: label,
              value: size(field, standard).clamp(min, max),
              min: min,
              max: max,
              format: (value) => '${value.round()} dp',
              onChanged: (value) =>
                  edit(() => draft.setBoard(field, value.round())),
            ),
          ),
      ],
    );
  }
}

/// The rest of 整体布局: names, hints and colour groups.
class BoardPanel extends StatelessWidget {
  const BoardPanel({super.key, required this.draft, required this.edit});
  final KeyboardDraft draft;
  final DraftEdit edit;

  @override
  Widget build(BuildContext context) {
    final layout = draft.layout;
    Widget field(
      String field,
      String label, {
      required String value,
      String? placeholder,
      required ValueChanged<String> onChanged,
    }) => DraftField(
      scope: draft.scopeOf('board-$field'),
      inputKey: ValueKey('board-$field'),
      label: label,
      value: value,
      placeholder: placeholder,
      onChanged: (text) => edit(() => onChanged(text)),
    );
    return Column(
      key: const ValueKey('keyboard-layout-settings'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        AppCard(
          title: '基本信息',
          children: [
            field(
              'name',
              '键盘名称',
              value: draft.name,
              onChanged: (text) => draft.setBoard('name', text),
            ),
            field(
              'description',
              '说明描述',
              value: (layout['description'] as String?) ?? '',
              onChanged: (text) => draft.setBoard(
                'description',
                text.trim().isEmpty ? null : text,
              ),
            ),
            field(
              'recommendedSchemas',
              '推荐关联的方案 ID（逗号分隔）',
              value: ((layout['recommendedSchemas'] as List?) ?? const []).join(
                ', ',
              ),
              placeholder: 'keytao, keydo',
              onChanged: (text) => draft.setBoard('recommendedSchemas', [
                for (final id in text.split(RegExp(r'[,，\s]+')))
                  if (id.isNotEmpty) id,
              ]),
            ),
          ],
        ),
        SettingGroup(
          title: '显示',
          children: [
            SettingTile(
              label: '独立数字行模式',
              control: AppSelect<String>(
                key: const ValueKey('board-numberRow'),
                label: '独立数字行模式',
                options: const {
                  'auto': '跟随设置（自动数字行）',
                  'embedded': '已内置数字行',
                  'disabled': '不显示独立数字行',
                },
                value: (layout['numberRow'] as String?) ?? 'auto',
                onChanged: (value) =>
                    edit(() => draft.setBoard('numberRow', value)),
              ),
            ),
            for (final (field, label, standard) in const [
              ('hintAlign', '上提示位置', 'left'),
              ('bottomHintAlign', '下提示位置', 'right'),
            ])
              SettingTile(
                label: label,
                control: Segmented<String>(
                  key: ValueKey('board-$field'),
                  label: label,
                  options: _aligns,
                  value: _aligns.containsKey(layout[field])
                      ? layout[field] as String
                      : standard,
                  onChanged: (value) => edit(
                    () =>
                        draft.setBoard(field, value == standard ? null : value),
                  ),
                ),
              ),
          ],
        ),
        PageSection(
          title: '键面配色分组',
          trailing: [
            AppButton(
              '新增分组',
              key: const ValueKey('group-add'),
              icon: AppIcons.plus,
              onPress: () => edit(draft.addGroup),
            ),
          ],
          children: [
            if (draft.groups.isEmpty)
              const AppCard(
                children: [EmptyState(icon: AppIcons.palette, title: '暂无配色分组')],
              )
            else
              _GroupGrid(
                children: [
                  for (final group in draft.groups) _group(context, group),
                ],
              ),
          ],
        ),
      ],
    );
  }

  static const _aligns = {'left': '左', 'center': '中', 'right': '右'};

  Widget _group(BuildContext context, String group) => AppCard(
    key: ValueKey('group-$group'),
    title: group,
    trailing: [
      AppIconButton(
        AppIcons.trash,
        key: ValueKey('group-delete-$group'),
        label: '删除分组 $group',
        onPress: () async {
          if (await confirm(
            context,
            title: '删除配色分组「$group」？',
            text: '使用该分组的按键会恢复默认配色。',
            ok: '删除',
            danger: true,
          )) {
            edit(() => draft.deleteGroup(group));
          }
        },
      ),
    ],
    children: [
      FieldGrid(
        columns: 2,
        minWidth: 104,
        children: [
          for (final (mode, field, label) in const [
            ('light', 'background', '浅色底色'),
            ('light', 'foreground', '浅色字色'),
            ('dark', 'background', '深色底色'),
            ('dark', 'foreground', '深色字色'),
          ])
            _ColorField(
              key: ValueKey('group-$group-$mode-$field'),
              scope: draft.scopeOf('$group-$mode-$field'),
              label: label,
              color: draft.groupColor(group, mode, field),
              onChanged: (color) =>
                  edit(() => draft.setGroupColor(group, mode, field, color)),
            ),
        ],
      ),
    ],
  );
}

/// A colour as text. What is not a colour stays in the field and out of the
/// draft.
class _ColorField extends StatefulWidget {
  const _ColorField({
    super.key,
    required this.scope,
    required this.label,
    required this.color,
    required this.onChanged,
  });
  final String scope, label, color;
  final ValueChanged<String> onChanged;

  @override
  State<_ColorField> createState() => _ColorFieldState();
}

class _ColorFieldState extends State<_ColorField> {
  static final _digits = RegExp(r'^#?([0-9a-fA-F]+)$');
  bool _wrong = false;

  /// The six or eight digits that every keyboard reads. #RGB is written out.
  static String? _hex(String text, {bool short = false}) {
    final digits = _digits.firstMatch(text)?[1];
    return switch (digits?.length) {
      6 || 8 => '#$digits',
      3 when short => '#${[for (final d in digits!.split('')) '$d$d'].join()}',
      _ => null,
    };
  }

  static Color? _swatch(String color) {
    final hex = _hex(color)?.substring(1).padRight(8, 'F');
    if (hex == null) return null;
    return Color(int.parse(hex.substring(6) + hex.substring(0, 6), radix: 16));
  }

  @override
  Widget build(BuildContext context) => DraftField(
    scope: widget.scope,
    label: widget.label,
    value: widget.color,
    placeholder: '默认',
    error: _wrong ? '颜色格式不正确' : null,
    trailing: Padding(
      padding: const EdgeInsetsDirectional.only(end: AppSpace.s12 + 1),
      child: SizedBox.square(
        dimension: 20,
        child: switch (_swatch(widget.color)) {
          null => CustomPaint(
            painter: _DashedSwatch(AppPalette.of(context).controlBorder),
          ),
          final color => DecoratedBox(
            decoration: AppDecoration(
              color: color,
              border: AppPalette.of(context).controlBorder,
              radius: AppRadius.xs,
            ),
          ),
        },
      ),
    ),
    onChanged: (text) {
      final value = text.trim();
      final color = value.isEmpty ? '' : _hex(value, short: true);
      final wrong = color == null;
      if (wrong != _wrong) setState(() => _wrong = wrong);
      if (color != null) widget.onChanged(color);
    },
  );
}

/// `.kb-groups`: 1 column on compact and expanded, 2 on medium, 12 px gap.
class _GroupGrid extends StatelessWidget {
  const _GroupGrid({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final columns = WidthClass.of(context) == WidthClass.medium ? 2 : 1;
    if (columns == 1) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s12,
        children: children,
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        for (var start = 0; start < children.length; start += 2)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s12,
            children: [
              Expanded(child: children[start]),
              Expanded(
                child: start + 1 < children.length
                    ? children[start + 1]
                    : const SizedBox.shrink(),
              ),
            ],
          ),
      ],
    );
  }
}

class _DashedSwatch extends CustomPainter {
  const _DashedSwatch(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(.5),
          const Radius.circular(AppRadius.xs),
        ),
      );
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 6) {
        canvas.drawPath(metric.extractPath(d, d + 3), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedSwatch old) => color != old.color;
}
