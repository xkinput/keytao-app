import 'package:flutter/widgets.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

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
        Expanded(child: slider),
        AppIconButton(
          AppIcons.arrowBackUp,
          label: '${slider.label}：恢复默认',
          onPress: onReset,
        ),
      ],
    ),
  );
}
