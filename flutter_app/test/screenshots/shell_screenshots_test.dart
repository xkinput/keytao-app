import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/logs_page.dart';

import 'shots.dart';

/// The list that the App reads at its start. Tests do not.
Stream<LicenseEntry> _licences() async* {
  final bytes = (await rootBundle.load('NOTICES.Z')).buffer.asUint8List();
  for (final part in utf8.decode(gzip.decode(bytes)).split('\n${'-' * 80}\n')) {
    final split = part.indexOf('\n\n');
    if (split < 0) continue;
    yield LicenseEntryWithLineBreaks(
      part.substring(0, split).split('\n'),
      part.substring(split + 2),
    );
  }
}

/// The three runtime logs of the prototype.
const _runtime = {
  LogSource.runtime: [
    '08:12:22 [INFO] 输入法已启动',
    '08:12:22 [VERBOSE] 读取设置 keyboard.yaml 3.1 ms',
    '08:12:23 [INFO] 方案 keytao 已加载',
    '08:12:46 [INFO] 部署完成',
    '08:12:46 [VERBOSE] 会话重建 18.4 ms',
    '08:30:05 [INFO] 切换方案 keytao → easy_en',
    '08:30:41 [INFO] 切换方案 easy_en → keytao',
    '08:55:19 [VERBOSE] 候选刷新 2.4 ms',
    '09:12:07 [INFO] 剪贴板历史已整理，保留 50 条',
    '09:40:51 [INFO] 输入法已启动',
    '09:40:52 [INFO] 方案 keytao 已加载',
    '09:41:06 [INFO] 部署完成',
    '09:41:06 [VERBOSE] 会话重建 17.9 ms',
    '09:52:13 [WARN] 下载重试 3 次后停止',
    '09:53:40 [INFO] 部署完成',
    '09:53:41 [INFO] 词典 keytao.extended 已加载，共 186,402 条',
  ],
  LogSource.ime: [
    '08:12:22 [INFO] KeyTao input method ready',
    '08:12:47 [INFO] librime session refreshed after reload stamp change',
    '08:55:19 [VERBOSE] candidate panel shown 6.2 ms',
    '09:40:51 [INFO] KeyTao input method ready',
    '09:41:07 [INFO] librime session refreshed after reload stamp change',
    '09:47:22 [VERBOSE] candidate panel shown 5.8 ms',
    '09:53:41 [INFO] librime session refreshed after reload stamp change',
  ],
  LogSource.app: [
    '08:12:20 [INFO] Settings loaded',
    '08:12:21 [VERBOSE] theme keytao resolved 1.8 ms',
    '08:12:46 [INFO] deploy finished in 7.9 s',
    '09:40:49 [INFO] Settings loaded',
    '09:41:06 [INFO] deploy finished in 8.2 s',
    '09:52:13 [ERROR] download failed: operation timed out',
    '09:53:40 [INFO] deploy finished in 10.6 s',
  ],
};

class _Controller extends ShotController {
  _Controller(super.platform);

  AppUpdateAction? _action;
  AiQuotaNotice? _notice;

  @override
  AppUpdateAction get appUpdateAction => _action ?? super.appUpdateAction;

  @override
  AiQuotaNotice? get aiQuotaNotice => _notice ?? super.aiQuotaNotice;

  @override
  Future<AppUpdateDto?> checkAppUpdateNow() async => appUpdate;

  @override
  Future<bool> refreshLogs() async => true;

  void readLogs({bool verbose = false}) {
    DebugLogFileDto read(LogSource kind) => DebugLogFileDto(
      lines: [
        for (final line in _runtime[kind]!)
          if (verbose || !line.contains('VERBOSE')) '2026-12-27 $line',
      ],
      truncated: verbose,
    );
    runtimeLog = read(LogSource.runtime);
    systemLogs = DebugLogsDto(
      ime: read(LogSource.ime),
      app: read(LogSource.app),
    );
  }

