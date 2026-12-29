import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/licences.dart';
import 'package:keytao/src/ui/features/about/logs_page.dart';
import 'package:keytao/src/ui/features/search/app_search.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';

import 'shots.dart';

/// The licences of the prototype: shorter texts, fewer packages.
String _bsd(String who) =>
    '''
Copyright (c) $who. All rights reserved.

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

  * Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.

  * Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

  * Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES ARE DISCLAIMED.''';
String _mit(String who) =>
    '''
MIT License

Copyright (c) $who

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED.''';
String _apache(String who) =>
    '''
Copyright $who

Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the License. You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.''';

const _rime = 'RIME Developers';
final _librime = <LicencePart>[
  (heading: null, text: _bsd('2014, $_rime')),
  (
    heading: 'chinese-ime-lm · Apache-2.0',
    text: _apache('chinese-ime-lm contributors'),
  ),
  (
    heading: 'librime-lua · BSD-3-Clause',
    text: _bsd('2021, librime-lua Developers'),
  ),
  (heading: 'Lua · MIT', text: _mit('1994-2024 Lua.org, PUC-Rio')),
  (heading: 'librime-octagram · BSD-3-Clause', text: _bsd('2014, $_rime')),
  (heading: 'librime-predict · BSD-3-Clause', text: _bsd('2023, $_rime')),
  (heading: 'leveldb · BSD-3-Clause', text: _bsd('2011 The LevelDB Authors')),
];

class _Licence extends LicenseEntry {
  _Licence(String package, this.text) : packages = [package];
  @override
  final List<String> packages;
  final String text;

  @override
  Iterable<LicenseParagraph> get paragraphs => [
    for (final part in text.split('\n\n'))
      LicenseParagraph(
        part.trimLeft(),
        (part.length - part.trimLeft().length) ~/ 2,
      ),
  ];
}

