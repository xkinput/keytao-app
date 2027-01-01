import 'package:flutter/widgets.dart' show IconData;

import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../settings/switch_keys.dart';

/// Identifies which interactive mock scene the showcase stage renders.
enum ShowcaseDemoKind {
  desktopPredict,
  desktopCorrection,
  desktopPreeditCorrection,
  desktopAssistant,
  mobileLiveTranslate,
  mobileTransform,
  mobilePredict,
  mobileCorrection,
}

/// Static copy and metadata for one AI feature in the showcase.
class ShowcaseFeatureSpec {
  const ShowcaseFeatureSpec({
    required this.id,
    required this.icon,
    required this.title,
    required this.summary,
    required this.usage,
    required this.demo,
    required this.stepLabels,
    required this.stepDescriptions,
  });

  final String id;
  final IconData icon;
  final String title;
  final String summary;
  final String usage;
  final ShowcaseDemoKind demo;
  final List<String> stepLabels;
  final List<String> stepDescriptions;

  /// Concise text for screen readers describing the current step.
  String stepAnnouncement(int step) {
    final index = step.clamp(0, stepLabels.length - 1);
    return '第 ${index + 1} 步，共 ${stepLabels.length} 步：'
        '${stepLabels[index]}。${stepDescriptions[index]}';
  }
}

