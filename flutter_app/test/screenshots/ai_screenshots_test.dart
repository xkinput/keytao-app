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

const _trialAdoption = <String, dynamic>{
  'total': {
    'wordCommits': 412,
    'spaceWordCommits': 371,
    'tabWordCommits': 16,
    'aiShownCount': 64,
    'aiAcceptedCount': 19,
    'aiAcceptedTabCount': 16,
    'aiAcceptedSpaceCount': 3,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 0,
    'aiCorrectionAcceptedCount': 0,
    'adoptionRate': 19 / 64,
    'correctionAdoptionRate': null,
    'aiContributionRate': 19 / 412,
  },
};

const _emptyAdoption = <String, dynamic>{
  'total': {
    'wordCommits': 0,
    'spaceWordCommits': 0,
    'tabWordCommits': 0,
    'aiShownCount': 0,
    'aiAcceptedCount': 0,
    'aiAcceptedTabCount': 0,
    'aiAcceptedSpaceCount': 0,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 0,
    'aiCorrectionAcceptedCount': 0,
    'adoptionRate': null,
    'correctionAdoptionRate': null,
    'aiContributionRate': null,
  },
};

class _AiShotController extends ShotController {
  _AiShotController(
    super.platform, {
    bool signedIn = true,
    String status = 'ACTIVE',
    String tier = 'pro',
    String planName = '专业版 Pro',
    String expiresAt = '2027-01-18T00:00:00Z',
    int daysRemaining = 22,
    bool canClaimTrial = false,
    bool unlimited = false,
    int dailyPredict = 932,
    int dailyTransform = 68,
    int monthlyPredict = 19158,
    int monthlyTransform = 986,
    int dailyPredictLimit = 1200,
    int dailyTransformLimit = 80,
    int monthlyPredictLimit = 25000,
    int monthlyTransformLimit = 1200,
    int bonusPredict = 0,
    int bonusTransform = 0,
    Map<String, dynamic> adoption = _sampleAdoption,
    bool upgradeRequired = false,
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
    if (error != null) {
      aiEntitlement = null;
      aiEntitlementError = error;
      return;
    }
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': status,
        'tier': tier,
        'planName': planName,
        'expiresAt': expiresAt,
        'daysRemaining': daysRemaining,
        'canClaimTrial': canClaimTrial,
        'isUnlimited': unlimited,
        'trialDays': 3,
        'trialPredictTotal': 300,
        'trialTransformTotal': 20,
        'plans': const [],
        'channels': const {'redeemCode': true},
        'adoption': adoption,
        if (upgradeRequired)
          'clientCompatibility': {
            'upgradeRequired': true,
            'upgradeMessage': 'AI 接口已升级，请更新至最新版 KeyTao App。',
          },
        'usage': {
          'remaining': {
            'dailyPredict': dailyPredict,
            'dailyTransform': dailyTransform,
            'monthlyPredict': monthlyPredict,
            'monthlyTransform': monthlyTransform,
          },
          'limits': {
            'dailyPredict': dailyPredictLimit,
            'dailyTransform': dailyTransformLimit,
            'monthlyPredict': monthlyPredictLimit,
            'monthlyTransform': monthlyTransformLimit,
          },
          'bonus': {'predict': bonusPredict, 'transform': bonusTransform},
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

  Future<void> fillSample() async {
    final input = find.byKey(const ValueKey('ai-workbench-input'));
    if (input.evaluate().isEmpty) return;
    await s.tester.ensureVisible(input);
    await s.settle();
    await s.tester.enterText(input, _sampleText);
    await s.settle();
  }

  Future<void> resetShowcase() async {
    final step0 = find.byKey(
      ValueKey(
        s.phone
            ? 'demo-step-mobile-live-translate-0'
            : 'demo-step-desktop-predict-0',
      ),
    );
    if (step0.evaluate().isEmpty) return;
    await s.tap(step0);
  }

  Future<void> shootAi(String name) async {
    await resetShowcase();
    await s.shootFull(name);
  }

  // `ai`: signed-out state (390, 700, 1200).
  _setAccessibilityStatus(s.tester, denied);
  await s.open(
    _AiShotController(s.platform, signedIn: false),
    page: AppPage.ai,
  );
  await shootAi('ai');

  // The remaining parity states are exported for 390 and 1200.
  if (s.size.width == 700) return;

  // `ai-signed-in`: Pro active, guide incomplete on macOS.
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await fillSample();
  await shootAi('ai-signed-in');

  // `ai-new`: signed in, trial claimable, zero stats.
  await s.open(
    _AiShotController(
      s.platform,
      status: 'NONE',
      canClaimTrial: true,
      dailyPredict: 0,
      dailyTransform: 0,
      monthlyPredict: 0,
      monthlyTransform: 0,
      dailyPredictLimit: 0,
      dailyTransformLimit: 0,
      monthlyPredictLimit: 0,
      monthlyTransformLimit: 0,
      adoption: _emptyAdoption,
    ),
    page: AppPage.ai,
  );
  await shootAi('ai-new');

  // `ai-trial`: active 3-day trial.
  await s.open(
    _AiShotController(
      s.platform,
      status: 'TRIAL',
      planName: '免费试用',
      expiresAt: '2026-12-30T00:00:00Z',
      daysRemaining: 3,
      dailyPredict: 236,
      dailyTransform: 13,
      monthlyPredict: 236,
      monthlyTransform: 13,
      dailyPredictLimit: 300,
      dailyTransformLimit: 20,
      monthlyPredictLimit: 300,
      monthlyTransformLimit: 20,
      adoption: _trialAdoption,
    ),
    page: AppPage.ai,
  );
  await fillSample();
  await shootAi('ai-trial');

  // `ai-pack`: bonus quota pack only.
  await s.open(
    _AiShotController(
      s.platform,
      status: 'NONE',
      dailyPredict: 0,
      dailyTransform: 0,
      monthlyPredict: 0,
      monthlyTransform: 0,
      dailyPredictLimit: 0,
      dailyTransformLimit: 0,
      monthlyPredictLimit: 0,
      monthlyTransformLimit: 0,
      bonusPredict: 500,
      bonusTransform: 50,
    ),
    page: AppPage.ai,
  );
  await fillSample();
  await shootAi('ai-pack');

  // `ai-unlimited`: unlimited plan, all setup done (guide collapsed at bottom).
  _setAccessibilityStatus(s.tester, effective);
  await s.open(
    _AiShotController(s.platform, unlimited: true, planName: 'AI 会员'),
    page: AppPage.ai,
  );
  await fillSample();
  await shootAi('ai-unlimited');

  // `ai-offline`: entitlement refresh failed after Pro had loaded.
  _setAccessibilityStatus(s.tester, denied);
  final offline = _AiShotController(s.platform);
  await s.open(offline, page: AppPage.ai);
  await fillSample();
  offline
    ..aiEntitlement = null
    ..aiEntitlementError = '无法连接 AI 服务，请检查网络后重试。'
    ..notifyListeners();
  await s.settle();
  await shootAi('ai-offline');

  // `ai-daily`: Lite plan with today transform exhausted.
  await s.open(
    _AiShotController(
      s.platform,
      tier: 'lite',
      planName: '轻享版 Lite',
      dailyPredict: 32,
      dailyTransform: 0,
      monthlyPredict: 158,
      monthlyTransform: 78,
      dailyPredictLimit: 300,
      dailyTransformLimit: 20,
      monthlyPredictLimit: 6000,
      monthlyTransformLimit: 300,
    ),
    page: AppPage.ai,
  );
  await shootAi('ai-daily');

  // `ai-upgrade`: upgradeRequired banner.
  await s.open(
    _AiShotController(s.platform, upgradeRequired: true),
    page: AppPage.ai,
  );
  await fillSample();
  await shootAi('ai-upgrade');

  // `ai-polish` and `ai-translate`: workbench results.
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await fillSample();
  await s.tap(find.byKey(const ValueKey('ai-workbench-submit')));
  await shootAi('ai-polish');

  await s.tap(find.text('翻译').last);
  await s.tap(find.byKey(const ValueKey('ai-workbench-live-switch')));
  await shootAi('ai-translate');

  // `ai-tuning`: advanced prediction expanded + usage details expanded.
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await fillSample();
  await s.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
  if (s.phone) {
    await s.tap(find.byKey(const ValueKey('ai-prediction-advanced-toggle')));
  }
  await shootAi('ai-tuning');

  // `ai-ready`: macOS accessibility effective -> guide collapsed at bottom.
  _setAccessibilityStatus(s.tester, effective);
  await s.open(_AiShotController(s.platform), page: AppPage.ai);
  await fillSample();
  await shootAi('ai-ready');
});
