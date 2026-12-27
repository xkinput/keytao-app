import 'package:flutter/semantics.dart' show SemanticsValidationResult;
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';

/// An [AppTextField] for an input code, which a phone must neither correct nor
/// complete: 'teh' is a code. The keyboard type alone does not keep iOS from
/// it.
// ponytail: a copy of the look of AppTextField with one line, until that has
// autocorrect and enableSuggestions. Then this file goes.
class CodeField extends StatelessWidget {
  const CodeField({
    super.key,
    required this.label,
    required this.controller,
    this.error,
    this.enabled = true,
    this.autofocus = false,
    this.onChanged,
    this.onSubmitted,
  });
  final String label;
  final TextEditingController controller;
  final String? error;
  final bool enabled, autofocus;
  final ValueChanged<String>? onChanged, onSubmitted;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final text = DefaultTextStyle.of(context).style.merge(density.labelStyle);
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderSide: BorderSide(color: color, width: width),
          borderRadius: BorderRadius.circular(density.controlRadius),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        // The field itself carries the name.
        ExcludeSemantics(
          child: Text(
            label,
            style: AppType.label.copyWith(color: palette.muted),
          ),
        ),
        Semantics(
          container: true,
          label: label,
          validationResult: error == null
              ? SemanticsValidationResult.none
              : SemanticsValidationResult.invalid,
          child: FTextField(
            control: FTextFieldControl.managed(
              controller: controller,
              onChange: (value) => onChanged?.call(value.text),
            ),
            style: FTextFieldStyleDelta.delta(
              color: FVariants.all(palette.fieldFill),
              contentTextStyle: FVariants(
                text.copyWith(color: palette.ink),
                variants: {
                  [FTextFieldVariant.disabled]: text.copyWith(
                    color: palette.unselected,
                  ),
                },
              ),
              border: FVariants(
                border(error == null ? palette.controlBorder : palette.error),
                variants: {
                  [FTextFieldVariant.focused]: border(palette.accentUi, 2),
                  [FTextFieldVariant.disabled]: border(palette.line),
                },
              ),
              cursorColor: palette.accentUi,
              constraints: BoxConstraints(minHeight: density.control),
              contentPadding: EdgeInsetsGeometryDelta.value(
                EdgeInsets.symmetric(
                  // The Material field adds 4 on both sides.
                  horizontal: AppSpace.s12 + 1 - 4,
                  vertical:
                      (density.control - text.fontSize! * text.height!) / 2,
                ),
              ),
            ),
            maxLines: 1,
            enabled: enabled,
            autofocus: autofocus,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            textInputAction: onSubmitted == null ? null : TextInputAction.done,
            // Enter that only commits a composition does not submit.
            onEditingComplete: onSubmitted == null
                ? null
                : () {
                    if (controller.value.composing.isValid) return;
                    FocusManager.instance.primaryFocus?.unfocus();
                    onSubmitted!(controller.text);
                  },
          ),
        ),
        if (error case final error?)
          Semantics(
            liveRegion: true,
            child: Text(
              error,
              style: AppType.caption.copyWith(color: palette.error),
            ),
          ),
      ],
    );
  }
}
