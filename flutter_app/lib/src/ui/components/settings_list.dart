import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../features/search/search_reveal.dart' show SearchMark;
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'status.dart';
import 'surface.dart';

/// A titled card with [SettingTile]s, parted by inset lines.
class SettingGroup extends StatelessWidget {
  const SettingGroup({
    super.key,
    this.title,
    this.titleWidget,
    this.description,
    this.trailing = const [],
    required this.children,
  });

  final String? title;
  final Widget? titleWidget;
  final String? description;
  final List<Widget> trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        if (title case final title?)
          SectionHeader(
            title: title,
            titleWidget: titleWidget,
            description: description,
            trailing: trailing,
          ),
        Container(
          decoration: AppDecoration(
            color: palette.surfaceFill,
            border: palette.line,
            highlight: palette.highlight,
            radius: AppRadius.lg,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(
              AppRadius.lg - AppDecoration.borderWidth,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, child) in children.indexed)
                  index == 0
                      ? child
                      : Stack(
                          children: [
                            child,
                            Positioned(
                              left: AppSpace.s16,
                              right: AppSpace.s16,
                              top: 0,
                              height: 1,
                              child: ColoredBox(color: palette.line),
                            ),
                          ],
                        ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// One line of a [SettingGroup]: a label with a [control], or a line to
/// press.
class SettingTile extends StatelessWidget {
  /// A label with a control, a value or both.
  const SettingTile({
    super.key,
    required String this.label,
    this.description,
    this.descriptionTone,
    this.icon,
    this.leading,
    this.value,
    this.control,
    this.enabled = true,
  }) : onPress = null,
       chevron = false,
       endIcon = null,
       danger = false,
       accent = false,
       expanded = null,
       below = null;

  /// A line that opens something or starts it.
  const SettingTile.action({
    super.key,
    required String this.label,
    this.description,
    this.descriptionTone,
    this.icon,
    this.leading,
    this.value,
    this.chevron = true,
    this.endIcon,
    this.danger = false,
    this.accent = false,
    this.expanded,
    required this.onPress,
  }) : control = null,
       enabled = true,
       below = null;

  /// A control that needs the whole width, below its label. An `AppSlider`
  /// and a field bring their own: leave [label] out.
  const SettingTile.stacked({
    super.key,
    this.label,
    this.description,
    this.descriptionTone,
    this.enabled = true,
    required Widget this.below,
  }) : icon = null,
       leading = null,
       value = null,
       control = null,
       onPress = null,
       chevron = false,
       endIcon = null,
       danger = false,
       accent = false,
       expanded = null;

  final String? label;
  final String? description;
  final Tone? descriptionTone;
  final IconData? icon;
  final Widget? leading;
  final String? value;
  final Widget? control;
  final Widget? below;

  /// Off for a line that only opens a dialog.
  final bool chevron;

  /// In place of the chevron, for a line that leaves the App.
  final IconData? endIcon;
  final bool danger;
  final bool accent;
  final bool enabled;

  /// Set for a line that shows more lines below it.
  final bool? expanded;
  final VoidCallback? onPress;

  /// Whether a [Segmented] with [names] has room next to [label] in a tile that
  /// is [width] wide, with [beside] for a button between the two.
  static bool hasRoom(
    BuildContext context,
    double width,
    String label,
    Iterable<String> names, {
    double beside = 0,
  }) {
    final control = Segmented.widthOf(context, names) + beside;
    final text = MediaQuery.textScalerOf(context)
        .scale(AppDensity.of(context).labelStyle.fontSize! * label.length);
    final room = width - 2 * AppSpace.s16;
    return control <= room * .7 && control + AppSpace.s12 + text <= room;
  }

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final Widget content;
    if (below case final below?) {
      final vertical = description != null && density.isTouch
          ? AppSpace.s12
          : AppSpace.s8;
      content = Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: vertical,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [
            if (label != null) _text(context, off: !enabled),
            below,
          ],
        ),
      );
    } else if (control != null || onPress == null && !chevron && !danger) {
      content = _line(context, density, off: !enabled);
    } else {
      content = Pressable(
        label: [label!, ?description, ?value].join('，'),
        radius: AppRadius.lg,
        ringInside: true,
        bounce: false,
        expanded: expanded,
        onPress: onPress,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          return ColoredBox(
            color: switch (state) {
              PressState.hovered => palette.hover,
              PressState.pressed => palette.control,
              _ => const Color(0x00000000),
            },
            child: _line(context, density, off: state == PressState.disabled),
          );
        },
      );
    }
    if (label == null) return content;
    return SearchMark(label: label, radius: AppRadius.md, child: content);
  }

  Widget _text(BuildContext context, {required bool off}) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label!,
          style: AppDensity.of(context).labelStyle.copyWith(
            fontWeight: accent ? FontWeight.w600 : null,
            color: off
                ? palette.unselected
                : danger
                ? palette.error
                : accent
                ? palette.accentText
                : palette.ink,
          ),
        ),
        if (description case final text?)
          Text(
            text,
            style: AppType.caption.copyWith(
              color: switch (descriptionTone) {
                Tone.warning => palette.warningText,
                Tone.error => palette.error,
                Tone.success => palette.success,
                Tone.accent => palette.accentText,
                Tone.neutral || null => palette.mutedControl,
              },
            ),
          ),
      ],
    );
  }

  Widget _line(BuildContext context, AppDensity density, {required bool off}) {
    final palette = AppPalette.of(context);
    final tall = description != null;
    final end = value != null || control != null || chevron;
    final trailing = [
      if (value case final text?)
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: density.labelStyle.copyWith(color: palette.mutedControl),
          ),
        ),
      if (control case final control?)
        value == null ? Flexible(child: control) : control,
      if (chevron)
        Icon(
          endIcon ?? AppIcons.chevronRight,
          size: AppIconSize.small,
          color: palette.mutedControl,
        ),
    ];
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: tall ? density.rowTall : density.row,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: !tall
              ? AppSpace.s4
              : density.isTouch && !end
              ? AppSpace.s12
              : AppSpace.s8,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            spacing: AppSpace.s12,
            children: [
              if (icon case final icon?)
                Icon(
                  icon,
                  size: AppIconSize.normal,
                  color: danger && !off
                      ? palette.error
                      : accent && !off
                      ? palette.accentUi
                      : palette.mutedControl,
                ),
              ?leading,
              if (control case final AppSwitch toggle
                  when value == null && !chevron)
                Expanded(
                  child: _SwitchRow(
                    gap: AppSpace.s12,
                    text: _text(context, off: off),
                    control: toggle,
                  ),
                )
              else ...[
                Expanded(child: _text(context, off: off)),
                if (trailing.isNotEmpty)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * .7,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: AppSpace.s8,
                      children: trailing,
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A label with a [Segmented]: beside it, or below it where the two do not fit
/// on one line.
class SegmentedTile<T extends Object> extends StatelessWidget {
  const SegmentedTile({
    super.key,
    required this.label,
    this.description,
    required this.options,
    required this.value,
    this.disabled = const {},
    this.compact = false,
    required this.onChanged,
  });
  final String label;
  final String? description;
  final Map<T, String> options;
  final T? value;

  /// Options that cannot be chosen now.
  final Set<T> disabled;

  /// Omits the extra touch row padding (`base.css:231`) instead of the 8 px
  /// settings/about/ai segmented row padding (`settings.css:65`).
  final bool compact;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final touch = AppDensity.of(context).isTouch;
      final beside =
          SettingTile.hasRoom(context, box.maxWidth, label, options.values) &&
          (description == null || !touch);
      final segmented = Segmented<T>(
        label: label,
        full: !beside,
        options: options,
        value: value,
        disabled: disabled,
        onChanged: onChanged,
      );
      return beside
          ? SettingTile(
              label: label,
              description: description,
              enabled: onChanged != null,
              // Keeps the tray off the lines of its row.
              control: Padding(
                padding: EdgeInsets.symmetric(
                  vertical: touch && !compact ? AppSpace.s4 : 0,
                ),
                child: segmented,
              ),
            )
          : SettingTile.stacked(
              label: label,
              description: description,
              enabled: onChanged != null,
              below: segmented,
            );
    },
  );
}