  /// One of the update states that the prototype can show.
  void update(String state) {
    final blocked = state == 'uninstall' || state == 'blocked';
    appUpdate = AppUpdateDto(
      hasUpdate: true,
      latestVersion: '3.1.0',
      currentVersion: '3.0.4',
      releaseUrl: 'https://example.invalid/release',
      installMode: blocked ? 'uninstall_required' : 'restart',
      requiresUninstall: blocked,
      currentRuntime: state == 'uninstall' ? 'exact' : 'flutter',
      runtime: state == 'blocked' ? 'exact' : 'flutter',
    );
    schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: 'keytao',
        installedVersion: '2026.09.26',
        latestVersion: '2026.12.20',
        hasUpdate: true,
      ),
    ];
    _action = switch (state) {
      'opening' || 'openPackage' => AppUpdateAction.openPackage,
      'openLink' => AppUpdateAction.openLink,
      'restart' || 'installing' || 'installError' => AppUpdateAction.restart,
      _ when blocked => AppUpdateAction.uninstallRequired,
      _ => AppUpdateAction.download,
    };
    appUpdateBusy = const {'busy', 'opening', 'installing'}.contains(state);
    if (state == 'busy') {
      appUpdateProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 40,
        message: '正在下载升级包…',
      );
    }
    appUpdateActionError = switch (state) {
      'downloadError' => '下载升级包失败：网络连接超时',
      'installError' => '安装升级包失败：安装包校验不通过',
      _ => null,
    };
  }

  void quota(AiSubscriptionEntryReason reason) {
    signIn();
    final (title, detail, action) = switch (reason) {
      AiSubscriptionEntryReason.trialExhausted => (
        'AI 体验用量已用完',
        '云端联想与纠错已暂停，订阅会员后可继续使用',
        '继续订阅',
      ),
      AiSubscriptionEntryReason.trialExpired => (
        '3 天免费体验已结束',
        '云端联想与纠错已暂停，订阅会员后可继续使用',
        '继续订阅',
      ),
      AiSubscriptionEntryReason.dailyQuotaExceeded => (
        '今日 AI 额度已用完',
        '云端联想与纠错今日已达上限，次日重置或升级额度后继续使用',
        '升级额度',
      ),
      AiSubscriptionEntryReason.monthlyQuotaExceeded => (
        '本月 AI 额度已用完',
        '云端联想与纠错当前周期已达上限，升级或购买额度包后继续使用',
        '升级额度',
      ),
      _ => ('AI 订阅已到期', '云端联想与纠错已暂停，续费或购买额度包后继续使用', '前往订阅'),
    };
    _notice = AiQuotaNotice(
      reason: reason,
      title: title,
      detail: detail,
      actionLabel: action,
    );
  }
}

Future<void> _about(Shots s) async {
  Future<_Controller> open([void Function(_Controller c)? change]) async {
    final c = _Controller(s.platform)..readLogs();
    change?.call(c);
    await s.open(c, page: s.phone ? AppPage.settings : AppPage.about);
    if (s.phone) await s.tap(find.byKey(const ValueKey('settings-about')));
    return c;
  }

  final check = find.byKey(const ValueKey('check-app-update'));
  await open();
  await s.shoot('about-window');
  await s.shootFull('about');
  s.scroll.jumpTo(40);
  await s.settle();
  s.scroll.jumpTo(30);
  await s.shoot('about-scrolled');
  await open((c) => c.checkingAppUpdate = true);
  await s.shootFull('about-checking');
  final c = await open();
  c.showToast('已是最新版本');
  await s.shoot('about-latest');

  for (final state in const [
    'download',
    'downloadError',
    'busy',
    'opening',
    'openPackage',
    'openLink',
    'restart',
    'installing',
    'installError',
    'uninstall',
    'blocked',
  ]) {
    final c = await open();
    c.update(state);
    // The button is off while an update is running: what is open stays open.
    final busy = c.appUpdateBusy;
    c.appUpdateBusy = false;
    await s.settle();
    await s.tap(check);
    c
      ..appUpdateBusy = busy
      ..dismissSchemeUpdate(c.schemeUpdates.single);
    await s.shoot(switch (state) {
      'download' => 'about-update',
      'blocked' => 'about-blocked',
      _ => 'about-update-$state',
    });
  }

  await open();
  await s.tap(find.text('librime').last);
  await s.load();
  await s.shoot('about-licence');
  if (!s.phone) {
    // Opens the question only. Never confirm it here.
    await open();
    await s.tap(find.byKey(const ValueKey('uninstall-keytao')));
    await s.shoot('about-uninstall');
    await s.tap(find.byType(AppCheckbox));
    await s.tap(find.text('继续'));
    await s.shoot('about-wipe');
    await s.tap(find.byType(AppCheckbox));
    await s.shoot('about-wipe-sure');
  }

  await open();
  await s.tap(find.text('全部开源许可'));
  await s.load();
  await s.shoot('licences-window');
  await s.shootFull('licences');
  if (s.size.width < 840) {
    await s.tap(find.text('forui'));
    await s.shoot('licences-package');
  }
}

