import 'dart:ui' show Locale;

// Keep dynamic copy here so both platform layouts share the same wording.
abstract final class AppStrings {
  static const title = 'KeyTao 键道';
  static const tagline = '键道，基于 librime 的跨平台原生输入法';
  static const migratingPackageDirs = '正在迁移方案目录…';
  static const retryPackageMigration = '迁移失败，重试';
  static const appUpdate = 'KeyTao 有新版本可用';
  static const allowAppUpdatePackage = '请允许安装来自此来源的应用，然后再打开升级包';
  static const input = '输入';
  static const scheme = '方案';
  static const skin = '皮肤';
  static const library = '词库与设置';
  static const selectSchemas = '选择方案';
  static const about = '关于';
  static const localSchemeTitle = '本地方案';
  static const addonTitle = '附加功能';
  static const schemesSectionTitle = '方案';
  static const modelsTitle = '模型';
  static const imeSettings = '输入法设置';
  static const username = '用户名';
  static const password = '密码';
  static const login = '登录';
  static const loggingIn = '登录中…';
  static const macosIme = 'macOS 系统输入法';
  static const windowsIme = 'Windows 系统输入法';
  static const linuxIme = 'Linux 系统输入法';
  static const windowsChecking = '正在检测 KeyTao Windows IME 状态';
  static const registering = '正在注册';
  static const repairing = '正在修复';
  static const checkingRegistration = '正在检测';
  static const repairFailed = '修复失败';
  static const registrationFailed = '未就绪';
  static const registered = '已注册';
  static const partiallyRegistered = '部分注册';
  static const runtimeMissing = '运行时缺失';
  static const notRegistered = '未注册';
  static const runtime = '运行时';
  static const registeredPath = '已注册';
  static const profile = 'Profile';
  static const running = '运行中';
  static const notRunning = '未启动';
  static const command = '命令';
  static const kdeSession = 'KDE 会话';
  static const nonKdeSession = '非 KDE 会话';
  static const iosOnboarding = '启用 KeyTao 键盘';
  static const fullAccess = '允许完全访问';
  static const deployScheme = '部署方案';
  static const iosAddKeyboard = '进入 设置 > 通用 > 键盘 > 键盘 > 添加新键盘。';
  static const iosChooseKeyboard = '在第三方键盘中选择 KeyTao 输入法。';
  static const iosEnableFullAccess = '请为 KeyTao 开启“允许完全访问”。';
  static const iosInstallDeploy = '回到 KeyTao 主 App，安装方案并执行部署。';
  static const iosGlobe = '打开任意普通文本框，长按地球键并选择 KeyTao 输入法。';
  static const iosFullAccessDescription = '允许完全访问后，键盘才能使用主 App 中的方案和主题。';
  static const iosKeyboardStatusRefresh = '打开一次 KeyTao 键盘即可刷新状态。';
  static const iosKeyboardReady = '已启用 · 已允许完全访问';
  static const mobileKeyboard = '移动端键盘';
  static const openDirectory = '打开目录';
  static const wanxiang = '万象拼音';
  static const wanxiangUpdateTitle = '更新万象拼音';
  static const wanxiangUpdateMessage = '更新后方案将切换到上游完整版，旧版学习记录不会保留。';
  static const wanxiangGrammar = '语法模型';
  static const grammarModelMenu = '语法模型';
  static const grammarModelOff = '关闭';
  static const wanxiangModelTitle = '万象语法模型（简体）';
  static const enableWanxiangGrammar = '启用万象模型';
  static const wanxiangGrammarNeedDownload = '请先在「附加功能 → 模型」中下载万象语法模型';
  static const wanxiangGrammarUnavailable = '语法模型不可用';
  static const rimeIce = '雾凇拼音';
  static const rimeMint = '薄荷拼音';
  static const rimeFrost = '白霜拼音';
  static const rimeSnow = '冰雪键道';
  static const rimeLssp = '李氏三拼';
  static const wanxiangVariant = '万象拼音版本';
  static const wanxiangVariants = {
    'base': '基础版',
    'pure': '纯净',
    'lite': '精简',
    'flypy': '小鹤',
    'hanxin': '汉心',
    'moqi': '墨奇',
    'shouyou': '首右',
    'shyplus': '首右+',
    'tiger': '虎码',
    'wubi': '五笔',
    'wx': '万象',
    'zrm': '自然码',
  };
  static const checking = '检测中';
  static const notInstalled = '未安装';
  static const install = '安装';
  static const download = '下载';
  static const replace = '替换';
  static const installScheme = download;
  static const updateScheme = '更新方案';
  static const update = '更新';
  static const deployed = '已部署';
  static const unknownVersion = '未知版本';
  static const redeploy = '重新部署';
  static const algorithmEngine = '算法引擎';
  static const algorithmEngineHint = '关闭后暂停组字与候选，重新开启即可恢复。';
  static const macosAlgorithmEngineHint = '关闭后退出 KeyTao 输入法，开启后可在系统菜单重新选择。';
  static const enablingAlgorithmEngine = '正在开启算法引擎…';
  static const disablingAlgorithmEngine = '正在关闭算法引擎…';
  static const uninstall = '卸载';
  static const checkingPermission = '检测权限…';
  static const installing = '安装中…';
  static const deploying = '部署中…';
  static const packageDeploying = '部署中';
  static const packageDeployQueued = '等待部署';
  static const deploy = '部署';
  static const deployingLibrime = '正在部署 librime…';
  static const deployingLibjd = '正在重新部署 ime-jd 词库…';
  static const deployCurrent = '部署当前方案';
  static const installFirst = '请先安装方案';
  static const installEnglishTooltip = '下载 Easy English';
  static const installWanxiangTooltip = '下载万象拼音';
  static const installRimeIceTooltip = '下载雾凇拼音';
  static const installRimeMintTooltip = '下载薄荷拼音';
  static const installRimeFrostTooltip = '下载白霜拼音';
  static const installRimeLsspTooltip = '下载李氏三拼';
  static const noSchemeForDeploy = '未安装方案，请先安装';
  static const componentMissing = '系统组件缺失';
  static const schemeMissing = '未安装方案';
  static const pendingDeploy = '待部署';
  static const usable = '可使用';
  static const systemLocation = '系统位置';
  static const directory = '目录';
  static const selection = '选择';
  static const checkLocal = '检查本地';
  static const checkUpdate = '检查新版本';
  static const changelog = '更新内容';
  static const releaseFailure = '获取版本信息失败：';
  static const localNotInstalled = '未安装，请先安装方案';
  static const dictManager = '词库管理器';
  static const testInput = '测试输入';
  static const operationLogs = '操作日志';
  static const clearOperationLogs = '清空日志';
  static const noLogs = '暂无日志';
  static const close = '关闭';
  static const cancel = '取消';
  static const apply = '应用';
  static const refresh = '刷新';
  static const embedded = '嵌入模式';
  static const on = '开启';
  static const off = '关闭';
  static const englishMode = '英文模式';
  static const englishSwitchKey = '切换中英键';
  static const switcherHotkey = '方案选单快捷键';
  static const englishSchema = '英文方案';
  static const englishAscii = 'ASCII 模式';
  static const englishHint = '请在方案库下载 Easy English，即可在 Rime 各方案中切换英文。';
  static const auto = '自动';
  static const light = '白天';
  static const dark = '夜间';
  static const candidateFontSize = '候选字号';
  static const candidatePanelMaxWidth = '候选条最大宽度';
  static const voiceInput = '语音输入';
  static const voiceInputEnabled = '启用长按空格语音输入';
  static const voiceInputEnabledHint = '关闭后空格键不再显示话筒图标，也不会在长按空格时启动语音输入。';
  static const voiceEngine = '当前语音引擎';
  static const voicePermission = '录音权限';
  static const voicePermissionGranted = '已开启';
  static const voicePermissionMissing = '未开启';
  static const voicePermissionDeniedHint = '录音权限已被永久拒绝，点击下方按钮前往系统应用权限页开启麦克风权限。';
  static const voiceEngineNotInstalled = '未检测到系统语音输入引擎，请先安装语音识别服务（如系统语音服务、Google 语音服务或离线语音引擎）。';
  static const voiceEngineNotSelected = '请选择键道语音输入使用的识别引擎。';
  static const voiceEngineSelectionInvalid = '之前选择的语音引擎已不可用，请重新选择。';
  static const voiceEngineSystemDefault = '系统默认';
  static const voiceRequestPermission = '开启录音权限';
  static const voiceOpenPermissionSettings = '前往开启录音权限';
  static const voiceChooseEngine = '选择语音引擎';
  static const voiceFollowSystem = '跟随系统';
  static const voiceChooseModel = '语音引擎设置';
  static const voiceModelSettingsUnavailable = '当前没有可打开的语音引擎设置页。';
  static const voiceIosHint = 'iOS 第三方输入法暂不支持直接调用系统听写，请点击系统键盘底部的听写按钮使用语音输入。';
  static const accentColor = '主题色';
  static const chooseAccentColor = '选择主题色';
  static const theme = '主题';
  static const openTheme = '打开主题配置';
  static const ibusThemeUnsupported = 'IBus 主题不支持修改';
  static const ibusUnsupported = '不支持 IBus';
  static const gestures = '手势与时序';
  static const layout = '布局';
  static const longPressDelay = '长按延迟';
  static const keyboardHeight = '键盘高度';
  static const deleteSpeed = '删除速度';
  static const slow = '慢';
  static const standard = '标准';
  static const fast = '快';
  static const backspaceGesture = '退格滑动模式';
  static const selectThenDelete = '选中后删除';
  static const immediateDelete = '即时删除';
  static const flickKeys = '下拉输入角标符号';
  static const flickKeysHint = '与常驻数字行功能部分重叠';
  static const doubleSpacePeriod = '双击空格输入句号';
  static const symbolAutoReturn = '输入符号后返回字母';
  static const phrases = '常用短语';
  static const clipboard = '剪贴板';
  static const clipboardHistoryEnabled = '记录剪贴板历史';
  static const clipboardHistoryLimit = '剪贴板历史记录上限';
  static const clipboardSuggestionEnabled = '显示剪贴板提示';
  static const clipboardSuggestionTimeoutSec = '剪贴板提示超时';
  static const clipboardReturnAfterPaste = '粘贴后返回';
  static const clipboardHideSensitive = '隐藏敏感信息（如密码）';
  static const doubleSpaceHint = '1100ms 内连按两次';
  static const swipeThreshold = '滑动判定阈值';
  static const floatingPortrait = '竖屏悬浮键盘';
  static const keyboardFlushBottom = '键盘贴底显示';
  static const keyboardFlushBottomHint = '收起键盘下方的系统底部留白，适合已隐藏导航条或辅助栏时使用。';
  static const floatingLandscape = '横屏悬浮键盘';
  static const oneHandedPortrait = '竖屏单手键盘';
  static const splitLandscape = '横屏分离键盘';
  static const scale = '缩放';
  static const enterKey = '回车键';
  static const smartEnter = '智能判断';
  static const newline = '始终换行';
  static const config = '配置';
  static const resetMobileKeyboard = '恢复移动端键盘默认设置';
  static const storagePermission = '需要文件访问权限';
  static const openStoragePermission = '开启文件访问权限';
  static const androidOnboarding = '启用 Android 输入法';
  static const ready = '已就绪';
  static const needsSetup = '待配置';
  static const enableKeytao = '启用 KeyTao';
  static const enableDescription = '系统设置中打开 KeyTao 输入法开关。';
  static const selectKeytao = '切换到 KeyTao';
  static const selectDescription = '从系统输入法选择器中选中 KeyTao。';
  static const grantStorage = '授予文件访问权限';
  static const installDescription = '将所选键道方案写入用户目录，安装完成后还需要手动部署。';
  static const deployDescription = '编译并启用已安装的方案，完成后输入法才可使用。';
  static const openSystemSettings = '打开系统设置';
  static const chooseKeytao = '选择 KeyTao';
  static const authorizeStorage = '授权文件访问';
  static const recheck = '重新检测';
  static const runtimeLogs = '运行日志';
  static const structuredRuntimeLogs = '结构化运行日志';
  static const imeLogs = 'keytao-ime (系统服务进程)';
  static const appLogs = 'keytao-app (当前界面进程)';
  static const logsEnabled = '已开启';
  static const logsDisabled = '已关闭';
  static const readingLogSettings = '读取设置中';
  static const logLevel = '级别';
  static const readLogSettingsFailure = '读取日志设置失败';
  static const readRuntimeLogFailure = '读取运行日志失败';
  static const readSystemLogsFailure = '读取系统日志失败';
  static const updateLogSettingsFailure = '更新日志设置失败';
  static const shareFailure = '分享失败';
  static const openLogDirectoryFailure = '打开日志目录失败';
  static const clearLogsFailure = '清空运行日志失败';
  static const copyPathFailure = '复制路径失败';
  static const logsCleared = '已清空运行日志';
  static const logPathCopied = '已复制日志目录路径';
  static const share = '分享';
  static const openLogDirectory = '打开日志目录';
  static const copyPath = '复制路径';
  static const clear = '清空';
  static const keytaoVersion = 'KeyTao IM 版本';
  static const librimeVersion = 'librime 版本';
  static const openccVersion = 'OpenCC 版本';
  static const platform = '平台';
  static const easyEnglishRemoved = '[ADDON] Easy English 已卸载';
  static const wanxiangInstalled = '[ADDON] 万象拼音已安装并部署';
  static const wanxiangRemoved = '[ADDON] 万象拼音已卸载';
  static const wanxiangGrammarInstalled = '[ADDON] 语法模型已安装并部署';
  static const wanxiangGrammarRemoved = '[ADDON] 语法模型已删除并部署';
  static const rimeIceInstalled = '[ADDON] 雾凇拼音已安装并部署';
  static const rimeIceRemoved = '[ADDON] 雾凇拼音已卸载';
  static const rimeMintInstalled = '[ADDON] 薄荷拼音已安装并部署';
  static const rimeMintRemoved = '[ADDON] 薄荷拼音已卸载';
  static const rimeFrostInstalled = '[ADDON] 白霜拼音已安装并部署';
  static const rimeFrostRemoved = '[ADDON] 白霜拼音已卸载';
  static const rimeLsspInstalled = '[ADDON] 李氏三拼已安装并部署';
  static const rimeLsspRemoved = '[ADDON] 李氏三拼已卸载';

