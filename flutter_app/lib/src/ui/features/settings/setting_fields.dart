import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';

/// Rows for the settings of the phone keyboard. Each one saves its own field.
class KeyboardFields {
  const KeyboardFields(this.controller);
  final AppController controller;

  AndroidImeInputSettingsDto? get settings => controller.androidSettings;
  bool get enabled => !controller.busyOutsideDeployment && settings != null;

  Widget toggle(
    String label,
    String field,
    bool value, {
    String? description,
    bool available = true,
    VoidCallback? onTouched,
  }) {
    final on = enabled && available;
    return SettingTile(
      key: ValueKey('mobile-toggle-$field'),
      label: label,
      description: description,
      enabled: on,
      control: AppSwitch(
        label: label,
        value: value,
        onChanged: on
            ? (value) {
                onTouched?.call();
                controller.saveAndroid({field: value});
              }
            : null,
      ),
    );
  }

  /// [group] names the slider for screen readers where [label] alone could
  /// mean two of them.
  Widget slider(
    String label,
    String field,
    num value, {
    required double min,
    required double max,
    double step = 1,
    required String unit,
    bool available = true,
    String? group,
    ValueChanged<double?>? onDraft,
  }) {
    final row = SettingTile.stacked(
      key: ValueKey('mobile-slider-$field'),
      below: _SavedSlider(
        label: label,
        value: value.toDouble(),
        min: min,
        max: max,
        step: step,
        unit: unit,
        onDraft: onDraft,
        onSave: enabled && available
            ? (value) => controller.saveAndroid({field: value})
            : null,
      ),
    );
    return group == null
        ? row
        : Semantics(
            container: true,
            explicitChildNodes: true,
            label: group,
            child: row,
          );
  }

  Widget choice(
    String label,
    String field,
    String value,
    Map<String, String> options,
  ) => SegmentedTile<String>(
    key: ValueKey('mobile-choice-$field'),
    label: label,
    value: value,
    options: options,
    onChanged: enabled
        ? (value) => controller.saveAndroid({field: value})
        : null,
  );
}

/// A label with a segmented control: beside it, or below it where the two do
/// not fit on one line.
class SegmentedTile<T extends Object> extends StatelessWidget {
  const SegmentedTile({
    super.key,
    required this.label,
    this.description,
    required this.options,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final String? description;
  final Map<T, String> options;
  final T value;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final touch = AppDensity.of(context).isTouch;
      final scaler = MediaQuery.textScalerOf(context);
      // As wide as its Chinese characters.
      double width(String text, double size) =>
          scaler.scale(size) * text.length;
      final control = options.values.fold(
        AppSpace.s8,
        (sum, option) => sum + width(option, 14) + AppSpace.s24,
      );
      final room = box.maxWidth - 2 * AppSpace.s16;
      final beside =
          control <= room * .7 &&
          control + AppSpace.s12 + width(label, touch ? 16 : 14) <= room &&
          (description == null || !touch);
      final segmented = Segmented<T>(
        label: label,
        full: !beside,
        options: options,
        value: value,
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
                  vertical: touch ? AppSpace.s4 : 0,
                ),
                child: segmented,
              ),
            )
          : SettingTile.stacked(
              label: label,
              description: description,
              below: segmented,
            );
    },
  );
}

/// Follows the finger and saves when it leaves.
class _SavedSlider extends StatefulWidget {
  const _SavedSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.unit,
    required this.onDraft,
    required this.onSave,
  });
  final String label;
  final double value, min, max, step;
  final String unit;

  /// The value under the finger, null when the saved one counts again.
  final ValueChanged<double?>? onDraft;
  final Future<void> Function(double value)? onSave;

  @override
  State<_SavedSlider> createState() => _SavedSliderState();
}

class _SavedSliderState extends State<_SavedSlider> {
  double? _draft;

  void _show(double? value) {
    setState(() => _draft = value);
    widget.onDraft?.call(value);
  }

  Future<void> _save(double value) async {
    await widget.onSave?.call(value);
    // Not when the next move has begun.
    if (mounted && _draft == value) _show(null);
  }

  @override
  Widget build(BuildContext context) => AppSlider(
    label: widget.label,
    value: _draft ?? widget.value,
    min: widget.min,
    max: widget.max,
    step: widget.step,
    format: (value) => '${value.round()}${widget.unit}',
    onChanged: widget.onSave == null ? null : _show,
    onChangeEnd: _save,
  );
}
