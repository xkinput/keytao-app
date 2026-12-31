import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/cloud_consent_dialog.dart';
import 'package:keytao/src/ui/features/ai/input_memory_card.dart';
import 'package:keytao/src/ui/features/library/cloud_items_sheet.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _captureKey = ValueKey('input-memory-shot');

class _MemoryShotCore extends ShotCore {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiCoreListCloudItems) {
      final kind = invocation.namedArguments[#kind] as String;
      if (kind == 'theme') return Future.value(_sampleThemes());
      if (kind == 'keyboard') return Future.value(_sampleKeyboards());
      return Future.value(const <CloudItemDto>[]);
    }
    return super.noSuchMethod(invocation);
  }
}

List<CloudItemDto> _sampleThemes() {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day, 15, 20);
  final yesterday = DateTime(now.year, now.month, now.day - 1, 21, 4);
  return [
    CloudItemDto(
      kind: 'theme',
      key: 'night',
      name: '夜航',
      local: true,
      cloud: true,
      synced: true,
      size: BigInt.from(24576),
      updatedAt: today.toIso8601String(),
      hasImage: false,
      state: 'synced',
    ),
    CloudItemDto(
      kind: 'theme',
      key: 'sunset',
      name: '海边黄昏',
      local: true,
      cloud: true,
      synced: true,
      size: BigInt.from(1258291),
      updatedAt: yesterday.toIso8601String(),
      hasImage: true,
      state: 'synced',
    ),
    CloudItemDto(
      kind: 'theme',
      key: 'pending',
      name: '青瓷',
      local: true,
      cloud: true,
      synced: true,
      size: BigInt.from(16384),
      updatedAt: today.toIso8601String(),
      hasImage: false,
      state: 'changed',
    ),
    CloudItemDto(
      kind: 'theme',
      key: 'local',
      name: '素笺',
      local: true,
      cloud: false,
      synced: false,
      size: BigInt.from(12288),
      hasImage: false,
      state: 'off',
    ),
    CloudItemDto(
      kind: 'theme',
      key: 'full',
      name: '暮雪',
      local: true,
      cloud: false,
      synced: false,
      size: BigInt.from(12288),
      hasImage: false,
      state: 'full',
    ),
    CloudItemDto(
      kind: 'theme',
      key: 'mint',
      name: '薄荷',
      local: false,
      cloud: true,
      synced: false,
      size: BigInt.from(16384),
      hasImage: false,
      state: 'cloudOnly',
    ),
  ];
}

List<CloudItemDto> _sampleKeyboards() {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day, 15, 20);
  final yesterday = DateTime(now.year, now.month, now.day - 1, 21, 4);
  return [
    CloudItemDto(
      kind: 'keyboard',
      key: 'my.qwerty-compact',
      name: '极简 26 键',
      local: true,
      cloud: true,
      synced: true,
      size: BigInt.from(18432),
      updatedAt: today.toIso8601String(),
      hasImage: false,
      state: 'synced',
    ),
    CloudItemDto(
      kind: 'keyboard',
      key: 'my.t9-draft',
      name: '自定义九键',
      local: true,
      cloud: true,
      synced: true,
      size: BigInt.from(14336),
      updatedAt: yesterday.toIso8601String(),
      hasImage: false,
      state: 'changed',
    ),
    CloudItemDto(
      kind: 'keyboard',
      key: 'my.local-kb',
      name: '手写单手布局',
      local: true,
      cloud: false,
      synced: false,
      size: BigInt.from(11264),
      hasImage: false,
      state: 'off',
    ),
    CloudItemDto(
      kind: 'keyboard',
      key: 'my.full-kb',
      name: '双拼紧凑版',
      local: true,
      cloud: false,
      synced: false,
      size: BigInt.from(12288),
      hasImage: false,
      state: 'full',
    ),
    CloudItemDto(
      kind: 'keyboard',
      key: 'my.cloud-kb',
      name: '平板分体键盘',
      local: false,
      cloud: true,
      synced: false,
      size: BigInt.from(15360),
      hasImage: false,
      state: 'cloudOnly',
    ),
  ];
}

