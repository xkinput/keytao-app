import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_editor.dart';
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _Controller extends ViewController {
  _Controller(super.platform);

  final calls = <String>[];
  final patches = <Map<String, Object>>[];

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) async {
    patches.add(patch);
    androidSettings = patchAndroidSettings(androidSettings!, patch);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveCandidatePageSize(int? size) async {
    calls.add('pageSize:$size');
    candidatePageSize = size;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> resetAndroidSettings() async {
    calls.add('reset');
    return true;
  }

  @override
  Future<bool> requestVoicePermission() async {
    calls.add('requestPermission');
    return true;
  }

  @override
  Future<bool> saveInputHabitsEnabled(bool enabled) async {
    calls.add('inputHabits:$enabled');
    inputHabitsSettings = InputHabitsSettingsDto(enabled: enabled);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> clearInputHabits() async {
    calls.add('clearInputHabits');
    inputHabitsCount = 0;
    notifyListeners();
    return true;
  }
}

class _MotionApi implements RustLibApi {
  final changes = <bool>[];

  @override
  Future<void> crateApiCoreSetReduceMotion({required bool enabled}) async =>
      changes.add(enabled);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _pages = ['输入与候选', '手势与删除', '键盘尺寸与布局', '工具栏、剪贴板与语音', '系统与应用'];

Future<void> _pump(
  WidgetTester tester,
  ViewController controller, {
  Size size = const Size(400, 860),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => InputSettingsPage(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _open(WidgetTester tester, String page) =>
    _tap(tester, find.byKey(ValueKey('settings-page-$page')));

Finder _tile(String label) => find.byWidgetPredicate(
  (widget) => widget is SettingTile && widget.label == label,
);

Finder _switch(String label) => find.byWidgetPredicate(
  (widget) => widget is AppSwitch && widget.label == label,
);

Finder _slider(String label) => find.byWidgetPredicate(
  (widget) => widget is AppSlider && widget.label == label,
);

void main() {
  testWidgets(
    'motion setting keeps the navigator and honors the system preference',
    (tester) async {
      final api = _MotionApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final c = ViewController(BridgePlatform.ios)
        ..activePage = AppPage.settings;
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();
      final navigator = find.byType(Navigator);
      final original = tester.state<NavigatorState>(navigator);
      bool effective() =>
          MediaQuery.disableAnimationsOf(tester.element(navigator));

      expect(find.text('显示网站'), findsNothing);
      expect(c.reduceMotion, isFalse);
      expect(effective(), isFalse);
      await _open(tester, '系统与应用');
      final toggle = _switch('减少动画');
      await _tap(tester, toggle);
      expect(c.reduceMotion, isTrue);
      expect(effective(), isTrue);
      expect(tester.state<NavigatorState>(navigator), same(original));

      final dispatcher = tester.binding.platformDispatcher;
      dispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(c.reduceMotion, isFalse);
      expect(effective(), isTrue);
      expect(api.changes, [true, false]);
      expect(tester.state<NavigatorState>(navigator), same(original));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'mobile keyboard height commits a five percent step after dragging',
    (tester) async {
      final c = _Controller(BridgePlatform.android);
      await _pump(tester, c);
      await _open(tester, '键盘尺寸与布局');
      final slider = find.descendant(
        of: _slider(AppStrings.keyboardHeight),
        matching: find.byType(Slider),
      );
      await tester.ensureVisible(slider);
      await tester.pumpAndSettle();
      final rect = tester.getRect(slider);
      final gesture = await tester.startGesture(
        Offset(rect.left + rect.width / 3, rect.center.dy),
      );
      await gesture.moveTo(
        Offset(rect.left + rect.width * .73, rect.center.dy),
      );
      await tester.pump();
      expect(c.patches, isEmpty);
      await gesture.up();
      await tester.pumpAndSettle();
      final value = c.patches.single['keyboardHeightScale'] as double;
      expect(value, inInclusiveRange(85, 130));
      expect(value % 5, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('clipboard controls follow history and suggestion switches', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.android);
    await _pump(tester, c, size: const Size(400, 1600));
    await _open(tester, '工具栏、剪贴板与语音');
    AppSwitch toggle(String label) => tester.widget<AppSwitch>(_switch(label));
    AppSlider slider(String label) => tester.widget<AppSlider>(_slider(label));
    const limit = '历史记录上限', timeout = '提示超时';
    for (final label in [
      AppStrings.clipboardHistoryEnabled,
      AppStrings.clipboardSuggestionEnabled,
      AppStrings.clipboardReturnAfterPaste,
      AppStrings.clipboardHideSensitive,
    ]) {
      expect(toggle(label).onChanged, isNotNull);
      expect(tester.widget<SettingTile>(_tile(label)).description, isNull);
    }
    expect(slider(limit).onChanged, isNotNull);
    expect(slider(timeout).onChanged, isNotNull);

    toggle(AppStrings.clipboardHistoryEnabled).onChanged!(false);
    await tester.pumpAndSettle();
    expect(toggle(AppStrings.clipboardHistoryEnabled).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardSuggestionEnabled).onChanged, isNull);
    expect(toggle(AppStrings.clipboardReturnAfterPaste).onChanged, isNull);
    expect(toggle(AppStrings.clipboardHideSensitive).onChanged, isNull);
    expect(slider(limit).onChanged, isNull);
    expect(slider(timeout).onChanged, isNull);
    expect(c.androidSettings!.clipboardHideSensitive, isTrue);

    toggle(AppStrings.clipboardHistoryEnabled).onChanged!(true);
    await tester.pumpAndSettle();
    toggle(AppStrings.clipboardSuggestionEnabled).onChanged!(false);
    await tester.pumpAndSettle();
    expect(slider(timeout).onChanged, isNull);
    expect(slider(limit).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardReturnAfterPaste).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardHideSensitive).onChanged, isNotNull);
    expect(c.androidSettings!.clipboardSuggestionTimeoutSec, 30);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final (platform, target) in [
    (BridgePlatform.android, TargetPlatform.android),
    (BridgePlatform.ios, TargetPlatform.iOS),
  ]) {
    testWidgets(
      '${platform.name} sets the candidate count and phone embedded mode',
      (tester) async {
        final c = _Controller(platform);
        // Theme trap: desktop theme.yaml embeddedComposition: true must not turn on phone switch.
        final ui = c.uiSettings!;
        c.uiSettings = ImeUiSettingsDto(
          colorScheme: ui.colorScheme,
          effectiveColorScheme: ui.effectiveColorScheme,
          orientation: ui.orientation,
          embeddedComposition: true,
          effectiveEmbeddedComposition: true,
          hideCandidatePanel: ui.hideCandidatePanel,
          showTrayModeIndicator: ui.showTrayModeIndicator,
          accentColor: ui.accentColor,
          cornerRadius: ui.cornerRadius,
          backgroundColor: ui.backgroundColor,
          fontSize: ui.fontSize,
          themeExists: ui.themeExists,
          themePath: ui.themePath,
          message: ui.message,
        );
        await _pump(tester, c);
        expect(find.text(AppStrings.embedded), findsNothing);
        await _open(tester, '输入与候选');
        expect(find.text('隐藏'), findsNothing);
        final embeddedTile = tester.widget<SettingTile>(
          find.byKey(const ValueKey('mobile-toggle-embeddedComposition')),
        );
        expect(embeddedTile.label, AppStrings.embedded);
        expect(embeddedTile.description, isNull);
        AppSwitch embeddedSwitch() => tester.widget<AppSwitch>(
          find.byWidgetPredicate(
            (widget) => widget is AppSwitch && widget.label == AppStrings.embedded,
          ),
        );
        expect(embeddedSwitch().value, isFalse);
        embeddedSwitch().onChanged!(true);
        await tester.pumpAndSettle();
        expect(embeddedSwitch().value, isTrue);
        expect(c.androidSettings!.embeddedComposition, isTrue);
        embeddedSwitch().onChanged!(false);
        await tester.pumpAndSettle();
        expect(embeddedSwitch().value, isFalse);
        expect(c.patches, [
          {'embeddedComposition': true},
          {'embeddedComposition': false},
        ]);
        for (final (label, size) in [('10', 10), ('跟随方案', null)]) {
          await _tap(tester, find.byType(AppSelect<int>));
          await _tap(tester, find.text(label).last);
          expect(c.candidatePageSize, size);
        }
        expect(c.calls, ['pageSize:10', 'pageSize:null']);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(target),
    );
  }

  for (final platform in [BridgePlatform.macOs, BridgePlatform.linux]) {
    testWidgets('${platform.name} lets the text of its card be copied', (
      tester,
    ) async {
      final c = _Controller(platform);
      await _pump(tester, c, size: const Size(1000, 900));
      final text = platform == BridgePlatform.macOs
          ? c.macosIme!.appPath!
          : c.linuxIme!.command;
      expect(
        find.ancestor(
          of: find.text(text),
          matching: find.byType(SelectionArea),
        ),
        findsOneWidget,
      );
    });
  }

  testWidgets('keyboard defaults come back only after a confirmation', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.android);
    await _pump(tester, c);
    await _open(tester, '系统与应用');
    final reset = find.byKey(const ValueKey('settings-reset-keyboard'));
    await _tap(tester, reset);
    expect(find.text('恢复移动端键盘默认设置？'), findsOneWidget);
    expect(find.textContaining('候选工具栏、按键音效、自制键盘和常用短语会保留'), findsOneWidget);
    await _tap(tester, find.text('取消'));
    expect(c.calls, isEmpty);
    await _tap(tester, reset);
    await _tap(tester, find.text('恢复默认'));
    expect(c.calls, ['reset']);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('macOS key recorders name Option key in help and error text', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.macOs);
    await _pump(tester, c, size: const Size(1200, 900));
    await _tap(
      tester,
      find.byKey(const ValueKey('switcher-hotkey-record-button')),
    );
    expect(find.textContaining('Option+`'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    expect(
      find.text('请使用 Ctrl / Option 组合键、Shift+空格 或功能键 F1–F12'),
      findsOneWidget,
    );
    expect(find.textContaining('Alt'), findsNothing);
    await _tap(tester, find.text('取消'));

    await _tap(
      tester,
      find.byKey(const ValueKey('english-switch-key-record-button')),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    expect(
      find.text('请轻按单个修饰键，或使用 Ctrl / Option 组合键、Shift+空格、F1–F12'),
      findsOneWidget,
    );
    expect(find.textContaining('Alt'), findsNothing);
    await _tap(tester, find.text('取消'));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  _voiceCases();
  _sizeCases();
}

void _voiceCases() {
  const page = '工具栏、剪贴板与语音';

  testWidgets(
    'android picks a recognition service locally and opens only its available settings',
    (tester) async {
      final controller = _Controller(BridgePlatform.android)
        ..voiceInput = {
          'enabled': true,
          'ready': false,
          'recognitionAvailable': true,
          'engineInstalled': true,
          'engineSelected': true,
          'usesSystemDefault': false,
          'selectionInvalid': false,
          'selectedEngineName': 'Google Speech',
          'preferredEngineComponent': null,
          'engines': [
            {'label': 'Google Speech', 'component': 'google/google.Recognizer'},
            {'label': 'Offline Speech', 'component': 'offline/offline.Service'},
          ],
          'hasModelSettings': true,
          'permissionGranted': false,
          'permissionPermanentlyDenied': false,
        };
      const channel = MethodChannel('keytao/android');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setVoiceEngine') {
          final component = call.arguments['component'] as String?;
          controller.calls.add('setVoiceEngine:$component');
          return {
            ...controller.voiceInput!,
            'preferredEngineComponent': component,
            'selectedEngineName': component == null
                ? 'Google Speech'
                : 'Offline Speech',
            'hasModelSettings': component == null,
          };
        }
        controller.calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await _pump(tester, controller);
      await _open(tester, page);

      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      expect(find.text('Google Speech'), findsOneWidget);
      expect(find.text(AppStrings.voicePermissionMissing), findsOneWidget);
      await _tap(tester, find.text(AppStrings.voiceRequestPermission));

      bool chosen(String label) => tester
          .widget<Pressable>(
            find.ancestor(
              of: find.text(label),
              matching: find.byType(Pressable),
            ),
          )
          .selected;
      final engine = _tile(AppStrings.voiceEngine);
      await _tap(tester, engine);
      expect(find.text('Offline Speech'), findsOneWidget);
      expect(chosen('跟随系统'), isTrue);
      await _tap(tester, find.text('Offline Speech'));
      expect(
        controller.voiceInput!['preferredEngineComponent'],
        'offline/offline.Service',
      );

      final settings = _tile(AppStrings.voiceChooseModel);
      expect(tester.widget<SettingTile>(settings).onPress, isNull);
      expect(
        find.text(AppStrings.voiceModelSettingsUnavailable),
        findsOneWidget,
      );
      await _tap(tester, engine);
      expect(
        tester
            .widget<Pressable>(
              find.descendant(
                of: find.byKey(
                  const ValueKey('voice-engine-option-offline/offline.Service'),
                ),
                matching: find.byType(Pressable),
              ),
            )
            .selected,
        isTrue,
      );
      await _tap(tester, find.text('跟随系统'));
      await _tap(tester, settings);

      expect(controller.calls, [
        'requestPermission',
        'setVoiceEngine:offline/offline.Service',
        'setVoiceEngine:null',
        'openVoiceModelSettings',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'android voice controls remain usable while unrelated app work is pending',
    (tester) async {
      final controller = ViewController(BridgePlatform.android);
      final ready = {
        'enabled': true,
        'ready': true,
        'engineInstalled': true,
        'engineSelected': true,
        'selectedEngineName': 'Muse',
        'engines': [
          {'label': 'Muse', 'component': 'muse/muse.Recognizer'},
        ],
        'hasModelSettings': true,
        'permissionGranted': true,
      };
      controller.voiceInput = ready;
      final appWork = Completer<void>();
      final voiceCheck = Completer<Map<String, Object>>();
      final calls = <String>[];
      const channel = MethodChannel('keytao/android');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'voiceInputStatus' => await voiceCheck.future,
          'setVoiceEngine' => {
            ...ready,
            'preferredEngineComponent': call.arguments['component'],
          },
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final work = controller.run(() => appWork.future);
      addTearDown(() {
        if (!appWork.isCompleted) appWork.complete();
        if (!voiceCheck.isCompleted) voiceCheck.complete(ready);
      });
      await _pump(tester, controller);
      await _open(tester, page);

      final recheck = find.byWidgetPredicate(
        (widget) =>
            widget is AppIconButton && widget.label == AppStrings.recheck,
      );
      final choose = _tile(AppStrings.voiceEngine);
      final settings = _tile(AppStrings.voiceChooseModel);
      expect(find.text(AppStrings.ready), findsOneWidget);
      expect(controller.busy, isTrue);
      expect(tester.widget<AppIconButton>(recheck).onPress, isNotNull);
      for (final row in [choose, settings]) {
        expect(tester.widget<SettingTile>(row).onPress, isNotNull);
      }
      await tester.ensureVisible(recheck);
      await tester.pump();
      await tester.tap(recheck);
      await tester.pump();
      expect(calls, ['voiceInputStatus']);
      expect(tester.widget<AppIconButton>(recheck).onPress, isNull);
      voiceCheck.complete(ready);
      await tester.pumpAndSettle();

      await _tap(tester, choose);
      await _tap(tester, find.text('Muse').last);
      expect(
        controller.voiceInput?['preferredEngineComponent'],
        'muse/muse.Recognizer',
      );
      await _tap(tester, settings);
      expect(calls, [
        'voiceInputStatus',
        'setVoiceEngine',
        'openVoiceModelSettings',
      ]);
      expect(controller.busy, isTrue);
      appWork.complete();
      await work;
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'ios shows shared voice controls with offline engine picker',
    (tester) async {
      final c = ViewController(BridgePlatform.ios)
        ..iosKeyboardEnabled = true
        ..iosKeyboardFullAccess = true
        ..voiceInput = const {
          'enabled': true,
          'permission': 'granted',
          'warmUntil': null,
          'recording': false,
        };
      await _pump(tester, c);
      await _open(tester, page);

      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      expect(find.text('请点击系统键盘底部的听写按钮使用语音输入'), findsNothing);
      expect(find.text('iOS 第三方输入法暂不支持直接调用系统听写'), findsNothing);
      expect(find.text(AppStrings.voiceInputEnabled), findsOneWidget);
      expect(find.text(AppStrings.voiceEngine), findsOneWidget);
      expect(find.text(AppStrings.voicePermission), findsOneWidget);
      expect(find.text(AppStrings.voicePermissionGranted), findsOneWidget);
      expect(find.text('离线模型'), findsOneWidget);
      expect(find.text('SenseVoice 离线模型尚未下载。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final (platform, target) in [
    (BridgePlatform.ios, TargetPlatform.iOS),
    (BridgePlatform.android, TargetPlatform.android),
  ]) {
    testWidgets('${platform.name} toolbar row opens editor directly', (
      tester,
    ) async {
      final c = _Controller(platform);
      await _pump(tester, c);
      await _open(tester, page);
      expect(find.text('皮肤与键盘'), findsNothing);
      expect(find.text('自定义工具栏'), findsOneWidget);
      expect(find.text('方案、中英、AI、选择、剪贴板、表情、布局'), findsOneWidget);
      await _tap(tester, find.text('自定义工具栏'));
      expect(find.byType(MobileToolbarEditorPage), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(target));
  }

  testWidgets(
    'windows card hides engine while checking and shows unregistered on repair failure',
    (tester) async {
      final c = _Controller(BridgePlatform.windows)..windowsIme = null;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.reset);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: ListenableBuilder(
            listenable: c,
            builder: (_, _) => InputSettingsPage(controller: c),
          ),
        ),
      );
      await tester.pump();
      expect(find.text(AppStrings.checkingRegistration), findsOneWidget);
      expect(find.text(AppStrings.algorithmEngine), findsNothing);

      c
        ..windowsIme = const WindowsImeStatusDto(
          packaged: true,
          registered: false,
          registeredDll: false,
          profileEnabled: false,
          registrationBusy: false,
          registrationState: 'repair_failed',
          runtimeDir: r'C:\Program Files\KeyTao\ime\keytao_tsf.dll',
          profileStatus: '',
          message: '',
        )
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(AppStrings.repairFailed), findsOneWidget);
      expect(find.text(AppStrings.notRegistered), findsOneWidget);
      expect(find.text(AppStrings.algorithmEngine), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'android voice permission row omits chevron and still requests permission',
    (tester) async {
      final c = _Controller(BridgePlatform.android)
        ..voiceInput = const {
          'enabled': true,
          'ready': false,
          'engineInstalled': true,
          'engineSelected': false,
          'permissionGranted': false,
        };
      await _pump(tester, c);
      await _open(tester, page);
      final row = _tile(AppStrings.voicePermission);
      expect(tester.widget<SettingTile>(row).chevron, isFalse);
      await _tap(tester, row);
      expect(c.calls, ['requestPermission']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'android voice engine row offers SenseVoice without a system engine and is disabled when voice input is off',
    (tester) async {
      final c = _Controller(BridgePlatform.android)
        ..voiceInput = const {
          'enabled': true,
          'ready': false,
          'engineInstalled': false,
          'engineSelected': false,
          'permissionGranted': false,
          'engines': <Object>[],
        };
      await _pump(tester, c);
      await _open(tester, page);
      expect(
        tester.widget<SettingTile>(_tile(AppStrings.voiceEngine)).onPress,
        isNotNull,
      );
      expect(find.text(AppStrings.voiceChooseModel), findsNothing);

      c
        ..voiceInput = const {
          'enabled': false,
          'ready': false,
          'recognitionAvailable': true,
          'engineInstalled': true,
          'engineSelected': true,
          'selectedEngineName': 'Google 语音服务',
          'hasModelSettings': true,
          'permissionGranted': true,
        }
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(
        tester.widget<SettingTile>(_tile(AppStrings.voiceEngine)).onPress,
        isNull,
      );
      expect(
        tester.widget<SettingTile>(_tile(AppStrings.voicePermission)).enabled,
        isFalse,
      );
      expect(
        tester.widget<SettingTile>(_tile(AppStrings.voiceChooseModel)).onPress,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('narrow phone fits at text scale 2.0 with long names', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    const longName = '超长自定义语音识别与按键方案测试名称三十个字超长自定义语音名';
    final c = _Controller(BridgePlatform.android)
      ..voiceInput = const {
        'enabled': true,
        'ready': true,
        'engineInstalled': true,
        'engineSelected': true,
        'selectedEngineName': longName,
        'permissionGranted': true,
      };
    await _pump(tester, c, size: const Size(320, 900));
    expect(tester.takeException(), isNull);
    for (final sub in _pages) {
      await _open(tester, sub);
      expect(tester.takeException(), isNull, reason: sub);
      Navigator.of(tester.element(find.byType(PageScaffold).last)).pop();
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final (platform, target, size, openInputPage) in [
    (BridgePlatform.ios, TargetPlatform.iOS, const Size(390, 844), true),
    (BridgePlatform.macOs, TargetPlatform.macOS, const Size(1200, 860), false),
  ]) {
    testWidgets(
      '${platform.name} input habits toggle and clear with confirmation work without AI',
      (tester) async {
        final c = _Controller(platform)
          ..accountUser = null
          ..cloudPredictionSettings = null
          ..inputHabitsSettings = const InputHabitsSettingsDto(enabled: true)
          ..inputHabitsCount = 42;
        await _pump(tester, c, size: size);
        if (openInputPage) {
          await _open(tester, '输入与候选');
        }

        // No explanatory sentences on either row.
        expect(tester.widget<SettingTile>(_tile('记住输入习惯')).description, isNull);
        expect(tester.widget<SettingTile>(_tile('已记住的习惯')).description, isNull);
        expect(tester.widget<SettingTile>(_tile('已记住的习惯')).value, '42');
        expect(tester.widget<AppSwitch>(_switch('记住输入习惯')).value, isTrue);

        // Toggle switch off and back on.
        await _tap(tester, _switch('记住输入习惯'));
        expect(c.inputHabitsEnabled, isFalse);
        expect(c.calls, contains('inputHabits:false'));
        await _tap(tester, _switch('记住输入习惯'));
        expect(c.inputHabitsEnabled, isTrue);

        // Tap 清空 -> confirmation dialog -> cancel keeps count.
        final clearBtn = find.byKey(const ValueKey('input-habits-clear-button'));
        await _tap(tester, clearBtn);
        expect(find.text('清空已记住的习惯'), findsOneWidget);
        await _tap(tester, find.text('取消'));
        expect(c.inputHabitsCount, 42);
        expect(c.calls, isNot(contains('clearInputHabits')));

        // Tap 清空 -> confirm clears count to 0 and disables button.
        await _tap(tester, clearBtn);
        await _tap(tester, find.widgetWithText(AppButton, '清空').last);
        expect(c.inputHabitsCount, 0);
        expect(c.calls, contains('clearInputHabits'));
        expect(tester.widget<SettingTile>(_tile('已记住的习惯')).value, '0');
        expect(tester.widget<AppButton>(clearBtn).onPress, isNull);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(target),
    );
  }
}

/// Every page in every width, with the text of the system at 1 and 1.5.
void _sizeCases() {
  for (final platform in BridgePlatform.values) {
    final phone =
        platform == BridgePlatform.android || platform == BridgePlatform.ios;
    for (final width in [320.0, 390.0, 700.0, 1000.0, 1440.0]) {
      for (final scale in [1.0, 1.5]) {
        testWidgets('${platform.name} settings fit $width at $scale', (
          tester,
        ) async {
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final c = _Controller(platform)
            ..windowsImeError = '注册失败'
            ..imeUiError = '读取失败'
            ..linuxImeError = 'keytao-ime 未在运行'
            ..macosImeError = '未找到 KeyTao.app'
            ..desktopSchemaEnglishSwitchKeys = const ['Shift_R', 'Control_L']
            ..desktopSwitcherHotkey = 'Control+Shift+Alt+F12'
            ..voiceInput = const {
              'enabled': true,
              'engineInstalled': true,
              'engineSelected': true,
              'permissionPermanentlyDenied': true,
            };
          if (platform == BridgePlatform.android) {
            c.ime = {'enabled': false, 'message': '尚未启用'};
            c.storage = {'granted': false};
          }
          await _pump(tester, c, size: Size(width, 900));
          expect(tester.takeException(), isNull);
          if (!phone) return tester.pumpWidget(const SizedBox.shrink());
          for (final page in _pages) {
            await _open(tester, page);
            expect(tester.takeException(), isNull, reason: page);
            final scroll = tester
                .stateList<ScrollableState>(
                  find.descendant(
                    of: find.byType(PageScaffold).last,
                    matching: find.byType(Scrollable),
                  ),
                )
                .first;
            scroll.position.jumpTo(scroll.position.maxScrollExtent);
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: page);
            Navigator.of(tester.element(find.byType(PageScaffold).last)).pop();
            await tester.pumpAndSettle();
          }
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}