Future<void> _logs(Shots s) async {
  Future<_Controller> open([
    LogSource source = LogSource.operation,
    void Function(_Controller c)? change,
  ]) async {
    final c = _Controller(s.platform)..readLogs();
    change?.call(c);
    await s.open(c, page: s.phone ? AppPage.settings : AppPage.about);
    openLogs(
      s.tester.element(find.byType(PageScaffold).first),
      c,
      source: source,
    );
    await s.settle();
    return c;
  }

  await open();
  await s.shoot('logs-window');
  await s.shootFull('logs');
  await open(LogSource.runtime);
  await s.shootFull('logs-runtime');
  await open(LogSource.ime);
  await s.shootFull('logs-ime');
  await open(LogSource.app);
  await s.shootFull('logs-app');
  await open(
    LogSource.runtime,
    (c) => c
      ..readLogs(verbose: true)
      ..logSettings = RuntimeLogSettingsDto(
        enabled: true,
        level: RuntimeLogLevelDto.verbose,
        logDir: c.logSettings!.logDir,
        files: c.logSettings!.files,
        fileCount: 3,
        totalBytes: c.logSettings!.totalBytes,
      ),
  );
  await s.shootFull('logs-verbose');
  await open(LogSource.ime, (c) => c.logsLoading = true);
  await s.shootFull('logs-loading');
  await open(
    LogSource.operation,
    (c) => c.logSettings = RuntimeLogSettingsDto(
      enabled: false,
      level: RuntimeLogLevelDto.info,
      logDir: c.logSettings!.logDir,
      files: c.logSettings!.files,
      fileCount: 3,
      totalBytes: c.logSettings!.totalBytes,
    ),
  );
  await s.shootFull('logs-off');
  await open(LogSource.runtime);
  await s.tap(find.byIcon(AppIcons.trash));
  await s.shoot('logs-clear');
  await open();
  await s.tap(find.byIcon(AppIcons.trash));
  await s.shoot('logs-clear-ops');
  await open(LogSource.operation, (c) {
    c.operationLogs.clear();
    c.logSettings = RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: c.logSettings!.logDir,
      files: const [],
      fileCount: 0,
      totalBytes: BigInt.zero,
    );
  });
  await s.shootFull('logs-empty');
}

Future<void> _frame(Shots s) async {
  Future<_Controller> open({
    AppPage page = AppPage.settings,
    void Function(_Controller c)? change,
  }) async {
    final c = _Controller(s.platform);
    change?.call(c);
    await s.open(c, page: page);
    return c;
  }

  for (final page in AppPage.values) {
    if (page == AppPage.scheme || page == AppPage.about && s.phone) continue;
    await open(page: page);
    await s.shoot('shell-${page == AppPage.input ? 'input' : page.id}');
  }
  await open(change: (c) => c.signIn());
  await s.shoot('shell-signed-in');
  await open();
  s.scroll.jumpTo(48);
  await s.shoot('shell-scrolled');
  for (final reason in AiSubscriptionEntryReason.values) {
    if (reason == AiSubscriptionEntryReason.general) continue;
    await open(change: (c) => c.quota(reason));
    await s.shoot('shell-quota-${reason.name}');
  }
  for (final state in const [
    'download',
    'downloadError',
    'busy',
    'openPackage',
    'opening',
    'openLink',
    'restart',
    'installing',
    'installError',
    'uninstall',
  ]) {
    await open(change: (c) => c.update(state));
    await s.shoot('shell-update-$state');
  }
  await open(
    change: (c) => c
      ..update('download')
      ..busy = true
      ..installingSchemeKey = 'keytao'
      ..installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 40,
        message: '更新中…',
      ),
  );
  await s.shoot('shell-scheme-busy');
}

void main() {
  setUpAll(() => LicenseRegistry.addLicense(_licences));
  group('about', () => shots(_about));
  group('logs', () => shots(_logs));
  group('frame', () => shots(_frame));
}