/// Text and switch side by side, letting the switch's flex box shrink into the
/// gap when a long description overflows (`base.css:235, 238`), while keeping
/// the switch pinned to the trailing edge without overlapping the text.
class _SwitchRow extends MultiChildRenderObjectWidget {
  _SwitchRow({
    required this.gap,
    required Widget text,
    required Widget control,
  }) : super(children: [text, control]);

  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSwitchRow(gap, Directionality.of(context));

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSwitchRow renderObject,
  ) {
    renderObject
      ..gap = gap
      ..textDirection = Directionality.of(context);
  }
}

class _SwitchRowParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderSwitchRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SwitchRowParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _SwitchRowParentData> {
  _RenderSwitchRow(this._gap, this._textDirection);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value == _textDirection) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SwitchRowParentData) {
      child.parentData = _SwitchRowParentData();
    }
  }

  @override
  void performLayout() {
    final text = firstChild!;
    final control = childAfter(text)!;
    final width = constraints.maxWidth;
    control.layout(BoxConstraints(maxWidth: width * .7), parentUsesSize: true);
    final ew = control.size.width;
    final baseRoom = math.max(0.0, width - _gap - ew);
    final natural = text.getMaxIntrinsicWidth(double.infinity);
    final overflow = natural - baseRoom;
    final shrink = overflow > 0 && natural + ew > 0
        ? (overflow * ew / (natural + ew)).clamp(
            0.0,
            math.max(0.0, _gap - AppSpace.s4),
          )
        : 0.0;
    final textRoom = math.max(0.0, baseRoom + shrink);
    text.layout(
      BoxConstraints(minWidth: textRoom, maxWidth: textRoom),
      parentUsesSize: true,
    );
    final height = math.max(text.size.height, control.size.height);
    size = constraints.constrain(Size(width, height));
    final textData = text.parentData! as _SwitchRowParentData;
    final controlData = control.parentData! as _SwitchRowParentData;
    final ltr = _textDirection == TextDirection.ltr;
    textData.offset = Offset(
      ltr ? 0 : size.width - text.size.width,
      (size.height - text.size.height) / 2,
    );
    controlData.offset = Offset(
      ltr ? size.width - ew : 0,
      (size.height - control.size.height) / 2,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
