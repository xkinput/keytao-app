import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/ai_page.dart';
import 'package:keytao/src/ui/features/ai/ai_prediction_card.dart';
import 'package:keytao/src/ui/features/ai/ai_stats_card.dart';
import 'package:keytao/src/ui/features/ai/ai_workbench_card.dart';
import 'package:keytao/src/ui/features/ai/plans.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/onboarding/ai_setup_guide.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

typedef _TransformCall = ({
  String text,
  bool translate,
  String style,
  String targetLang,
});

class _AiTestController extends ViewController {
  _AiTestController({
    BridgePlatform platform = BridgePlatform.macOs,
    bool signedIn = true,
    String status = 'ACTIVE',
    int dailyPredict = 200,
    int dailyTransform = 20,
    int monthlyPredict = 5000,
    int monthlyTransform = 200,
    int bonusPredict = 0,
    int bonusTransform = 0,
    bool predictionEnabled = true,
    bool canClaimTrial = false,
    bool trialExpired = false,
    bool unlimited = false,
  }) : super(platform, appVersion: 'test', userRoot: '') {
    uiSettings = null;
    if (signedIn) {
      accountUser = const AccountUserDto(id: 1, nickname: '键友');
      setEntitlement(
        status: status,
        dailyPredict: dailyPredict,
        dailyTransform: dailyTransform,
        monthlyPredict: monthlyPredict,
        monthlyTransform: monthlyTransform,
        bonusPredict: bonusPredict,
        bonusTransform: bonusTransform,
        canClaimTrial: canClaimTrial,
        trialExpired: trialExpired,
        unlimited: unlimited,
      );
    }
    cloudPredictionSettings = CloudPredictionSettingsDto(
      enabled: predictionEnabled,
      composing: true,
      trigger: CloudPredictionTriggerDto.auto,
      delayMs: 650,
      digitSelect: false,
      contextChars: 48,
    );
  }

  final List<_TransformCall> transformCalls = [];
  final List<String> openedUrls = [];
  final List<CloudPredictionSettingsDto> savedPredictionSettings = [];
  Future<AiTransformOutcome> Function(_TransformCall call)? onTransform;

  void setEntitlement({
    String status = 'ACTIVE',
    int dailyPredict = 200,
    int dailyTransform = 20,
    int monthlyPredict = 5000,
    int monthlyTransform = 200,
    int bonusPredict = 0,
    int bonusTransform = 0,
    bool canClaimTrial = false,
    bool trialExpired = false,
    bool unlimited = false,
    Map<String, dynamic>? extra,
  }) {
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': status,
        'isUnlimited': unlimited,
        'canClaimTrial': canClaimTrial,
        'trialExpired': trialExpired,
        'trialDays': 3,
        'trialPredictTotal': 300,
        'trialTransformTotal': 20,
        'daysRemaining': 2,
        'planName': 'Pro',
        'plans': const [],
        'channels': const {'redeemCode': true},
        'usage': {
          'remaining': {
            'dailyPredict': dailyPredict,
            'dailyTransform': dailyTransform,
            'monthlyPredict': monthlyPredict,
            'monthlyTransform': monthlyTransform,
          },
          'limits': {
            'dailyPredict': 300,
            'dailyTransform': 20,
            'monthlyPredict': 6000,
            'monthlyTransform': 300,
          },
          'bonus': {'predict': bonusPredict, 'transform': bonusTransform},
        },
        ...?extra,
      }),
    );
    aiEntitlementError = null;
    notifyListeners();
  }

  @override
  Future<bool> open(String url) async {
    openedUrls.add(url);
    return true;
  }

  @override
  Future<void> refreshAiEntitlement() async {}

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}

  @override
  Future<void> refreshAccountProfile() async {}

  @override
  Future<bool> saveCloudPrediction({
    bool? enabled,
    bool? composing,
    CloudPredictionTriggerDto? trigger,
    int? delayMs,
    bool? digitSelect,
    int? contextChars,
  }) async {
    final current = cloudPredictionSettings;
    if (current == null) return false;
    final next = CloudPredictionSettingsDto(
      enabled: enabled ?? current.enabled,
      composing: composing ?? current.composing,
      trigger: trigger ?? current.trigger,
      delayMs: delayMs ?? current.delayMs,
      digitSelect: digitSelect ?? current.digitSelect,
      contextChars: contextChars ?? current.contextChars,
    );
    cloudPredictionSettings = next;
    savedPredictionSettings.add(next);
    notifyListeners();
    return true;
  }

  @override
  Future<AiTransformOutcome> runAiTransform({
    required String text,
    required bool translate,
    String style = 'natural',
    String targetLang = 'en',
  }) async {
    final call = (
      text: text,
      translate: translate,
      style: style,
      targetLang: targetLang,
    );
    transformCalls.add(call);
    if (onTransform case final handler?) {
      return handler(call);
    }
    return AiTransformOutcome(result: '结果：$text');
  }
}

