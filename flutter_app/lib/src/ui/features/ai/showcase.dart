import 'dart:math' as math;

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../theme.dart';

enum _DemoKind {
  desktopPredict,
  desktopCorrection,
  desktopPreeditCorrection,
  desktopAssistant,
  mobileLiveTranslate,
  mobileTransform,
  mobilePredict,
  mobileCorrection,
}

class _AiFeatureSpec {
  const _AiFeatureSpec({
    required this.id,
    required this.icon,
    required this.title,
    required this.badge,
    required this.summary,
    required this.usage,
    required this.demo,
    required this.stageLabels,
  });

  final String id;
  final IconData icon;
  final String title;
  final String badge;
  final String summary;
  final String usage;
  final _DemoKind demo;
  final List<String> stageLabels;
}

class AiFeatureShowcase extends StatelessWidget {
  const AiFeatureShowcase({super.key, required this.controller});

  final AppController controller;

  List<_AiFeatureSpec> _specsForPlatform() {
    if (controller.isMobile) {
      final isIos = controller.isIos;
      return [
        const _AiFeatureSpec(
          id: 'mobile-live-translate',
          icon: AppIcons.activity,
          title: '边输边译 / 边输边润色',
          badge: '输入即译即润',
          summary: '在键盘内正常打字，停顿片刻自动实时生成外语译文或润色建议，点一下直接替换上屏。',
          usage: '用法：点键盘工具栏「AI」→ 选择「润色 / 翻译」后点「边输边译」或「边输边润色」→ 正常打字即可实时出建议，点「替换上屏」即可。',
          demo: _DemoKind.mobileLiveTranslate,
          stageLabels: ['开启边输模式', '输入中文', '实时生成结果', '一键替换上屏'],
        ),
        const _AiFeatureSpec(
          id: 'mobile-transform',
          icon: AppIcons.pencil,
          title: 'AI 润色与翻译',
          badge: '4 种风格 · 8 国语言',
          summary: '无需切出聊天或笔记 App，直接润色语气或互译中/英/日/韩/法/德/西/俄。',
          usage: '用法：选中文字或输完一句后，点键盘工具栏「AI」，切换「润色 / 翻译」后点「替换原文」或「插入」。',
          demo: _DemoKind.mobileTransform,
          stageLabels: ['输入原句', '点工具栏 AI', '生成润色结果', '一键替换原文'],
        ),
        _AiFeatureSpec(
          id: 'mobile-predict',
          icon: AppIcons.cloud,
          title: '云端智能联想',
          badge: '悬浮云条',
          summary: '结合上下文实时预测下文词句，加载时 AI 图标闪烁提示，未弹出绝不扣额度。',
          usage: isIos
              ? '用法：开启「云端联想与纠错」及系统「允许完全访问」，上屏或组字停顿时轻点上方云条胶囊即可上屏。'
              : '用法：开启「云端联想与纠错」后，上屏或组字停顿时键盘上方自动滑出云条，轻点胶囊即可补全。',
          demo: _DemoKind.mobilePredict,
          stageLabels: ['输入上文', '云端加载中', '弹出云条候选', '轻点补全上屏'],
        ),
        const _AiFeatureSpec(
          id: 'mobile-correction',
          icon: AppIcons.shieldCheck,
          title: 'AI 错字修复',
          badge: '轻点原地修正',
          summary: '自动识别刚打出的同音/形近错字，以红色删除线直观对比原词与修正词。',
          usage: '用法：键盘上方云条首位出现带删除线的纠错胶囊时，轻点一次即可自动删改错字并原地替换。',
          demo: _DemoKind.mobileCorrection,
          stageLabels: ['误打错别字', '识别错词中', '云条标红对比', '轻点原地修复'],
        ),
      ];
    }

    final isMacOs = controller.info.platform == BridgePlatform.macOs;
    return [
      const _AiFeatureSpec(
        id: 'desktop-predict',
        icon: AppIcons.cloud,
        title: '云端联想与续写',
        badge: 'Tab 一键上屏',
        summary: '结合上下文实时推荐词组与整句，请求时显示 AI 星标闪烁动画，未展示绝不扣额度。',
        usage: '用法：上屏后停顿自动浮出（或高级调节改为按空格触发），按 Tab 上屏首位、数字键选词、Esc 关闭。',
        demo: _DemoKind.desktopPredict,
        stageLabels: ['上屏上文', '悬浮加载中', '弹出云联想', '按 Tab 上屏'],
      ),
      _AiFeatureSpec(
        id: 'desktop-correction',
        icon: AppIcons.shieldCheck,
        title: 'AI 错字修复（原地纠错）',
        badge: '无需退格',
        summary: '识别已上屏文本中的同音/形近错别字，纠错卡片直接浮在错词上方对比展示。',
        usage: isMacOs
            ? '用法：看到错词上方浮出「原错词 → 修正词」卡片时，直接按 Tab 自动原地替换（浏览器/Electron 需授辅助功能权限）。'
            : '用法：看到云纠错提示「原错词 → 修正词」时，直接按 Tab 即可自动原地替换，无需手动退格。',
        demo: _DemoKind.desktopCorrection,
        stageLabels: ['误打错字', '检测上下文', '浮出错词对比', '按 Tab 原地修'],
      ),
      const _AiFeatureSpec(
        id: 'desktop-preedit-correction',
        icon: AppIcons.cursorText,
        title: '输入中预编辑纠错与英文纠偏',
        badge: '未上屏即修',
        summary: '在下划线组字阶段同步补全整句并修正中文错字与英文拼写（如 Documetn → Document）。',
        usage: '用法：开启「输入中联想与预编辑纠错」后，云卡片浮于候选框上方，按 Tab 一键纠错，或按 ↑ / Tab 切至云候选。',
        demo: _DemoKind.desktopPreeditCorrection,
        stageLabels: ['下划线输入', '云端分析中', '标出拼写纠偏', '按 Tab 修正'],
      ),
      _AiFeatureSpec(
        id: 'desktop-assistant',
        icon: AppIcons.pencil,
        title: 'AI 润色与翻译 · 边输边译 / 边输边润色',
        badge: isMacOs ? '⌃⌥T 边译 · ⌃⌥P 边润 · ⌃⌥A' : '右键输入法图标直达',
        summary: isMacOs
            ? '支持边输边译、边输边润色实时条，以及 ⌃⌥A 完整浮窗；4 种润色风格与 8 国语言互译，按 Ctrl+回车 原地替换。'
            : '支持 4 种润色风格与 8 国语言互译，以及边输边译、边输边润色；右键状态栏输入法图标即可一键直达工作台。',
        usage: isMacOs
            ? '用法：按 ⌃⌥T 开启「边输边译」或按 ⌃⌥P 开启「边输边润色」（也可在菜单栏输入法菜单开启），停顿后自动给出建议，按 ⌃↩（Ctrl+回车）直接替换当前句；也可按 ⌃⌥A 打开完整浮窗。'
            : '用法：右键任务栏/托盘中的 KeyTao 输入法图标，选择「AI 润色与翻译」「边输边译」或「边输边润色」即可立即使用。',
        demo: _DemoKind.desktopAssistant,
        stageLabels: isMacOs
            ? ['边输入/选中', '实时生成建议', '润色或译文就绪', '⌃↩ 原地替换']
            : ['右键输入法图标', '输入或开启边输', '润色或译文就绪', '一键复制使用'],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final specs = _specsForPlatform();
    final isMobile = controller.isMobile;
    final platformLabel = isMobile ? '移动端功能一览' : 'PC 端功能一览';

    return DecoratedBox(
      key: const ValueKey('ai-feature-showcase'),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: EdgeInsets.all(isMobile ? 14 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      'AI 功能介绍与动态演示',
                      style: typography.sm.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      isMobile
                          ? '以下均为手机键盘内直接可用的 AI 能力，点击圆点可分步查看效果。'
                          : '以下均为电脑输入法内直接可用的 AI 能力，点击圆点可分步查看效果。',
                      style: typography.xs.copyWith(
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.10),
                    border: Border.all(
                      color: colors.primary.withValues(alpha: 0.25),
                    ),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    platformLabel,
                    style: typography.xs.copyWith(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: colors.primary,
                    ),
                  ),
                ),
              ],
            ),
            LayoutBuilder(
              builder: (context, constraints) {
                final twoColumn = !isMobile && constraints.maxWidth >= 660;
                if (!twoColumn) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 12,
                    children: [
                      for (final spec in specs) _FeatureDemoCard(spec: spec),
                    ],
                  );
                }
                final rows = <Widget>[];
                for (var i = 0; i < specs.length; i += 2) {
                  rows.add(
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 12,
                        children: [
                          Expanded(child: _FeatureDemoCard(spec: specs[i])),
                          Expanded(
                            child: i + 1 < specs.length
                                ? _FeatureDemoCard(spec: specs[i + 1])
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ),
                    ),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: rows,
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _FeatureDemoCard extends StatefulWidget {
  const _FeatureDemoCard({required this.spec});

  final _AiFeatureSpec spec;

  @override
  State<_FeatureDemoCard> createState() => _FeatureDemoCardState();
}

class _FeatureDemoCardState extends State<_FeatureDemoCard>
    with SingleTickerProviderStateMixin {
  static const _cycleDuration = Duration(milliseconds: 6000);
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _cycleDuration,
  );
  bool _manualPaused = false;
  int _manualStage = 0;
  bool _canAutoPlay = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final liveBinding = WidgetsBinding.instance is WidgetsFlutterBinding;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final allowAuto = liveBinding && !reducedMotion;
    if (allowAuto != _canAutoPlay) {
      _canAutoPlay = allowAuto;
      if (_canAutoPlay && !_manualPaused) {
        _controller.repeat();
      } else {
        _controller.stop();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  int get _stageCount => widget.spec.stageLabels.length;

  int get _activeStage {
    if (_canAutoPlay && !_manualPaused) {
      return (_controller.value * _stageCount).floor().clamp(
        0,
        _stageCount - 1,
      );
    }
    return _manualStage;
  }

  void _selectStage(int index) {
    setState(() {
      _manualPaused = true;
      _manualStage = index.clamp(0, _stageCount - 1);
      _controller.stop();
      _controller.value = (_manualStage + 0.5) / _stageCount;
    });
  }

  void _togglePlay() {
    setState(() {
      if (_canAutoPlay && !_manualPaused) {
        _manualStage = _activeStage;
        _manualPaused = true;
        _controller.stop();
      } else if (_canAutoPlay) {
        _manualPaused = false;
        _controller.repeat();
      } else {
        _manualStage = (_manualStage + 1) % _stageCount;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    final typography = context.theme.typography.body;
    final spec = widget.spec;

    return DecoratedBox(
      key: ValueKey('ai-feature-card-${spec.id}'),
      decoration: BoxDecoration(
        color: palette.ground,
        border: Border.all(color: palette.hairline),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(spec.icon, size: 15, color: colors.primary),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            spec.title,
                            style: typography.sm.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: colors.secondary,
                              border: Border.all(color: colors.border),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              spec.badge,
                              style: typography.xs.copyWith(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: colors.mutedForeground,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Text(
                        spec.summary,
                        style: typography.xs.copyWith(
                          color: colors.mutedForeground,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final stage = _activeStage;
                final playing = _canAutoPlay && !_manualPaused;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    _DemoStageViewport(kind: spec.demo, stage: stage),
                    Row(
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              for (var i = 0; i < spec.stageLabels.length; i++)
                                MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    key: ValueKey('demo-step-${spec.id}-$i'),
                                    onTap: () => _selectStage(i),
                                    child: AnimatedContainer(
                                      duration: const Duration(
                                        milliseconds: 180,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: i == stage
                                            ? colors.primary.withValues(
                                                alpha: 0.14,
                                              )
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        '${i + 1}.${spec.stageLabels[i]}',
                                        style: typography.xs.copyWith(
                                          fontSize: 10.5,
                                          fontWeight: i == stage
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color: i == stage
                                              ? colors.primary
                                              : colors.mutedForeground,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Tooltip(
                          message: playing ? '暂停演示' : '播放下一步',
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: _togglePlay,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  playing ? AppIcons.dots : AppIcons.playerPlay,
                                  size: 13,
                                  color: colors.mutedForeground,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
            Text(
              spec.usage,
              style: typography.xs.copyWith(
                color: colors.foreground.withValues(alpha: 0.85),
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DemoStageViewport extends StatelessWidget {
  const _DemoStageViewport({required this.kind, required this.stage});

  final _DemoKind kind;
  final int stage;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final dark = colors.brightness == Brightness.dark;
    final stageBg = dark ? const Color(0xFF14161B) : const Color(0xFFF6F7FA);
    final stageBorder = colors.border.withValues(alpha: dark ? 0.75 : 0.9);

    return Container(
      height: 136,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: stageBg,
        border: Border.all(color: stageBorder),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: switch (kind) {
          _DemoKind.desktopPredict => _buildDesktopPredict(context),
          _DemoKind.desktopCorrection => _buildDesktopCorrection(context),
          _DemoKind.desktopPreeditCorrection => _buildDesktopPreeditCorrection(
            context,
          ),
          _DemoKind.desktopAssistant => _buildDesktopAssistant(context),
          _DemoKind.mobileLiveTranslate => _buildMobileLiveTranslate(context),
          _DemoKind.mobileTransform => _buildMobileTransform(context),
          _DemoKind.mobilePredict => _buildMobilePredict(context),
          _DemoKind.mobileCorrection => _buildMobileCorrection(context),
        },
      ),
    );
  }

  Widget _buildDesktopPredict(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    final committed = stage == 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 8,
      children: [
        _EditorLine(
          children: [
            const TextSpan(text: '今天天气'),
            if (committed)
              TextSpan(
                text: '真不错',
                style: TextStyle(
                  color: palette.successForeground,
                  backgroundColor: palette.successBackground,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
          trailingBadge: committed ? 'Tab 已上屏' : null,
        ),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            1 => const _CloudCapsule(key: ValueKey('loading'), loading: true),
            2 => _CloudCapsule(
              key: const ValueKey('items'),
              showTabKeycap: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5,
                children: [
                  _CandidateChip('1 真不错', selected: true),
                  _CandidateChip('2 挺好的'),
                  _CandidateChip('3 有点冷'),
                ],
              ),
            ),
            3 => _HintChip(
              key: const ValueKey('done'),
              icon: AppIcons.check,
              label: '已按 Tab 直接上屏，支持 1-8 快捷选词',
              accent: palette.successForeground,
            ),
            _ => _HintChip(
              key: const ValueKey('idle'),
              icon: AppIcons.cursorText,
              label: '打字停顿片刻，自动触发云端上下文联想',
              accent: colors.mutedForeground,
            ),
          },
        ),
      ],
    );
  }

  Widget _buildDesktopCorrection(BuildContext context) {
    final palette = AppPalette.of(context);
    final fixed = stage == 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 8,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            1 => const _CloudCapsule(
              key: ValueKey('corr-loading'),
              loading: true,
            ),
            2 => _CloudCapsule(
              key: const ValueKey('corr-card'),
              showTabKeycap: true,
              child: _CorrectionChip(wrong: '格试', fixed: '格式'),
            ),
            3 => _HintChip(
              key: const ValueKey('corr-done'),
              icon: AppIcons.check,
              label: '已按 Tab 原地替换错词，无需退格重打',
              accent: palette.successForeground,
            ),
            _ => _HintChip(
              key: const ValueKey('corr-idle'),
              icon: AppIcons.alertCircle,
              label: '检测到同音错别字「格试」',
              accent: const Color(0xFFD97706),
            ),
          },
        ),
        _EditorLine(
          children: [
            const TextSpan(text: '这个接口的返回'),
            fixed
                ? TextSpan(
                    text: '格式',
                    style: TextStyle(
                      color: palette.successForeground,
                      backgroundColor: palette.successBackground,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : const TextSpan(
                    text: '格试',
                    style: TextStyle(
                      color: Color(0xFFDC2626),
                      decoration: TextDecoration.underline,
                      decorationStyle: TextDecorationStyle.wavy,
                      decorationColor: Color(0xFFDC2626),
                    ),
                  ),
            const TextSpan(text: '不太对'),
          ],
          trailingBadge: fixed ? '已修复' : null,
        ),
      ],
    );
  }

  Widget _buildDesktopPreeditCorrection(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    final fixed = stage == 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 6,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            1 => const _CloudCapsule(
              key: ValueKey('pre-loading'),
              loading: true,
            ),
            2 => _CloudCapsule(
              key: const ValueKey('pre-corr'),
              showTabKeycap: true,
              child: _CorrectionChip(wrong: 'Documetn', fixed: 'Document'),
            ),
            3 => _HintChip(
              key: const ValueKey('pre-done'),
              icon: AppIcons.check,
              label: '预编辑阶段直接修正上屏，支持中英文拼写纠偏',
              accent: palette.successForeground,
            ),
            _ => _HintChip(
              key: const ValueKey('pre-idle'),
              icon: AppIcons.cursorText,
              label: '下划线未上屏时即开始云端纠错与补全',
              accent: colors.mutedForeground,
            ),
          },
        ),
        _EditorLine(
          children: [
            const TextSpan(text: '打开 '),
            fixed
                ? TextSpan(
                    text: 'Document',
                    style: TextStyle(
                      color: palette.successForeground,
                      backgroundColor: palette.successBackground,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : TextSpan(
                    text: 'Documetn',
                    style: TextStyle(
                      color: colors.primary,
                      decoration: TextDecoration.underline,
                      decorationColor: colors.primary,
                    ),
                  ),
          ],
          trailingBadge: fixed ? 'Tab 修正' : '预编辑中',
        ),
      ],
    );
  }

  Widget _buildDesktopAssistant(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: switch (stage) {
        0 => Column(
          key: const ValueKey('da-0'),
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            _EditorLine(
              children: [
                TextSpan(
                  text: '明天开会改到下午三点',
                  style: TextStyle(
                    backgroundColor: colors.primary.withValues(alpha: 0.22),
                  ),
                ),
              ],
              trailingBadge: '⌃⌥A',
            ),
            _HintChip(
              icon: AppIcons.keyboard,
              label: '选中文字后按 ⌃⌥A 呼出 AI 润色与翻译浮窗',
              accent: colors.mutedForeground,
            ),
          ],
        ),
        1 => _MiniPanelCard(
          key: const ValueKey('da-1'),
          header: 'AI 润色与翻译 · 润色（正式）',
          body: Row(
            spacing: 6,
            children: [
              _MiniSpinner(color: colors.primary),
              Text(
                '正在按「正式」风格改写…',
                style: TextStyle(fontSize: 11.5, color: colors.mutedForeground),
              ),
            ],
          ),
        ),
        2 => _MiniPanelCard(
          key: const ValueKey('da-2'),
          header: 'AI 润色与翻译 · 正式',
          body: Text(
            '会议时间已调整至明天下午三点，请知悉。',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: colors.foreground,
              fontWeight: FontWeight.w500,
            ),
          ),
          action: '替换原文',
        ),
        _ => Column(
          key: const ValueKey('da-3'),
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            _EditorLine(
              children: [
                TextSpan(
                  text: '会议时间已调整至明天下午三点，请知悉。',
                  style: TextStyle(
                    color: palette.successForeground,
                    backgroundColor: palette.successBackground,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
              trailingBadge: '已替换',
            ),
            _HintChip(
              icon: AppIcons.check,
              label: '支持 4 种润色风格与 8 种语言互译，一键替换/插入/复制',
              accent: palette.successForeground,
            ),
          ],
        ),
      },
    );
  }

  Widget _buildMobileLiveTranslate(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 7,
      children: [
        _EditorLine(
          children: [
            stage == 3
                ? TextSpan(
                    text: 'Meeting at 3 PM tomorrow.',
                    style: TextStyle(
                      color: palette.successForeground,
                      backgroundColor: palette.successBackground,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : TextSpan(
                    text: stage == 0 ? '点键盘工具栏 AI → 边输边译 / 边输边润色' : '明天下午三点开会',
                    style: stage == 0
                        ? TextStyle(color: colors.mutedForeground)
                        : null,
                  ),
          ],
          trailingBadge: stage == 3 ? '已替换' : null,
        ),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            0 => _MobileBarMock(
              key: const ValueKey('ml-0'),
              children: [
                _MiniPill('AI', highlighted: true),
                const Icon(AppIcons.arrowRight, size: 11),
                _MiniPill('边输边译', highlighted: true),
              ],
            ),
            1 => _MobileBarMock(
              key: const ValueKey('ml-1'),
              children: [
                _MiniPill('译→EN ▾', highlighted: true),
                _MiniSpinner(color: colors.primary),
                Expanded(
                  child: Text(
                    '正在译为英语…',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.mutedForeground,
                    ),
                  ),
                ),
              ],
            ),
            2 => _MobileBarMock(
              key: const ValueKey('ml-2'),
              children: [
                _MiniPill('译→EN'),
                Expanded(
                  child: Text(
                    'Meeting at 3 PM tomorrow.',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: colors.foreground,
                    ),
                  ),
                ),
                _MiniPill('替换上屏', highlighted: true),
              ],
            ),
            _ => _HintChip(
              key: const ValueKey('ml-3'),
              icon: AppIcons.check,
              label: '边打字边出译文或润色建议，点一下直接替换上屏',
              accent: palette.successForeground,
            ),
          },
        ),
      ],
    );
  }

  Widget _buildMobileTransform(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: switch (stage) {
        0 => Column(
          key: const ValueKey('mt-0'),
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 7,
          children: [
            const _EditorLine(children: [TextSpan(text: '麻烦尽快帮我看下这个')]),
            _MobileBarMock(
              children: [
                _MiniPill('剪贴板'),
                _MiniPill('AI 润色/翻译', highlighted: true),
                _MiniPill('符号'),
              ],
            ),
          ],
        ),
        1 => _MiniPanelCard(
          key: const ValueKey('mt-1'),
          header: '润色 · 自然 / 正式 / 精简 / 友好',
          body: Row(
            spacing: 6,
            children: [
              _MiniSpinner(color: colors.primary),
              Text(
                '正在按「正式」风格润色…',
                style: TextStyle(fontSize: 11.5, color: colors.mutedForeground),
              ),
            ],
          ),
        ),
        2 => _MiniPanelCard(
          key: const ValueKey('mt-2'),
          header: '润色结果 · 正式',
          body: Text(
            '烦请您尽快协助查看此项内容，谢谢。',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: colors.foreground,
            ),
          ),
          action: '替换原文',
        ),
        _ => Column(
          key: const ValueKey('mt-3'),
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 7,
          children: [
            _EditorLine(
              children: [
                TextSpan(
                  text: '烦请您尽快协助查看此项内容，谢谢。',
                  style: TextStyle(
                    color: palette.successForeground,
                    backgroundColor: palette.successBackground,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
              trailingBadge: '已替换',
            ),
            _HintChip(
              icon: AppIcons.check,
              label: '键盘内直接完成润色或翻译，无需切出当前 App',
              accent: palette.successForeground,
            ),
          ],
        ),
      },
    );
  }

  Widget _buildMobilePredict(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    final committed = stage == 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 7,
      children: [
        _EditorLine(
          children: [
            const TextSpan(text: '周末去'),
            if (committed)
              TextSpan(
                text: '露营',
                style: TextStyle(
                  color: palette.successForeground,
                  backgroundColor: palette.successBackground,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
          trailingBadge: committed ? '已补全' : null,
        ),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            1 => _MobileBarMock(
              key: const ValueKey('mp-1'),
              children: [
                Text(
                  'K',
                  style: TextStyle(fontSize: 11, color: colors.mutedForeground),
                ),
                Text(
                  '中',
                  style: TextStyle(fontSize: 11, color: colors.mutedForeground),
                ),
                _AiSparkleIndicator(
                  key: const ValueKey('ai-sparkle-loading'),
                  color: colors.primary,
                  loading: true,
                  size: 16,
                ),
                Icon(AppIcons.pencil, size: 12, color: colors.mutedForeground),
              ],
            ),
            2 => _MobileBarMock(
              key: const ValueKey('mp-2'),
              children: [
                _AiSparkleIndicator(
                  color: colors.primary,
                  loading: false,
                  size: 15,
                ),
                _CandidateChip('哪玩'),
                _CandidateChip('露营', selected: true),
                _CandidateChip('看电影'),
              ],
            ),
            3 => _HintChip(
              key: const ValueKey('mp-3'),
              icon: AppIcons.check,
              label: '轻点云条胶囊即可上屏，点右侧 × 随时关闭',
              accent: palette.successForeground,
            ),
            _ => _HintChip(
              key: const ValueKey('mp-0'),
              icon: AppIcons.cloud,
              label: '上屏或组字停顿时，键盘上方自动滑出云联想条',
              accent: colors.mutedForeground,
            ),
          },
        ),
      ],
    );
  }

  Widget _buildMobileCorrection(BuildContext context) {
    final colors = context.theme.colors;
    final palette = AppPalette.of(context);
    final fixed = stage == 3;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.center,
      spacing: 7,
      children: [
        _EditorLine(
          children: [
            const TextSpan(text: '我今天去'),
            fixed
                ? TextSpan(
                    text: '吃饭',
                    style: TextStyle(
                      color: palette.successForeground,
                      backgroundColor: palette.successBackground,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : const TextSpan(
                    text: '吃反',
                    style: TextStyle(
                      color: Color(0xFFDC2626),
                      decoration: TextDecoration.underline,
                      decorationStyle: TextDecorationStyle.wavy,
                      decorationColor: Color(0xFFDC2626),
                    ),
                  ),
          ],
          trailingBadge: fixed ? '已修复' : null,
        ),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: switch (stage) {
            1 => _MobileBarMock(
              key: const ValueKey('mc-1'),
              children: [
                Text(
                  'K',
                  style: TextStyle(fontSize: 11, color: colors.mutedForeground),
                ),
                Text(
                  '中',
                  style: TextStyle(fontSize: 11, color: colors.mutedForeground),
                ),
                _AiSparkleIndicator(
                  color: colors.primary,
                  loading: true,
                  size: 16,
                ),
                Icon(AppIcons.pencil, size: 12, color: colors.mutedForeground),
              ],
            ),
            2 => _MobileBarMock(
              key: const ValueKey('mc-2'),
              children: [
                _AiSparkleIndicator(
                  color: colors.primary,
                  loading: false,
                  size: 15,
                ),
                _CorrectionChip(wrong: '吃反', fixed: '吃饭'),
              ],
            ),
            3 => _HintChip(
              key: const ValueKey('mc-3'),
              icon: AppIcons.check,
              label: '轻点纠错胶囊即可原地替换错字，免去手动退格',
              accent: palette.successForeground,
            ),
            _ => _HintChip(
              key: const ValueKey('mc-0'),
              icon: AppIcons.alertCircle,
              label: '自动捕捉刚打出的同音/形近错字',
              accent: const Color(0xFFD97706),
            ),
          },
        ),
      ],
    );
  }
}

class _EditorLine extends StatelessWidget {
  const _EditorLine({required this.children, this.trailingBadge});

  final List<InlineSpan> children;
  final String? trailingBadge;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        spacing: 6,
        children: [
          Expanded(
            child: RichText(
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              text: TextSpan(
                style: TextStyle(
                  fontSize: 12.5,
                  color: colors.foreground,
                  height: 1.3,
                ),
                children: [
                  ...children,
                  TextSpan(
                    text: '|',
                    style: TextStyle(
                      color: colors.primary,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (trailingBadge != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                trailingBadge!,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: colors.primary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CloudCapsule extends StatelessWidget {
  const _CloudCapsule({
    super.key,
    this.child,
    this.showTabKeycap = false,
    this.loading = false,
  });

  final Widget? child;
  final bool showTabKeycap;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: child == null ? 9 : 8,
        vertical: 5,
      ),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.primary.withValues(alpha: 0.28)),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          _AiSparkleIndicator(
            key: loading ? const ValueKey('ai-sparkle-loading') : null,
            color: colors.primary,
            loading: loading,
            size: 15,
          ),
          if (child != null) ...[
            if (showTabKeycap)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: colors.secondary,
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  'Tab',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
            Container(width: 1, height: 12, color: colors.border),
            Flexible(child: child!),
          ],
        ],
      ),
    );
  }
}

class _MobileBarMock extends StatelessWidget {
  const _MobileBarMock({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(spacing: 6, children: children),
    );
  }
}

class _MiniPanelCard extends StatelessWidget {
  const _MiniPanelCard({
    super.key,
    required this.header,
    required this.body,
    this.action,
  });

  final String header;
  final Widget body;
  final String? action;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.primary.withValues(alpha: 0.30)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        spacing: 6,
        children: [
          Text(
            header,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: colors.mutedForeground,
            ),
          ),
          body,
          if (action != null)
            Align(
              alignment: Alignment.centerRight,
              child: _MiniPill(action!, highlighted: true),
            ),
        ],
      ),
    );
  }
}

class _CandidateChip extends StatelessWidget {
  const _CandidateChip(this.text, {this.selected = false});

  final String text;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: selected
            ? colors.primary.withValues(alpha: 0.14)
            : colors.secondary,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          color: selected ? colors.primary : colors.foreground,
        ),
      ),
    );
  }
}

class _CorrectionChip extends StatelessWidget {
  const _CorrectionChip({required this.wrong, required this.fixed});

  final String wrong;
  final String fixed;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: colors.primary.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: RichText(
        text: TextSpan(
          style: TextStyle(fontSize: 11.5, color: colors.foreground),
          children: [
            TextSpan(
              text: wrong,
              style: const TextStyle(
                color: Color(0xFFDC2626),
                decoration: TextDecoration.lineThrough,
                decorationColor: Color(0xFFDC2626),
              ),
            ),
            TextSpan(
              text: ' → ',
              style: TextStyle(color: colors.mutedForeground),
            ),
            TextSpan(
              text: fixed,
              style: TextStyle(
                color: colors.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniPill extends StatelessWidget {
  const _MiniPill(this.label, {this.highlighted = false});

  final String label;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: highlighted ? colors.primary : colors.secondary,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: highlighted ? colors.primaryForeground : colors.foreground,
        ),
      ),
    );
  }
}

class _HintChip extends StatelessWidget {
  const _HintChip({
    super.key,
    required this.icon,
    required this.label,
    required this.accent,
  });

  final IconData icon;
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 5,
    children: [
      Icon(icon, size: 12, color: accent),
      Flexible(
        child: Text(
          label,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: accent),
        ),
      ),
    ],
  );
}

class _AiSparkleIndicator extends StatefulWidget {
  const _AiSparkleIndicator({
    super.key,
    required this.color,
    required this.loading,
    this.size = 16,
  });

  final Color color;
  final bool loading;
  final double size;

  @override
  State<_AiSparkleIndicator> createState() => _AiSparkleIndicatorState();
}

class _AiSparkleIndicatorState extends State<_AiSparkleIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1300),
  );

  bool get _canAnimate =>
      widget.loading &&
      WidgetsBinding.instance is WidgetsFlutterBinding &&
      !MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _AiSparkleIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading != widget.loading) {
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    if (_canAnimate) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (_, _) => CustomPaint(
        size: Size.square(widget.size),
        painter: _AiSparklePainter(
          color: widget.color,
          loadingPhase: widget.loading
              ? (_canAnimate ? _controller.value : 0.5)
              : null,
        ),
      ),
    );
  }
}

class _AiSparklePainter extends CustomPainter {
  const _AiSparklePainter({required this.color, required this.loadingPhase});

  final Color color;
  final double? loadingPhase;

  static double _wave(double p) => 0.5 - 0.5 * math.cos(p * 2 * math.pi);

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    if (s <= 0) return;
    final unit = s / 24.0;
    final left = (size.width - s) * 0.5;
    final top = (size.height - s) * 0.5;
    final paint = Paint()..style = PaintingStyle.fill;

    final double glowAlpha;
    final double mainScale, mainAlpha;
    final double sub1Scale, sub1Alpha;
    final double sub2Scale, sub2Alpha;
    if (loadingPhase case final phase?) {
      final mainW = _wave(phase);
      final sub1W = _wave((phase * 1.18) % 1.0);
      final sub2W = _wave((phase * 1.18 + 0.5) % 1.0);
      glowAlpha = 0.08 + 0.18 * mainW;
      mainScale = 0.90 + 0.16 * mainW;
      mainAlpha = 0.55 + 0.45 * mainW;
      sub1Scale = 0.45 + 0.77 * sub1W;
      sub1Alpha = 0.14 + 0.86 * sub1W;
      sub2Scale = 0.45 + 0.77 * sub2W;
      sub2Alpha = 0.14 + 0.86 * sub2W;
    } else {
      glowAlpha = 0;
      mainScale = 1;
      mainAlpha = 1;
      sub1Scale = 1;
      sub1Alpha = 0.78;
      sub2Scale = 1;
      sub2Alpha = 0.55;
    }

    if (glowAlpha > 0.005) {
      paint.color = color.withValues(alpha: glowAlpha);
      canvas.drawCircle(
        Offset(size.width * 0.5, size.height * 0.5),
        s * (0.48 + 0.08 * _wave(loadingPhase ?? 0)),
        paint,
      );
    }

    void drawStar(
      double sx,
      double sy,
      double baseR,
      double insetRatio,
      double scale,
      double alpha,
    ) {
      final r = baseR * unit * scale;
      if (r <= 0.1) return;
      final i = r * insetRatio;
      final cx = left + sx * unit;
      final cy = top + sy * unit;
      final path = Path()
        ..moveTo(cx, cy - r)
        ..lineTo(cx + i, cy - i)
        ..lineTo(cx + r, cy)
        ..lineTo(cx + i, cy + i)
        ..lineTo(cx, cy + r)
        ..lineTo(cx - i, cy + i)
        ..lineTo(cx - r, cy)
        ..lineTo(cx - i, cy - i)
        ..close();
      paint.color = color.withValues(alpha: alpha);
      canvas.drawPath(path, paint);
    }

    drawStar(10.5, 11.5, 8.0, 0.28, mainScale, mainAlpha);
    drawStar(18.5, 5.5, 3.2, 0.30, sub1Scale, sub1Alpha);
    drawStar(18.0, 18.0, 2.7, 0.30, sub2Scale, sub2Alpha);
  }

  @override
  bool shouldRepaint(covariant _AiSparklePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.loadingPhase != loadingPhase;
}

class _MiniSpinner extends StatelessWidget {
  const _MiniSpinner({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    final animate =
        WidgetsBinding.instance is WidgetsFlutterBinding &&
        !MediaQuery.disableAnimationsOf(context);
    return SizedBox.square(
      dimension: 11,
      child: CircularProgressIndicator(
        value: animate ? null : 0.72,
        strokeWidth: 1.6,
        valueColor: AlwaysStoppedAnimation<Color>(color),
      ),
    );
  }
}
