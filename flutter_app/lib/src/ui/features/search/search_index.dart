import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart';
import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' show MarketKindDto;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../shell_frame.dart';
import '../about/about_page.dart' show openAbout;
import '../about/licences.dart' show LicencesPage;
import '../about/logs_page.dart' show LogSource, openLogs;
import '../input/addon_view.dart' show addonViews;
import '../keyboard/keyboard_library_page.dart' show openKeyboardLibrary;
import '../keyboard/toolbar_editor.dart' show showMobileToolbarEditor;
import '../library/dictionary_page.dart' show openDictionaryEditor;
import '../library/learning_page.dart' show showLearningPage;
import '../library/user_words_page.dart' show openUserWords;
import '../market/market_share_page.dart' show openMarketShare;
import '../settings/display_page.dart' show DisplayPage;
import '../settings/phone_pages.dart' show GesturePage, InputPage, SystemPage;
import '../settings/speech_model_widgets.dart' show tinyAsrEngineName;
import '../settings/tinyasr_page.dart' show openTinyAsrPage;
import '../settings/tools_page.dart' show ToolsPage;
import '../skin/editor/theme_fields.dart';
import '../skin/skin_page.dart' show SkinTab, openSkin;
import '../skin/theme_editor.dart' show showThemeEditorDialog;
import '../skin/theme_library.dart' show themeGroupLabel;
import 'search_match.dart';
import 'search_reveal.dart';

/// The five result groups of App search.
enum SearchGroup {
  page('页面'),
  setting('设置'),
  theme('主题'),
  scheme('方案'),
  themeStyle('主题样式');

  const SearchGroup(this.label);
  final String label;
}

/// One searchable entry in the App index.
@immutable
class SearchEntry {
  const SearchEntry({
    required this.id,
    required this.group,
    required this.icon,
    required this.name,
    this.path,
    required this.keywords,
    required this.open,
    this.isThemeEditor = false,
    this.themeFieldMobile,
  });

  final String id;
  final SearchGroup group;
  final IconData icon;
  final String name;
  final String? path;
  final List<String> keywords;
  final Future<void> Function(BuildContext context, AppController controller)
  open;

  /// True for entries whose destination stays inside 编辑主题.
  final bool isThemeEditor;

  /// Non-null for [SearchGroup.themeStyle]: true = 移动端, false = 电脑端.
  final bool? themeFieldMobile;
}

/// Loaded dynamic catalog data (themes + bundled schemes) for [buildSearchIndex].
@immutable
class SearchCatalogData {
  const SearchCatalogData({
    this.themes = const [],
    this.bundledSchemes = const [],
  });

  final List<ThemeSummaryDto> themes;
  final List<BundledSchemeChoice> bundledSchemes;
}

/// Cached per controller to avoid redundant IPC calls when re-opening search.
final _catalogCache = Expando<({int revision, SearchCatalogData data})>();

Future<SearchCatalogData> loadSearchCatalogData(AppController controller) async {
  final cached = _catalogCache[controller];
  if (cached != null && cached.revision == controller.themeLibraryRevision) {
    return cached.data;
  }
  var themes = const <ThemeSummaryDto>[];
  var bundled = const <BundledSchemeChoice>[];
  if (controller.bridgeReady &&
      (!controller.isAndroid || controller.storageReady) &&
      controller.uiSettings != null &&
      !controller.usesIbusSystemPanel) {
    try {
      final all = await core.getThemeLibrary();
      final hidden = controller.hiddenThemePresets();
      themes = [
        for (final theme in all)
          if (theme.current || !hidden.contains(theme.id)) theme,
      ];
    } catch (_) {
      themes = const [];
    }
  }
  if (controller.startupStatus == null && controller.startupError == null) {
    try {
      bundled = await controller.listBundledSchemes();
    } catch (_) {
      bundled = const [];
    }
  }
  final data = SearchCatalogData(themes: themes, bundledSchemes: bundled);
  _catalogCache[controller] = (
    revision: controller.themeLibraryRevision,
    data: data,
  );
  return data;
}