  // Existing Flutter fallbacks retained for callers of the original controller.
  static const systemFailure = '系统操作失败';
  static const installDone = '安装完成';
  static const installFailed = '安装失败';
  static const downloadCancelled = '下载已取消';
  static const deployIncomplete = '部署未完成';
  static const deployDone = '部署完成';
  static const deployFailed = '部署失败';
  static const deployCheckFailed = '部署后检查未通过，请查看操作日志';
  static const finishSetupFirst = '请先完成输入法设置';
  static const englishNotReady = '英文方案未就绪';
  static const schemaSwitchUnavailable = '方案开关暂不可用，请重试';

  static String easyEnglishInstalled(String version) =>
      '[ADDON] Easy English 已安装并部署 v$version';
  static String windowsSearchFailure(String error) =>
      '系统搜索框方案准备失败，可在方案页重新安装主方案重试：$error';
  static String localCheckFailure(String error) => '检查本地方案失败：$error';
  static String windowsPackage(bool packaged) =>
      '安装包 ${packaged ? '完整' : '缺少 IME 运行时'}';
  static String windowsRegistration(String label) => '注册 $label';
  static String windowsDll(bool matched) => 'DLL ${matched ? '匹配' : '未匹配'}';
  static String windowsProfile(bool enabled) =>
      'Profile ${enabled ? '已启用' : '不可用'}';
  static String kdeConfiguration(bool configured) =>
      'KDE ${configured ? '已配置' : '未配置'}';
  static String managedPid(int pid) => 'pid $pid';
  static String kdeProcesses(int count) => 'KWIN_WAYLAND $count';
  static String fallbackProcesses(int count) => 'XIM+IBUS $count';

