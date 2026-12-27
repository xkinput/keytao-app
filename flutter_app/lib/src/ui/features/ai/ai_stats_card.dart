import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';

/// Input volume and AI adoption statistics card.
class AiAdoptionStatsCard extends StatefulWidget {
  const AiAdoptionStatsCard({
    super.key,
    required this.adoption,
    this.wide = false,
  });

  final Object? adoption;

  /// Displays the three metrics side by side when the viewport is at least
  /// [WidthClass.medium] (when not paired beside the hero plan card).
  final bool wide;

  @override
  State<AiAdoptionStatsCard> createState() => _AiAdoptionStatsCardState();
}

class _AiAdoptionStatsCardState extends State<AiAdoptionStatsCard> {
  static const _periods = {'today': '今日', 'month': '本月', 'total': '累计'};

  String _period = 'total';

  Map<String, dynamic> _periodMap() {
    final root = widget.adoption;
    if (root is Map) {
      final bucket = root[_period];
      if (bucket is Map) {
        return bucket.cast<String, dynamic>();
      }
    }
    return const {};
  }

  int _intOf(Map<String, dynamic> data, String key) {
    final value = data[key];
    return value is num ? value.toInt() : 0;
  }

  String _pctOf(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value is! num) return '—';
    return '${(value.toDouble() * 100).toStringAsFixed(1)}%';
  }

  static String _count(int value) {
    final sign = value < 0 ? '-' : '';
    final digits = value.abs().toString();
    final buffer = StringBuffer(sign);
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
      buffer.write(digits[i]);
    }
    return buffer.toString();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final width = WidthClass.of(context);
    final compact = width == WidthClass.compact;
    final horizontal = widget.wide && width >= WidthClass.medium;

    final data = _periodMap();
    final wordCommits = _intOf(data, 'wordCommits');
    final spaceCommits = _intOf(data, 'spaceWordCommits');
    final tabCommits = _intOf(data, 'tabWordCommits');
    final aiShown = _intOf(data, 'aiShownCount');
    final aiAccepted = _intOf(data, 'aiAcceptedCount');
    final aiTab = _intOf(data, 'aiAcceptedTabCount');
    final aiSpace = _intOf(data, 'aiAcceptedSpaceCount');
    final aiOther = _intOf(data, 'aiAcceptedOtherCount');
    final corrShown = _intOf(data, 'aiCorrectionShownCount');
    final corrAccepted = _intOf(data, 'aiCorrectionAcceptedCount');
    final adoptionRate = _pctOf(data, 'adoptionRate');
    final contributionRate = _pctOf(data, 'aiContributionRate');
    final correctionRate = _pctOf(data, 'correctionAdoptionRate');

    final items = [
      (
        label: 'AI 推荐采用率',
        value: adoptionRate,
        sub: '采用 ${_count(aiAccepted)} / 展示 ${_count(aiShown)}',
      ),
      (
        label: '选词输入量',
        value: '${_count(wordCommits)} 词',
        sub: '空格 ${_count(spaceCommits)} · Tab ${_count(tabCommits)}',
      ),
      (
        label: 'AI 贡献占比',
        value: contributionRate,
        sub: corrShown > 0
            ? '纠错采用 $correctionRate (${_count(corrAccepted)}/${_count(corrShown)})'
            : 'Tab ${_count(aiTab)} · 空格 ${_count(aiSpace)} · 点选 ${_count(aiOther)}',
      ),
    ];

    Widget buildSegmented({required bool full}) => Segmented<String>(
      label: '统计范围',
      options: _periods,
      value: _period,
      full: full,
      onChanged: (value) => setState(() => _period = value),
    );

    return Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.all(AppSpace.s16),
        decoration: AppDecoration(
          color: palette.surfaceFill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final bounded = constraints.hasBoundedHeight;
            final segWidth = Segmented.widthOf(context, _periods.values);
            final titleStyle = DefaultTextStyle.of(
              context,
            ).style.merge(AppType.title);
            final titleWidth = TextPainter.computeMaxIntrinsicWidth(
              text: TextSpan(text: '输入统计与 AI 采用率', style: titleStyle),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
            );
            final segInHeader =
                !compact &&
                constraints.maxWidth >= titleWidth + AppSpace.s8 + segWidth;

            Widget statsList;
            if (horizontal) {
              final textScaler = MediaQuery.textScalerOf(context);
              final textDirection = Directionality.of(context);
              final baseText = DefaultTextStyle.of(context).style;
              double measureText(String text, TextStyle style) =>
                  TextPainter.computeMaxIntrinsicWidth(
                    text: TextSpan(text: text, style: baseText.merge(style)),
                    textDirection: textDirection,
                    textScaler: textScaler,
                  );
              final bases = [
                for (final (index, item) in items.indexed)
                  [
                    measureText(
                      item.value,
                      AppType.pagePhone.merge(AppType.tabular),
                    ),
                    measureText(item.label, AppType.body),
                    measureText(
                      item.sub,
                      AppType.caption.merge(AppType.tabular),
                    ),
                  ].reduce((a, b) => a > b ? a : b) +
                      (index == 0 ? AppSpace.s16 : AppSpace.s32),
              ];
              final available = (constraints.maxWidth - (items.length - 1))
                  .clamp(0.0, double.infinity);
              final sumBases = bases.reduce((a, b) => a + b);
              final extra =
                  ((available - sumBases).clamp(0.0, double.infinity)) /
                  items.length;
              statsList = IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, item) in items.indexed) ...[
                      if (index > 0) Container(width: 1, color: palette.line),
                      Expanded(
                        // Match CSS `flex: 1 1 auto`: share free room equally.
                        flex: ((bases[index] + extra) * 100).round().clamp(
                          1,
                          1000000,
                        ),
                        child: Padding(
                          padding: EdgeInsets.only(
                            left: index == 0 ? 0 : AppSpace.s16,
                            right: AppSpace.s16,
                          ),
                          child: _WideStatItem(
                            label: item.label,
                            value: item.value,
                            sub: item.sub,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            } else {
              statsList = Column(
                mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
                mainAxisAlignment: bounded
                    ? MainAxisAlignment.spaceBetween
                    : MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, item) in items.indexed)
                    _StackedStatItem(
                      label: item.label,
                      value: item.value,
                      sub: item.sub,
                      divider: index > 0,
                    ),
                ],
              );
            }

            final stretch = bounded || constraints.minHeight > 0;
            return Column(
              mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: stretch && !bounded
                  ? MainAxisAlignment.spaceBetween
                  : MainAxisAlignment.start,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [
                SectionHeader(
                  title: '输入统计与 AI 采用率',
                  minHeight: 24,
                  trailing: segInHeader ? [buildSegmented(full: false)] : const [],
                ),
                if (!segInHeader) buildSegmented(full: compact),
                if (bounded && !horizontal)
                  Expanded(child: statsList)
                else
                  statsList,
                Text(
                  '仅统计选词与采用次数，绝不记录或上传任何输入词条内容。',
                  style: AppType.caption.copyWith(color: palette.muted),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _StackedStatItem extends StatelessWidget {
  const _StackedStatItem({
    required this.label,
    required this.value,
    required this.sub,
    this.divider = false,
  });

  final String label;
  final String value;
  final String sub;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return DecoratedBox(
      decoration: divider
          ? BoxDecoration(
              border: Border(top: BorderSide(color: palette.line)),
            )
          : const BoxDecoration(),
      child: Padding(
        padding: EdgeInsets.only(
          top: AppSpace.s8 + (divider ? 1 : 0),
          bottom: AppSpace.s8,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: AppType.body),
                  Text(
                    sub,
                    style: AppType.caption
                        .merge(AppType.tabular)
                        .copyWith(color: palette.muted),
                  ),
                ],
              ),
            ),
            Text(
              value,
              style: AppType.pagePhone.merge(AppType.tabular),
            ),
          ],
        ),
      ),
    );
  }
}

class _WideStatItem extends StatelessWidget {
  const _WideStatItem({
    required this.label,
    required this.value,
    required this.sub,
  });

  final String label;
  final String value;
  final String sub;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.end,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s4,
      children: [
        Text(value, style: AppType.pagePhone.merge(AppType.tabular)),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: AppType.body),
            Text(
              sub,
              style: AppType.caption
                  .merge(AppType.tabular)
                  .copyWith(color: palette.muted),
            ),
          ],
        ),
      ],
    );
  }
}
