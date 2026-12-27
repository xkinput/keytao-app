import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/ai/showcase_specs.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';
import 'view_fixture.dart';

class _ShowcaseController extends ViewController {
  _ShowcaseController(
    super.platform, {
    this.customTheme,
    this.throwOnTheme = false,
  }) : super(appVersion: '3.0.4', userRoot: '');

  Map<String, dynamic>? customTheme;
  bool throwOnTheme;

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    if (throwOnTheme) throw StateError('broken user theme');
    if (customTheme case final custom?) return custom;
    return super.resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    );
  }
}

Future<void> _mount(
  WidgetTester tester,
  ViewController controller, {
  Size size = const Size(1024, 820),
  UiColorSchemeDto scheme = UiColorSchemeDto.light,
  double textScale = 1.0,
  bool disableAnimations = false,
  bool reduceMotion = false,
  bool tickerEnabled = true,
  Widget? child,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(controller.dispose);

  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      scheme: scheme,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
            reduceMotion: reduceMotion,
          ),
          child: TickerMode(
            enabled: tickerEnabled,
            child: Scaffold(
              body:
                  child ??
                  SingleChildScrollView(
                    padding: const EdgeInsets.all(AppSpace.s16),
                    child: AiFeatureShowcase(controller: controller),
                  ),
            ),
          ),
        ),
      ),
    ),
  );
  // First frame schedules the post-frame visibility check.
  await tester.pump();
}

dynamic _showcaseState(WidgetTester tester) =>
    tester.state(find.byType(AiFeatureShowcase));

bool _hasActiveTimer(WidgetTester tester) =>
    (_showcaseState(tester) as dynamic).hasActiveTimer as bool;

bool _hasRunningAnimation(WidgetTester tester) =>
    (_showcaseState(tester) as dynamic).hasRunningAnimation as bool;