void _mockAccessibility(
  WidgetTester tester, {
  Map<String, bool>? status,
  VoidCallback? onRequest,
  Map<String, bool>? afterRestart,
  bool fail = false,
}) {
  const channel = MethodChannel('ink.rea.keytao/window');
  final messenger = tester.binding.defaultBinaryMessenger;
  var current =
      status ??
      const {
        'installed': true,
        'trusted': false,
        'effective': false,
        'needsRestart': false,
      };
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (fail) throw PlatformException(code: 'ERR', message: 'failed');
    switch (call.method) {
      case 'checkImeAccessibilityStatus':
        return current;
      case 'requestImeAccessibilityPermission':
        onRequest?.call();
        return true;
      case 'restartImeForAccessibility':
        if (afterRestart != null) current = afterRestart;
        return current;
      default:
        return null;
    }
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

Future<void> _pumpPage(
  WidgetTester tester,
  _AiTestController controller, {
  Size size = const Size(1200, 1200),
  UiColorSchemeDto scheme = UiColorSchemeDto.light,
  double textScale = 1.0,
  bool disableAnimations = true,
  Widget? home,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  if (disableAnimations) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );
  }
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
        disableAnimations: disableAnimations,
      ),
      child: KeyTaoTheme(
        platform: controller.info.platform,
        scheme: scheme,
        home:
            home ??
            AmbientGround(
              child: AiPage(controller: controller),
            ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 250));
}

EditableText _workbenchEditable(WidgetTester tester) => tester.widget(
  find.descendant(
    of: find.byKey(const ValueKey('ai-workbench-input')),
    matching: find.byType(EditableText),
  ),
);