/// Builds the single unified index for [controller] on its current platform.
/// Entries that the platform or current state does not show are omitted.
List<SearchEntry> buildSearchIndex(
  AppController controller, {
  SearchCatalogData data = const SearchCatalogData(),
}) {
  final c = controller;
  final mobile = c.isMobile;
  final storageReady = !c.isAndroid || c.storageReady;
  final skinReady =
      c.bridgeReady &&
      c.uiSettings != null &&
      storageReady &&
      !c.usesIbusSystemPanel;
  final libraryReady =
      c.bridgeReady &&
      !c.busyOutsideDeployment &&
      (c.installedPackages.isNotEmpty || c.local?.installed == true);
  final entries = <SearchEntry>[];

  Future<bool> leaveOther(BuildContext context, AppController c) =>
      closeSubPages(c);

  Future<void> goMain(
    BuildContext context,
    AppController c,
    AppPage page, {
    String? revealLabel,
  }) async {
    if (!await goToPage(c, page)) return;
    if (revealLabel != null) {
      SearchReveal.of(c).request(page: page.heading, label: revealLabel);
    }
  }

  Future<void> goSkinTab(
    BuildContext context,
    AppController c,
    SkinTab tab, {
    String? revealLabel,
  }) async {
    if (!await closeSubPages(c)) return;
    openSkin(c, tab);
    if (revealLabel != null) {
      SearchReveal.of(c).request(page: AppPage.skin.heading, label: revealLabel);
    }
  }

  Future<void> goSubPage(
    BuildContext context,
    AppController c, {
    required VoidCallback open,
    String? revealPage,
    String? revealLabel,
  }) async {
    if (!await leaveOther(context, c)) return;
    if (!context.mounted) return;
    open();
    if (revealLabel != null) {
      SearchReveal.of(c).request(page: revealPage, label: revealLabel);
    }
  }

  // ---------- 1. 页面 ----------
  const pageExtra = {
    AppPage.input: '方案 试打 词库 模型',
    AppPage.skin: '主题 键盘 候选框 声音',
    AppPage.market: '市场 主题 方案 键盘 分享 下载',
    AppPage.library: '自造词 词典 短语 同步',
    AppPage.ai: '云端 联想 纠错 润色 翻译',
    AppPage.settings: '快捷键 引擎 手势 剪贴板 语音',
    AppPage.about: '版本 更新 许可 卸载',
  };
  for (final page in c.visiblePages) {
    if (page != AppPage.input && !c.bridgeReady) continue;
    entries.add(
      SearchEntry(
        id: 'page:${page.id}',
        group: SearchGroup.page,
        icon: page.icon,
        name: page.heading,
        keywords: [page.heading, page.title, pageExtra[page] ?? ''],
        open: (context, c) => goMain(context, c, page),
      ),
    );
  }
  if (mobile && c.bridgeReady) {
    entries.add(
      SearchEntry(
        id: 'page:about',
        group: SearchGroup.page,
        icon: AppPage.about.icon,
        name: AppPage.about.heading,
        path: '输入设置',
        keywords: [AppPage.about.heading, '输入设置', pageExtra[AppPage.about]!],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openAbout(context, c),
        ),
      ),
    );
  }
  if (skinReady) {
    entries.add(
      SearchEntry(
        id: 'page:skin-theme-editor',
        group: SearchGroup.page,
        icon: AppIcons.palette,
        name: '编辑主题',
        path: '皮肤与键盘',
        isThemeEditor: true,
        keywords: const ['编辑主题', '皮肤与键盘', '皮肤 主题 样式'],
        open: (context, c) async {
          if (SearchReveal.of(c).isThemeEditorOpen) return;
          if (!await leaveOther(context, c)) return;
          if (!context.mounted) return;
          unawaited(showThemeEditorDialog(context, controller: c));
        },
      ),
    );
  }
  if (c.bridgeReady) {
    entries.add(
      SearchEntry(
        id: 'page:market-share-scheme',
        group: SearchGroup.page,
        icon: AppIcons.upload,
        name: '分享方案',
        path: '在线市场',
        keywords: const ['分享方案', '在线市场', '方案 分享 上传 市场'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openMarketShare(context, c, kind: MarketKindDto.scheme),
        ),
      ),
    );
    entries.add(
      SearchEntry(
        id: 'page:skin-keyboards',
        group: SearchGroup.page,
        icon: AppIcons.keyboard,
        name: '键盘方案',
        path: '皮肤与键盘',
        keywords: const [
          '键盘方案',
          '全部键盘',
          '手写',
          '手写键盘',
          '笔画',
          '皮肤与键盘',
          '布局 导入 行间距 列间距 垂直间距 水平间距 留白',
        ],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openKeyboardLibrary(context, c),
        ),
      ),
    );
  }
  if (mobile && c.bridgeReady && c.androidSettings != null) {
    entries.add(
      SearchEntry(
        id: 'page:skin-toolbar',
        group: SearchGroup.page,
        icon: AppIcons.adjustmentsHorizontal,
        name: '候选工具栏设置',
        path: '输入设置 › 工具栏、剪贴板与语音',
        keywords: const ['候选工具栏设置', '工具栏', '按钮', '自定义工具栏'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => showMobileToolbarEditor(context, controller: c),
        ),
      ),
    );
  }
  if (libraryReady) {
    entries.addAll([
      SearchEntry(
        id: 'page:library-words',
        group: SearchGroup.page,
        icon: AppIcons.book,
        name: '自造词',
        path: '词库与设置',
        keywords: const ['自造词', '词库与设置', '加词 冲突 草稿'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openUserWords(context, c, schemeKey: c.activeSchemeKey),
        ),
      ),
      SearchEntry(
        id: 'page:library-dict',
        group: SearchGroup.page,
        icon: AppIcons.books,
        name: 'Rime 词库',
        path: '词库与设置',
        keywords: const ['Rime 词库', '词库与设置', '词典 编码 重码'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openDictionaryEditor(context, c),
        ),
      ),
    ]);
  }
  if (c.bridgeReady) {
    entries.add(
      SearchEntry(
        id: 'page:library-learning',
        group: SearchGroup.page,
        icon: AppIcons.keyboard,
        name: '键位编码学习',
        path: '词库与设置',
        keywords: const ['键位编码学习', '词库与设置', '练习 键位 学习'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => showLearningPage(context, controller: c),
        ),
      ),
    );
  }
  if (mobile && c.bridgeReady) {
    entries.addAll([
      SearchEntry(
        id: 'page:settings-input',
        group: SearchGroup.page,
        icon: AppIcons.language,
        name: InputPage.title,
        path: '输入设置',
        keywords: const [InputPage.title, '输入设置', '英文 候选 标点 换行'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openSubPage(context, c, (_) => InputPage(controller: c)),
        ),
      ),
      SearchEntry(
        id: 'page:settings-gesture',
        group: SearchGroup.page,
        icon: AppIcons.handFinger,
        name: GesturePage.title,
        path: '输入设置',
        keywords: const [GesturePage.title, '输入设置', '长按 滑动 退格'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () =>
              openSubPage(context, c, (_) => GesturePage(controller: c)),
        ),
      ),
      SearchEntry(
        id: 'page:settings-display',
        group: SearchGroup.page,
        icon: AppIcons.keyboard,
        name: DisplayPage.title,
        path: '输入设置',
        keywords: const [DisplayPage.title, '输入设置', '高度 悬浮 单手 横屏 竖屏'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () =>
              openSubPage(context, c, (_) => DisplayPage(controller: c)),
        ),
      ),
      SearchEntry(
        id: 'page:settings-tools',
        group: SearchGroup.page,
        icon: AppIcons.clipboard,
        name: ToolsPage.title,
        path: '输入设置',
        keywords: const [ToolsPage.title, '输入设置', '剪贴板 语音 工具栏'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openSubPage(context, c, (_) => ToolsPage(controller: c)),
        ),
      ),
      SearchEntry(
        id: 'page:settings-system',
        group: SearchGroup.page,
        icon: AppIcons.deviceMobile,
        name: SystemPage.title,
        path: '输入设置',
        keywords: const [SystemPage.title, '输入设置', '引擎 动画 恢复默认'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openSubPage(context, c, (_) => SystemPage(controller: c)),
        ),
      ),
    ]);
  }
  if (c.bridgeReady &&
      (mobile || c.supportsDesktopVoice) &&
      (!c.isAndroid ||
          (c.voiceInput?['tinyAsrSupported'] ??
                  c.voiceInput?['senseVoiceSupported']) !=
              false)) {
    entries.add(
      SearchEntry(
        id: 'page:tinyasr',
        group: SearchGroup.page,
        icon: AppIcons.microphone,
        name: tinyAsrEngineName,
        path: mobile
            ? '输入设置 › ${ToolsPage.title}'
            : '输入设置 › ${AppStrings.voiceInput}',
        keywords: const [tinyAsrEngineName, '离线模型', '语音', '识别语言'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openTinyAsrPage(context, c),
        ),
      ),
    );
  }
  entries.add(
    SearchEntry(
      id: 'page:logs',
      group: SearchGroup.page,
      icon: AppIcons.fileDescription,
      name: '日志',
      path: '关于 KeyTao',
      keywords: const ['日志', '关于 KeyTao', '运行日志 操作日志'],
      open: (context, c) => goSubPage(
        context,
        c,
        open: () => openLogs(context, c),
      ),
    ),
  );
  if (c.bridgeReady) {
    entries.add(
      SearchEntry(
        id: 'page:about-licences',
        group: SearchGroup.page,
        icon: AppIcons.fileDescription,
        name: '全部开源许可',
        path: '关于 KeyTao',
        keywords: const ['全部开源许可', '关于 KeyTao', '开源 协议'],
        open: (context, c) => goSubPage(
          context,
          c,
          open: () => openSubPage(context, c, (_) => const LicencesPage()),
        ),
      ),
    );
  }

  // ---------- 2. 设置 ----------
  void addSkinSetting(
    String label,
    String path,
    IconData icon,
    SkinTab tab, [
    String extra = '',
  ]) {
    entries.add(
      SearchEntry(
        id: 'setting:skin:${tab.name}:$label',
        group: SearchGroup.setting,
        icon: icon,
        name: label,
        path: path,
        keywords: [label, path, extra],
        open: (context, c) => goSkinTab(context, c, tab, revealLabel: label),
      ),
    );
  }

  void addMainSetting(
    AppPage page,
    String label,
    String path,
    IconData icon, [
    String extra = '',
  ]) {
    entries.add(
      SearchEntry(
        id: 'setting:${page.id}:$label',
        group: SearchGroup.setting,
        icon: icon,
        name: label,
        path: path,
        keywords: [label, path, extra],
        open: (context, c) => goMain(context, c, page, revealLabel: label),
      ),
    );
  }

  void addSubSetting(
    String subId,
    String pageTitle,
    String label,
    String path,
    IconData icon,
    VoidCallback Function(BuildContext, AppController) opener, [
    String extra = '',
  ]) {
    entries.add(
      SearchEntry(
        id: 'setting:$subId:$label',
        group: SearchGroup.setting,
        icon: icon,
        name: label,
        path: path,
        keywords: [label, path, extra],
        open: (context, c) => goSubPage(
          context,
          c,
          open: opener(context, c),
          revealPage: pageTitle,
          revealLabel: label,
        ),
      ),
    );
  }

  if (c.bridgeReady) {
    // 皮肤与键盘 settings
    addSkinSetting(
      '外观',
      '皮肤与键盘 › KeyTao 应用',
      AppIcons.palette,
      SkinTab.theme,
      '浅色 深色 自动 主题',
    );
    if (skinReady) {
      addSkinSetting(
        AppStrings.accentColor,
        '皮肤与键盘 › 调整输入主题',
        AppIcons.palette,
        SkinTab.theme,
        '强调色 颜色',
      );
      addSkinSetting(
        '背景色',
        '皮肤与键盘 › 调整输入主题',
        AppIcons.palette,
        SkinTab.theme,
        '底色 颜色',
      );
      addSkinSetting(
        '圆角',
        '皮肤与键盘 › 调整输入主题',
        AppIcons.palette,
        SkinTab.theme,
        '弧度 半径',
      );
      addSkinSetting(
        '字体',
        '皮肤与键盘 › 调整输入主题',
        AppIcons.typography,
        SkinTab.theme,
        '字体族 导入字体',
      );
      addSkinSetting(
        '字重',
        '皮肤与键盘 › 调整输入主题',
        AppIcons.typography,
        SkinTab.theme,
        '粗细 字体',
      );
    }
    if (!mobile && c.uiSettings != null) {
      addSkinSetting(
        '候选模式',
        '皮肤与键盘 › 候选框',
        AppIcons.palette,
        SkinTab.candidate,
        '横排 竖排 隐藏',
      );
      addSkinSetting(
        '候选个数',
        '皮肤与键盘 › 候选框',
        AppIcons.palette,
        SkinTab.candidate,
        '数量',
      );
      addSkinSetting(
        AppStrings.candidatePanelMaxWidth,
        '皮肤与键盘 › 候选框',
        AppIcons.palette,
        SkinTab.candidate,
        '宽度',
      );
      if (!c.usesIbusSystemPanel) {
        addSkinSetting(
          AppStrings.candidateFontSize,
          '皮肤与键盘 › 候选框',
          AppIcons.typography,
          SkinTab.candidate,
          '大小 字体',
        );
      }
      if (c.showsEmbeddedComposition) {
        addSkinSetting(
          AppStrings.embedded,
          '皮肤与键盘 › 候选框',
          AppIcons.palette,
          SkinTab.candidate,
          '内嵌',
        );
      }
      if (c.isWindows) {
        addSkinSetting(
          '托盘显示中英状态',
          '皮肤与键盘 › 候选框',
          AppIcons.palette,
          SkinTab.candidate,
        );
      }
    }
    if (mobile && c.uiSettings != null && storageReady) {
      addSkinSetting(
        '键角提示',
        '皮肤与键盘 › 键盘',
        AppIcons.keyboard,
        SkinTab.keyboard,
      );
      if (c.currentKeyboardHasMnemonics) {
        addSkinSetting(
          '开启键盘助记',
          '皮肤与键盘 › 键盘',
          AppIcons.keyboard,
          SkinTab.keyboard,
          '助记',
        );
      }
      addSkinSetting(
        '常驻数字行',
        '皮肤与键盘 › 键盘',
        AppIcons.keyboard,
        SkinTab.keyboard,
        '数字',
      );
      addSkinSetting(
        '按键预览气泡',
        '皮肤与键盘 › 键盘',
        AppIcons.keyboard,
        SkinTab.keyboard,
        '气泡',
      );
      addSkinSetting(
        '震动',
        '皮肤与键盘 › 声音与触感',
        AppIcons.volume,
        SkinTab.feedback,
        '触感 反馈',
      );
      addSkinSetting(
        '启用按键音',
        '皮肤与键盘 › 声音与触感',
        AppIcons.volume,
        SkinTab.feedback,
        '声音 音效',
      );
      addSkinSetting(
        '按键音量',
        '皮肤与键盘 › 声音与触感',
        AppIcons.volume,
        SkinTab.feedback,
        '声音 大小',
      );
      addSkinSetting(
        '主音效方案',
        '皮肤与键盘 › 声音与触感',
        AppIcons.volume,
        SkinTab.feedback,
        '机械青轴 打字机 音频',
      );
    }

    // 输入设置 settings
    if (!mobile) {
      final winChecking =
          c.isWindows &&
          (c.windowsRegistrationBusy ||
              (c.windowsIme == null && c.windowsImeError == null));
      if (!winChecking) {
        addMainSetting(
          AppPage.settings,
          AppStrings.algorithmEngine,
          '输入设置',
          AppIcons.settings,
          '输入法 开关',
        );
      }
      if (c.uiSettings != null) {
        addMainSetting(
          AppPage.settings,
          AppStrings.englishMode,
          '输入设置 › 输入与快捷键',
          AppIcons.language,
          'ASCII 英文方案',
        );
        addMainSetting(
          AppPage.settings,
          AppStrings.englishSwitchKey,
          '输入设置 › 输入与快捷键',
          AppIcons.keyboard,
          'Shift Control 快捷键',
        );
        addMainSetting(
          AppPage.settings,
          AppStrings.switcherHotkey,
          '输入设置 › 输入与快捷键',
          AppIcons.keyboard,
          'F4 快捷键 菜单',
        );
        addMainSetting(
          AppPage.settings,
          'AI 润色与翻译',
          '输入设置 › 输入与快捷键',
          AppIcons.keyboard,
          'AI 快捷键 润色 翻译',
        );
        addMainSetting(
          AppPage.settings,
          '边输边译',
          '输入设置 › 输入与快捷键',
          AppIcons.keyboard,
          'AI 快捷键 翻译',
        );
        addMainSetting(
          AppPage.settings,
          '边输边润色',
          '输入设置 › 输入与快捷键',
          AppIcons.keyboard,
          'AI 快捷键 润色',
        );
      }
      if (c.supportsDesktopVoice) {
        addMainSetting(
          AppPage.settings,
          AppStrings.voiceInput,
          '输入设置 › 语音输入',
          AppIcons.microphone,
          '语音 识别 SenseVoice TinyASR 离线模型',
        );
        addMainSetting(
          AppPage.settings,
          AppStrings.voiceHotkey,
          '输入设置 › 语音输入',
          AppIcons.keyboard,
          '语音 快捷键',
        );
        addMainSetting(
          AppPage.settings,
          AppStrings.voiceEngine,
          '输入设置 › 语音输入',
          AppIcons.microphone,
          '语音引擎 语音 识别 SenseVoice TinyASR',
        );
        addSubSetting(
          'tinyasr',
          tinyAsrEngineName,
          AppStrings.voiceRecognitionLanguage,
          '输入设置 › ${AppStrings.voiceInput}',
          AppIcons.language,
          (ctx, c) => () => openTinyAsrPage(ctx, c),
          '语音 语言 TinyASR 简体 繁体',
        );
      }
      addMainSetting(
        AppPage.settings,
        '记住输入习惯',
        '输入设置 › 输入习惯',
        AppIcons.language,
        '习惯 联想 下一词',
      );
      addMainSetting(
        AppPage.settings,
        '已记住的习惯',
        '输入设置 › 输入习惯',
        AppIcons.language,
        '清空 输入习惯',
      );
      addMainSetting(
        AppPage.settings,
        '减少动画',
        '输入设置 › 应用',
        AppIcons.settings,
        '动效 减弱',
      );
    } else {
      VoidCallback openSettingsSub(
        BuildContext context,
        AppController c,
        WidgetBuilder page,
      ) => () => openSubPage(context, c, page);

      for (final (label, extra) in const [
        (AppStrings.englishMode, 'ASCII 英文方案'),
        ('候选个数', '数量'),
        (AppStrings.embedded, '内嵌'),
        ('记住输入习惯', '输入习惯 联想 下一词'),
        ('已记住的习惯', '清空 输入习惯'),
        (AppStrings.doubleSpacePeriod, '标点'),
        (AppStrings.symbolAutoReturn, '符号'),
        (AppStrings.enterKey, '换行'),
      ]) {
        addSubSetting(
          'settings-input',
          InputPage.title,
          label,
          '输入设置 › ${InputPage.title}',
          AppIcons.language,
          (ctx, c) => openSettingsSub(ctx, c, (_) => InputPage(controller: c)),
          extra,
        );
      }
      for (final (label, extra) in const [
        (AppStrings.longPressDelay, ''),
        (AppStrings.swipeThreshold, ''),
        (AppStrings.flickKeys, ''),
        (AppStrings.deleteSpeed, '退格'),
        (AppStrings.backspaceGesture, '退格'),
      ]) {
        addSubSetting(
          'settings-gesture',
          GesturePage.title,
          label,
          '输入设置 › ${GesturePage.title}',
          AppIcons.handFinger,
          (ctx, c) =>
              openSettingsSub(ctx, c, (_) => GesturePage(controller: c)),
          extra,
        );
      }
      final displayItems = <(String, String)>[
        (AppStrings.keyboardHeight, '大小 尺寸'),
        if (c.isAndroid) (AppStrings.keyboardFlushBottom, ''),
        (c.isIos ? AppStrings.oneHandedPortrait : AppStrings.floatingPortrait, ''),
        (c.isIos ? AppStrings.splitLandscape : AppStrings.floatingLandscape, ''),
      ];
      for (final (label, extra) in displayItems) {
        addSubSetting(
          'settings-display',
          DisplayPage.title,
          label,
          '输入设置 › ${DisplayPage.title}',
          AppIcons.keyboard,
          (ctx, c) =>
              openSettingsSub(ctx, c, (_) => DisplayPage(controller: c)),
          extra,
        );
      }
      final toolItems = <(String, IconData, String)>[
        ('自定义工具栏', AppIcons.adjustmentsHorizontal, '工具栏'),
        (AppStrings.clipboardHistoryEnabled, AppIcons.clipboard, ''),
        ('历史记录上限', AppIcons.clipboard, '剪贴板'),
        (AppStrings.clipboardSuggestionEnabled, AppIcons.clipboard, '剪贴板'),
        ('提示超时', AppIcons.clipboard, '剪贴板'),
        (AppStrings.clipboardReturnAfterPaste, AppIcons.clipboard, '剪贴板'),
        (AppStrings.clipboardHideSensitive, AppIcons.clipboard, '密码 隐私'),
        if (c.isMobile) ...[
          (
            AppStrings.voiceInputEnabled,
            AppIcons.microphone,
            '语音 识别 SenseVoice TinyASR 离线模型',
          ),
          (
            AppStrings.voiceEngine,
            AppIcons.microphone,
            '语音 识别 SenseVoice TinyASR',
          ),
          (AppStrings.voicePermission, AppIcons.microphone, '语音 麦克风'),
        ],
      ];
      for (final (label, icon, extra) in toolItems) {
        addSubSetting(
          'settings-tools',
          ToolsPage.title,
          label,
          '输入设置 › ${ToolsPage.title}',
          icon,
          (ctx, c) => openSettingsSub(ctx, c, (_) => ToolsPage(controller: c)),
          extra,
        );
      }
      if (!c.isAndroid ||
          (c.voiceInput?['tinyAsrSupported'] ??
                  c.voiceInput?['senseVoiceSupported']) !=
              false) {
        addSubSetting(
          'tinyasr',
          tinyAsrEngineName,
          AppStrings.voiceRecognitionLanguage,
          '输入设置 › ${ToolsPage.title}',
          AppIcons.language,
          (ctx, c) => () => openTinyAsrPage(ctx, c),
          '语音 语言 TinyASR 简体 繁体',
        );
      }
      for (final (label, extra) in const [
        (AppStrings.algorithmEngine, '输入法 开关'),
        ('减少动画', '动效'),
      ]) {
        addSubSetting(
          'settings-system',
          SystemPage.title,
          label,
          '输入设置 › ${SystemPage.title}',
          AppIcons.deviceMobile,
          (ctx, c) => openSettingsSub(ctx, c, (_) => SystemPage(controller: c)),
          extra,
        );
      }
    }

    // AI settings
    addMainSetting(
      AppPage.ai,
      '云端联想与纠错',
      'AI 智能服务',
      AppIcons.sparkles,
      'AI 联想 纠错',
    );
    addMainSetting(
      AppPage.ai,
      'AI 润色与翻译工作台',
      'AI 智能服务',
      AppIcons.sparkles,
      'AI 润色 润色风格 目标语言 翻译',
    );

    // About / Logs settings
    if (!mobile) {
      addMainSetting(
        AppPage.about,
        '更新频道',
        '关于 KeyTao › 更新',
        AppIcons.infoCircle,
        '正式版 测试版',
      );
      addMainSetting(
        AppPage.about,
        '客户端版本线',
        '关于 KeyTao › 更新',
        AppIcons.infoCircle,
        'Flutter Exact',
      );
    } else {
      for (final (label, extra) in const [
        ('更新频道', '正式版 测试版'),
        ('客户端版本线', 'Flutter Exact'),
      ]) {
        addSubSetting(
          'about',
          AppPage.about.heading,
          label,
          '关于 KeyTao › 更新',
          AppIcons.infoCircle,
          (ctx, c) => () => openAbout(ctx, c),
          extra,
        );
      }
    }
    addSubSetting(
      'logs',
      '日志',
      '记录运行日志',
      '关于 KeyTao › 日志',
      AppIcons.fileDescription,
      (ctx, c) => () => openLogs(ctx, c, source: LogSource.runtime),
      '日志 调试',
    );
  }

  // ---------- 3. 主题 ----------
  if (skinReady) {
    for (final theme in data.themes) {
      final category = themeGroupLabel(theme);
      entries.add(
        SearchEntry(
          id: 'theme:${theme.id}',
          group: SearchGroup.theme,
          icon: AppIcons.palette,
          name: theme.name,
          path: '皮肤与键盘 › $category',
          keywords: [theme.name, theme.id, category],
          open: (context, c) async {
            if (!await closeSubPages(c)) return;
            openSkin(c, SkinTab.theme);
            SearchReveal.of(c).revealTheme(theme.id);
          },
        ),
      );
    }
  }

  // ---------- 4. 方案 ----------
  if (c.startupStatus == null && c.startupError == null) {
    final xmjd = c.schemeFamily == 'xmjd'
        ? c.scheme
        : c.activeSchemeKey == 'xmjd-feiding'
        ? 'xmjd-feiding'
        : 'xmjd';
    String visibleKey(String key) {
      final normalized = key.startsWith('builtin/')
          ? key.substring('builtin/'.length)
          : key;
      return xmjdVariantSchemes.containsKey(normalized) ? xmjd : normalized;
    }

    final addons = addonViews(c);
    final bundledMap = {
      for (final choice in data.bundledSchemes) choice.packageKey: choice,
    };
    final accountKeys = <String>[
      if (c.accountUser != null)
        for (final package in c.cloudPackages)
          if (package['schemeKey'] is String && package['id'] is String)
            package['schemeKey'] as String,
    ];
    final keys = <String>{
      for (final key in schemes.keys) visibleKey(key),
      for (final package in c.installedPackages) visibleKey(package.schemeKey),
      ...addons.keys,
      ...accountKeys.map(visibleKey),
      ...recommendedSchemes.keys,
      ...bundledMap.keys,
    };

    String schemeNameOf(String key) {
      if (key == 'wanxiang') return AppStrings.wanxiang;
      if (c.rimeAddons[key] case final slot?) return slot.title;
      if (c.installedPackageFor(key) == null && bundledMap[key] != null) {
        return bundledMap[key]!.name;
      }
      return c.packageDisplayName(key);
    }

    for (final key in keys) {
      if (c.isSchemeHidden(key)) continue;
      final name = schemeNameOf(key);
      final installed = c.installedPackageFor(key);
      final aliases = [
        if (installed?.displayName case final display? when display.isNotEmpty)
          display,
        if (xmjdVariantSchemes.containsKey(key)) ...['星猫键道', '顶功', '非顶'],
        if (key == 'kagiroi') ...['日语', '日本語', '整句转换'],
        if (key == 'jaroomaji') ...['日语', '日本語', '罗马字', '按词转换'],
        if (key == 'bopomofo') ...['台湾', '地球拼音词库'],
      ];
      entries.add(
        SearchEntry(
          id: 'scheme:$key',
          group: SearchGroup.scheme,
          icon: AppIcons.keyboard,
          name: name,
          path: '输入工作台 › 方案库',
          keywords: [name, key, ...aliases],
          open: (context, c) async {
            if (!await goToPage(c, AppPage.input)) return;
            SearchReveal.of(c).revealScheme(key);
          },
        ),
      );
    }
  }

  // ---------- 5. 主题样式 (from theme_fields.dart, no second list) ----------
  if (skinReady) {
    for (final mobileHalf in const [false, true]) {
      final halfLabel = mobileHalf ? '移动端' : '电脑端';
      for (final category in themeCategories(mobile: mobileHalf)) {
        for (final field in category.fields) {
          // Fields gated by `onlyWith` (e.g. texture color/scale when texture is
          // off) are hidden in the editor by default.
          if (field.onlyWith != null) continue;
          entries.add(
            SearchEntry(
              id: 'theme-field:${mobileHalf ? 'm' : 'p'}:${field.path}',
              group: SearchGroup.themeStyle,
              icon: AppIcons.palette,
              name: field.label,
              path: '皮肤与键盘 › 编辑主题 › $halfLabel › ${category.label}',
              isThemeEditor: true,
              themeFieldMobile: mobileHalf,
              keywords: themeFieldSearchTexts(
                category,
                field,
                mobile: mobileHalf,
              ),
              open: (context, c) async {
                final reveal = SearchReveal.of(c);
                if (!reveal.isThemeEditorOpen) {
                  if (!await leaveOther(context, c)) return;
                  if (!context.mounted) return;
                  reveal.revealThemeField(
                    mobile: mobileHalf,
                    path: field.path,
                  );
                  unawaited(showThemeEditorDialog(context, controller: c));
                } else {
                  reveal.revealThemeField(
                    mobile: mobileHalf,
                    path: field.path,
                  );
                }
              },
            ),
          );
        }
      }
    }
  }

  return entries;
}