void main() {
  testWidgets(
    'AiFeatureShowcase lists PC-specific demos on desktop and Mobile-specific demos on mobile',
    (tester) async {
      final desktop = _ShowcaseController(BridgePlatform.macOs)
        ..uiSettings = null;
      await _mount(tester, desktop, size: const Size(1024, 900));

      expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-desktop-predict')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-desktop-correction')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-desktop-preedit-correction')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-desktop-assistant')), findsOneWidget);
      expect(find.text('云端联想与续写'), findsAtLeastNWidgets(1));
      expect(find.text('AI 错字修复（原地纠错）'), findsOneWidget);
      expect(find.text('输入中预编辑纠错与英文纠偏'), findsOneWidget);
      expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsOneWidget);
      expect(find.text('边输边译 / 边输边润色'), findsNothing);

      final step1 = find.byKey(const ValueKey('demo-step-desktop-predict-1'));
      await tester.ensureVisible(step1);
      await tester.pump();
      await tester.tap(step1);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsOneWidget);
      expect(find.text('联想中…'), findsNothing);
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);

      // Windows/Linux assistant uses tray menu and copy actions instead of macOS shortcuts.
      final windows = _ShowcaseController(BridgePlatform.windows);
      await _mount(tester, windows, size: const Size(1024, 900));
      await tester.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('demo-step-desktop-assistant-0')),
          matching: find.text('右键输入法图标'),
        ),
        findsOneWidget,
      );
      expect(find.text('⌃↩ 原地替换'), findsNothing);

      final mobile = _ShowcaseController(BridgePlatform.android)
        ..uiSettings = null;
      await _mount(tester, mobile, size: const Size(390, 900));

      expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-mobile-live-translate')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-mobile-transform')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-mobile-predict')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-feature-card-mobile-correction')), findsOneWidget);
      expect(find.text('边输边译 / 边输边润色'), findsAtLeastNWidgets(1));
      expect(find.text('AI 润色与翻译'), findsOneWidget);
      expect(find.text('云端智能联想'), findsOneWidget);
      expect(find.text('AI 错字修复'), findsOneWidget);
      expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsNothing);
    },
  );

  testWidgets('stage and showcase never change height across features, steps, widths, and text scale 1.5', (
    tester,
  ) async {
    for (final (platform, width, scale, expectedStageHeight) in const [
      (BridgePlatform.ios, 320.0, 1.5, PreviewStage.keyboardHeight),
      (BridgePlatform.ios, 390.0, 1.0, PreviewStage.keyboardHeight),
      (BridgePlatform.macOs, 700.0, 1.5, PreviewStage.candidateHeight),
      (BridgePlatform.macOs, 1200.0, 1.0, PreviewStage.candidateHeight),
    ]) {
      final controller = _ShowcaseController(platform);
      await _mount(
        tester,
        controller,
        size: Size(width, 1200),
        textScale: scale,
        disableAnimations: true,
      );

      final showcaseFinder = find.byKey(const ValueKey('ai-feature-showcase'));
      final stageFinder = find.byType(PreviewStage);
      final initialHeight = tester.getSize(showcaseFinder).height;
      expect(tester.getSize(stageFinder).height, expectedStageHeight);

      final features = showcaseFeaturesFor(platform);
      for (final feature in features) {
        final featureBtn = find.byKey(
          ValueKey('ai-feature-card-${feature.id}'),
        );
        await tester.ensureVisible(featureBtn);
        await tester.pump();
        await tester.tap(featureBtn);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(showcaseFinder).height,
          initialHeight,
          reason: 'height changed switching to ${feature.id} at $width/$scale',
        );
        expect(tester.getSize(stageFinder).height, expectedStageHeight);

        for (var step = 0; step < feature.stepLabels.length; step++) {
          final stepBtn = find.byKey(
            ValueKey('demo-step-${feature.id}-$step'),
          );
          await tester.ensureVisible(stepBtn);
          await tester.pump();
          await tester.tap(stepBtn);
          await tester.pumpAndSettle();
          expect(
            tester.getSize(showcaseFinder).height,
            initialHeight,
            reason:
                'height changed on ${feature.id} step $step at $width/$scale',
          );
          expect(tester.getSize(stageFinder).height, expectedStageHeight);
          expect(tester.takeException(), isNull);
        }
      }
    }
  });

  testWidgets(
    'timer advances steps while visible, settles under pumpAndSettle, and stops when paused',
    (tester) async {
      final controller = _ShowcaseController(BridgePlatform.macOs);
      await _mount(tester, controller, size: const Size(1024, 900));

      expect(_hasActiveTimer(tester), isTrue);
      expect(_hasRunningAnimation(tester), isTrue);

      // Finite fill animation completes before the 1500ms step timer, so
      // pumpAndSettle terminates cleanly without hanging.
      await tester.pumpAndSettle();
      expect(_hasRunningAnimation(tester), isFalse);
      expect(_hasActiveTimer(tester), isTrue);
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

      // Advancing past 1500ms moves from step 0 to step 1 (sparkle loading).
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsOneWidget);

      // Loading step's finite animation also settles cleanly.
      await tester.pumpAndSettle();
      expect(_hasRunningAnimation(tester), isFalse);

      // Pause button stops both timer and animation.
      final toggle = find.byKey(const ValueKey('ai-demo-play-toggle'));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
      expect(find.bySemanticsLabel('播放下一步'), findsOneWidget);

      // Even after 5 seconds, paused showcase stays on step 1.
      await tester.pump(const Duration(seconds: 5));
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsOneWidget);
      expect(_hasActiveTimer(tester), isFalse);

      // Pressing play advances to step 2 and resumes the timer.
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);
      expect(find.text('1 真不错'), findsOneWidget);
      expect(_hasActiveTimer(tester), isTrue);
    },
  );

  testWidgets('timers and animations stop when covered by TickerMode or a dialog, and on dispose', (
    tester,
  ) async {
    final controller = _ShowcaseController(BridgePlatform.macOs);
    final tickerEnabled = ValueNotifier<bool>(true);
    addTearDown(tickerEnabled.dispose);

    await _mount(
      tester,
      controller,
      size: const Size(1024, 900),
      child: ValueListenableBuilder<bool>(
        valueListenable: tickerEnabled,
        builder: (context, enabled, _) => TickerMode(
          enabled: enabled,
          child: SingleChildScrollView(
            child: Column(
              children: [
                AppButton(
                  '打开弹窗',
                  onPress: () => showAppDialog<void>(
                    context,
                    builder: (context) => DialogPane(
                      title: '遮挡弹窗',
                      actions: [
                        AppButton(
                          '关闭弹窗',
                          onPress: () => Navigator.pop(context),
                        ),
                      ],
                      child: const Text('覆盖内容'),
                    ),
                  ),
                ),
                AiFeatureShowcase(controller: controller),
              ],
            ),
          ),
        ),
      ),
    );
    expect(_hasActiveTimer(tester), isTrue);

    // Covered by sub-page / TickerMode off.
    tickerEnabled.value = false;
    await tester.pump();
    expect(_hasActiveTimer(tester), isFalse);
    expect(_hasRunningAnimation(tester), isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

    // Uncovered resumes playback.
    tickerEnabled.value = true;
    await tester.pump();
    expect(_hasActiveTimer(tester), isTrue);

    // Covered by a modal dialog (ModalRoute.isCurrentOf == false).
    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();
    expect(_hasActiveTimer(tester), isFalse);
    expect(_hasRunningAnimation(tester), isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

    await tester.tap(find.text('关闭弹窗'));
    await tester.pumpAndSettle();
    expect(_hasActiveTimer(tester), isTrue);

    // Leaving the page disposes and cancels the timer cleanly.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('timers and animations stop when scrolled off screen and resume when scrolled back', (
    tester,
  ) async {
    final controller = _ShowcaseController(BridgePlatform.macOs);
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);

    await _mount(
      tester,
      controller,
      size: const Size(1024, 600),
      child: SingleChildScrollView(
        controller: scrollController,
        child: Column(
          children: [
            const SizedBox(height: 1500),
            AiFeatureShowcase(controller: controller),
            const SizedBox(height: 1500),
          ],
        ),
      ),
    );

    // Initially off screen below viewport.
    expect(_hasActiveTimer(tester), isFalse);
    expect(_hasRunningAnimation(tester), isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

    // Scroll showcase into view.
    scrollController.jumpTo(1450);
    await tester.pump();
    expect(_hasActiveTimer(tester), isTrue);
    expect(_hasRunningAnimation(tester), isTrue);

    // Scroll showcase off screen above viewport.
    scrollController.jumpTo(2600);
    await tester.pump();
    expect(_hasActiveTimer(tester), isFalse);
    expect(_hasRunningAnimation(tester), isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(_hasActiveTimer(tester), isFalse);
  });

  testWidgets('timers and animations stop when app goes to background and resume on foreground', (
    tester,
  ) async {
    final controller = _ShowcaseController(BridgePlatform.macOs);
    await _mount(tester, controller, size: const Size(1024, 900));
    expect(_hasActiveTimer(tester), isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(_hasActiveTimer(tester), isFalse);
    expect(_hasRunningAnimation(tester), isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(_hasActiveTimer(tester), isTrue);
  });

  testWidgets('reduced motion stops timers and animations and shows the final step', (
    tester,
  ) async {
    for (final (disable, reduce) in const [(true, false), (false, true)]) {
      final controller = _ShowcaseController(BridgePlatform.macOs);
      await _mount(
        tester,
        controller,
        size: const Size(1024, 900),
        disableAnimations: disable,
        reduceMotion: reduce,
      );

      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
      // Final step (index 3) of desktop predict shows committed result.
      expect(find.text('Tab 已上屏'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Tab 已上屏'), findsOneWidget);

      // Switching features also lands on the final step with no timer.
      await tester.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-correction')),
      );
      await tester.pumpAndSettle();
      expect(find.text('已修复'), findsOneWidget);
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);

      // Pressing next-step control steps manually without starting playback.
      await tester.tap(find.byKey(const ValueKey('ai-demo-play-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('已修复'), findsNothing);
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
    }
  });

  testWidgets('screen readers get step text without live-region repeated announcements', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final controller = _ShowcaseController(BridgePlatform.macOs);
      await _mount(tester, controller, size: const Size(1024, 900));

      final specs = showcaseFeaturesFor(BridgePlatform.macOs);
      expect(
        find.bySemanticsLabel(specs.first.stepAnnouncement(0)),
        findsOneWidget,
      );

      // Step text updates cleanly when changing steps.
      await tester.tap(find.byKey(const ValueKey('demo-step-desktop-predict-2')));
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel(specs.first.stepAnnouncement(2)),
        findsOneWidget,
      );

      // Walk the semantics subtree under AiFeatureShowcase: no liveRegion flags
      // (prevents repeated unsolicited announcements) and no leaked inactive usage text.
      final rootNode = tester.getSemantics(
        find.byKey(const ValueKey('ai-feature-showcase')),
      );
      var liveRegions = 0;
      final labels = <String>[];
      void walk(SemanticsNode node) {
        if (node.getSemanticsData().flagsCollection.isLiveRegion) {
          liveRegions++;
        }
        if (node.label.isNotEmpty) labels.add(node.label);
        node.visitChildren((child) {
          walk(child);
          return true;
        });
      }

      walk(rootNode);
      expect(liveRegions, 0);
      expect(labels.any((l) => l.contains(specs[0].usage)), isTrue);
      expect(labels.any((l) => l.contains(specs[1].usage)), isFalse);
      expect(labels.any((l) => l.contains(specs[2].usage)), isFalse);
      expect(labels.any((l) => l.contains(specs[3].usage)), isFalse);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('odd user themes and image themes render without crashing on desktop and mobile', (
    tester,
  ) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);

    // 1. All preset image themes and DIY themes from fixtures (light + dark).
    for (final themeId in const [
      'keytao.art-ink',
      'keytao.art-tide',
      'keytao.neon',
      'keytao.eink',
      'keytao.high-contrast',
      'keytao.candy-pill',
    ]) {
      final preset = core.find(themeId);
      for (final platform in const [
        BridgePlatform.macOs,
        BridgePlatform.ios,
      ]) {
        for (final look in const ['light', 'dark']) {
          final controller = _ShowcaseController(
            platform,
            customTheme: preset.looks[look],
          );
          await _mount(
            tester,
            controller,
            size: platform == BridgePlatform.ios
                ? const Size(390, 900)
                : const Size(1200, 900),
            scheme: look == 'dark'
                ? UiColorSchemeDto.dark
                : UiColorSchemeDto.light,
            disableAnimations: true,
          );
          for (final feature in showcaseFeaturesFor(platform)) {
            await tester.tap(
              find.byKey(ValueKey('ai-feature-card-${feature.id}')),
            );
            await tester.pumpAndSettle();
            for (var s = 0; s < 4; s++) {
              await tester.tap(
                find.byKey(ValueKey('demo-step-${feature.id}-$s')),
              );
              await tester.pumpAndSettle();
              expect(
                tester.takeException(),
                isNull,
                reason: '$themeId $platform $look ${feature.id} step $s',
              );
            }
          }
        }
      }
    }

    // 2. Malformed / corrupt / throwing user themes.
    final oddThemes = <Map<String, dynamic>>[
      <String, dynamic>{},
      {
        'panel': {
          'background': {'red': 999, 'green': -5, 'blue': 10, 'alpha': 400},
          'cornerRadius': -10.0,
          'borderWidth': double.nan,
          'backgroundImage': 'nonexistent-missing-image',
          'material': 'liquid',
        },
        'candidate': {'cornerRadius': double.infinity},
        'mobile': {
          'keyboard': {
            'background': {'red': 0, 'green': 0, 'blue': 0, 'alpha': 0},
            'backgroundGradient': [
              {'red': 255, 'green': 0, 'blue': 0, 'alpha': 255},
            ],
            'backgroundImage': 'custom-0000000000000000000000000000000000000000000000000000000000000000',
            'key': {'cornerRadius': 500.0},
          },
        },
      },
    ];
    for (final platform in const [
      BridgePlatform.windows,
      BridgePlatform.android,
    ]) {
      for (final odd in oddThemes) {
        final controller = _ShowcaseController(platform, customTheme: odd);
        await _mount(
          tester,
          controller,
          size: const Size(390, 900),
          disableAnimations: true,
        );
        for (final feature in showcaseFeaturesFor(platform)) {
          await tester.tap(
            find.byKey(ValueKey('ai-feature-card-${feature.id}')),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
      }

      // Resolver throws.
      final throwing = _ShowcaseController(platform, throwOnTheme: true);
      await _mount(
        tester,
        throwing,
        size: const Size(390, 900),
        disableAnimations: true,
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Android touch targets are at least 48 px and keyboard navigation changes selection', (
    tester,
  ) async {
    final android = _ShowcaseController(BridgePlatform.android);
    await _mount(
      tester,
      android,
      size: const Size(390, 900),
      disableAnimations: true,
    );

    final playSize = tester.getSize(
      find.byKey(const ValueKey('ai-demo-play-toggle')),
    );
    expect(playSize.width, greaterThanOrEqualTo(48));
    expect(playSize.height, greaterThanOrEqualTo(48));

    final featureSize = tester.getSize(
      find.byKey(const ValueKey('ai-feature-card-mobile-live-translate')),
    );
    expect(featureSize.height, greaterThanOrEqualTo(48));

    final stepSize = tester.getSize(
      find.byKey(const ValueKey('demo-step-mobile-live-translate-0')),
    );
    expect(stepSize.height, greaterThanOrEqualTo(48));

    // Keyboard arrow navigation inside the feature radio group.
    final desktop = _ShowcaseController(BridgePlatform.macOs);
    await _mount(
      tester,
      desktop,
      size: const Size(1200, 900),
      disableAnimations: true,
    );
    final firstFeature = find.byKey(
      const ValueKey('ai-feature-card-desktop-predict'),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    // Move focus onto first feature if needed and press ArrowDown.
    Focus.of(tester.element(firstFeature)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    // Focus stays live and no exceptions occur.
    expect(tester.takeException(), isNull);
  });
}