/// Returns the platform-specific feature list matching the approved prototype.
List<ShowcaseFeatureSpec> showcaseFeaturesFor(
  BridgePlatform platform, {
  String? aiAssistantHotkey,
  String? aiLiveTranslateHotkey,
  String? aiLivePolishHotkey,
}) {
  final isMobile =
      platform == BridgePlatform.android || platform == BridgePlatform.ios;
  if (isMobile) {
    final isIos = platform == BridgePlatform.ios;
    return [
      const ShowcaseFeatureSpec(
        id: 'mobile-live-translate',
        icon: AppIcons.pencil,
        title: '边输边译 / 边输边润色',
        summary: '在键盘内正常打字，停顿片刻自动实时生成外语译文或润色建议，点一下直接替换上屏。',
        usage:
            '点键盘工具栏「AI」→ 选择「润色 / 翻译」后点「边输边译」或「边输边润色」→ 正常打字即可实时出建议，点「替换上屏」即可。',
        demo: ShowcaseDemoKind.mobileLiveTranslate,
        stepLabels: ['开启边输模式', '输入中文', '实时生成结果', '一键替换上屏'],
        stepDescriptions: [
          '点击键盘工具栏的 AI 按钮开启边输边译。',
          '输入「明天下午三点开会」，键盘上方正在译为英语。',
          '生成译文「Meeting at 3 PM tomorrow.」，点击替换上屏。',
          '输入框原文已替换为「Meeting at 3 PM tomorrow.」。',
        ],
      ),
      const ShowcaseFeatureSpec(
        id: 'mobile-transform',
        icon: AppIcons.language,
        title: 'AI 润色与翻译',
        summary: '无需切出聊天或笔记 App，直接润色语气或互译中/英/日/韩/法/德/西/俄。',
        usage: '选中文字或输完一句后，点键盘工具栏「AI」，切换「润色 / 翻译」后点「替换原文」或「插入」。',
        demo: ShowcaseDemoKind.mobileTransform,
        stepLabels: ['输入原句', '点工具栏 AI', '生成润色结果', '一键替换原文'],
        stepDescriptions: [
          '输入原句「麻烦尽快帮我看下这个」，准备点工具栏 AI。',
          '打开键盘内润色面板，正在按「正式」风格润色。',
          '润色完成：「烦请您尽快协助查看此项内容，谢谢。」，可点击替换原文。',
          '输入框原文已替换为「烦请您尽快协助查看此项内容，谢谢。」。',
        ],
      ),
      ShowcaseFeatureSpec(
        id: 'mobile-predict',
        icon: AppIcons.cloud,
        title: '云端智能联想',
        summary: '结合上下文实时预测下文词句，先给出你常打的词，再由 AI 补充；没有显示出来的不扣额度。',
        usage: isIos
            ? '开启「云端联想与纠错」及系统「允许完全访问」，上屏后或组字停顿时，在候选栏里轻点推荐的词即可上屏。'
            : '开启「云端联想与纠错」后，上屏后或组字停顿时，在候选栏里轻点推荐的词即可补全。',
        demo: ShowcaseDemoKind.mobilePredict,
        stepLabels: ['输入上文', '先出常用词', 'AI 补充推荐', '轻点补全上屏'],
        stepDescriptions: const [
          '输入上文「周末去」。',
          '候选栏先给出你以前打过的「哪玩」，AI 星标闪动表示正在联想。',
          'AI 补充后变成「露营」「哪玩」「看电影」，轻点「露营」。',
          '已轻点补全为「周末去露营」。',
        ],
      ),
      const ShowcaseFeatureSpec(
        id: 'mobile-correction',
        icon: AppIcons.shieldCheck,
        title: 'AI 错字修复',
        summary: '自动识别刚打出的同音/形近错字，以红色删除线直观对比原词与修正词。',
        usage: '候选栏首位出现带删除线的纠错提示时，轻点一次即可自动删改错字并原地替换。',
        demo: ShowcaseDemoKind.mobileCorrection,
        stepLabels: ['误打错别字', '识别错词中', '候选栏给出修正', '轻点原地修复'],
        stepDescriptions: [
          '输入「我今天去吃反」，其中「吃反」为错别字。',
          '停顿片刻，AI 正在根据上下文识别错词。',
          '候选栏用删除线对比「吃反 → 吃饭」。',
          '轻点一次，已原地修复为「我今天去吃饭」。',
        ],
      ),
    ];
  }

  final isMacOs = platform == BridgePlatform.macOs;
  final isLinux = platform == BridgePlatform.linux;
  final assistantKey = aiShortcutCompactLabel(
    aiAssistantHotkey ?? aiShortcutDefault('assistant', isLinux: isLinux),
    isMacOs: isMacOs,
  );
  final liveTranslateKey = aiShortcutCompactLabel(
    aiLiveTranslateHotkey ??
        aiShortcutDefault('live_translate', isLinux: isLinux),
    isMacOs: isMacOs,
  );
  final livePolishKey = aiShortcutCompactLabel(
    aiLivePolishHotkey ?? aiShortcutDefault('live_polish', isLinux: isLinux),
    isMacOs: isMacOs,
  );
  final activeKeys = [?assistantKey, ?liveTranslateKey, ?livePolishKey];
  final String assistantSummary;
  final String assistantUsage;
  final List<String> assistantStepLabels;
  final List<String> assistantStepDescriptions;
  if (isMacOs) {
    assistantSummary = assistantKey != null
        ? '支持边输边译、边输边润色实时条，以及 $assistantKey 完整浮窗；4 种润色风格与 8 国语言互译，按 Ctrl+回车 原地替换。'
        : '支持边输边译、边输边润色实时条，以及通过输入法菜单打开完整浮窗；4 种润色风格与 8 国语言互译，按 Ctrl+回车 原地替换。';
    final liveIntro = switch ((liveTranslateKey, livePolishKey)) {
      (final t?, final p?) =>
        '按 $t 开启「边输边译」或按 $p 开启「边输边润色」（也可在菜单栏输入法菜单开启）',
      (final t?, null) => '按 $t 开启「边输边译」或在菜单栏输入法菜单开启「边输边润色」',
      (null, final p?) => '在菜单栏输入法菜单开启「边输边译」或按 $p 开启「边输边润色」',
      (null, null) => '在菜单栏输入法菜单开启「边输边译」或「边输边润色」',
    };
    final assistantTail = assistantKey != null
        ? '也可按 $assistantKey 打开完整浮窗。'
        : '也可在菜单栏输入法菜单打开完整浮窗。';
    assistantUsage =
        '$liveIntro，停顿后自动给出建议，按 ⌃↩（Ctrl+回车）直接替换当前句；$assistantTail';
    assistantStepLabels = const [
      '边输入/选中',
      '实时生成建议',
      '润色或译文就绪',
      '⌃↩ 原地替换',
    ];
    assistantStepDescriptions = [
      assistantKey != null
          ? '选中文字「明天开会改到下午三点」，按 $assistantKey 呼出浮窗。'
          : '选中文字「明天开会改到下午三点」，在菜单栏输入法菜单选择「AI 润色与翻译」呼出浮窗。',
      '浮窗正在按「正式」风格改写。',
      '生成正式版本「会议时间已调整至明天下午三点，请知悉。」，可点替换原文。',
      '已按 ⌃↩ 原地替换为「会议时间已调整至明天下午三点，请知悉。」。',
    ];
  } else {
    assistantSummary = activeKeys.isNotEmpty
        ? '支持 4 种润色风格与 8 国语言互译，以及边输边译、边输边润色；按快捷键或右键状态栏输入法图标即可直达工作台。'
        : '支持 4 种润色风格与 8 国语言互译，以及边输边译、边输边润色；右键状态栏输入法图标即可直达工作台。';
    if (assistantKey != null &&
        liveTranslateKey != null &&
        livePolishKey != null) {
      assistantUsage =
          '按 $assistantKey 打开「AI 润色与翻译」，按 $liveTranslateKey 开启「边输边译」，按 $livePolishKey 开启「边输边润色」（也可右键任务栏/托盘中的 KeyTao 输入法图标开启）。';
    } else if (activeKeys.isEmpty) {
      assistantUsage =
          '右键任务栏/托盘中的 KeyTao 输入法图标，打开「AI 润色与翻译」或开启「边输边译」「边输边润色」。';
    } else {
      final enabledClauses = <String>[
        if (assistantKey != null) '按 $assistantKey 打开「AI 润色与翻译」',
        if (liveTranslateKey != null) '按 $liveTranslateKey 开启「边输边译」',
        if (livePolishKey != null) '按 $livePolishKey 开启「边输边润色」',
      ];
      final disabledNames = <String>[
        if (assistantKey == null) 'AI 润色与翻译',
        if (liveTranslateKey == null) '边输边译',
        if (livePolishKey == null) '边输边润色',
      ];
      assistantUsage =
          '${enabledClauses.join('，')}；「${disabledNames.join('」「')}」可右键任务栏/托盘中的 KeyTao 输入法图标开启。';
    }
    assistantStepLabels = activeKeys.isNotEmpty
        ? const ['快捷键或右键菜单', '输入或开启边输', '润色或译文就绪', '一键复制使用']
        : const ['右键菜单开启', '输入或开启边输', '润色或译文就绪', '一键复制使用'];
    assistantStepDescriptions = [
      activeKeys.isNotEmpty
          ? '按 ${activeKeys.join(' / ')}，或右键状态栏 KeyTao 输入法图标打开 AI 润色与翻译、边输边译、边输边润色。'
          : '右键状态栏 KeyTao 输入法图标打开 AI 润色与翻译、边输边译、边输边润色。',
      '输入「明天开会改到下午三点」，浮窗正在按「正式」风格改写。',
      '生成正式版本「会议时间已调整至明天下午三点，请知悉。」，可点复制结果。',
      '已复制正式润色结果。',
    ];
  }
  return [
    const ShowcaseFeatureSpec(
      id: 'desktop-predict',
      icon: AppIcons.cloud,
      title: '云端联想与续写',
      summary: '结合上下文实时推荐词组与整句，请求时显示 AI 星标闪烁动画，未展示绝不扣额度。',
      usage: '上屏后停顿自动浮出（或高级调节改为按空格触发），按 Tab 上屏首位、Esc 关闭。',
      demo: ShowcaseDemoKind.desktopPredict,
      stepLabels: ['上屏上文', '悬浮加载中', '弹出云联想', '按 Tab 上屏'],
      stepDescriptions: [
        '输入框已上屏上文「今天天气」。',
        '输入框下方浮出云条，AI 星标提示正在加载联想。',
        '浮出 Tab 云联想候选：「1 真不错」「2 挺好的」「3 有点冷」。',
        '已按 Tab 上屏「真不错」，输入框内容为「今天天气真不错」。',
      ],
    ),
    ShowcaseFeatureSpec(
      id: 'desktop-correction',
      icon: AppIcons.shieldCheck,
      title: 'AI 错字修复（原地纠错）',
      summary: '识别已上屏文本中的同音/形近错别字，纠错卡片直接浮在错词上方对比展示。',
      usage: isMacOs
          ? '看到错词上方浮出「原错词 → 修正词」卡片时，直接按 Tab 自动原地替换（浏览器/Electron 需授辅助功能权限）。'
          : '看到云纠错提示「原错词 → 修正词」时，直接按 Tab 即可自动原地替换，无需手动退格。',
      demo: ShowcaseDemoKind.desktopCorrection,
      stepLabels: const ['误打错字', '检测上下文', '浮出错词对比', '按 Tab 原地修'],
      stepDescriptions: const [
        '输入框中「这个接口的返回格试不太对」包含错别字「格试」。',
        '错词上方浮出云条，正在检测上下文。',
        '浮出 Tab 纠错对比卡片「格试 → 格式」。',
        '已按 Tab 原地修复为「这个接口的返回格式不太对」。',
      ],
    ),
    const ShowcaseFeatureSpec(
      id: 'desktop-preedit-correction',
      icon: AppIcons.cursorText,
      title: '输入中预编辑纠错与英文纠偏',
      summary: '在下划线组字阶段同步补全整句并修正中文错字与英文拼写（如 Documetn → Document）。',
      usage: '开启「输入中联想与预编辑纠错」后，云卡片浮于候选框上方，按 Tab 一键纠错，或按 ↑ / Tab 切至云候选。',
      demo: ShowcaseDemoKind.desktopPreeditCorrection,
      stepLabels: ['下划线输入', '云端分析中', '标出拼写纠偏', '按 Tab 修正'],
      stepDescriptions: [
        '预编辑状态下划线输入「打开 Documetn」。',
        '上方浮出云条，正在进行云端分析。',
        '浮出 Tab 拼写纠偏卡片「Documetn → Document」。',
        '已按 Tab 修正为「打开 Document」。',
      ],
    ),
    ShowcaseFeatureSpec(
      id: 'desktop-assistant',
      icon: AppIcons.pencil,
      title: 'AI 润色与翻译 · 边输边译 / 边输边润色',
      summary: assistantSummary,
      usage: assistantUsage,
      demo: ShowcaseDemoKind.desktopAssistant,
      stepLabels: assistantStepLabels,
      stepDescriptions: assistantStepDescriptions,
    ),
  ];
}