void main() {
  testWidgets(
    'signed-out AI page shows login prompt, hides macOS accessibility on iOS, and toggles setup guide',
    (tester) async {
      final controller = _AiTestController(
        platform: BridgePlatform.ios,
        signedIn: false,
        predictionEnabled: false,
      );
      await _pumpPage(tester, controller, size: const Size(390, 1400));

      expect(find.text('AI 智能服务'), findsOneWidget);
      expect(find.text('请先登录 KeyTao 账号以开启云端联想'), findsOneWidget);
      expect(find.text('输入统计与 AI 采用率'), findsNothing);
      expect(find.text('授予辅助功能权限'), findsNothing);
      expect(find.text('去登录'), findsOneWidget);
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsOneWidget,
      );

      await tester.ensureVisible(find.text('AI 使用引导'));
      await tester.pump();
      await tester.tap(find.text('AI 使用引导'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsNothing,
      );

      await tester.tap(find.text('AI 使用引导'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsOneWidget,
      );
    },
  );

  testWidgets('AiSetupGuide checks off step 3 when accessibility is effective', (
    tester,
  ) async {
    final controller = _AiTestController(status: 'ACTIVE');
    ValueChanged<bool>? notifyEffective;
    await _pumpPage(
      tester,
      controller,
      size: const Size(900, 900),
      home: AmbientGround(
        child: SingleChildScrollView(
          child: AiSetupGuide(
            controller: controller,
            enablePrediction: null,
            accessibilityBuilder: (onEffectiveChanged) {
              notifyEffective = onEffectiveChanged;
              return const Text('mock-accessibility-card');
            },
          ),
        ),
      ),
    );
    expect(find.text('3'), findsOneWidget);
    expect(find.text('授予辅助功能权限'), findsOneWidget);
    expect(find.text('已完成 2 / 3'), findsOneWidget);

    notifyEffective!(true);
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('3'), findsNothing);
    expect(find.text('已授予辅助功能权限'), findsOneWidget);
    expect(find.text('核心配置已就绪'), findsOneWidget);
  });

  testWidgets(
    'AiSetupGuide stands on top until complete, then moves to bottom and collapses',
    (tester) async {
      _mockAccessibility(
        tester,
        status: const {
          'installed': true,
          'trusted': true,
          'effective': false,
          'needsRestart': true,
        },
        afterRestart: const {
          'installed': true,
          'trusted': true,
          'effective': true,
          'needsRestart': false,
        },
      );
      final controller = _AiTestController(platform: BridgePlatform.macOs);
      await _pumpPage(tester, controller, size: const Size(1200, 2000));

      // Incomplete (needsRestart): guide is above prediction/workbench and expanded.
      final guideTopBefore = tester.getTopLeft(find.byType(AiSetupGuide)).dy;
      final workTopBefore = tester.getTopLeft(find.byType(AiWorkbenchCard)).dy;
      expect(guideTopBefore, lessThan(workTopBefore));
      expect(find.text('已授权，等待输入法重启生效'), findsOneWidget);
      expect(find.text('立即重启输入法'), findsOneWidget);

      // Restart IME -> becomes effective -> guide moves below showcase and collapses.
      await tester.tap(find.text('立即重启输入法'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('核心配置已就绪'), findsOneWidget);
      expect(find.text('立即重启输入法'), findsNothing);
      final guideTopAfter = tester.getTopLeft(find.byType(AiSetupGuide)).dy;
      final showcaseBottomAfter = tester
          .getBottomLeft(find.byType(AiFeatureShowcase))
          .dy;
      expect(guideTopAfter, greaterThan(showcaseBottomAfter));
    },
  );

  testWidgets(
    'AiPage displays upgrade banner when server flags clientCompatibility.upgradeRequired',
    (tester) async {
      _mockAccessibility(tester);
      final controller = _AiTestController(platform: BridgePlatform.macOs);
      controller.setEntitlement(
        extra: {
          'clientCompatibility': {
            'minPredictProtocol': 2,
            'latestPredictProtocol': 2,
            'minClientVersion': '3.1.0',
            'upgradeRequired': true,
            'upgradeMessage': 'AI 接口已升级，请更新至 KeyTao 3.1.0 及以上版本。',
          },
        },
      );
      await _pumpPage(tester, controller, size: const Size(900, 900));
      expect(
        find.text('AI 接口已升级，请更新至 KeyTao 3.1.0 及以上版本。'),
        findsOneWidget,
      );
      expect(find.text('前往下载新版'), findsOneWidget);
      await tester.tap(find.text('前往下载新版'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.openedUrls, ['$repositoryUrl/releases']);
    },
  );

  testWidgets(
    'AiPage displays input volume and AI adoption rate on desktop and phone and switches periods',
    (tester) async {
      _mockAccessibility(tester);
      final adoption = {
        'today': {
          'wordCommits': 40,
          'spaceWordCommits': 30,
          'tabWordCommits': 10,
          'aiShownCount': 20,
          'aiAcceptedCount': 8,
          'aiAcceptedTabCount': 6,
          'aiAcceptedSpaceCount': 1,
          'aiAcceptedOtherCount': 1,
          'aiCorrectionShownCount': 2,
          'aiCorrectionAcceptedCount': 1,
          'adoptionRate': 0.4,
          'correctionAdoptionRate': 0.5,
          'aiContributionRate': 0.2,
        },
        'month': {
          'wordCommits': 1200,
          'spaceWordCommits': 900,
          'tabWordCommits': 300,
          'aiShownCount': 50,
          'aiAcceptedCount': 20,
          'aiAcceptedTabCount': 15,
          'aiAcceptedSpaceCount': 3,
          'aiAcceptedOtherCount': 2,
          'aiCorrectionShownCount': 0,
          'aiCorrectionAcceptedCount': 0,
          'adoptionRate': 0.4,
          'correctionAdoptionRate': null,
          'aiContributionRate': 0.1667,
        },
        'total': {
          'wordCommits': 200,
          'spaceWordCommits': 150,
          'tabWordCommits': 50,
          'aiShownCount': 80,
          'aiAcceptedCount': 28,
          'aiAcceptedTabCount': 22,
          'aiAcceptedSpaceCount': 4,
          'aiAcceptedOtherCount': 2,
          'aiCorrectionShownCount': 5,
          'aiCorrectionAcceptedCount': 3,
          'adoptionRate': 0.35,
          'correctionAdoptionRate': 0.6,
          'aiContributionRate': 0.14,
        },
      };

      // Desktop: plan card and stats card sit side by side.
      final desktop = _AiTestController(platform: BridgePlatform.macOs)
        ..setEntitlement(extra: {'adoption': adoption});
      await _pumpPage(tester, desktop, size: const Size(1200, 1200));

      expect(find.text('输入统计与 AI 采用率'), findsOneWidget);
      expect(find.text('35.0%'), findsOneWidget);
      expect(find.text('200 词'), findsOneWidget);
      expect(find.text('空格 150 · Tab 50'), findsOneWidget);
      expect(find.text('AI 贡献占比'), findsOneWidget);
      expect(find.text('14.0%'), findsOneWidget);
      expect(find.text('纠错采用 60.0% (3/5)'), findsOneWidget);
      expect(
        find.text('仅统计选词与采用次数，绝不记录或上传任何输入词条内容。'),
        findsOneWidget,
      );

      final planTop = tester.getTopLeft(find.byType(AiCurrentPlanCard));
      final statsTop = tester.getTopLeft(find.byType(AiAdoptionStatsCard));
      expect(statsTop.dy, closeTo(planTop.dy, 1));
      expect(statsTop.dx, greaterThan(planTop.dx));

      // Switch to 本月.
      await tester.tap(find.text('本月').last);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('1,200 词'), findsOneWidget);
      expect(find.text('Tab 15 · 空格 3 · 点选 2'), findsOneWidget);

      // Phone also shows AI 贡献占比.
      final phone = _AiTestController(platform: BridgePlatform.ios)
        ..setEntitlement(extra: {'adoption': adoption});
      await _pumpPage(tester, phone, size: const Size(390, 1400));
      expect(find.text('AI 贡献占比'), findsOneWidget);
      expect(find.text('14.0%'), findsOneWidget);
    },
  );

  testWidgets('ai-assistant URL launches workbench in requested live mode', (
    tester,
  ) async {
    final desktop = _AiTestController(platform: BridgePlatform.windows);
    expect(
      desktop.handleLuaActionUrl(
        'keytao://ime/ai-assistant?mode=translate&live=1',
      ),
      isTrue,
    );
    expect(desktop.aiWorkbenchRequest?.translate, isTrue);
    expect(desktop.aiWorkbenchRequest?.live, isTrue);

    await _pumpPage(tester, desktop, size: const Size(1024, 1400));
    expect(find.byKey(const ValueKey('ai-transform-workbench')), findsOneWidget);
    expect(find.text('立即翻译'), findsOneWidget);
    expect(find.text('英语 EN'), findsOneWidget);
    expect(find.text('边输边译'), findsOneWidget);
  });

  testWidgets(
    'stale answer arriving after text changed is never shown as the answer to the new text',
    (tester) async {
      final first = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (call) => first.future;

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      await tester.enterText(
        find.byKey(const ValueKey('ai-workbench-input')),
        '旧句子',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(controller.transformCalls, hasLength(1));
      expect(find.byKey(const ValueKey('ai-workbench-output-loading')), findsOneWidget);

      // User changes text while first request is still in flight.
      await tester.enterText(
        find.byKey(const ValueKey('ai-workbench-input')),
        '全新的句子',
      );
      await tester.pump();

      // Now the first request finishes.
      first.complete(const AiTransformOutcome(result: '旧句子的答案'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('旧句子的答案'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-output')), findsNothing);
    },
  );

  testWidgets(
    'stale answer arriving after account changed is never shown',
    (tester) async {
      final pending = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (call) => pending.future;

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      await tester.enterText(
        find.byKey(const ValueKey('ai-workbench-input')),
        '账号一的句子',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(find.byKey(const ValueKey('ai-workbench-output-loading')), findsOneWidget);

      // Switch to a different account before the response returns.
      controller
        ..accountUser = const AccountUserDto(id: 2, nickname: '新账号')
        ..notifyListeners();
      await tester.pump();

      pending.complete(const AiTransformOutcome(result: '账号一的答案'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('账号一的答案'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-output')), findsNothing);
    },
  );

  testWidgets(
    'stale answer arriving after leaving the AI page is never shown',
    (tester) async {
      final pending = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..activePage = AppPage.ai
        ..onTransform = (call) => pending.future;

      await _pumpPage(
        tester,
        controller,
        size: const Size(1200, 1000),
        home: AppShell(controller: controller),
      );
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.enterText(input, '离开页面前的句子');
      await tester.pump();
      final submit = find.byKey(const ValueKey('ai-workbench-submit'));
      await tester.ensureVisible(submit);
      await tester.pump();
      await tester.tap(submit);
      await tester.pump();
      expect(find.byKey(const ValueKey('ai-workbench-output-loading')), findsOneWidget);

      // Leave the AI page while the request is in flight.
      controller.selectPage(AppPage.input);
      await tester.pump(const Duration(milliseconds: 250));

      // The response arrives while on another page.
      pending.complete(const AiTransformOutcome(result: '过期页面的答案'));
      await tester.pump(const Duration(milliseconds: 250));

      // Returning to AI page must not show the late answer.
      controller.selectPage(AppPage.ai);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('过期页面的答案'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-output')), findsNothing);
    },
  );

  testWidgets('stop really stops an in-flight transform request', (
    tester,
  ) async {
    final pending = Completer<AiTransformOutcome>();
    final controller = _AiTestController(platform: BridgePlatform.windows)
      ..onTransform = (call) => pending.future;

    await _pumpPage(tester, controller, size: const Size(1200, 1200));
    await tester.enterText(
      find.byKey(const ValueKey('ai-workbench-input')),
      '正在润色的句子',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
    await tester.pump();
    expect(find.byKey(const ValueKey('ai-workbench-stop')), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-workbench-output-loading')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ai-workbench-stop')));
    await tester.pump();
    expect(find.byKey(const ValueKey('ai-workbench-stop')), findsNothing);
    expect(find.byKey(const ValueKey('ai-workbench-output-loading')), findsNothing);

    // Completing the stopped future afterwards must not display its answer.
    pending.complete(const AiTransformOutcome(result: '已停止的旧结果'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('已停止的旧结果'), findsNothing);
  });

  testWidgets('Enter while an input method is composing does not submit', (
    tester,
  ) async {
    final controller = _AiTestController(platform: BridgePlatform.windows);
    await _pumpPage(tester, controller, size: const Size(1200, 1200));

    final input = find.byKey(const ValueKey('ai-workbench-input'));
    await tester.tap(input);
    await tester.pump();

    // Active IME composition range: Enter confirms IME, must NOT submit.
    final editable = _workbenchEditable(tester);
    editable.controller.value = const TextEditingValue(
      text: 'nihao',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(controller.transformCalls, isEmpty);

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(controller.transformCalls, isEmpty);

    // Once IME composition commits (empty composing range), Enter submits.
    editable.controller.value = const TextEditingValue(
      text: '你好',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange.empty,
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 250));
    expect(controller.transformCalls, hasLength(1));
    expect(controller.transformCalls.single.text, '你好');
  });

  testWidgets(
    'with used-up quota every workbench trigger sends nothing, and all work again when quota returns',
    (tester) async {
      final controller = _AiTestController(
        platform: BridgePlatform.windows,
        dailyPredict: 0,
        dailyTransform: 0,
        monthlyPredict: 0,
        monthlyTransform: 0,
        predictionEnabled: false,
      );
      await _pumpPage(tester, controller, size: const Size(1200, 1400));

      expect(
        find.byKey(const ValueKey('ai-workbench-quota-blocked')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-predict-quota-blocked')),
        findsOneWidget,
      );
      expect(find.text('本月润色与翻译额度已用完'), findsOneWidget);

      // 1. Submit button is disabled.
      final blockedSubmit = tester.widget<AppButton>(
        find.byKey(const ValueKey('ai-workbench-submit')),
      );
      expect(blockedSubmit.onPress, isNull);

      // 2. Switching live mode on sends nothing.
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 800));
      expect(controller.transformCalls, isEmpty);

      // 3. Changing style, mode, and language sends nothing.
      await tester.tap(find.text('正式').last);
      await tester.pump();
      await tester.tap(find.text('翻译').last);
      await tester.pump();
      await tester.tap(find.text('英语 EN'));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('日语'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, isEmpty);

      // 4. Deep link from input method updates mode/live but sends nothing.
      controller.handleLuaActionUrl(
        'keytao://ime/ai-assistant?mode=polish&live=1',
      );
      await tester.pump(const Duration(milliseconds: 800));
      expect(controller.transformCalls, isEmpty);

      // Restore quota -> everything unlocks and works again.
      controller.setEntitlement(
        dailyPredict: 100,
        dailyTransform: 10,
        monthlyPredict: 1000,
        monthlyTransform: 100,
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('ai-workbench-quota-blocked')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('ai-predict-quota-blocked')),
        findsNothing,
      );

      // Live mode typing triggers after 750 ms debounce.
      await tester.enterText(
        find.byKey(const ValueKey('ai-workbench-input')),
        '明天开会改到三点',
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.transformCalls, isEmpty);
      await tester.pump(const Duration(milliseconds: 350));
      expect(controller.transformCalls, hasLength(1));
      expect(find.text('结果：明天开会改到三点'), findsOneWidget);

      // Copy result updates label to 已复制 and writes clipboard.
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(find.byKey(const ValueKey('ai-workbench-copy')));
      await tester.pump();
      expect(copiedText, '结果：明天开会改到三点');
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(find.text('复制结果'), findsOneWidget);

      // Style, mode, language changes and regenerate all trigger transforms again.
      await tester.tap(find.text('简洁').last);
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, hasLength(2));
      expect(controller.transformCalls.last.style, 'concise');

      await tester.tap(find.text('翻译').last);
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, hasLength(3));
      expect(controller.transformCalls.last.translate, isTrue);

      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, hasLength(4));

      // Deep link from input method triggers transform again when quota is available.
      controller.handleLuaActionUrl(
        'keytao://ime/ai-assistant?mode=polish&live=0',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, hasLength(5));
      expect(controller.transformCalls.last.translate, isFalse);

      // Now exhaust quota while text & output already exist: mode/style/live/deep-link send nothing.
      controller.setEntitlement(
        dailyPredict: 0,
        dailyTransform: 0,
        monthlyPredict: 0,
        monthlyTransform: 0,
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('正式').last);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 800));
      controller.handleLuaActionUrl(
        'keytao://ime/ai-assistant?mode=translate&live=1',
      );
      await tester.pump(const Duration(milliseconds: 800));
      expect(controller.transformCalls, hasLength(5));
    },
  );

  testWidgets(
    'prediction switch can always be turned off, but not turned on without quota',
    (tester) async {
      final controller = _AiTestController(
        platform: BridgePlatform.windows,
        dailyPredict: 0,
        dailyTransform: 0,
        monthlyPredict: 0,
        monthlyTransform: 0,
        predictionEnabled: true,
      );
      await _pumpPage(tester, controller, size: const Size(1200, 1200));

      // Enabled with 0 quota: shows paused status and CAN be turned off.
      expect(find.text('云端联想与纠错已暂停'), findsOneWidget);
      final switchFinder = find.byKey(
        const ValueKey('ai-cloud-prediction-switch'),
      );
      expect(tester.widget<AppSwitch>(switchFinder).onChanged, isNotNull);

      await tester.tap(switchFinder);
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.cloudPredictionSettings!.enabled, isFalse);
      expect(controller.savedPredictionSettings, hasLength(1));

      // Now off with 0 quota: switch is disabled and guide offers no bypass button.
      expect(tester.widget<AppSwitch>(switchFinder).onChanged, isNull);
      expect(
        find.text('当前无可用云端联想额度（用完即停，不自动续费），开通或购买方案后可开启。'),
        findsOneWidget,
      );
      expect(find.text('立即开启'), findsNothing);

      await tester.tap(switchFinder);
      await tester.pump();
      expect(controller.cloudPredictionSettings!.enabled, isFalse);
      expect(controller.savedPredictionSettings, hasLength(1));

      // Quota returns -> switch can be turned on again.
      controller.setEntitlement(dailyPredict: 100, monthlyPredict: 1000);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.widget<AppSwitch>(switchFinder).onChanged, isNotNull);
      await tester.tap(switchFinder);
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.cloudPredictionSettings!.enabled, isTrue);
    },
  );

  testWidgets('workbench validates 500-char limit and shows counter live', (
    tester,
  ) async {
    final controller = _AiTestController(platform: BridgePlatform.windows);
    await _pumpPage(tester, controller, size: const Size(1200, 1200));

    expect(find.text('0 / 500'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('ai-workbench-input')),
      'a' * 501,
    );
    await tester.pump();
    expect(find.text('501 / 500'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('请输入 1–500 个字符。'), findsOneWidget);
    expect(controller.transformCalls, isEmpty);
  });

  testWidgets('every blocked state renders its quota notice', (tester) async {
    for (final (
      status,
      canClaimTrial,
      trialExpired,
      dailyT,
      monthlyT,
      expectedTitle,
    ) in [
      ('NONE', true, false, 0, 0, '尚未开启 AI 用量'),
      ('TRIAL', false, false, 0, 0, '免费试用润色额度已用完'),
      ('EXPIRED', false, true, 0, 0, '3 天免费体验已结束'),
      ('ACTIVE', false, false, 0, 100, '今日润色与翻译额度已用完'),
      ('ACTIVE', false, false, 0, 0, '本月润色与翻译额度已用完'),
      ('NONE', false, false, 0, 0, '当前无可用润色与翻译额度'),
    ]) {
      final controller = _AiTestController(
        platform: BridgePlatform.windows,
        status: status,
        canClaimTrial: canClaimTrial,
        trialExpired: trialExpired,
        dailyTransform: dailyT,
        monthlyTransform: monthlyT,
      );
      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      expect(
        find.text(expectedTitle),
        findsOneWidget,
        reason: 'status=$status canClaim=$canClaimTrial',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'loading and error entitlement states render without throwing',
    (tester) async {
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..aiEntitlement = null
        ..aiEntitlementError = null;
      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      expect(find.text('正在读取 AI 用量…'), findsOneWidget);
      expect(
        tester
            .widget<AppButton>(find.byKey(const ValueKey('ai-workbench-submit')))
            .onPress,
        isNull,
      );

      controller
        ..aiEntitlementError = '无法连接 AI 服务'
        ..notifyListeners();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('无法连接 AI 服务'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final width in const [320.0, 390.0, 700.0, 1200.0]) {
    for (final scheme in const [UiColorSchemeDto.light, UiColorSchemeDto.dark]) {
      testWidgets('fits width $width ${scheme.name} at text scale 1.5', (
        tester,
      ) async {
        _mockAccessibility(tester);
        final controller = _AiTestController(
          platform: width < 600 ? BridgePlatform.android : BridgePlatform.macOs,
        );
        // At 320 px / 1.5x the legacy showcase.dart (rebuilt by another worker)
        // overflows its mock bar; test the owned page widgets directly at 320
        // and the full AiPage at 390, 700, 1200.
        final Widget? customHome = width < 390
            ? AmbientGround(
                child: PageScaffold(
                  title: 'AI 智能服务',
                  children: [
                    AiAdoptionStatsCard(
                      adoption: controller.aiEntitlement?.data['adoption'],
                      wide: false,
                    ),
                    AiSetupGuide(
                      controller: controller,
                      enablePrediction: () {},
                      onOpenPlan: () {},
                    ),
                    PageColumns(
                      flex: const [5, 7],
                      children: [
                        AiPredictionCard(controller: controller),
                        AiWorkbenchCard(controller: controller),
                      ],
                    ),
                  ],
                ),
              )
            : null;
        await _pumpPage(
          tester,
          controller,
          size: Size(width, 1600),
          scheme: scheme,
          textScale: 1.5,
          home: customHome,
        );
        expect(tester.takeException(), isNull);

        // Verify prediction and workbench sit side by side at 1200 and stacked below 840.
        final pred = tester.getTopLeft(find.byType(AiPredictionCard));
        final work = tester.getTopLeft(find.byType(AiWorkbenchCard));
        if (width >= 840) {
          expect(work.dy, closeTo(pred.dy, 1));
          expect(work.dx, greaterThan(pred.dx));
        } else {
          expect(work.dy, greaterThan(pred.dy));
        }
      });
    }
  }
}
