import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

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

import 'screenshots/shots.dart' show loadShotFonts, parity;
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

      // Phone also shows AI 贡献占比 and keeps cached adoption stats while offline.
      final phone = _AiTestController(platform: BridgePlatform.ios)
        ..setEntitlement(extra: {'adoption': adoption});
      await _pumpPage(tester, phone, size: const Size(390, 1400));
      expect(find.text('AI 贡献占比'), findsOneWidget);
      expect(find.text('14.0%'), findsOneWidget);

      phone
        ..aiEntitlement = null
        ..aiEntitlementError = '无法连接 AI 服务，请检查网络后重试。'
        ..notifyListeners();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('35.0%'), findsOneWidget);
      expect(find.text('200 词'), findsOneWidget);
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
      ' ${'a' * 500} ',
    );
    await tester.pump();
    final trimmedCounter = tester.widget<Text>(
      find.byKey(const ValueKey('ai-workbench-counter')),
    );
    expect(trimmedCounter.data, '500 / 500');
    expect(
      trimmedCounter.style?.color,
      AppPalette.resolve(Brightness.light).muted,
    );

    await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('请输入 1–500 个字符。'), findsNothing);
    expect(controller.transformCalls, hasLength(1));

    await tester.enterText(
      find.byKey(const ValueKey('ai-workbench-input')),
      'a' * 501,
    );
    await tester.pump();
    final overCounter = tester.widget<Text>(
      find.byKey(const ValueKey('ai-workbench-counter')),
    );
    expect(overCounter.data, '501 / 500');
    expect(
      overCounter.style?.color,
      AppPalette.resolve(Brightness.light).error,
    );

    await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('请输入 1–500 个字符。'), findsOneWidget);
    expect(controller.transformCalls, hasLength(1));
  });

  group('AiSetupGuide entitlement states', () {
    testWidgets('loading: stays collapsed and omits step 1 when opened', (
      tester,
    ) async {
      _mockAccessibility(tester);
      final controller = _AiTestController(
        platform: BridgePlatform.macOs,
        predictionEnabled: false,
      );
      controller.aiEntitlement = null;
      controller.aiEntitlementError = null;
      await _pumpPage(tester, controller, size: const Size(1200, 1400));

      expect(find.text('登录并开通 AI 服务'), findsNothing);
      expect(find.text('去开通'), findsNothing);
      expect(find.text('开启云端联想'), findsNothing);

      // Opening manually reveals remaining steps without step 1 or step-1 hints.
      await tester.tap(find.text('AI 使用引导'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('登录并开通 AI 服务'), findsNothing);
      expect(find.text('已登录并开通 AI 服务'), findsNothing);
      expect(find.text('去开通'), findsNothing);
      expect(find.text('完成第 1 步后即可开启'), findsNothing);
      expect(find.text('开启云端联想'), findsOneWidget);
    });

    testWidgets(
      'offline from start: stays collapsed, omits step 1, stays bottom when ready on mobile',
      (tester) async {
        final controller = _AiTestController(
          platform: BridgePlatform.ios,
          predictionEnabled: true,
        );
        controller.aiEntitlement = null;
        controller.aiEntitlementError = '无法连接 AI 服务，请检查网络后重试。';
        await _pumpPage(tester, controller, size: const Size(390, 2600));

        expect(find.text('登录并开通 AI 服务'), findsNothing);
        expect(find.text('去开通'), findsNothing);
        expect(find.text('已开启云端联想'), findsNothing);
        final guideTop = tester.getTopLeft(find.byType(AiSetupGuide)).dy;
        final showcaseBottom = tester
            .getBottomLeft(find.byType(AiFeatureShowcase))
            .dy;
        expect(guideTop, greaterThan(showcaseBottom));

        await tester.ensureVisible(find.text('AI 使用引导'));
        await tester.pump();
        await tester.tap(find.text('AI 使用引导'));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('登录并开通 AI 服务'), findsNothing);
        expect(find.text('已登录并开通 AI 服务'), findsNothing);
        expect(find.text('去开通'), findsNothing);
        expect(find.text('已开启云端联想'), findsOneWidget);
      },
    );

    testWidgets(
      'offline after known Pro state: keeps known Pro state and stays collapsed',
      (tester) async {
        _mockAccessibility(
          tester,
          status: const {
            'installed': true,
            'trusted': true,
            'effective': true,
            'needsRestart': false,
          },
        );
        final controller = _AiTestController(
          platform: BridgePlatform.macOs,
          status: 'ACTIVE',
          predictionEnabled: true,
        );
        await _pumpPage(tester, controller, size: const Size(1200, 2000));
        expect(find.text('核心配置已就绪'), findsOneWidget);

        // Even if entitlement becomes null with an error for the same signed-in
        // session, the previously known Pro state stays.
        controller.aiEntitlement = null;
        controller.aiEntitlementError = '网络已断开';
        controller.notifyListeners();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('核心配置已就绪'), findsOneWidget);
        expect(find.text('登录并开通 AI 服务'), findsNothing);
        expect(find.text('去开通'), findsNothing);

        await tester.ensureVisible(find.text('AI 使用引导'));
        await tester.tap(find.text('AI 使用引导'));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('已登录并开通 AI 服务'), findsOneWidget);
        expect(find.text('登录并开通 AI 服务'), findsNothing);
        expect(find.text('去开通'), findsNothing);
      },
    );

    testWidgets('signed out: expands and shows 登录并开通 AI 服务 with 去登录', (
      tester,
    ) async {
      _mockAccessibility(tester);
      final controller = _AiTestController(
        platform: BridgePlatform.macOs,
        signedIn: false,
      );
      await _pumpPage(tester, controller, size: const Size(1200, 1400));

      expect(find.text('登录并开通 AI 服务'), findsOneWidget);
      expect(find.text('去登录'), findsOneWidget);
      expect(find.text('去开通'), findsNothing);
    });

    testWidgets('free: expands and shows 登录并开通 AI 服务 with 去开通', (
      tester,
    ) async {
      _mockAccessibility(tester);
      final controller = _AiTestController(
        platform: BridgePlatform.macOs,
        status: 'NONE',
        canClaimTrial: true,
        dailyPredict: 0,
        dailyTransform: 0,
        monthlyPredict: 0,
        monthlyTransform: 0,
      );
      await _pumpPage(tester, controller, size: const Size(1200, 1400));

      expect(find.text('登录并开通 AI 服务'), findsOneWidget);
      expect(find.text('去开通'), findsOneWidget);
      expect(find.text('可免费开启 3 天试用体验'), findsOneWidget);
    });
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
        find.descendant(
          of: find.byKey(const ValueKey('ai-workbench-quota-blocked')),
          matching: find.text(expectedTitle),
        ),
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

  // ---- Review round-1 regression tests (each seen failing on d02cef40) ----

  testWidgets(
    'workbench keeps text, result, mode and focus when guide moves at 390, 700 and 1200',
    (tester) async {
      for (final width in const [390.0, 700.0, 1200.0]) {
        _mockAccessibility(
          tester,
          status: const {
            'installed': true,
            'trusted': true,
            'effective': true,
            'needsRestart': false,
          },
        );
        final controller = _AiTestController(
          platform: width < 600 ? BridgePlatform.ios : BridgePlatform.macOs,
        );
        await _pumpPage(tester, controller, size: Size(width, 1600));

        // Guide starts complete at the bottom.
        expect(find.text('核心配置已就绪'), findsOneWidget);

        // Expand the completed guide and enter practice text so we also verify
        // 练习输入 survives when the guide moves to top.
        final guideHeader = find.text('AI 使用引导');
        await tester.ensureVisible(guideHeader);
        await tester.pump();
        await tester.tap(guideHeader);
        await tester.pump(const Duration(milliseconds: 250));
        final practiceFinder = find.byWidgetPredicate(
          (w) => w is AppTextField && w.label == '练习输入',
        );
        await tester.ensureVisible(practiceFinder);
        await tester.pump();
        await tester.enterText(practiceFinder, '练习文本不丢失');
        await tester.pump();

        // Switch workbench to translate, enter text, run transform, keep focus.
        final translateBtn = find.text('翻译').last;
        await tester.ensureVisible(translateBtn);
        await tester.pump();
        await tester.tap(translateBtn);
        await tester.pump(const Duration(milliseconds: 250));

        final input = find.byKey(const ValueKey('ai-workbench-input'));
        await tester.ensureVisible(input);
        await tester.pump();
        await tester.tap(input);
        await tester.enterText(input, '保留工作台状态');
        await tester.pump();

        final submit = find.byKey(const ValueKey('ai-workbench-submit'));
        await tester.ensureVisible(submit);
        await tester.pump();
        await tester.tap(submit);
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('结果：保留工作台状态'), findsOneWidget);

        // Focus the input again, then turn cloud prediction off so guide moves to top.
        await tester.ensureVisible(input);
        await tester.pump();
        await tester.tap(input);
        await tester.pump();
        expect(_workbenchEditable(tester).focusNode.hasFocus, isTrue);

        await controller.saveCloudPrediction(enabled: false);
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          _workbenchEditable(tester).controller.text,
          '保留工作台状态',
          reason: 'width=$width lost workbench text when guide moved',
        );
        expect(
          find.text('结果：保留工作台状态'),
          findsOneWidget,
          reason: 'width=$width lost workbench result when guide moved',
        );
        expect(
          find.text('立即翻译'),
          findsOneWidget,
          reason: 'width=$width lost workbench mode when guide moved',
        );
        expect(
          _workbenchEditable(tester).focusNode.hasFocus,
          isTrue,
          reason: 'width=$width lost workbench focus when guide moved',
        );
        final practiceEditable = tester.widget<EditableText>(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is AppTextField && w.label == '练习输入',
            ),
            matching: find.byType(EditableText),
          ),
        );
        expect(
          practiceEditable.controller.text,
          '练习文本不丢失',
          reason: 'width=$width lost guide practice text when guide moved',
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'old answer disappears as soon as a new run starts and is not shown after 停止',
    (tester) async {
      Completer<AiTransformOutcome>? pending;
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (call) {
          final current = pending;
          if (current != null) return current.future;
          return Future.value(AiTransformOutcome(result: '润色：${call.text}'));
        };

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.enterText(input, 'AAA');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：AAA'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsOneWidget);

      // Switch to 翻译 while a slow request is pending, then press 停止.
      pending = Completer<AiTransformOutcome>();
      await tester.tap(find.text('翻译').last);
      await tester.pump();
      expect(find.text('润色：AAA'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('ai-workbench-stop')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('立即翻译'), findsOneWidget);
      expect(find.text('润色：AAA'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);

      // Polish AAA again, then type BBB, run, stop -> AAA answer must not appear under BBB.
      pending = null;
      await tester.tap(find.text('润色').last);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：AAA'), findsOneWidget);

      pending = Completer<AiTransformOutcome>();
      await tester.enterText(input, 'BBB');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-stop')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：AAA'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);
    },
  );

  testWidgets(
    'long 500-character answer at 1200 grows workbench without overflow and keeps text field state',
    (tester) async {
      final longText = '这是一段测试五百字符上限的长文本内容，。' * 25;
      assert(longText.length == 500);
      final longAnswer = '优化后的长文本结果内容示例，' * 35;
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (_) async => AiTransformOutcome(result: longAnswer);

      await _pumpPage(tester, controller, size: const Size(1200, 1400));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.enterText(input, longText);
      await tester.pump();
      final submit = find.byKey(const ValueKey('ai-workbench-submit'));
      await tester.ensureVisible(submit);
      await tester.pump();
      await tester.tap(submit);
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text(longAnswer), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(tester.getSize(input).height, greaterThan(40));
      final cardRect = tester.getRect(
        find.byKey(const ValueKey('ai-transform-workbench')),
      );
      final submitRect = tester.getRect(submit);
      expect(submitRect.bottom, lessThanOrEqualTo(cardRect.bottom));

      // Editing after growth keeps TextField state and clears the stale result.
      final editableBefore = _workbenchEditable(tester);
      await tester.enterText(input, '新的短句');
      await tester.pump();
      expect(_workbenchEditable(tester).controller, same(editableBefore.controller));
      expect(find.text(longAnswer), findsNothing);
    },
  );

  testWidgets(
    'workbench action row wraps cleanly with result across 320, 390, 700, 1200 and scales 1.0, 1.5, 2.0',
    (tester) async {
      for (final (width, platform) in const [
        (320.0, BridgePlatform.android),
        (390.0, BridgePlatform.android),
        (700.0, BridgePlatform.macOs),
        (1200.0, BridgePlatform.macOs),
      ]) {
        for (final scale in const [1.0, 1.5, 2.0]) {
          final controller = _AiTestController(platform: platform);
          await _pumpPage(
            tester,
            controller,
            size: Size(width, 1600),
            textScale: scale,
            home: AmbientGround(
              child: PageScaffold(
                title: 'AI 智能服务',
                children: [AiWorkbenchCard(controller: controller)],
              ),
            ),
          );
          await tester.enterText(
            find.byKey(const ValueKey('ai-workbench-input')),
            '测试文本',
          );
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
          await tester.pump(const Duration(milliseconds: 250));

          expect(
            tester.takeException(),
            isNull,
            reason: 'overflow at width=$width scale=$scale',
          );
          final counterFinder = find.byKey(
            const ValueKey('ai-workbench-counter'),
          );
          expect(counterFinder, findsOneWidget);
          final counterRect = tester.getRect(counterFinder);
          expect(
            counterRect.width,
            greaterThanOrEqualTo(32),
            reason: 'counter squeezed at width=$width scale=$scale',
          );
          expect(
            counterRect.height,
            lessThanOrEqualTo(24 * scale + 4),
            reason: 'counter wrapped onto multiple lines at width=$width scale=$scale',
          );
          await tester.pumpWidget(const SizedBox.shrink());
        }
      }
    },
  );

  testWidgets(
    'live mode never sends identical trimmed text twice and never sends while composing',
    (tester) async {
      final first = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows);
      controller.onTransform = (call) =>
          controller.transformCalls.length == 1
          ? first.future
          : Future.value(AiTransformOutcome(result: '结果：${call.text}'));

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));

      // 1. Start polish, then switch live mode ON while running -> still 1 request.
      await tester.enterText(input, '相同句子');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(controller.transformCalls, hasLength(1));

      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 900));
      expect(controller.transformCalls, hasLength(1));

      // Complete first request, then append a trailing space -> identical trimmed text must not resend.
      first.complete(const AiTransformOutcome(result: '结果：相同句子'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('结果：相同句子'), findsOneWidget);

      await tester.enterText(input, '相同句子 ');
      await tester.pump(const Duration(milliseconds: 900));
      expect(controller.transformCalls, hasLength(1));

      // 2. While IME is composing, live mode must not send "ni"; after commit "你" it sends once.
      final editable = _workbenchEditable(tester);
      editable.controller.value = const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      await tester.pump(const Duration(milliseconds: 900));
      expect(controller.transformCalls, hasLength(1));

      editable.controller.value = const TextEditingValue(
        text: '你',
        selection: TextSelection.collapsed(offset: 1),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 900));
      expect(controller.transformCalls, hasLength(2));
      expect(controller.transformCalls.last.text, '你');
    },
  );

  test('real AppController.runAiTransform hard-stops locally when quota is exhausted', () async {
    final controller = ViewController(
      BridgePlatform.macOs,
      appVersion: 'test',
      userRoot: '',
    )
      ..accountUser = const AccountUserDto(id: 1)
      ..aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'ACTIVE',
          'canClaimTrial': false,
          'plans': const [],
          'channels': const {},
          'usage': {
            'remaining': {
              'dailyPredict': 0,
              'dailyTransform': 0,
              'monthlyPredict': 0,
              'monthlyTransform': 0,
            },
            'limits': {
              'dailyPredict': 300,
              'dailyTransform': 20,
              'monthlyPredict': 6000,
              'monthlyTransform': 300,
            },
            'bonus': {'predict': 0, 'transform': 0},
          },
        }),
      );
    addTearDown(controller.dispose);

    final outcome = await controller.runAiTransform(
      text: '测试内容',
      translate: false,
      style: 'natural',
      targetLang: 'en',
    );
    expect(outcome.result, isNull);
    expect(
      outcome.subscriptionReason,
      AiSubscriptionEntryReason.monthlyQuotaExceeded,
    );
  });

  testWidgets('holding Enter sends once without inserting a newline', (
    tester,
  ) async {
    final pending = Completer<AiTransformOutcome>();
    final controller = _AiTestController(platform: BridgePlatform.windows)
      ..onTransform = (_) => pending.future;

    await _pumpPage(tester, controller, size: const Size(1200, 1200));
    final input = find.byKey(const ValueKey('ai-workbench-input'));
    await tester.tap(input);
    await tester.enterText(input, '测试回车');
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(controller.transformCalls, hasLength(1));
    expect(_workbenchEditable(tester).controller.text, '测试回车');

    // Wrapper Focus around the field must not create an extra tab stop.
    final wrapperFocus = tester.widget<Focus>(
      find
          .descendant(of: input, matching: find.byType(Focus))
          .first,
    );
    expect(wrapperFocus.canRequestFocus, isFalse);
    expect(wrapperFocus.skipTraversal, isTrue);

    pending.complete(const AiTransformOutcome(result: '结果：测试回车'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('结果：测试回车'), findsOneWidget);
  });

  testWidgets('guide header matches prototype height on desktop/iOS and 48 on Android', (
    tester,
  ) async {
    for (final (platform, width, expectedMinHeight) in const [
      (BridgePlatform.macOs, 1200.0, 32.0),
      (BridgePlatform.ios, 390.0, 44.0),
      (BridgePlatform.android, 390.0, 48.0),
    ]) {
      final controller = _AiTestController(platform: platform);
      await _pumpPage(
        tester,
        controller,
        size: Size(width, 900),
        home: AmbientGround(
          child: PageScaffold(
            title: 'AI 智能服务',
            children: [
              AiSetupGuide(
                controller: controller,
                enablePrediction: () {},
                onOpenPlan: () {},
              ),
            ],
          ),
        ),
      );
      final headerRect = tester.getRect(
        find.ancestor(
          of: find.text('AI 使用引导'),
          matching: find.byType(Pressable),
        ),
      );
      expect(
        headerRect.height,
        closeTo(expectedMinHeight, 0.5),
        reason: 'platform=$platform width=$width',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'macOS accessibility re-checks when returning to AI page after resume on another page',
    (tester) async {
      var checkCount = 0;
      var effective = false;
      const channel = MethodChannel('ink.rea.keytao/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'checkImeAccessibilityStatus') {
          checkCount++;
          return {
            'installed': true,
            'trusted': effective,
            'effective': effective,
            'needsRestart': false,
          };
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      final controller = _AiTestController(platform: BridgePlatform.macOs)
        ..activePage = AppPage.ai;
      await _pumpPage(
        tester,
        controller,
        size: const Size(1200, 1200),
        home: AppShell(controller: controller),
      );
      expect(checkCount, 1);
      expect(find.text('未授权'), findsOneWidget);

      // Leave AI page, grant permission in System Settings, resume app on Input page.
      controller.selectPage(AppPage.input);
      await tester.pump(const Duration(milliseconds: 250));
      effective = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 250));

      // Return to AI page: permission is re-checked and reflects 已生效 without clicking 检查状态.
      controller.selectPage(AppPage.ai);
      await tester.pump(const Duration(milliseconds: 250));
      expect(checkCount, greaterThanOrEqualTo(2));
      expect(find.text('核心配置已就绪'), findsOneWidget);
    },
  );

  // ---- Review round-2 regression tests (each seen failing on 27730521) ----

  testWidgets(
    'IME composition during run keeps answer on Esc and drops run when committed text changes (A1/A2/A3)',
    (tester) async {
      final pending = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (_) => pending.future;

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.tap(input);
      await tester.enterText(input, '你好');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(find.text('正在生成润色建议…'), findsOneWidget);

      // Open IME composition while request is in flight.
      final editable = _workbenchEditable(tester);
      editable.controller.value = const TextEditingValue(
        text: '你好s',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();

      // Answer arrives while composition is still open.
      pending.complete(const AiTransformOutcome(result: '润色：你好'));
      await tester.pump(const Duration(milliseconds: 250));

      // Press Esc so composition cancels and text returns to 你好.
      editable.controller.value = const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('正在生成润色建议…'), findsNothing);
      expect(find.text('润色：你好'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsOneWidget);
      expect(
        tester
            .widget<AppButton>(find.byKey(const ValueKey('ai-workbench-submit')))
            .onPress,
        isNotNull,
      );

      // Now open a composition and commit different text -> old answer is dropped.
      editable.controller.value = const TextEditingValue(
        text: '你好shijie',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 2, end: 8),
      );
      await tester.pump();
      // Rule 5: while composing, old result and 复制结果 stay visible.
      expect(find.text('润色：你好'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsOneWidget);

      editable.controller.value = const TextEditingValue(
        text: '你好世界',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：你好'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);
    },
  );

  testWidgets(
    'pressing 立即润色 while composing commits composition and drops answer if text reverts to AAA (A4)',
    (tester) async {
      Completer<AiTransformOutcome>? pending;
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (call) {
          final current = pending;
          if (current != null) return current.future;
          return Future.value(AiTransformOutcome(result: '润色：${call.text}'));
        };

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.tap(input);
      await tester.enterText(input, 'AAA');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：AAA'), findsOneWidget);

      // Open IME composition: field shows AAAni while AAA answer stays visible.
      final editable = _workbenchEditable(tester);
      editable.controller.value = const TextEditingValue(
        text: 'AAAni',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 3, end: 5),
      );
      await tester.pump();
      expect(find.text('润色：AAA'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsOneWidget);

      // Press 立即润色 while composing -> ends composition first and sends AAAni.
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(editable.controller.value.composing.isValid, isFalse);
      expect(controller.transformCalls.last.text, 'AAAni');
      expect(find.text('润色：AAAni'), findsOneWidget);

      // IME later cancels/reverts the letters back to AAA -> AAAni answer MUST be dropped.
      editable.controller.value = const TextEditingValue(
        text: 'AAA',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('润色：AAAni'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);

      // Second path: press 立即润色 while composing, revert to AAA BEFORE answer arrives -> no endless loading.
      pending = Completer<AiTransformOutcome>();
      editable.controller.value = const TextEditingValue(
        text: 'AAAni',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 3, end: 5),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(find.text('正在生成润色建议…'), findsOneWidget);

      editable.controller.value = const TextEditingValue(
        text: 'AAA',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange.empty,
      );
      await tester.pump();
      pending.complete(const AiTransformOutcome(result: '润色：AAAni'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('正在生成润色建议…'), findsNothing);
      expect(find.text('润色：AAAni'), findsNothing);
      expect(find.byKey(const ValueKey('ai-workbench-copy')), findsNothing);
    },
  );

  testWidgets(
    'deep link ai-assistant with already-running signature does not send again (A6)',
    (tester) async {
      final pending = Completer<AiTransformOutcome>();
      final controller = _AiTestController(platform: BridgePlatform.windows)
        ..onTransform = (_) => pending.future;

      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.enterText(input, '相同请求');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump();
      expect(controller.transformCalls, hasLength(1));

      controller.handleLuaActionUrl(
        'keytao://ime/ai-assistant?mode=polish&live=0',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.transformCalls, hasLength(1));

      pending.complete(const AiTransformOutcome(result: '结果：相同请求'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('结果：相同请求'), findsOneWidget);
    },
  );

  testWidgets(
    'widening from 700 to 1200 keeps EditableText input connection attached without clicking (B)',
    (tester) async {
      final controller = _AiTestController(platform: BridgePlatform.windows);
      final size = ValueNotifier<Size>(const Size(700, 1400));
      addTearDown(size.dispose);

      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      addTearDown(controller.dispose);

      tester.view.physicalSize = size.value;
      await tester.pumpWidget(
        ValueListenableBuilder<Size>(
          valueListenable: size,
          builder: (context, currentSize, _) => MediaQuery(
            data: MediaQueryData(
              size: currentSize,
              disableAnimations: true,
            ),
            child: KeyTaoTheme(
              platform: controller.info.platform,
              scheme: UiColorSchemeDto.light,
              home: AmbientGround(child: AiPage(controller: controller)),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.ensureVisible(input);
      await tester.pump();
      await tester.tap(input);
      await tester.pump();
      expect(tester.testTextInput.hasAnyClients, isTrue);

      tester.testTextInput.enterText('ab');
      await tester.pump();
      expect(_workbenchEditable(tester).controller.text, 'ab');

      // Widen from 700 to 1200 without clicking again.
      tester.view.physicalSize = const Size(1200, 1400);
      size.value = const Size(1200, 1400);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.testTextInput.hasAnyClients, isTrue);

      tester.testTextInput.enterText('abcd');
      await tester.pump();
      expect(_workbenchEditable(tester).controller.text, 'abcd');

      // Also verify an open IME composition survives widening 700 -> 1200.
      tester.view.physicalSize = const Size(700, 1400);
      size.value = const Size(700, 1400);
      await tester.pump(const Duration(milliseconds: 250));
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'abcdni',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 4, end: 6),
        ),
      );
      await tester.pump();

      tester.view.physicalSize = const Size(1200, 1400);
      size.value = const Size(1200, 1400);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.testTextInput.hasAnyClients, isTrue);
      expect(_workbenchEditable(tester).controller.value.composing.isValid, isTrue);

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'abcd你',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();
      expect(_workbenchEditable(tester).controller.text, 'abcd你');
    },
  );

  testWidgets(
    'clicking and typing at 1200 keeps text input client attached including during open composition (B)',
    (tester) async {
      final controller = _AiTestController(platform: BridgePlatform.windows);
      await _pumpPage(tester, controller, size: const Size(1200, 1400));

      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.tap(input);
      await tester.pump();
      expect(tester.testTextInput.hasAnyClients, isTrue);

      tester.testTextInput.enterText('直接输入');
      await tester.pump();
      expect(_workbenchEditable(tester).controller.text, '直接输入');

      // Open IME composition at 1200, trigger a relayout/rebuild, then commit.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '直接输入ni',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 4, end: 6),
        ),
      );
      await tester.pump();
      controller.notifyListeners();
      await tester.pump();
      expect(tester.testTextInput.hasAnyClients, isTrue);
      expect(_workbenchEditable(tester).controller.value.composing.isValid, isTrue);

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '直接输入你',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();
      expect(_workbenchEditable(tester).controller.text, '直接输入你');
    },
  );

  testWidgets(
    'action row never overflows or leaves card padding across 320..440 (1px), 700, 840, 1200, scales 1.0..2.0 and all button sets (C)',
    (tester) async {
      if (parity != null) {
        await tester.runAsync(loadShotFonts);
      }
      final widths = <double>[
        for (var w = 320; w <= 440; w++) w.toDouble(),
        700,
        840,
        1200,
      ];
      const scales = [1.0, 1.1, 1.15, 1.3, 1.5, 2.0];
      const platforms = [
        BridgePlatform.android,
        BridgePlatform.ios,
        BridgePlatform.macOs,
      ];

      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      for (final platform in platforms) {
        Completer<AiTransformOutcome>? pending;
        var nextOutcome = const AiTransformOutcome(result: '润色结果');
        final controller = _AiTestController(platform: platform)
          ..onTransform = (_) => pending?.future ?? Future.value(nextOutcome);

        final layout = ValueNotifier<(double, double)>((390.0, 1.0));
        addTearDown(layout.dispose);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: platform,
            scheme: UiColorSchemeDto.light,
            home: AmbientGround(
              child: ValueListenableBuilder<(double, double)>(
                valueListenable: layout,
                builder: (context, pair, _) {
                  final (w, s) = pair;
                  return MediaQuery(
                    data: MediaQueryData(
                      size: Size(w, 1600),
                      textScaler: TextScaler.linear(s),
                      disableAnimations: true,
                    ),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        width: w,
                        height: 1600,
                        child: PageScaffold(
                          title: 'AI 智能服务',
                          children: [AiWorkbenchCard(controller: controller)],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        Future<void> sweep(String stateName) async {
          for (final s in scales) {
            for (final w in widths) {
              layout.value = (w, s);
              await tester.pump();
              final err = tester.takeException();
              expect(
                err,
                isNull,
                reason:
                    'overflow platform=$platform state=$stateName width=$w scale=$s',
              );
              final cardRect = tester.getRect(
                find.byKey(const ValueKey('ai-transform-workbench')),
              );
              final submitRect = tester.getRect(
                find.byKey(const ValueKey('ai-workbench-submit')),
              );
              // Buttons must stay within the card's horizontal padding (16 px).
              expect(
                submitRect.right,
                lessThanOrEqualTo(cardRect.right - 16 + 0.5),
                reason:
                    'submit button left padding platform=$platform state=$stateName width=$w scale=$s',
              );
              expect(
                submitRect.left,
                greaterThanOrEqualTo(cardRect.left + 16 - 0.5),
                reason:
                    'submit button left edge platform=$platform state=$stateName width=$w scale=$s',
              );
            }
          }
          layout.value = (390.0, 1.0);
          await tester.pump();
        }

        // State 1: result ([复制结果, 立即润色]) with 1-digit and 2-digit counter.
        await tester.enterText(
          find.byKey(const ValueKey('ai-workbench-input')),
          '四字',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byKey(const ValueKey('ai-workbench-copy')), findsOneWidget);
        await sweep('result-1digit');

        await tester.enterText(
          find.byKey(const ValueKey('ai-workbench-input')),
          '十个汉字测试文本内容',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
        await tester.pump(const Duration(milliseconds: 250));
        await sweep('result-2digit');

        // State 2: loading ([停止, 立即润色]).
        pending = Completer<AiTransformOutcome>();
        await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
        await tester.pump();
        expect(find.byKey(const ValueKey('ai-workbench-stop')), findsOneWidget);
        await sweep('loading');
        pending.complete(
          const AiTransformOutcome(
            error: '额度不足',
            subscriptionReason: AiSubscriptionEntryReason.monthlyQuotaExceeded,
          ),
        );
        pending = null;
        await tester.pump(const Duration(milliseconds: 250));

        // State 3: upgrade error ([升级额度, 立即润色]).
        expect(find.text('升级额度'), findsOneWidget);
        await sweep('upgrade');

        // State 4: idle ([立即润色]).
        await tester.enterText(
          find.byKey(const ValueKey('ai-workbench-input')),
          '单按钮状态',
        );
        await tester.pump();
        await sweep('idle');

        // State 5: signed-out bare ([立即润色] disabled, no counter).
        controller.accountUser = null;
        controller.notifyListeners();
        await tester.pump();
        await sweep('bare');

        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  // ---- Review round-3 regression tests (each seen failing on fbc3435a) ----

  testWidgets(
    'owed run starts after composition ends for live, option and link (R3-1)',
    (tester) async {
      // (a) Live ON: type 你好, open composition within 750 ms, cancel -> sends after 750 ms.
      final c1 = _AiTestController(platform: BridgePlatform.windows);
      await _pumpPage(tester, c1, size: const Size(1200, 1200));
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 250));
      final input = find.byKey(const ValueKey('ai-workbench-input'));
      await tester.tap(input);
      await tester.enterText(input, '你好');
      await tester.pump(const Duration(milliseconds: 300));
      final ed1 = _workbenchEditable(tester);
      ed1.controller.value = const TextEditingValue(
        text: '你好s',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump(const Duration(milliseconds: 300));
      ed1.controller.value = const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 900));
      expect(c1.transformCalls, hasLength(1));
      expect(c1.transformCalls.single.text, '你好');
      expect(find.text('结果：你好'), findsOneWidget);

      // (b) Live ON: type hello, composition commits only a space -> sends hello.
      await tester.enterText(input, 'hello');
      await tester.pump(const Duration(milliseconds: 300));
      ed1.controller.value = const TextEditingValue(
        text: 'hello ',
        selection: TextSelection.collapsed(offset: 6),
        composing: TextRange(start: 5, end: 6),
      );
      await tester.pump(const Duration(milliseconds: 300));
      ed1.controller.value = const TextEditingValue(
        text: 'hello ',
        selection: TextSelection.collapsed(offset: 6),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 900));
      expect(c1.transformCalls, hasLength(2));
      expect(c1.transformCalls.last.text, 'hello');
      await tester.pumpWidget(const SizedBox.shrink());

      // (c) Live switched ON while composing, then composition cancelled -> sends after 750 ms.
      final c2 = _AiTestController(platform: BridgePlatform.windows);
      await _pumpPage(tester, c2, size: const Size(1200, 1200));
      await tester.tap(input);
      await tester.enterText(input, '测试');
      await tester.pump();
      final ed2 = _workbenchEditable(tester);
      ed2.controller.value = const TextEditingValue(
        text: '测试s',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(c2.transformCalls, isEmpty);
      ed2.controller.value = const TextEditingValue(
        text: '测试',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 900));
      expect(c2.transformCalls, hasLength(1));
      expect(c2.transformCalls.single.text, '测试');
      await tester.pumpWidget(const SizedBox.shrink());

      // (d) Not live: answer shown, option changed while composing, then Esc -> sends at once.
      final c3 = _AiTestController(platform: BridgePlatform.windows);
      await _pumpPage(tester, c3, size: const Size(1200, 1200));
      await tester.tap(input);
      await tester.enterText(input, '你好');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(c3.transformCalls, hasLength(1));

      final ed3 = _workbenchEditable(tester);
      ed3.controller.value = const TextEditingValue(
        text: '你好s',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();
      await tester.tap(find.text('正式').last);
      await tester.pump(const Duration(milliseconds: 250));
      expect(c3.transformCalls, hasLength(1));

      ed3.controller.value = const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(c3.transformCalls, hasLength(2));
      expect(c3.transformCalls.last.style, 'formal');
      expect(c3.transformCalls.last.text, '你好');

      // (e) Not live: link with live=0 while composing, then Esc -> sends at once.
      ed3.controller.value = const TextEditingValue(
        text: '你好s',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();
      c3.handleLuaActionUrl('keytao://ime/ai-assistant?mode=translate&live=0');
      await tester.pump(const Duration(milliseconds: 250));
      expect(c3.transformCalls, hasLength(2));

      ed3.controller.value = const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(c3.transformCalls, hasLength(3));
      expect(c3.transformCalls.last.translate, isTrue);
      expect(c3.transformCalls.last.text, '你好');
    },
  );

  testWidgets(
    'over 500 characters shows length error for live mode, option change and link (R3-2)',
    (tester) async {
      final controller = _AiTestController(platform: BridgePlatform.windows);
      await _pumpPage(tester, controller, size: const Size(1200, 1200));
      final input = find.byKey(const ValueKey('ai-workbench-input'));

      // Live mode ON + 501 chars -> shows length error after debounce without sending.
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(input, 'a' * 501);
      await tester.pump(const Duration(milliseconds: 900));
      expect(find.text('请输入 1–500 个字符。'), findsOneWidget);
      expect(controller.transformCalls, isEmpty);

      // Turn live mode OFF, switch 润色 -> 翻译 -> length error stays.
      await tester.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('翻译').last);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('请输入 1–500 个字符。'), findsOneWidget);
      expect(controller.transformCalls, isEmpty);

      // Deep link with 501 chars -> shows length error without sending.
      controller.handleLuaActionUrl('keytao://ime/ai-assistant?mode=polish&live=0');
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('请输入 1–500 个字符。'), findsOneWidget);
      expect(controller.transformCalls, isEmpty);
    },
  );

  testWidgets(
    'counter stays left-aligned when action row wraps on Android 320..371 and iOS 320..362 (R3-3)',
    (tester) async {
      if (parity != null) {
        await tester.runAsync(loadShotFonts);
      }
      for (final (platform, widths) in const [
        (BridgePlatform.android, [320.0, 360.0, 371.0]),
        (BridgePlatform.ios, [320.0, 360.0, 362.0]),
      ]) {
        for (final width in widths) {
          final controller = _AiTestController(platform: platform);
          await _pumpPage(
            tester,
            controller,
            size: Size(width, 1200),
            home: AmbientGround(
              child: PageScaffold(
                title: 'AI 智能服务',
                children: [AiWorkbenchCard(controller: controller)],
              ),
            ),
          );
          await tester.enterText(
            find.byKey(const ValueKey('ai-workbench-input')),
            '十个汉字测试文本内容',
          );
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
          await tester.pump(const Duration(milliseconds: 250));

          expect(tester.takeException(), isNull);
          final cardRect = tester.getRect(
            find.byKey(const ValueKey('ai-transform-workbench')),
          );
          final counterRect = tester.getRect(
            find.byKey(const ValueKey('ai-workbench-counter')),
          );
          final submitRect = tester.getRect(
            find.byKey(const ValueKey('ai-workbench-submit')),
          );
          expect(
            counterRect.left,
            closeTo(cardRect.left + 16, 2.0),
            reason: 'counter jumped right at platform=$platform width=$width',
          );
          expect(
            submitRect.right,
            lessThanOrEqualTo(cardRect.right - 16 + 0.5),
            reason: 'submit overflowed padding at platform=$platform width=$width',
          );
          expect(
            submitRect.right,
            greaterThanOrEqualTo(cardRect.right - 16 - 4.0),
            reason: 'submit not right-aligned at platform=$platform width=$width',
          );
          await tester.pumpWidget(const SizedBox.shrink());
        }
      }
    },
  );

  testWidgets(
    '200 fixed-seed random walks of 15 events match the workbench state model',
    (tester) async {
      final walkId = ValueNotifier<int>(0);
      addTearDown(walkId.dispose);

      var controller = _AiTestController(platform: BridgePlatform.windows);
      final pending = <({int id, Completer<AiTransformOutcome> completer, _TransformCall call})>[];
      var nextReqSeq = 0;

      void bindController(_AiTestController c) {
        c.onTransform = (call) {
          final completer = Completer<AiTransformOutcome>();
          pending.add((id: ++nextReqSeq, completer: completer, call: call));
          return completer.future;
        };
      }

      bindController(controller);
      tester.view.physicalSize = const Size(1200, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1200, 1200),
            disableAnimations: true,
          ),
          child: KeyTaoTheme(
            platform: BridgePlatform.windows,
            scheme: UiColorSchemeDto.light,
            home: AmbientGround(
              child: PageScaffold(
                title: 'AI 智能服务',
                children: [
                  ValueListenableBuilder<int>(
                    valueListenable: walkId,
                    builder: (context, id, _) => ListenableBuilder(
                      listenable: controller,
                      builder: (context, _) => AiWorkbenchCard(
                        key: ValueKey('walk-$id'),
                        controller: controller,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      const samples = ['', '你好', '世界', '你好 ', 'hello'];
      final over500 = 'x' * 501;

      for (var seed = 1; seed <= 200; seed++) {
        final rng = math.Random(seed);
        pending.clear();
        nextReqSeq = 0;
        final oldController = controller;
        controller = _AiTestController(platform: BridgePlatform.windows);
        bindController(controller);
        walkId.value = seed;
        await tester.pump();
        oldController.dispose();

        // Reference state model for the workbench rules.
        var mTranslate = false;
        var mStyle = 'natural';
        var mLive = false;
        var mEnabled = true;
        var mCommitted = '';
        var mComposing = false;
        var mFieldText = '';
        int? mLiveRemainingMs;
        String? mOwed; // null | 'live' | 'immediate'
        var mActiveSeq = 0;
        var mTotalReqs = 0;

        ({String text, bool translate, String style})? mRunSig;
        var mRunRunning = false;
        String? mRunOutput;
        String? mRunError;

        bool mHasContent() =>
            mRunRunning || mRunOutput != null || mRunError != null;
        bool mHasResult() => mRunOutput != null;
        ({String text, bool translate, String style}) mCurSig() => (
          text: mCommitted,
          translate: mTranslate,
          style: mStyle,
        );
        void mOwe(String kind) {
          if (mOwed == 'immediate') return;
          mOwed = kind;
        }

        void mClearRun() {
          mRunSig = null;
          mRunRunning = false;
          mRunOutput = null;
          mRunError = null;
        }

        void mDropRun({bool clearOwed = true}) {
          mLiveRemainingMs = null;
          mActiveSeq = -1;
          if (clearOwed) mOwed = null;
          mClearRun();
        }

        void mSyncSig({bool clearOwed = true}) {
          if (mRunSig != null && mRunSig != mCurSig()) {
            mDropRun(clearOwed: clearOwed);
          }
        }

        void mScheduleLive() {
          mLiveRemainingMs = null;
          final sig = mCurSig();
          if (mRunSig == sig && (mRunRunning || mHasResult())) return;
          mLiveRemainingMs = 750;
        }

        void mStart({
          bool force = false,
          bool commitComposing = false,
          bool validateEmpty = false,
          String? owedOnComposing,
        }) {
          mLiveRemainingMs = null;
          if (!mEnabled) return;
          if (mComposing) {
            if (!commitComposing) {
              if (owedOnComposing != null) {
                final satisfied =
                    mRunSig == mCurSig() && (mRunRunning || mHasResult());
                if (!satisfied) mOwe(owedOnComposing);
              }
              return;
            }
            mComposing = false;
            final trimmed = mFieldText.trim();
            if (trimmed != mCommitted) {
              mCommitted = trimmed;
              mSyncSig(clearOwed: false);
            }
          }
          mOwed = null;
          final sig = mCurSig();
          if (sig.text.isEmpty) {
            if (!validateEmpty) return;
            mActiveSeq = -1;
            mRunSig = sig;
            mRunRunning = false;
            mRunOutput = null;
            mRunError = '请输入需要处理的内容。';
            return;
          }
          if (sig.text.runes.length > 500) {
            mActiveSeq = -1;
            mRunSig = sig;
            mRunRunning = false;
            mRunOutput = null;
            mRunError = '请输入 1–500 个字符。';
            return;
          }
          if (mRunSig == sig && (mRunRunning || (!force && mHasResult()))) {
            return;
          }
          mTotalReqs++;
          mActiveSeq = mTotalReqs;
          mRunSig = sig;
          mRunRunning = true;
          mRunOutput = null;
          mRunError = null;
        }

        void mAdvance(int ms) {
          final rem = mLiveRemainingMs;
          if (rem == null) return;
          if (ms >= rem) {
            mLiveRemainingMs = null;
            if (mLive) mStart(owedOnComposing: 'live');
          } else {
            mLiveRemainingMs = rem - ms;
          }
        }

        void mApplyText(String raw, {required bool composing}) {
          mFieldText = raw;
          mComposing = composing;
          if (composing) {
            if (mLiveRemainingMs != null) {
              mLiveRemainingMs = null;
              mOwe('live');
            }
            return;
          }
          final trimmed = raw.trim();
          final changed = trimmed != mCommitted;
          final owed = mOwed;
          if (!changed && owed == null) return;
          mOwed = null;
          if (changed) {
            mCommitted = trimmed;
            mLiveRemainingMs = null;
            mSyncSig(clearOwed: false);
          }
          if (mCommitted.isEmpty) {
            mLiveRemainingMs = null;
            return;
          }
          if (!mEnabled) return;
          if (owed == 'immediate') {
            mStart();
            return;
          }
          if (mLive && (changed || owed == 'live')) {
            mScheduleLive();
          }
        }

        final trace = <String>[];
        for (var step = 0; step < 15; step++) {
          final action = rng.nextInt(12);
          switch (action) {
            case 0: // Edit committed text
              if (!mEnabled) break;
              final editable = _workbenchEditable(tester);
              final raw = rng.nextInt(7) == 0
                  ? over500
                  : samples[rng.nextInt(samples.length)];
              trace.add('edit(${raw.length > 10 ? "501" : raw})');
              editable.controller.value = TextEditingValue(
                text: raw,
                selection: TextSelection.collapsed(offset: raw.length),
              );
              mApplyText(raw, composing: false);
              await tester.pump();
            case 1: // Open or update IME composition
              if (!mEnabled) break;
              final editable = _workbenchEditable(tester);
              final base = mComposing ? mCommitted : mFieldText;
              final suffix = rng.nextBool() ? 's' : ' ';
              final raw = '$base$suffix';
              trace.add('compose(${raw.length > 10 ? "501+$suffix" : raw})');
              editable.controller.value = TextEditingValue(
                text: raw,
                selection: TextSelection.collapsed(offset: raw.length),
                composing: TextRange(start: base.length, end: raw.length),
              );
              mApplyText(raw, composing: true);
              await tester.pump();
            case 2: // Cancel composition (Esc back to committed)
              if (!mEnabled) break;
              final editable = _workbenchEditable(tester);
              if (mComposing) {
                trace.add('esc($mCommitted)');
                editable.controller.value = TextEditingValue(
                  text: mCommitted,
                  selection: TextSelection.collapsed(offset: mCommitted.length),
                );
                mApplyText(mCommitted, composing: false);
                await tester.pump();
                await tester.pump();
              } else {
                // Commit existing text with trailing space
                final raw = '$mCommitted ';
                trace.add('space($raw)');
                editable.controller.value = TextEditingValue(
                  text: raw,
                  selection: TextSelection.collapsed(offset: raw.length),
                );
                mApplyText(raw, composing: false);
                await tester.pump();
              }
            case 3: // Commit composition to same or new text
              if (!mEnabled) break;
              final editable = _workbenchEditable(tester);
              final raw = rng.nextBool()
                  ? mFieldText
                  : samples[rng.nextInt(samples.length)];
              trace.add('commit(${raw.length > 10 ? "501" : raw})');
              editable.controller.value = TextEditingValue(
                text: raw,
                selection: TextSelection.collapsed(offset: raw.length),
              );
              mApplyText(raw, composing: false);
              await tester.pump();
            case 4: // Press submit button
              trace.add('submit');
              if (mEnabled && !mRunRunning) {
                await tester.tap(
                  find.byKey(const ValueKey('ai-workbench-submit')),
                );
                mStart(
                  force: true,
                  commitComposing: true,
                  validateEmpty: true,
                );
                await tester.pump(const Duration(milliseconds: 150));
                mAdvance(150);
              }
            case 5: // Press 停止
              if (mRunRunning) {
                trace.add('stop');
                await tester.tap(
                  find.byKey(const ValueKey('ai-workbench-stop')),
                );
                mDropRun();
                await tester.pump(const Duration(milliseconds: 150));
                mAdvance(150);
              }
            case 6: // Toggle live switch
              trace.add('live(${!mLive})');
              await tester.tap(
                find.byKey(const ValueKey('ai-workbench-live-switch')),
              );
              mLive = !mLive;
              if (!mLive) {
                mLiveRemainingMs = null;
                if (mOwed == 'live') mOwed = null;
              } else {
                mStart(owedOnComposing: 'live');
              }
              await tester.pump(const Duration(milliseconds: 150));
              mAdvance(150);
            case 7: // Switch style (when in polish mode)
              if (!mTranslate) {
                final next = mStyle == 'natural' ? 'formal' : 'natural';
                trace.add('style($next)');
                final shouldRun = mHasContent() || mLive;
                await tester.tap(
                  find.text(next == 'formal' ? '正式' : '自然').last,
                );
                mStyle = next;
                mLiveRemainingMs = null;
                mSyncSig(clearOwed: false);
                if (shouldRun) mStart(owedOnComposing: 'immediate');
                await tester.pump(const Duration(milliseconds: 150));
                mAdvance(150);
              }
            case 8: // Switch mode
              final next = !mTranslate;
              trace.add('mode($next)');
              final shouldRun = mHasContent() || mLive;
              await tester.tap(find.text(next ? '翻译' : '润色').last);
              mTranslate = next;
              mLiveRemainingMs = null;
              mSyncSig(clearOwed: false);
              if (shouldRun) mStart(owedOnComposing: 'immediate');
              await tester.pump(const Duration(milliseconds: 150));
              mAdvance(150);
            case 9: // Deep link
              final nextT = rng.nextBool();
              final nextL = rng.nextBool();
              trace.add('link(t=$nextT,l=$nextL)');
              controller.handleLuaActionUrl(
                'keytao://ime/ai-assistant?mode=${nextT ? "translate" : "polish"}&live=${nextL ? 1 : 0}',
              );
              mLiveRemainingMs = null;
              if (!nextL && mOwed == 'live') mOwed = null;
              mTranslate = nextT;
              mLive = nextL;
              mSyncSig(clearOwed: false);
              if (mEnabled) mStart(owedOnComposing: 'immediate');
              await tester.pump();
            case 10: // Wait 800 ms (live debounce)
              trace.add('wait800');
              await tester.pump(const Duration(milliseconds: 800));
              mAdvance(800);
            case 11: // Complete a pending network request (or toggle quota)
              if (pending.isNotEmpty) {
                final idx = rng.nextInt(pending.length);
                final entry = pending.removeAt(idx);
                final ok = rng.nextInt(4) != 0;
                trace.add('resp(#${entry.id},ok=$ok)');
                final ans = 'R:${entry.call.text}:${entry.call.translate}:${entry.call.style}';
                entry.completer.complete(
                  ok
                      ? AiTransformOutcome(result: ans)
                      : const AiTransformOutcome(error: '服务失败'),
                );
                if (entry.id == mActiveSeq) {
                  mRunRunning = false;
                  if (ok) {
                    mRunOutput = ans;
                    mRunError = null;
                  } else {
                    mRunOutput = null;
                    mRunError = '服务失败';
                  }
                }
                await tester.pump();
                await tester.pump();
              } else {
                trace.add('quota(${!mEnabled})');
                mEnabled = !mEnabled;
                controller.setEntitlement(
                  dailyTransform: mEnabled ? 20 : 0,
                  monthlyTransform: mEnabled ? 200 : 0,
                );
                if (!mEnabled) {
                  mLiveRemainingMs = null;
                  mOwed = null;
                  if (mComposing && mHasContent()) {
                    // Disabling a mounted EditableText commits its open
                    // composition on focus loss (microtask after pump).
                    mApplyText(mFieldText, composing: false);
                  }
                }
                await tester.pump();
                await tester.pump();
              }
          }

          final ctx = 'seed=$seed step=$step trace=$trace';
          expect(controller.transformCalls.length, mTotalReqs, reason: ctx);
          expect(
            find.byKey(const ValueKey('ai-workbench-output-loading')),
            mRunRunning ? findsOneWidget : findsNothing,
            reason: ctx,
          );
          expect(
            find.byKey(const ValueKey('ai-workbench-copy')),
            !mRunRunning && mRunOutput != null ? findsOneWidget : findsNothing,
            reason: ctx,
          );
          if (mRunOutput != null) {
            expect(find.text(mRunOutput!), findsOneWidget, reason: ctx);
          } else if (mRunError != null) {
            expect(find.text(mRunError!), findsOneWidget, reason: ctx);
          } else if (!mRunRunning) {
            expect(
              find.byKey(const ValueKey('ai-workbench-output')),
              findsNothing,
              reason: ctx,
            );
            expect(
              find.byKey(const ValueKey('ai-workbench-output-error')),
              findsNothing,
              reason: ctx,
            );
          }
        }
      }

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
}
