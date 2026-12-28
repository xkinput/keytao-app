import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'unified_gate_cases.dart';
import 'view_fixture.dart';

class _SetupController extends ViewController {
  _SetupController(super.platform) {
    local = const LocalSchemaDto(
      installed: false,
      deployed: false,
      schemas: [],
    );
  }

  int finishCalls = 0;
  int iosChecks = 0;
  int releaseRefreshes = 0;
  int stateRefreshes = 0;
  int openSettingsCalls = 0;
  bool nativeFullAccess = false;
  final openedUrls = <String>[];

  @override
  Future<bool> open(String value) async {
    openedUrls.add(value);
    return true;
  }

  void detectedAndroid({
    required bool enabled,
    required bool selected,
    required bool writable,
  }) {
    ime = {'enabled': enabled, 'selected': selected, 'canShowPicker': enabled};
    storage = {
      'granted': writable,
      'writable': writable,
      'canOpenSettings': true,
    };
    notifyListeners();
  }

  void detectedIos({required bool enabled, required bool fullAccess}) {
    iosKeyboardEnabled = enabled;
    iosKeyboardFullAccess = fullAccess;
    notifyListeners();
  }

  @override
  Future<bool> finishOnboarding() async {
    finishCalls++;
    onboardingCompleted = setupReady;
    return onboardingCompleted;
  }

  @override
  Future<void> refreshIosKeyboardStatus() async {
    iosChecks++;
    detectedIos(enabled: true, fullAccess: nativeFullAccess);
  }

  @override
  Future<bool> refreshRelease() async {
    releaseRefreshes++;
    return true;
  }

  @override
  Future<bool> refreshState() async {
    stateRefreshes++;
    return true;
  }

  @override
  Future<bool> openInputMethodSettings() async {
    openSettingsCalls++;
    return true;
  }
}

