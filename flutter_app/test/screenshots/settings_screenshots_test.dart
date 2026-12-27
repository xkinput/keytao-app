import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';

import 'shots.dart';

const _pages = {
  'input': '输入与候选',
  'gesture': '手势与删除',
  'display': '键盘尺寸与布局',
  'tools': '工具栏、剪贴板与语音',
  'system': '系统与应用',
};

const _voice = <String, dynamic>{
  'enabled': true,
  'ready': false,
  'engineInstalled': true,
  'engineSelected': false,
  'permissionGranted': false,
  'preferredEngineComponent': 'com.example.speech/.RecognitionService',
  'engines': [
    {'label': '离线识别', 'component': 'com.example.speech/.RecognitionService'},
  ],
};

/// Keeps what the page saves.
class _Phone extends ShotController {
  _Phone(super.platform) {
    candidatePageSize = 6;
    iosKeyboardEnabled = true;
    iosKeyboardFullAccess = true;
    if (isAndroid) voiceInput = {..._voice};
  }

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) async {
    androidSettings = patchAndroidSettings(androidSettings!, patch);
    notifyListeners();
    return true;
  }
}

void main() => shots((s) async {
  final page = AppPage.settings;
  if (s.phone) return _phone(s);

  Future<void> shoot(
    BridgePlatform platform,
    String name, [
    void Function(ShotController c)? change,
  ]) async {
    final c = ShotController(platform);
    change?.call(c);
    await s.open(c, page: page);
    await s.shootFull(name);
  }

  await shoot(BridgePlatform.macOs, 'settings');
  await shoot(BridgePlatform.windows, 'settings-windows');
  await shoot(BridgePlatform.linux, 'settings-linux');
  await shoot(BridgePlatform.macOs, 'settings-macos-missing', (c) {
    c
      ..macosIme = const MacosImeStatusDto(installed: false, message: '')
      ..macosImeError = '未找到 KeyTao.app，请重新安装';
  });
  await shoot(BridgePlatform.windows, 'settings-windows-failed', (c) {
    c
      ..windowsIme = _windowsFailed
      ..windowsImeError = '注册 KeyTao TSF 失败：拒绝访问 (0x80070005)';
  });
  await shoot(BridgePlatform.windows, 'settings-windows-checking', (c) {
    c.windowsIme = null;
  });
  await shoot(BridgePlatform.linux, 'settings-linux-stopped', (c) {
    c
      ..linuxIme = null
      ..linuxImeError = 'keytao-ime 未在运行';
  });
  await shoot(BridgePlatform.macOs, 'settings-busy', (c) => c.busy = true);

  final c = ShotController(BridgePlatform.macOs)
    ..desktopSchemaEnglishSwitchKeys = const ['Shift_L']
    ..desktopSchemaSwitcherHotkeys = const ['Control+grave'];
  await s.open(c, page: page);
  await s.tap(find.bySemanticsLabel('切换中英键：跟随方案'));
  await s.shoot('settings-keys');
  await s.tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await s.settle();
  await s.tap(find.byKey(const ValueKey('english-switch-key-record-button')));
  await s.shoot('settings-recorder-empty');
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await s.tester.sendKeyEvent(LogicalKeyboardKey.space);
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await s.shoot('settings-recorder');
  await s.tap(find.text('取消'));
  await s.tap(find.byKey(const ValueKey('switcher-hotkey-record-button')));
  await s.tester.sendKeyEvent(LogicalKeyboardKey.keyA);
  await s.shoot('settings-recorder-error');
});

Finder _switch(String field) => find.descendant(
  of: find.byKey(ValueKey('mobile-toggle-$field')),
  matching: find.byType(AppSwitch),
);

Future<void> _phone(Shots s) async {
  for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
    final name = platform.name;
    _Phone fresh() => _Phone(platform);

    Future<AppController> open([String? page, ShotController? c]) async {
      c ??= fresh();
      await s.open(c, page: AppPage.settings);
      if (page != null) {
        await s.tap(find.byKey(ValueKey('settings-page-${_pages[page]}')));
      }
      return c;
    }

    await open();
    await s.shoot('settings-$name');
    await s.shootFull('settings-$name-full');
    for (final page in _pages.keys) {
      await open(page);
      await s.shoot('settings-$name-$page');
      await s.shootFull('settings-$name-$page-full');
    }

    await open('display');
    await s.tap(_switch('floatingPortraitEnabled'));
    await s.shoot('settings-$name-display-portrait');
    await s.tap(_switch('floatingLandscapeEnabled'));
    await s.shoot('settings-$name-display-landscape-full');
    await s.tap(_switch('floatingLandscapeEnabled'));
    await s.shoot('settings-$name-display-landscape');
    await open('system');
    await s.tap(find.byKey(const ValueKey('settings-reset-keyboard')));
    await s.shoot('settings-$name-reset');

    if (platform == BridgePlatform.ios) {
      await open(null, fresh()..iosKeyboardEnabled = false);
      await s.shoot('settings-ios-off');
      await open(
        null,
        fresh()
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = false,
      );
      await s.shoot('settings-ios-access');
      continue;
    }
    await s.open(fresh(), page: AppPage.settings);
    await s.tap(find.byIcon(AppIcons.chevronDown).first);
    await s.shoot('settings-android-open');
    await open(
      null,
      fresh()
        ..ime = {'enabled': true, 'selected': false, 'canShowPicker': true},
    );
    await s.shoot('settings-android-pending');
    await open('tools');
    await s.tap(find.text('当前语音引擎'));
    await s.shoot('settings-android-engine');
  }
}

const _windowsFailed = WindowsImeStatusDto(
  registrationBusy: false,
  registrationState: 'repair_failed',
  packaged: true,
  registered: false,
  registeredDll: false,
  profileEnabled: false,
  runtimeDir: r'C:\Program Files\KeyTao\ime\keytao_tsf.dll',
  profileStatus: '',
  message: '',
);