Stream<LicenseEntry> _licences() {
  final dart = _bsd('2013, the Dart project authors');
  final flutter = _bsd('2013 The Flutter Authors');
  return Stream.fromIterable([
    for (final name in const [
      'async',
      'characters',
      'collection',
      'crypto',
      'ffi',
      'http',
      'intl',
      'logging',
      'meta',
      'path',
      'string_scanner',
      'typed_data',
      'web',
    ])
      _Licence(name, dart),
    for (final name in const ['file_selector', 'flutter', 'sky_engine'])
      _Licence(name, flutter),
    _Licence('clock', _apache('2018 Google LLC')),
    _Licence('flutter_rust_bridge', _mit('2021 fzyzcjy')),
    _Licence('forui', _mit('2024 Forus Labs')),
    _Licence('material_color_utilities', _apache('2021 Google LLC')),
    _Licence('petitparser', _mit('2006-2025 Lukas Renggli')),
    _Licence('sugar', _mit('2022 Forus Labs')),
    _Licence('toml', _mit('2015 Jan Boon')),
    _Licence('vector_math', _bsd('2015, Google Inc.')),
    _Licence('yaml', _mit('2006 Kirill Simonov')),
  ]);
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

/// Real release notes fixture (from 4.0.0-alpha.3) for update notice and dialog states.
const _updateNotes = '''
这是 4.0 的第三个测试版，主要更新主题、手机键盘和语音输入。日常使用请继续用 3.0.4。

**语音输入**
- 新增 SenseVoice 离线识别：在 App 里下载模型（约 254 MB）后，不联网也能用。也可以继续用系统自带的识别。
- 边说边出字，停顿约两秒自动结束。
- 安卓：在键盘上直接使用。
- Windows、macOS、Linux：默认按 Ctrl+Alt+R（Mac 是 ⌃⌥R）开始，再按一次结束；屏幕上会出现一个小条显示状态和文字，用完自动消失。快捷键可以修改或关闭。
- iPhone：长按空格会打开 KeyTao 开始录音，点左上角返回后继续说，文字直接出现在输入框里；之后 5 分钟内再说不用跳转。需要允许键盘「完全访问」。
- 说到一半锁屏或收起键盘，已经显示的文字会留在输入框里（手机）。

**主题**
- 内置主题重新设计，共 13 个，分为「纯色」和「定制」两类。
- 默认主题跟随平台：Windows 11、macOS、GNOME（Linux）、液态玻璃（iPhone）、Material You（安卓，手机不提供配色时用流光）。
- 快速设置（颜色、圆角、字号等）按主题分别保存，切换主题互不影响。
- 主题卡片同时显示候选框和键盘，以及日间和夜间效果；在线市场也一样。
- 字重移到「字体」下面，Windows 也支持。

**手机键盘**
- 各行高度和间距统一，工具栏和字母键之间不再有多余的空隙。
- 键盘编辑可以调整行距、列距和单个键两侧的留白。
- 表情和符号页重新设计，版面一致，共用一个搜索，中文、英文都能搜。
- 中英切换键改用图标，只显示当前状态；全选、复制、剪切、粘贴等图标统一。
- 方案开关里的多选项会显示选项名称。

**同步**
- 改进设置同步：切换账号、保存失败或正在应用云端配置时，不会再丢掉刚改的设置。
- 只有别的设备真的改了设置，才会询问是否应用；选了「暂不应用」就不会再为同一处改动询问。

**安装说明**
- 从 3.x 检查更新时，旧版本仍可能提示“先卸载”。请在下面下载安装包，直接覆盖安装；升级前建议先同步或备份自己的词。
- Linux 安装包需要 Debian 13、Ubuntu 24.04 或更新的系统。
''';

class _Controller extends ShotController {
  _Controller(super.platform) {
    candidatePageSize = 6;
  }

  AppUpdateAction? _action;

  @override
  AppUpdateAction get appUpdateAction => _action ?? super.appUpdateAction;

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
    appUpdate = const AppUpdateDto(
      hasUpdate: true,
      latestVersion: '4.0.0-alpha.3',
      currentVersion: '3.0.4',
      releaseUrl: 'https://example.invalid/release',
      installMode: 'restart',
      notes: _updateNotes,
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
    int left(AiSubscriptionEntryReason empty) => reason == empty ? 0 : 60;
    final daily = left(AiSubscriptionEntryReason.dailyQuotaExceeded);
    final monthly = switch (reason) {
      AiSubscriptionEntryReason.trialExhausted ||
      AiSubscriptionEntryReason.monthlyQuotaExceeded => 0,
      _ => 900,
    };
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': switch (reason) {
          AiSubscriptionEntryReason.trialExhausted => 'TRIAL',
          AiSubscriptionEntryReason.trialExpired ||
          AiSubscriptionEntryReason.subscriptionRequired => 'EXPIRED',
          _ => 'ACTIVE',
        },
        'trialExpired': reason == AiSubscriptionEntryReason.trialExpired,
        'usage': {
          'remaining': {
            'dailyPredict': daily,
            'dailyTransform': daily,
            'monthlyPredict': monthly,
            'monthlyTransform': monthly,
          },
          'limits': {
            'dailyPredict': 60,
            'dailyTransform': 60,
            'monthlyPredict': 900,
            'monthlyTransform': 900,
          },
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
    assert(aiQuotaNotice?.reason == reason);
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
  await open((c) => c.update('download'));
  await s.shootFull('about-pending');
  await open();
  showToast(s.tester.element(find.byType(PageScaffold).first), '已是最新版本');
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
    await s.shoot(state == 'download' ? 'about-update' : 'about-update-$state');
  }

  await open();
  showLicence(
    s.tester.element(find.byType(PageScaffold).first),
    'librime',
    SynchronousFuture(_librime),
  );
  await s.settle();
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
  if (s.size.width >= 840) await s.tap(find.text('flutter'));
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
  ]) {
    await open(change: (c) => c.update(state));
    await s.shoot('shell-update-$state');
  }
  await open(
    change: (c) => c
      ..update('download')
      ..busy = true
      ..operation = OperationKind.install
      ..installingSchemeKey = 'keytao'
      ..installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 40,
        message: '更新中…',
      ),
  );
  await s.shoot('shell-scheme-busy');

  // App search dialog (desktop) and full page (phone).
  if (s.phone || s.size.width >= 1200) {
    final c = await open(page: AppPage.input);
    final data = await loadSearchCatalogData(c);
    Future<void> shootSearch(String name, String query) async {
      final ctx = s.tester.element(find.byType(PageScaffold).first);
      unawaited(showAppSearch(ctx, c, initialQuery: query, catalogData: data));
      await s.settle();
      await s.shoot(name);
      Navigator.of(ctx).pop();
      await s.settle();
    }

    await shootSearch('shell-search-empty', '');
    if (s.phone) {
      await shootSearch('shell-search-radius', '圆角');
    } else {
      await shootSearch('shell-search-shadow', '阴影');
      await shootSearch('shell-search-qinghua', '青花');
      await shootSearch('shell-search-wusong', '雾凇');
    }
  }
}

void main() {
  setUpAll(() => LicenseRegistry.addLicense(_licences));
  group('about', () => shots(_about));
  group('logs', () => shots(_logs));
  group('frame', () => shots(_frame));
}