  static String currentVersion(String version) => '当前 v$version';
  static String checkAppUpdate(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '检查更新' : 'Check for updates';
  static String appUpdateChannelSaveFailure(Locale locale, String error) =>
      locale.languageCode.startsWith('zh')
      ? '保存更新频道失败：$error'
      : 'Could not save the update channel: $error';
  static String appUpToDate(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '已是最新版本' : 'Already up to date';
  static String rimeSync(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '同步' : 'Sync';
  static String syncSettings(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '同步设置' : 'Sync settings';
  static String syncInstallationId(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '同步文件夹名称' : 'Sync folder name';
  static String syncDirectory(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '同步路径' : 'Sync path';
  static String syncSave(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '保存' : 'Save';
  static String syncChoose(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '选择' : 'Choose';
  static String syncReset(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '重置' : 'Reset';
  static String syncDefault(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '默认' : 'Default';
  static String syncOpen(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '打开' : 'Open';
  static String syncFolderUnavailable(Locale locale, String path) =>
      locale.languageCode.startsWith('zh')
      ? '同步文件夹不可用：$path'
      : 'Sync folder unavailable: $path';
  static String syncNow(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '立即同步' : 'Sync now';
  static String syncing(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '同步中' : 'Syncing';
  static String syncLastAt(Locale locale, DateTime time) =>
      '${locale.languageCode.startsWith('zh') ? '上次同步' : 'Last sync'} '
      '${time.toString().substring(0, 16)}';
  static String appUpdateFailure(Locale locale, String message) =>
      locale.languageCode.startsWith('zh')
      ? '检查更新失败：$message'
      : 'Update check failed: $message';
  static String downloadAppUpdate(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '前往下载' : 'Download';
  static String downloadAppUpdatePackage(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '下载升级包' : 'Download update';
  static String redownloadAppUpdatePackage(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '重新下载升级包' : 'Download again';
  static String openAppUpdatePackage(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '打开升级包' : 'Open installer';
  static String restartForAppUpdate(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '安装并重启' : 'Install and restart';
  static String appUpdateUninstallRequiredTitle(Locale locale) =>
      locale.languageCode.startsWith('zh')
      ? '请先卸载当前版本后再安装'
      : 'Uninstall current version first';
  static String appUpdateUninstallRequiredBody(
    Locale locale, {
    required String currentRuntime,
    required String targetRuntime,
    required String currentVersion,
    required String latestVersion,
  }) {
    final curTrack = currentRuntime == 'exact' ? 'Exact' : 'Flutter';
    final tgtTrack = targetRuntime == 'exact' ? 'Exact' : 'Flutter';
    return locale.languageCode.startsWith('zh')
        ? '当前运行 $curTrack v$currentVersion，目标为 $tgtTrack v$latestVersion。跨版本或跨客户端架构切换不支持一键安装，请先卸载当前已安装版本后再手动下载安装新版本（本机方案与词库数据不会丢失）。'
        : 'Current: $curTrack v$currentVersion → Target: $tgtTrack v$latestVersion. Cross-version or cross-edition switches cannot use one-click install. Please uninstall the existing version first, then install the new release manually (local schemes and dictionaries are preserved).';
  }
  static String openReleaseForManualInstall(Locale locale) =>
      locale.languageCode.startsWith('zh')
      ? '前往发布页手动下载'
      : 'Open release page';
  static String appUpdateDownloading(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '正在下载升级包…' : 'Downloading update…';
  static String appUpdateInstalling(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '正在安装升级包…' : 'Installing update…';
  static String appUpdateOpening(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '正在打开…' : 'Opening…';
  static String copyAppUpdateError(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '复制错误详情' : 'Copy error details';
  static String appUpdateErrorCopied(Locale locale) =>
      locale.languageCode.startsWith('zh') ? '已复制错误详情' : 'Error details copied';
  static const appUpdateReopenManually = '更新已安装，请重新打开 KeyTao';
  static String changelogTitle(String release) => '$release 更新内容';
  static String operationLogCount(int count) => '日志 ($count)';
  static String useColor(String hex) => '使用颜色 $hex';
  static String toggle(String label) => '切换$label';
  static String floatingScale(String label) => '$label缩放';
  static String permissionDescription(String? path) =>
      path == null || path.isEmpty
      ? '授权后 KeyTao 才能写入用户目录并让输入法读取方案。'
      : '授权后 KeyTao 才能写入 $path 并让输入法读取方案。';
  static String recentLines(int count) => '仅显示最近 $count 行';
  static String logStats(int count, String size) => '$count 个文件 · 共 $size';
  static String failure(String prefix, String error) => '$prefix：$error';
  static String savedLog(String path) => path.startsWith('Download/')
      ? '已保存到 下载/${path.substring('Download/'.length)}'
      : '下载目录保存失败，日志暂存于应用缓存：$path';
  static String localStatus({
    required bool installed,
    required bool deployed,
    String? version,
    String? label,
  }) {
    if (!installed) return localNotInstalled;
    final suffix =
        '${version == null || version.isEmpty ? '' : ' $version'}'
        '${label == null ? '' : ' · $label'}';
    return deployed ? '已安装并部署$suffix' : '方案已安装$suffix，请手动部署后使用';
  }
}
