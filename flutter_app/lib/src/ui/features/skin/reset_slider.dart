import 'package:flutter/widgets.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

/// An [AppSlider] whose thumb stays under the finger. The value of a preview
/// follows only some time later.
class LiveSlider extends StatefulWidget {
  const LiveSlider(this.slider, {super.key});
  final AppSlider slider;

  @override
  State<LiveSlider> createState() => _LiveSliderState();
}

class _LiveSliderState extends State<LiveSlider> {
  double? _dragged;

  @override
  Widget build(BuildContext context) {
    final slider = widget.slider, onChanged = slider.onChanged;
    return AppSlider(
      label: slider.label,
      value: onChanged == null ? slider.value : _dragged ?? slider.value,
      min: slider.min,
      max: slider.max,
      step: slider.step,
      format: slider.format,
      onChanged: onChanged == null
          ? null
          : (value) {
              setState(() => _dragged = value);
              onChanged(value);
            },
      onChangeEnd: (value) {
        setState(() => _dragged = null);
        slider.onChangeEnd?.call(value);
      },
    );
  }
}

/// A slider with a way back to the default. The button keeps its place while
/// there is nothing to reset.
class ResetSlider extends StatelessWidget {
  const ResetSlider({super.key, required this.slider, required this.onReset});
  final AppSlider slider;

  /// Null while the default is in use.
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpace.s16,
      AppSpace.s8,
      AppSpace.s8,
      AppSpace.s8,
    ),
    child: Row(
      spacing: AppSpace.s8,
      children: [
        Expanded(child: LiveSlider(slider)),
        AppIconButton(
          AppIcons.arrowBackUp,
          label: '${slider.label}：恢复默认',
          onPress: onReset,
        ),
      ],
    ),
  );
}