void main() {
  unifiedGateCases(BridgePlatform.android);

  testWidgets('Android first-run setup survives a deferred workspace migration', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.android)
      ..detectedAndroid(enabled: false, selected: false, writable: false);
    addTearDown(c.dispose);
    await tester.pumpWidget(KeyTaoApp(controller: c));

    c.initialOnboardingCompleted = false;
    c.migrationError = 'I/O error: Permission denied (os error 13)';
    c.detectedAndroid(enabled: false, selected: false, writable: false);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('setup-enable')), findsOneWidget);
    expect(find.byKey(const PageStorageKey('ime')), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android reopens setup when restored state has neither permission nor IME', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.android)
      ..detectedAndroid(enabled: false, selected: false, writable: false);
    addTearDown(c.dispose);
    await tester.pumpWidget(KeyTaoApp(controller: c));

    c.initialOnboardingCompleted = true;
    c.detectedAndroid(enabled: false, selected: false, writable: false);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('setup-enable')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android detected setup advances and opens schemes', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.android)
      ..detectedAndroid(enabled: false, selected: false, writable: false);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-enable')), findsOneWidget);

    c.detectedAndroid(enabled: true, selected: false, writable: false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-select')), findsOneWidget);

    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    c.detectedAndroid(enabled: true, selected: false, writable: false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-enable')), findsOneWidget);

    c.detectedAndroid(enabled: true, selected: true, writable: false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-storage')), findsOneWidget);
    expect(find.byKey(const ValueKey('setup-nav-install')), findsNothing);
    expect(find.byKey(const ValueKey('setup-nav-deploy')), findsNothing);
    expect(c.finishCalls, 0);

    c.detectedAndroid(enabled: true, selected: true, writable: true);
    await tester.pumpAndSettle();
    // Phones stop at 完成 instead of auto-closing onboarding.
    expect(find.byType(OnboardingPage), findsOneWidget);
    expect(c.finishCalls, 0);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(OnboardingPage), findsNothing);
    expect(find.byKey(const PageStorageKey('ime')), findsOneWidget);
    expect(c.activePage, AppPage.input);
    expect(find.byKey(const ValueKey('scheme-shelf')), findsOneWidget);
    expect(c.finishCalls, 1);
    expect(c.local!.installed, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS detected keyboard access opens schemes after tapping 完成', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.ios)
      ..detectedIos(enabled: false, fullAccess: false);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-enable')), findsOneWidget);

    c.detectedIos(enabled: true, fullAccess: false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setup-fullAccess')), findsOneWidget);
    expect(find.byKey(const ValueKey('setup-nav-install')), findsNothing);
    expect(find.byKey(const ValueKey('setup-nav-deploy')), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text('长按地球键切换到 KeyTao，然后随意输入。'), findsNothing);
    AppButton settingsButton() => tester.widget<AppButton>(
      find.widgetWithText(AppButton, AppStrings.openSystemSettings),
    );
    expect(settingsButton().rank, ButtonRank.primary);

    // Pressing 打开系统设置 reveals the probe field and demotes the button.
    await tester.tap(find.text(AppStrings.openSystemSettings));
    await tester.pumpAndSettle();
    expect(c.openSettingsCalls, 1);
    expect(find.text('长按地球键切换到 KeyTao，然后随意输入。'), findsOneWidget);
    expect(find.byType(EditableText), findsOneWidget);
    expect(settingsButton().rank, ButtonRank.secondary);

    // User grants access in system settings, returns and types in 测试输入.
    c.nativeFullAccess = true;
    await tester.enterText(find.byType(EditableText), 'a');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(c.iosChecks, greaterThanOrEqualTo(1));
    expect(find.byType(EditableText), findsNothing);
    expect(find.byType(OnboardingPage), findsOneWidget);
    expect(c.finishCalls, 0);

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(OnboardingPage), findsNothing);
    expect(find.byKey(const PageStorageKey('ime')), findsOneWidget);
    expect(c.activePage, AppPage.input);
    expect(find.byKey(const ValueKey('scheme-shelf')), findsOneWidget);
    expect(c.finishCalls, 1);
    expect(c.local!.installed, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('macOS install button follows Rust download and extract stages', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.macOs)
      ..macosIme = const MacosImeStatusDto(
        installed: true,
        appPath: '/Library/Input Methods/KeyTao.app',
        message: '',
      )
      ..busy = true
      ..operation = OperationKind.install
      ..installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 40,
        message: '正在下载键道6',
      );
    addTearDown(c.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 820);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: ListenableBuilder(
          listenable: c,
          builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('下载中…'), findsOneWidget);
    expect(find.text('安装中…'), findsNothing);

    c
      ..installProgress = const InstallProgressDto(
        stage: 'extracting',
        percent: 60,
        message: '下载完成，准备解压...',
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text('安装中…'), findsOneWidget);
    expect(find.text('下载中…'), findsNothing);

    c
      ..installProgress = const InstallProgressDto(
        stage: 'done',
        percent: 100,
        message: '安装完成！',
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text('安装中…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'operation logs dialog follows live updates, starts at newest, keeps scroll, and builds lazily',
    (tester) async {
      final c = _SetupController(BridgePlatform.macOs)
        ..macosIme = const MacosImeStatusDto(
          installed: true,
          appPath: '/Library/Input Methods/KeyTao.app',
          message: '',
        )
        ..operationLogs.clear()
        ..operationLogs.addAll(
          List.generate(5000, (i) => '[09:40:00] [INSTALL] line $i'),
        );
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: ListenableBuilder(
            listenable: c,
            builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('日志 (5000)'));
      await tester.pumpAndSettle();

      // Starts at the newest line and builds only visible lines (not line 0).
      expect(find.text('[09:40:00] [INSTALL] line 4999'), findsOneWidget);
      expect(find.text('[09:40:00] [INSTALL] line 0'), findsNothing);

      // Follows live updates while at the newest line.
      c
        ..operationLogs.add('[09:40:01] [DEPLOY] line 5000')
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('[09:40:01] [DEPLOY] line 5000'), findsOneWidget);

      // Scroll away from the newest line, append another, and verify it stays put.
      final dialogScroll = find.descendant(
        of: find.byType(DialogPane),
        matching: find.byType(CustomScrollView),
      );
      await tester.drag(dialogScroll, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('[09:40:01] [DEPLOY] line 5000'), findsNothing);
      final before = tester.state<ScrollableState>(
        find.descendant(of: dialogScroll, matching: find.byType(Scrollable)),
      );
      final offsetBefore = before.position.pixels;

      c
        ..operationLogs.add('[09:40:02] [DEPLOY] line 5001')
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('[09:40:02] [DEPLOY] line 5001'), findsNothing);
      expect(before.position.pixels, offsetBefore);

      await tester.tap(find.text(AppStrings.close));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'macOS steps 2 and 3 offer retry when local scheme cannot be read',
    (tester) async {
      final c = _SetupController(BridgePlatform.macOs)
        ..macosIme = const MacosImeStatusDto(
          installed: true,
          appPath: '/Library/Input Methods/KeyTao.app',
          message: '',
        )
        ..local = null
        ..error = '读取本地方案失败';
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: ListenableBuilder(
            listenable: c,
            builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-install')), findsOneWidget);
      expect(find.text('读取本地方案失败'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(c.stateRefreshes, 1);

      await tester.tap(find.byKey(const ValueKey('setup-nav-deploy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-deploy')), findsOneWidget);
      expect(find.text('读取本地方案失败'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(c.stateRefreshes, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'macOS onboarding shows recheck on step 1 only, retry on error, and log dialog',
    (tester) async {
      final c = _SetupController(BridgePlatform.macOs)
        ..macosIme = const MacosImeStatusDto(
          installed: false,
          message: '未检测到 KeyTao 输入法组件',
        )
        ..operationLogs.clear()
        ..operationLogs.addAll(const [
          '[09:40:58] [INSTALL] 键道6 已写入用户目录',
          '[09:41:06] [DEPLOY] 键道6 部署完成',
        ]);
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: ListenableBuilder(
            listenable: c,
            builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // First step shows 重新检测.
      expect(find.byKey(const ValueKey('setup-component')), findsOneWidget);
      expect(find.text(AppStrings.recheck), findsOneWidget);

      // Install step omits 重新检测, offers 重试 on release error, and opens 操作日志 dialog.
      c
        ..macosIme = const MacosImeStatusDto(
          installed: true,
          appPath: '/Library/Input Methods/KeyTao.app',
          message: '',
        )
        ..releaseError = '网络超时'
        ..notifyListeners();
      await tester.tap(find.byKey(const ValueKey('setup-nav-install')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-install')), findsOneWidget);
      expect(find.text(AppStrings.recheck), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(c.releaseRefreshes, 1);

      await tester.tap(find.text('日志 (2)'));
      await tester.pumpAndSettle();
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text(AppStrings.operationLogs), findsOneWidget);
      expect(find.text('[09:40:58] [INSTALL] 键道6 已写入用户目录'), findsOneWidget);
      await tester.tap(find.text(AppStrings.close));
      await tester.pumpAndSettle();

      // Deploy step omits 重新检测.
      await tester.tap(find.byKey(const ValueKey('setup-nav-deploy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-deploy')), findsOneWidget);
      expect(find.text(AppStrings.recheck), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'narrow phone onboarding and xmjd variant picker fit at text scale 2.0',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 900);
      addTearDown(tester.view.reset);

      final c = _SetupController(BridgePlatform.macOs)
        ..macosIme = const MacosImeStatusDto(
          installed: true,
          appPath: '/Library/Input Methods/KeyTao.app',
          message: '',
        )
        ..scheme = 'xmjd';
      addTearDown(c.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: ListenableBuilder(
            listenable: c,
            builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('setup-install')), findsOneWidget);
      expect(find.text('具体文件'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Android storage description keeps plain path for semantics and copy',
    (tester) async {
      final c = _SetupController(BridgePlatform.android)
        ..detectedAndroid(enabled: true, selected: true, writable: false);
      c.storage = {
        ...c.storage!,
        'path': '/storage/emulated/0/rime',
      };
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      String? copied;
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: SelectionArea(
            onSelectionChanged: (content) => copied = content?.plainText,
            child: OnboardingPage(controller: c, onFinished: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      const plain =
          '授权后 KeyTao 才能写入 /storage/emulated/0/rime 并让输入法读取方案。';
      final finder = find.bySemanticsLabel(plain);
      expect(finder, findsOneWidget);
      // Rendered height is 3 lines (60 px at 14/20).
      expect(tester.getSize(finder).height, 60.0);

      // Selecting inside SelectionArea yields the plain path without invisible marks.
      final area = tester.state<SelectionAreaState>(find.byType(SelectionArea));
      area.selectableRegion.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      expect(copied, contains(plain));
      expect(copied, isNot(contains('\u200B')));
      expect(copied, isNot(contains('\u2060')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('missing macOS component download button opens the install page', (
    tester,
  ) async {
    final c = _SetupController(BridgePlatform.macOs)
      ..macosIme = const MacosImeStatusDto(
        installed: false,
        appPath: '',
        message: '未检测到系统输入法组件',
      );
    addTearDown(c.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: OnboardingPage(controller: c, onFinished: () {}),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, '下载安装包'));
    await tester.pumpAndSettle();
    expect(c.openedUrls, [installPageUrl]);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