class _ShotController extends ShotController {
  _ShotController(super.platform, {bool signedIn = false}) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 15, 20);
    cloudPredictionSettings = CloudPredictionSettingsDto(
      enabled: signedIn,
      composing: true,
      trigger: CloudPredictionTriggerDto.auto,
      delayMs: 650,
      digitSelect: false,
      contextChars: 48,
    );
    inputMemoryState = InputMemoryStateDto(
      enabled: true,
      localCount: 3420,
      cloudCount: signedIn ? 3420 : null,
      lastSyncedAt: signedIn ? today.toIso8601String() : null,
      consent: signedIn ? 'yes' : 'none',
      otherAccount: false,
      syncing: false,
    );
    if (signedIn) {
      signIn();
      followAccountSync = true;
      lastSchemeSyncAt = today.toIso8601String();
      cloudUsage = const CloudUsageDto(
        tier: 'lite',
        themes: CloudUsageCountDto(used: 4, limit: 10),
        keyboards: CloudUsageCountDto(used: 2, limit: 10),
        schemes: CloudUsageCountDto(used: 10, limit: 10),
      );
      aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'ACTIVE',
          'tier': 'lite',
          'planName': '轻享版 Lite',
          'expiresAt': '2027-01-18T00:00:00Z',
          'daysRemaining': 22,
          'canClaimTrial': false,
          'isUnlimited': false,
          'trialDays': 3,
          'plans': const [],
          'channels': const {'redeemCode': true},
          'adoption': {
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
          },
          'usage': {
            'remaining': {
              'dailyPredict': 268,
              'dailyTransform': 18,
              'monthlyPredict': 5400,
              'monthlyTransform': 280,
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
    }
  }

  @override
  Future<void> refreshAiEntitlement() async {}

  @override
  Future<List<CloudItemDto>> loadCloudItems(String kind) async => switch (kind) {
    'theme' => _sampleThemes(),
    'keyboard' => _sampleKeyboards(),
    _ => const [],
  };
}

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  final cases = <({
    String tag,
    BridgePlatform platform,
    TargetPlatform target,
    Size size,
    double textScale,
    Brightness brightness,
  })>[
    for (final brightness in const [Brightness.light, Brightness.dark]) ...[
      (
        tag: '1200-${brightness.name}',
        platform: BridgePlatform.macOs,
        target: TargetPlatform.macOS,
        size: const Size(1200, 1180),
        textScale: 1.0,
        brightness: brightness,
      ),
      (
        tag: '900-${brightness.name}',
        platform: BridgePlatform.macOs,
        target: TargetPlatform.macOS,
        size: const Size(900, 1280),
        textScale: 1.0,
        brightness: brightness,
      ),
      (
        tag: '390-${brightness.name}',
        platform: BridgePlatform.ios,
        target: TargetPlatform.iOS,
        size: const Size(390, 1380),
        textScale: 1.0,
        brightness: brightness,
      ),
      (
        tag: '390-s16-${brightness.name}',
        platform: BridgePlatform.ios,
        target: TargetPlatform.iOS,
        size: const Size(390, 2240),
        textScale: 1.6,
        brightness: brightness,
      ),
    ],
  ];

  Future<void> capture(
    WidgetTester tester,
    String fileName, {
    required Size size,
  }) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(tester.takeException(), isNull);
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(_captureKey),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      image.dispose();
      await File(
        '$shotsDirectory/$fileName.png',
      ).writeAsBytes(png.buffer.asUint8List());
    });
  }

  for (final spec in cases) {
    testWidgets(
      'input memory cloud shots ${spec.tag}',
      (tester) async {
        if (!shotsEnabled) return;
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        RustLib.initMock(api: _MemoryShotCore());
        addTearDown(RustLib.dispose);

        const windowChannel = MethodChannel('ink.rea.keytao/window');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowChannel,
          (call) async {
            if (call.method == 'resolveSystemFontFamily') {
              return (call.arguments as Map)['family'];
            }
            if (call.method == 'checkImeAccessibilityStatus') {
              return {
                'installed': true,
                'trusted': true,
                'effective': true,
                'needsRestart': false,
              };
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            windowChannel,
            null,
          ),
        );

        tester.view.devicePixelRatio = 2;
        tester.platformDispatcher.textScaleFactorTestValue = spec.textScale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(tester.view.reset);

        Future<void> mountShell(
          _ShotController c, {
          required AppPage page,
          Size? overrideSize,
        }) async {
          final s = overrideSize ?? spec.size;
          await tester.pumpWidget(const SizedBox.shrink());
          tester.view.physicalSize = Size(s.width * 2, s.height * 2);
          c.activePage = page;
          await tester.pumpWidget(
            RepaintBoundary(
              key: _captureKey,
              child: KeyTaoTheme(
                platform: spec.platform,
                scheme: spec.brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: AppShell(controller: c),
              ),
            ),
          );
          for (var i = 0; i < 8; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        final modalSize = Size(
          spec.size.width,
          spec.size.width < 600 ? 844 : 860,
        );

        // 1. AI page signed in.
        final aiIn = _ShotController(spec.platform, signedIn: true);
        addTearDown(aiIn.dispose);
        await mountShell(aiIn, page: AppPage.ai);
        await capture(tester, 'ai-signed-in-${spec.tag}', size: spec.size);

        // 2. AI page signed out.
        final aiOut = _ShotController(spec.platform, signedIn: false);
        addTearDown(aiOut.dispose);
        await mountShell(
          aiOut,
          page: AppPage.ai,
          overrideSize: Size(
            spec.size.width,
            spec.size.width < 600
                ? (spec.textScale > 1 ? 1850 : 1280)
                : spec.size.height,
          ),
        );
        await capture(tester, 'ai-signed-out-${spec.tag}', size: spec.size);

        // 3. 账号与同步 with full scheme row.
        final lib = _ShotController(spec.platform, signedIn: true);
        addTearDown(lib.dispose);
        await mountShell(
          lib,
          page: AppPage.library,
          overrideSize: Size(
            spec.size.width,
            spec.size.width < 600
                ? (spec.textScale > 1 ? 1850 : 1450)
                : 1120,
          ),
        );
        await capture(
          tester,
          'account-sync-full-${spec.tag}',
          size: spec.size,
        );

        // 4. 我的主题 list with all 5 core states.
        await mountShell(lib, page: AppPage.library, overrideSize: modalSize);
        unawaited(
          showCloudItemsDialog(
            tester.element(find.byType(AppShell)),
            lib,
            kind: 'theme',
          ),
        );
        await capture(tester, 'themes-list-${spec.tag}', size: modalSize);
        Navigator.of(tester.element(find.byType(AppShell))).pop();
        await tester.pumpAndSettle();

        // 4b. 我的键盘 list with all 5 core states.
        unawaited(
          showCloudItemsDialog(
            tester.element(find.byType(AppShell)),
            lib,
            kind: 'keyboard',
          ),
        );
        await capture(tester, 'keyboards-list-${spec.tag}', size: modalSize);
        Navigator.of(tester.element(find.byType(AppShell))).pop();
        await tester.pumpAndSettle();

        // 5. Consent dialog.
        unawaited(
          showCloudConsentDialog(
            tester.element(find.byType(AppShell)),
            otherAccount: false,
            memoryCount: 3420,
            themesCount: 4,
            keyboardsCount: 2,
          ),
        );
        await capture(tester, 'consent-dialog-${spec.tag}', size: modalSize);
        Navigator.of(tester.element(find.byType(AppShell))).pop();
        await tester.pumpAndSettle();

        // 6. Reminder banner (signed out, top of shell).
        final reminderCtrl = _ShotController(spec.platform, signedIn: false)
          ..inputMemoryState = const InputMemoryStateDto(
            enabled: true,
            localCount: 520,
            consent: 'none',
            otherAccount: false,
            syncing: false,
            reminder: 500,
          );
        addTearDown(reminderCtrl.dispose);
        await mountShell(
          reminderCtrl,
          page: AppPage.ai,
          overrideSize: modalSize,
        );
        await capture(tester, 'reminder-${spec.tag}', size: modalSize);

        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(spec.target),
    );
  }

  // Dedicated memory-card state gallery (light & dark, phone & desktop).
  final cardSpecs = <({
    String tag,
    BridgePlatform platform,
    TargetPlatform target,
    Size size,
    Brightness brightness,
  })>[
    for (final brightness in const [Brightness.light, Brightness.dark]) ...[
      (
        tag: 'desktop-${brightness.name}',
        platform: BridgePlatform.macOs,
        target: TargetPlatform.macOS,
        size: const Size(520, 420),
        brightness: brightness,
      ),
      (
        tag: 'phone-${brightness.name}',
        platform: BridgePlatform.ios,
        target: TargetPlatform.iOS,
        size: const Size(390, 420),
        brightness: brightness,
      ),
    ],
  ];

  for (final spec in cardSpecs) {
    testWidgets(
      'memory card states shots ${spec.tag}',
      (tester) async {
        if (!shotsEnabled) return;
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        RustLib.initMock(api: _MemoryShotCore());
        addTearDown(RustLib.dispose);

        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = Size(spec.size.width * 2, spec.size.height * 2);
        addTearDown(tester.view.reset);

        final now = DateTime.now();
        final today = DateTime(now.year, now.month, now.day, 15, 20);
        final cardStates = <({
          String name,
          bool signedIn,
          bool followSync,
          InputMemoryStateDto state,
        })>[
          (
            name: 'synced',
            signedIn: true,
            followSync: true,
            state: InputMemoryStateDto(
              enabled: true,
              localCount: 3420,
              cloudCount: 3420,
              lastSyncedAt: today.toIso8601String(),
              consent: 'yes',
              otherAccount: false,
              syncing: false,
            ),
          ),
          (
            name: 'unknown-count',
            signedIn: true,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: true,
              localCount: null,
              cloudCount: null,
              lastSyncedAt: null,
              consent: 'yes',
              otherAccount: false,
              syncing: false,
            ),
          ),
          (
            name: 'signed-out',
            signedIn: false,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: true,
              localCount: 3420,
              consent: 'none',
              otherAccount: false,
              syncing: false,
            ),
          ),
          (
            name: 'syncing',
            signedIn: true,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: true,
              localCount: 3420,
              consent: 'yes',
              otherAccount: false,
              syncing: true,
            ),
          ),
          (
            name: 'sync-off',
            signedIn: true,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: true,
              localCount: 3420,
              consent: 'no',
              otherAccount: false,
              syncing: false,
            ),
          ),
          (
            name: 'switch-off',
            signedIn: true,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: false,
              localCount: 3420,
              consent: 'yes',
              otherAccount: false,
              syncing: false,
            ),
          ),
          (
            name: 'error',
            signedIn: true,
            followSync: true,
            state: const InputMemoryStateDto(
              enabled: true,
              localCount: 3420,
              consent: 'yes',
              otherAccount: false,
              syncing: false,
              error: '记忆同步网络请求失败',
            ),
          ),
        ];

        for (final entry in cardStates) {
          final c = _ShotController(spec.platform, signedIn: entry.signedIn)
            ..followAccountSync = entry.followSync
            ..inputMemoryState = entry.state;
          await tester.pumpWidget(
            RepaintBoundary(
              key: _captureKey,
              child: KeyTaoTheme(
                platform: spec.platform,
                scheme: spec.brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: Builder(
                  builder: (context) => ColoredBox(
                    color: AppPalette.of(context).ground,
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: InputMemoryCard(controller: c),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await capture(
            tester,
            'memory-card-${entry.name}-${spec.tag}',
            size: spec.size,
          );
          c.dispose();
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(spec.target),
    );
  }
}
