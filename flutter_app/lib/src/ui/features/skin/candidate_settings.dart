import 'package:material_ui/material_ui.dart';

import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'reset_slider.dart';
import 'skin_values.dart';

/// 候选框: the candidate box of every desktop system.
class CandidateSettings extends StatelessWidget {
  const CandidateSettings({super.key, required this.values});
  final SkinValues values;

  /// 隐藏 stands next to the two directions.
  static const _hidden = '隐藏';

  @override
  Widget build(BuildContext context) {
    final c = values.controller, settings = c.uiSettings!;
    final hidden = settings.hideCandidatePanel;
    final enabled = c.canSaveTheme && !hidden;
    final width = values.maxWidth;
    void show(SkinValue value, double next) => values.show(value, next);
    return SettingGroup(
      title: '候选框',
      children: [
        SettingTile(
          label: '候选模式',
          control: Segmented<Object>(
            label: '候选模式',
            options: const {...orientations, _hidden: _hidden},
            value: hidden ? _hidden : values.orientation,
            onChanged: c.canSaveTheme
                ? (next) => next is PanelOrientationDto
                      ? values.save(SkinValue.orientation, next)
                      : c.saveHideCandidatePanel(true)
                : null,
          ),
        ),
        SettingTile(
          label: '候选个数',
          control: AppSelect<int>(
            label: '候选个数',
            options: {
              0: '跟随方案',
              for (var size = 1; size <= 10; size++) size: '$size 个',
            },
            value: c.candidatePageSize ?? 0,
            onChanged: c.busy
                ? null
                : (size) => c.saveCandidatePageSize(size == 0 ? null : size),
          ),
        ),
        if (c.usesIbusSystemPanel)
          const SettingTile(
            label: AppStrings.candidatePanelMaxWidth,
            value: AppStrings.ibusUnsupported,
          )
        else ...[
          ResetSlider(
            key: const ValueKey('pc-candidate-panel-max-width'),
            slider: AppSlider(
              label: AppStrings.candidatePanelMaxWidth,
              value: width ?? candidatePanelMaxWidthDefault,
              min: candidatePanelMaxWidthMin,
              max: candidatePanelMaxWidthMax,
              step: 20,
              format: (value) => '${value.round()} px',
              onChanged: enabled
                  ? (value) => show(SkinValue.maxWidth, value)
                  : null,
              onChangeEnd: (value) => values.save(SkinValue.maxWidth, value),
            ),
            onReset:
                enabled &&
                    width != null &&
                    width != candidatePanelMaxWidthDefault
                ? () => values.save(SkinValue.maxWidth, null)
                : null,
          ),
          ResetSlider(
            slider: AppSlider(
              label: AppStrings.candidateFontSize,
              value: values.fontSize,
              min: candidateFontMin,
              max: candidateFontMax,
              onChanged: enabled
                  ? (value) => show(SkinValue.fontSize, value)
                  : null,
              onChangeEnd: (value) => values.save(SkinValue.fontSize, value),
            ),
            onReset: enabled && values.hasFontSizeOverride
                ? () => values.save(SkinValue.fontSize, null)
                : null,
          ),
        ],
        if (c.showsEmbeddedComposition)
          SettingTile(
            label: AppStrings.embedded,
            enabled: !hidden,
            control: AppSwitch(
              label: AppStrings.embedded,
              value: settings.effectiveEmbeddedComposition,
              onChanged: enabled ? c.saveEmbedded : null,
            ),
          ),
        if (c.isWindows)
          SettingTile(
            label: '托盘显示中英状态',
            control: AppSwitch(
              label: '托盘显示中英状态',
              value: settings.showTrayModeIndicator,
              onChanged: c.canSaveTheme ? c.saveShowTrayModeIndicator : null,
            ),
          ),
      ],
    );
  }
}
