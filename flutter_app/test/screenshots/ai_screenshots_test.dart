import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';

import 'shots.dart';

const _sampleText = '明天开会改到下午三点，麻烦提前把材料发我看下';
const _samplePolish = '明天的会改到下午三点了，麻烦提前把材料发给我看一下。';
const _sampleTranslate =
    'Tomorrow’s meeting has been moved to 3 PM. Could you send me the materials beforehand so I can take a look?';

const _sampleAdoption = <String, dynamic>{
  'today': {
    'wordCommits': 1386,
    'spaceWordCommits': 1180,
    'tabWordCommits': 94,
    'aiShownCount': 268,
    'aiAcceptedCount': 112,
    'aiAcceptedTabCount': 94,
    'aiAcceptedSpaceCount': 18,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 9,
    'aiCorrectionAcceptedCount': 6,
    'adoptionRate': 112 / 268,
    'correctionAdoptionRate': 6 / 9,
    'aiContributionRate': 112 / 1386,
  },
  'month': {
    'wordCommits': 31204,
    'spaceWordCommits': 26918,
    'tabWordCommits': 1873,
    'aiShownCount': 5842,
    'aiAcceptedCount': 2266,
    'aiAcceptedTabCount': 1873,
    'aiAcceptedSpaceCount': 393,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 130,
    'aiCorrectionAcceptedCount': 80,
    'adoptionRate': 2266 / 5842,
    'correctionAdoptionRate': 80 / 130,
    'aiContributionRate': 2266 / 31204,
  },
  'total': {
    'wordCommits': 126540,
    'spaceWordCommits': 108722,
    'tabWordCommits': 7514,
    'aiShownCount': 24310,
    'aiAcceptedCount': 9086,
    'aiAcceptedTabCount': 7514,
    'aiAcceptedSpaceCount': 1572,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 485,
    'aiCorrectionAcceptedCount': 290,
    'adoptionRate': 9086 / 24310,
    'correctionAdoptionRate': 290 / 485,
    'aiContributionRate': 9086 / 126540,
  },
};

class _AiShotController extends ShotController {
  _AiShotController(
    super.platform, {
    bool signedIn = true,
    bool quotaExhausted = false,
    bool upgradeRequired = false,
    bool loading = false,
    String? error,
    bool predictionEnabled = true,
  }) {
    cloudPredictionSettings = CloudPredictionSettingsDto(
      enabled: signedIn && predictionEnabled,
      composing: true,
      trigger: CloudPredictionTriggerDto.auto,
      delayMs: 650,
      digitSelect: false,
      contextChars: 48,
    );
    if (!signedIn) return;
    signIn();
    if (loading) {
      aiEntitlement = null;
      aiEntitlementError = null;
      return;
    }
    if (error != null) {
      aiEntitlement = null;
      aiEntitlementError = error;
      return;
    }
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': 'ACTIVE',
        'tier': 'pro',
        'planName': '专业版 Pro',
        'expiresAt': '2027-01-18T00:00:00Z',
        'daysRemaining': 22,
        'trialDays': 3,
        'trialPredictTotal': 300,
        'trialTransformTotal': 20,
        'plans': const [],
        'channels': const {'redeemCode': true},
        'adoption': _sampleAdoption,
        if (upgradeRequired)
          'clientCompatibility': {
            'upgradeRequired': true,
            'upgradeMessage': 'AI 接口已升级，请更新至最新版 KeyTao App。',
          },
        'usage': {
          'remaining': {
            'dailyPredict': quotaExhausted ? 0 : 932,
            'dailyTransform': quotaExhausted ? 0 : 68,
            'monthlyPredict': quotaExhausted ? 5842 : 19158,
            'monthlyTransform': quotaExhausted ? 214 : 986,
          },
          'limits': {
            'dailyPredict': 1200,
            'dailyTransform': 80,
            'monthlyPredict': 25000,
            'monthlyTransform': 1200,
          },
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
  }

  @override
  Future<void> refreshAiEntitlement() async {}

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
    cloudPredictionSettings = CloudPredictionSettingsDto(
      enabled: enabled ?? current.enabled,
      composing: composing ?? current.composing,
      trigger: trigger ?? current.trigger,
      delayMs: delayMs ?? current.delayMs,
      digitSelect: digitSelect ?? current.digitSelect,
      contextChars: contextChars ?? current.contextChars,
    );
    notifyListeners();
    return true;
  }

  @override
  Future<AiTransformOutcome> runAiTransform({
    required String text,
    required bool translate,
    String style = 'natural',
    String targetLang = 'en',
  }) async => AiTransformOutcome(
    result: translate ? _sampleTranslate : _samplePolish,
  );
}

void _setAccessibilityStatus(WidgetTester tester, Map<String, bool> status) {
  const channel = MethodChannel('ink.rea.keytao/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
    call,
  ) async {
    if (call.method == 'resolveSystemFontFamily') {
      return (call.arguments as Map)['family'];
    }
    if (call.method == 'checkImeAccessibilityStatus') {
      return status;
    }
    return null;
  });
}

void main() => shots((s) async {
  const denied = {
    'installed': true,
    'trusted': false,
    'effective': false,
    'needsRestart': false,
  };
  const effective = {
    'installed': true,
    'trusted': true,
    'effective': true,
    'needsRestart': false,
  };

  _setAccessibilityStatus(s.tester, denied);

  // 1. Signed-out state.
  await s.open(
    _AiShotController(s.platform, signedIn: false),
    page: AppPage.ai,
  );
  await s.shootFull('ai-signed-out');

  // 2. Default signed-in active state (guide incomplete on macOS, complete on iOS).
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await s.shootFull('ai');

  // 3. Ready state (all setup steps done -> guide collapsed at bottom).
  _setAccessibilityStatus(s.tester, effective);
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await s.shootFull('ai-ready');

  // 4. Workbench polish & translate results.
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  final workbench = find.byKey(const ValueKey('ai-transform-workbench'));
  final input = find.byKey(const ValueKey('ai-workbench-input'));
  await s.tester.ensureVisible(input);
  await s.settle();
  await s.tester.enterText(input, _sampleText);
  await s.settle();
  await s.tap(find.byKey(const ValueKey('ai-workbench-submit')));
  await s.tester.ensureVisible(workbench);
  await s.settle();
  await s.shoot('ai-polish');

  await s.tap(find.text('翻译').last);
  await s.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
  await s.tester.ensureVisible(workbench);
  await s.settle();
  await s.shoot('ai-translate');

  // 5. Quota exhausted state.
  _setAccessibilityStatus(s.tester, denied);
  await s.open(
    _AiShotController(s.platform, quotaExhausted: true),
    page: AppPage.ai,
  );
  await s.shootFull('ai-quota');

  // 6. Upgrade banner + loading + error states (desktop only to keep runtime lean).
  if (!s.phone) {
    await s.open(
      _AiShotController(s.platform, upgradeRequired: true),
      page: AppPage.ai,
    );
    await s.shoot('ai-upgrade');

    await s.open(
      _AiShotController(s.platform, loading: true),
      page: AppPage.ai,
    );
    await s.shoot('ai-loading');

    await s.open(
      _AiShotController(s.platform, error: '无法连接 AI 服务，请检查网络后重试。'),
      page: AppPage.ai,
    );
    await s.shoot('ai-error');
  }
});