/// Filters and orders [all] entries according to [query], device half, and
/// whether search was opened from `皮肤与键盘`.
List<({SearchGroup? group, List<SearchEntry> entries})> filterSearchEntries(
  List<SearchEntry> all,
  String query, {
  required bool isPhone,
  required bool fromSkin,
}) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) {
    final pages = [
      for (final entry in all)
        if (entry.group == SearchGroup.page) entry,
    ];
    return [if (pages.isNotEmpty) (group: null, entries: pages)];
  }

  final order = fromSkin
      ? const [
          SearchGroup.theme,
          SearchGroup.themeStyle,
          SearchGroup.page,
          SearchGroup.setting,
          SearchGroup.scheme,
        ]
      : const [
          SearchGroup.page,
          SearchGroup.setting,
          SearchGroup.theme,
          SearchGroup.scheme,
          SearchGroup.themeStyle,
        ];
  final lower = trimmed.toLowerCase();

  int rankEntry(SearchEntry entry) {
    final exact = entry.name.toLowerCase() == lower ? 0 : 1;
    if (entry.group == SearchGroup.themeStyle) {
      final halfRank = entry.themeFieldMobile == isPhone ? 0 : 2;
      return halfRank + exact;
    }
    return exact;
  }

  final result = <({SearchGroup? group, List<SearchEntry> entries})>[];
  for (final group in order) {
    final hits = [
      for (final entry in all)
        if (entry.group == group && matchesSearch(trimmed, entry.keywords))
          entry,
    ];
    if (hits.isEmpty) continue;
    // Dart's List.sort is a merge sort (stable) on lists.
    hits.sort((a, b) => rankEntry(a).compareTo(rankEntry(b)));
    result.add((group: group, entries: hits));
  }
  return result;
}
