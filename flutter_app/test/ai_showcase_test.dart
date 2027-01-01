import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/ai/showcase_specs.dart';
import 'package:keytao/src/ui/features/onboarding/ai_setup_guide.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';
import 'view_fixture.dart';

class _ShowcaseController extends ViewController {
  _ShowcaseController(
    super.platform, {
    this.customTheme,
    this.throwOnTheme = false,
    super.userRoot = '',
  }) : super(appVersion: '3.0.4');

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

/// Drains FTappable's 100 ms press timer without requiring a looping showcase
/// to settle.
Future<void> _drainTap(WidgetTester tester) =>
    tester.pump(const Duration(milliseconds: 150));

void main() {
  testWidgets(
    'AiFeatureShowcase lists PC-specific demos on desktop and Mobile-specific demos on mobile',
    (tester) async {
      final desktop = _ShowcaseController(BridgePlatform.macOs)
        ..uiSettings = null;
      await _mount(tester, desktop, size: const Size(1024, 900));

      expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('ai-feature-card-desktop-predict')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-feature-card-desktop-correction')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('ai-feature-card-desktop-preedit-correction'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
        findsOneWidget,
      );
      expect(find.text('云端联想与续写'), findsAtLeastNWidgets(1));
      expect(find.text('AI 错字修复（原地纠错）'), findsOneWidget);
      expect(find.text('输入中预编辑纠错与英文纠偏'), findsOneWidget);
      expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsOneWidget);
      expect(find.text('边输边译 / 边输边润色'), findsNothing);

      // Tapping step 1 pauses playback, so pumpAndSettle completes with the
      // loading sparkle drawn still.
      final step1 = find.byKey(const ValueKey('demo-step-desktop-predict-1'));
      await tester.ensureVisible(step1);
      await tester.pump();
      await tester.tap(step1);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-cloud-divider')), findsNothing);
      expect(find.text('联想中…'), findsNothing);
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);

      // Step 2 shows the Tab keycap, a thin divider line, then the suggestions.
      final step2 = find.byKey(const ValueKey('demo-step-desktop-predict-2'));
      await tester.tap(step2);
      await tester.pumpAndSettle();
      final divider = find.byKey(const ValueKey('ai-cloud-divider'));
      expect(divider, findsOneWidget);
      final tabRect = tester.getRect(find.text('Tab'));
      final divRect = tester.getRect(divider);
      final firstRect = tester.getRect(find.text('1 真不错'));
      expect(divRect.left, greaterThan(tabRect.right));
      expect(divRect.right, lessThan(firstRect.left));
      expect(divRect.width, closeTo(1.0, 0.1));

      // Windows/Linux assistant names shortcuts first and tray menu second.
      final windows = _ShowcaseController(BridgePlatform.windows);
      await _mount(tester, windows, size: const Size(1024, 900));
      await tester.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
      );
      await _drainTap(tester);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('demo-step-desktop-assistant-0')),
          matching: find.text('快捷键或右键菜单'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('按 Ctrl+Alt+A'), findsOneWidget);
      expect(find.textContaining('Ctrl+Alt+T'), findsOneWidget);
      expect(find.text('⌃↩ 原地替换'), findsNothing);

      final linuxSpec = showcaseFeaturesFor(
        BridgePlatform.linux,
      ).firstWhere((spec) => spec.id == 'desktop-assistant');
      expect(linuxSpec.usage, contains('Ctrl+Alt+Y'));
      expect(linuxSpec.stepLabels.first, '快捷键或右键菜单');

      final mobile = _ShowcaseController(BridgePlatform.android)
        ..uiSettings = null;
      await _mount(tester, mobile, size: const Size(390, 900));

      expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('ai-feature-card-mobile-live-translate')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-feature-card-mobile-transform')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-feature-card-mobile-predict')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-feature-card-mobile-correction')),
        findsOneWidget,
      );
      expect(find.text('边输边译 / 边输边润色'), findsAtLeastNWidgets(1));
      expect(find.text('AI 润色与翻译'), findsOneWidget);
      expect(find.text('云端智能联想'), findsOneWidget);
      expect(find.text('AI 错字修复'), findsOneWidget);
      expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsNothing);
    },
  );

  testWidgets(
    'stage and showcase never change height across features, steps, widths, and text scale 1.5',
    (tester) async {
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
    },
  );

  testWidgets(
    'timer advances every 1.5 s with full 1.5 s fill and looping busy indicator, and stops when paused',
    (tester) async {
      final controller = _ShowcaseController(BridgePlatform.macOs);
      await _mount(tester, controller, size: const Size(1024, 900));

      expect(_hasActiveTimer(tester), isTrue);
      expect(_hasRunningAnimation(tester), isTrue);

      // Still filling at 1400 ms (real 1.5 s fill duration, not 1.1 s).
      await tester.pump(const Duration(milliseconds: 1400));
      expect(_hasRunningAnimation(tester), isTrue);
      expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsNothing);

      // At 1500 ms timer fires and advances to step 1 (loading sparkle loops).
      await tester.pump(const Duration(milliseconds: 100));
      final sparkleKey = find.byKey(const ValueKey('ai-sparkle-loading'));
      expect(sparkleKey, findsOneWidget);
      expect(_hasActiveTimer(tester), isTrue);
      expect(_hasRunningAnimation(tester), isTrue);

      double sparkleOpacity() => tester
          .widget<Opacity>(
            find.descendant(of: sparkleKey, matching: find.byType(Opacity)),
          )
          .opacity;

      // Cycle 1: 1.0 -> 0.5 at 500 ms -> 1.0 at 1000 ms.
      await tester.pump(const Duration(milliseconds: 500));
      expect(sparkleOpacity(), lessThan(0.65));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sparkleOpacity(), greaterThan(0.90));
      // Cycle 2 (t = 1250 ms inside the 1.5 s step): must drop again; fails if
      // _SparklePulse uses forward(from: 0) instead of repeat().
      await tester.pump(const Duration(milliseconds: 250));
      expect(sparkleKey, findsOneWidget);
      expect(sparkleOpacity(), lessThan(0.85));

      // Pause button stops timer and looping busy indicator immediately.
      final toggle = find.byKey(const ValueKey('ai-demo-play-toggle'));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
      expect(find.bySemanticsLabel('播放下一步'), findsOneWidget);

      // Even after 5 seconds, paused showcase stays on step 1.
      await tester.pump(const Duration(seconds: 5));
      expect(sparkleKey, findsOneWidget);
      expect(_hasActiveTimer(tester), isFalse);

      // Pressing play advances to step 2 and resumes the timer.
      await tester.tap(toggle);
      await _drainTap(tester);
      expect(sparkleKey, findsNothing);
      expect(find.text('1 真不错'), findsOneWidget);
      expect(_hasActiveTimer(tester), isTrue);

      // Verify _LoadingSpinner also loops past its 1 s cycle during step 1 of
      // desktop feature 4 (AI assistant).
      await tester.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
      );
      await _drainTap(tester);
      // Advance the remaining step 0 time to enter step 1 (loading spinner).
      await tester.pump(const Duration(milliseconds: 1400));
      final spinnerIcon = find.byIcon(AppIcons.loader2);
      expect(spinnerIcon, findsOneWidget);

      double spinnerCos() => tester
          .widget<Transform>(
            find
                .ancestor(of: spinnerIcon, matching: find.byType(Transform))
                .first,
          )
          .transform
          .entry(0, 0);

      // Cycle 1: 250 ms -> ~90 deg (cos ~ 0), 1000 ms -> ~360 deg (cos ~ 1).
      await tester.pump(const Duration(milliseconds: 250));
      expect(spinnerCos(), lessThan(0.25));
      await tester.pump(const Duration(milliseconds: 750));
      expect(spinnerCos(), greaterThan(0.85));
      // Cycle 2 (t = 1250 ms inside step 1): must rotate past 0 again; fails if
      // _LoadingSpinner uses forward(from: 0) instead of repeat().
      await tester.pump(const Duration(milliseconds: 250));
      expect(spinnerIcon, findsOneWidget);
      expect(spinnerCos(), lessThan(0.25));
    },
  );

  testWidgets(
    'timers and animations stop when covered by TickerMode or a dialog, and on dispose',
    (tester) async {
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
      await tester.pump(const Duration(milliseconds: 350));
      expect(_hasActiveTimer(tester), isTrue);

      // Leaving the page disposes and cancels the timer cleanly.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'requires ~200 px of the stage visible to play and stops when scrolled off screen',
    (tester) async {
      final controller = _ShowcaseController(BridgePlatform.ios);
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _mount(
        tester,
        controller,
        size: const Size(390, 600),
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

      // Initially completely off screen below viewport.
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);

      // Scroll until only ~80 px of the 304 px stage peeks in (< 200 px):
      // still must not play.
      final stageTop = tester.getTopLeft(find.byType(PreviewStage)).dy;
      scrollController.jumpTo(stageTop - 600 + 80);
      await tester.pump();
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(_hasActiveTimer(tester), isFalse);

      // Scroll until >= 220 px of the stage is visible: starts playing.
      scrollController.jumpTo(stageTop - 600 + 240);
      await tester.pump();
      expect(_hasActiveTimer(tester), isTrue);
      expect(_hasRunningAnimation(tester), isTrue);

      // Scroll stage off screen above viewport: stops immediately.
      scrollController.jumpTo(stageTop + 500);
      await tester.pump();
      expect(_hasActiveTimer(tester), isFalse);
      expect(_hasRunningAnimation(tester), isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(_hasActiveTimer(tester), isFalse);
    },
  );

  testWidgets(
    'timers and animations stop when app goes to background and resume on foreground',
    (tester) async {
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
    },
  );

  testWidgets(
    'reduced motion stops timers and animations and shows the final step',
    (tester) async {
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
        expect(find.text('Tab 已上屏'), findsOneWidget);

        await tester.pump(const Duration(seconds: 5));
        expect(find.text('Tab 已上屏'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('ai-feature-card-desktop-correction')),
        );
        await tester.pumpAndSettle();
        expect(find.text('已修复'), findsOneWidget);
        expect(_hasActiveTimer(tester), isFalse);
        expect(_hasRunningAnimation(tester), isFalse);

        await tester.tap(find.byKey(const ValueKey('ai-demo-play-toggle')));
        await tester.pumpAndSettle();
        expect(find.text('已修复'), findsNothing);
        expect(_hasActiveTimer(tester), isFalse);
        expect(_hasRunningAnimation(tester), isFalse);
      }
    },
  );

  testWidgets(
    'screen readers get step text without live-region repeated announcements',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final controller = _ShowcaseController(BridgePlatform.macOs);
        await _mount(tester, controller, size: const Size(1024, 900));

        final specs = showcaseFeaturesFor(BridgePlatform.macOs);
        expect(
          find.bySemanticsLabel(specs.first.stepAnnouncement(0)),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('demo-step-desktop-predict-2')),
        );
        await tester.pumpAndSettle();
        expect(
          find.bySemanticsLabel(specs.first.stepAnnouncement(2)),
          findsOneWidget,
        );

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
    },
  );

  testWidgets(
    'image themes, glass themes, and mutated user themes render cleanly with centred content',
    (tester) async {
      final core = SkinCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      // Real userRoot pointing at preset background pictures so Image widgets
      // load genuine PNGs instead of silently falling back on empty root.
      final tempRoot = Directory.systemTemp.createTempSync('keytao-showcase-');
      addTearDown(() {
        if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
      });
      Link('${tempRoot.path}/theme-backgrounds').createSync(
        Directory('../crates/keytao-theme/backgrounds').absolute.path,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        final context = tester.element(find.byType(SizedBox));
        for (final id in const ['ridge-day', 'sky-day']) {
          final img = themeBackgroundImage(tempRoot.path, id)!;
          await precacheImage(img, context);
        }
      });

      // 1. All preset image, glass, and custom themes through all 16 steps per
      // platform (light + dark), plus vertical centring checks on image/glass
      // themes with real background pictures loaded from tempRoot.
      const centredThemes = {
        'keytao.ridge',
        'keytao.sky',
        'keytao.liquid-glass',
        'keytao.peach',
      };
      for (final themeId in const [
        'keytao.ridge',
        'keytao.sky',
        'keytao.leaves',
        'keytao.liquid-glass',
        'keytao.flow',
        'keytao.phosphor',
        'keytao.keycap',
        'keytao.peach',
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
              userRoot: tempRoot.path,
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
              for (var s = 0; s < feature.stepLabels.length; s++) {
                await tester.tap(
                  find.byKey(ValueKey('demo-step-${feature.id}-$s')),
                );
                await tester.pumpAndSettle();
                expect(
                  tester.takeException(),
                  isNull,
                  reason: '$themeId $platform $look ${feature.id} step $s',
                );
                if (centredThemes.contains(themeId)) {
                  if (platform == BridgePlatform.macOs &&
                      feature.id == 'desktop-predict' &&
                      s == 2) {
                    final chipText = find.text('1 真不错');
                    final panelClip = find
                        .ancestor(of: chipText, matching: find.byType(ClipRRect))
                        .first;
                    final panelRect = tester.getRect(panelClip);
                    final textRect = tester.getRect(chipText);
                    expect(
                      (textRect.center.dy - panelRect.center.dy).abs(),
                      lessThanOrEqualTo(0.5),
                      reason: '$themeId $look desktop cloud text not centred',
                    );
                  } else if (platform == BridgePlatform.ios &&
                      feature.id == 'mobile-correction' &&
                      s == 2) {
                    final chipText = find.text('吃饭');
                    // The suggestion sits in the keyboard's own top row.
                    final row = find.ancestor(
                      of: chipText,
                      matching: find.byKey(const ValueKey('ai-phone-row')),
                    );
                    expect(
                      find.ancestor(
                        of: row,
                        matching: find.byType(MobileKeyboardPreview),
                      ),
                      findsOneWidget,
                    );
                    final stripRect = tester.getRect(row);
                    final textRect = tester.getRect(chipText);
                    expect(
                      (textRect.center.dy - stripRect.center.dy).abs(),
                      lessThanOrEqualTo(0.5),
                      reason: '$themeId $look phone strip text not centred',
                    );
                  }
                }
              }
            }
          }
        }
      }

      // 2. Corrupt panel themes and mutated themes targeting every guard check.
      Map<String, dynamic> validCopy() => Map<String, dynamic>.from(
        (core.find('keytao.blank').looks['light'] as Map<String, dynamic>).map(
          (k, v) => MapEntry(k, v),
        ),
      );
      Map<String, dynamic> deepCopy(Map<String, dynamic> src) => {
        for (final e in src.entries)
          e.key: e.value is Map<String, dynamic>
              ? deepCopy(e.value as Map<String, dynamic>)
              : e.value is List
              ? List.of(e.value as List)
              : e.value,
      };
      final corruptPanel = <String, dynamic>{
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
            'backgroundImage':
                'custom-0000000000000000000000000000000000000000000000000000000000000000',
            'key': {'cornerRadius': 500.0},
          },
        },
      };
      final mutations = <Map<String, dynamic>>[
        <String, dynamic>{},
        corruptPanel,
        deepCopy(validCopy())..['ui'] = 'not-a-map',
        deepCopy(validCopy())..['font']['effectiveFamily'] = 12345,
        deepCopy(validCopy())..['modeHint']['englishText'] = 42,
        deepCopy(validCopy())..['modeHint']['chineseText'] = true,
        deepCopy(validCopy())
          ..['mobile']['keyboard']['backgroundGradientAngle'] = '90deg',
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes']['enter']['backgroundGradientAngle'] =
              'bad',
        deepCopy(validCopy())
          ..['mobile']['keyboard']['backgroundImage'] = 999,
        deepCopy(validCopy())
          ..['mobile']['candidateBar']['commentFontSize'] = 'large',
        deepCopy(validCopy())
          ..['mobile']['keyboard']['key'].remove('hintFontScale'),
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes'].remove('enter'),
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes'].remove('space'),
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes'].remove('shift'),
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes'].remove('backspace'),
        deepCopy(validCopy())
          ..['mobile']['keyboard']['keyTypes']['function']['background'] = null,
        deepCopy(validCopy())
          ..['mobile']['keyboard']['key']['borderWidth'] = -2.0,
        deepCopy(validCopy())
          ..['mobile']['keyboard']['toolbar']['buttonBorderWidth'] = -1.0,
        deepCopy(validCopy())
          ..['mobile']['keyboard']['backgroundGradient'] = [
            {'red': 255, 'green': 0, 'blue': 0, 'alpha': 255},
          ],
      ];

      for (final platform in const [
        BridgePlatform.windows,
        BridgePlatform.ios,
        BridgePlatform.android,
      ]) {
        for (final odd in mutations) {
          final controller = _ShowcaseController(platform, customTheme: odd);
          await _mount(
            tester,
            controller,
            size: const Size(390, 900),
            disableAnimations: true,
          );
          if (identical(odd, corruptPanel)) {
            for (final feature in showcaseFeaturesFor(platform)) {
              await tester.tap(
                find.byKey(ValueKey('ai-feature-card-${feature.id}')),
              );
              await tester.pumpAndSettle();
              expect(tester.takeException(), isNull);
            }
          } else {
            expect(tester.takeException(), isNull);
          }
        }

        final throwing = _ShowcaseController(platform, throwOnTheme: true);
        await _mount(
          tester,
          throwing,
          size: const Size(390, 900),
          disableAnimations: true,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'mobile keyboard fills phone mockup width with no bottom gap across window sizes',
    (tester) async {
      final core = SkinCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      const sizes = <Size>[
        Size(360, 800),
        Size(390, 844),
        Size(412, 915),
        Size(430, 932),
        Size(700, 860),
        Size(768, 1024),
        Size(844, 390),
      ];
      for (final platform in const [
        BridgePlatform.ios,
        BridgePlatform.android,
      ]) {
        for (final size in sizes) {
          final controller = _ShowcaseController(platform);
          await _mount(
            tester,
            controller,
            size: size,
            disableAnimations: true,
          );
          // Step 0 shows the phone mockup with MobileKeyboardPreview.
          final step0 = find.byKey(
            const ValueKey('demo-step-mobile-live-translate-0'),
          );
          await tester.ensureVisible(step0);
          await tester.pump();
          await tester.tap(step0);
          await tester.pumpAndSettle();
          final kbFinder = find.byType(MobileKeyboardPreview);
          expect(kbFinder, findsOneWidget, reason: '$platform $size');
          final phoneBox = find
              .ancestor(of: kbFinder, matching: find.byType(Stack))
              .first;
          final phoneRect = tester.getRect(phoneBox);
          final kbRect = tester.getRect(kbFinder);
          expect(
            (kbRect.left - phoneRect.left).abs(),
            lessThanOrEqualTo(1.0),
            reason: '$platform $size left gap=${kbRect.left - phoneRect.left}',
          );
          expect(
            (phoneRect.right - kbRect.right).abs(),
            lessThanOrEqualTo(1.0),
            reason:
                '$platform $size right gap=${phoneRect.right - kbRect.right}',
          );
          expect(
            (phoneRect.bottom - kbRect.bottom).abs(),
            lessThanOrEqualTo(1.0),
            reason:
                '$platform $size bottom gap=${phoneRect.bottom - kbRect.bottom}',
          );
          expect(tester.takeException(), isNull);
        }
      }
    },
  );

  testWidgets('matches prototype typography, sizing, alignment, and phone aspect ratio', (
    tester,
  ) async {
    // Desktop checks at 1200 wide.
    final desktop = _ShowcaseController(BridgePlatform.macOs);
    await _mount(
      tester,
      desktop,
      size: const Size(1200, 900),
      disableAnimations: true,
    );

    // Selected feature card has no top highlight; unselected card has highlight.
    final selectedDecor = tester
        .widget<AnimatedContainer>(
          find
              .descendant(
                of: find.byKey(
                  const ValueKey('ai-feature-card-desktop-predict'),
                ),
                matching: find.byType(AnimatedContainer),
              )
              .first,
        )
        .decoration! as AppDecoration;
    expect(selectedDecor.highlight, isNull);
    final unselectedDecor = tester
        .widget<AnimatedContainer>(
          find
              .descendant(
                of: find.byKey(
                  const ValueKey('ai-feature-card-desktop-correction'),
                ),
                matching: find.byType(AnimatedContainer),
              )
              .first,
        )
        .decoration! as AppDecoration;
    expect(unselectedDecor.highlight, isNotNull);

    // Loading card is 40 x 40 (includes 1 px border on both sides).
    await tester.tap(find.byKey(const ValueKey('demo-step-desktop-predict-1')));
    await tester.pumpAndSettle();
    final loadingClip = find
        .ancestor(
          of: find.byKey(const ValueKey('ai-sparkle-loading')),
          matching: find.byType(ClipRRect),
        )
        .first;
    final loadingCard = find
        .ancestor(of: loadingClip, matching: find.byType(Container))
        .first;
    expect(tester.getSize(loadingCard).width, closeTo(40.0, 0.5));
    expect(tester.getSize(loadingCard).height, closeTo(40.0, 0.5));

    // Desktop candidate chips inherit 16/24.
    await tester.tap(find.byKey(const ValueKey('demo-step-desktop-predict-2')));
    await tester.pumpAndSettle();
    final chipWidget = tester.widget<Text>(find.text('1 真不错'));
    expect(chipWidget.style!.fontSize, 16.0);
    expect(chipWidget.style!.height, closeTo(24 / 16, 0.001));

    // Desktop assistant: mark is tight around its text (19 px high inside a
    // 48 px editor, never stretching or wrapping the caret); second row sits
    // right below header.
    await tester.tap(
      find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('demo-step-desktop-assistant-2')),
    );
    await tester.pumpAndSettle();
    final markText = find.text('明天开会改到下午三点');
    final markStack = find
        .ancestor(of: markText, matching: find.byType(Stack))
        .first;
    final markHighlight = find
        .descendant(of: markStack, matching: find.byType(ColoredBox))
        .first;
    expect(tester.getSize(markHighlight).height, closeTo(19.0, 0.5));
    expect(tester.getSize(markHighlight).width, lessThan(220.0));
    final editorContainer = find
        .ancestor(of: markText, matching: find.byType(Container))
        .first;
    expect(tester.getSize(editorContainer).height, closeTo(48.0, 0.5));

    final assistHeaderRect = tester.getRect(find.text('AI 润色与翻译 · 正式'));
    final assistResultWidget = tester.widget<Text>(
      find.text('会议时间已调整至明天下午三点，请知悉。'),
    );
    expect(assistResultWidget.style!.fontSize, 15.0);
    expect(assistResultWidget.style!.height, closeTo(24 / 15, 0.001));
    final assistResultRect = tester.getRect(
      find.text('会议时间已调整至明天下午三点，请知悉。'),
    );
    // Second row (32 px) begins immediately below the 18 px header: 24 px text
    // centred inside 32 px sits 4 px below header bottom (not pushed 11 px down).
    expect(
      assistResultRect.top - assistHeaderRect.bottom,
      closeTo(4.0, 1.0),
    );

    // Desktop correction step 0: red wavy underline renders at ~3.33 px total
    // height (matching Blink's 1 px wavy underline, not flattened to 1.67 px).
    await tester.tap(
      find.byKey(const ValueKey('ai-feature-card-desktop-correction')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('demo-step-desktop-correction-0')),
    );
    await tester.pumpAndSettle();
    final wrongText = find.text('格试');
    final wrongRect = tester.getRect(wrongText);
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.ancestor(of: wrongText, matching: find.byType(RepaintBoundary)).first,
    );
    final boundaryTopLeft = boundary.localToGlobal(Offset.zero);
    final localRect = wrongRect.shift(-boundaryTopLeft);
    final waveMetrics = await tester.runAsync(() async {
      const dpr = 3.0;
      final image = await boundary.toImage(pixelRatio: dpr);
      final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final w = image.width;
      final h = image.height;
      image.dispose();
      final x0 = (localRect.left * dpr).floor().clamp(0, w - 1);
      final x1 = (localRect.right * dpr).ceil().clamp(x0 + 1, w);
      final y0 = ((localRect.top + 18) * dpr).floor().clamp(0, h - 1);
      final y1 = ((localRect.bottom + 6) * dpr).ceil().clamp(y0 + 1, h);
      var minY = h;
      var maxY = -1;
      for (var y = y0; y < y1; y++) {
        var rowRed = 0;
        for (var x = x0; x < x1; x++) {
          final i = (y * w + x) * 4;
          final r = data.getUint8(i);
          final g = data.getUint8(i + 1);
          if (r - g > 20) rowRed++;
        }
        if (rowRed >= 4) {
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
      final heightCss = maxY >= minY ? (maxY - minY + 1) / dpr : 0.0;
      final topOffsetCss = minY / dpr - localRect.top;
      final bottomOffsetCss = (maxY + 1) / dpr - localRect.top;
      return (heightCss, topOffsetCss, bottomOffsetCss);
    });
    expect(waveMetrics!.$1, closeTo(3.33, 0.5));
    expect(waveMetrics.$2, closeTo(21.83, 1.0));
    expect(waveMetrics.$3, closeTo(25.17, 1.0));

    // Phone at 700 wide keeps true 390:386 aspect ratio (~244.5 x 242).
    final phone = _ShowcaseController(BridgePlatform.ios);
    await _mount(
      tester,
      phone,
      size: const Size(700, 900),
      disableAnimations: true,
    );
    await tester.tap(
      find.byKey(const ValueKey('demo-step-mobile-live-translate-2')),
    );
    await tester.pumpAndSettle();
    final langChip = tester.widget<Text>(find.text('译'));
    expect(langChip.style!.fontSize, 17.0);
    expect(langChip.style!.height, closeTo(24 / 17, 0.001));
    expect(find.text('EN'), findsOneWidget);
    expect(find.byIcon(AppIcons.arrowRight), findsOneWidget);
    expect(find.byIcon(AppIcons.chevronDown), findsOneWidget);

    final phoneBox = find
        .ancestor(
          of: find.textContaining('明天下午三点开会'),
          matching: find.byType(Stack),
        )
        .first;
    final phoneRect = tester.getRect(phoneBox);
    expect(phoneRect.width / phoneRect.height, closeTo(390 / 386, 0.01));
    expect(phoneRect.width, closeTo(244.5, 2.0));
    expect(phoneRect.height, closeTo(242.0, 2.0));

    // Phone feature 2 step 2: status text sits at top of the sheet card.
    await tester.tap(
      find.byKey(const ValueKey('ai-feature-card-mobile-transform')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('demo-step-mobile-transform-1')),
    );
    await tester.pumpAndSettle();
    final waitFinder = find.text('正在按「正式」风格润色…');
    final sheetCard = find
        .ancestor(of: waitFinder, matching: find.byType(Container))
        .first;
    final sheetCardRect = tester.getRect(sheetCard);
    final waitRect = tester.getRect(waitFinder);
    expect(
      waitRect.top - sheetCardRect.top,
      lessThan(sheetCardRect.height * 0.25),
    );

    // Phone feature 2 step 4: result wraps (not ellipsized to 1 line).
    await tester.tap(
      find.byKey(const ValueKey('demo-step-mobile-transform-3')),
    );
    await tester.pumpAndSettle();
    final wrappedRich = tester.widget<Text>(
      find.byWidgetPredicate(
        (w) =>
            w is Text &&
            w.textSpan != null &&
            w.textSpan!.toPlainText().contains('烦请您尽快协助查看此项内容，谢谢。'),
      ),
    );
    expect(wrappedRich.maxLines, isNull);
    expect(wrappedRich.overflow, isNull);
  });

  testWidgets(
    'Android touch targets are at least 44 px and keyboard navigation changes selection',
    (tester) async {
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
      expect(playSize.width, greaterThanOrEqualTo(44));
      expect(playSize.height, greaterThanOrEqualTo(44));

      final featureSize = tester.getSize(
        find.byKey(const ValueKey('ai-feature-card-mobile-live-translate')),
      );
      expect(featureSize.height, greaterThanOrEqualTo(44));

      final stepSize = tester.getSize(
        find.byKey(const ValueKey('demo-step-mobile-live-translate-0')),
      );
      expect(stepSize.height, greaterThanOrEqualTo(44));

      // Keyboard arrow navigation actually moves selection in both radio groups.
      final desktop = _ShowcaseController(BridgePlatform.macOs);
      await _mount(
        tester,
        desktop,
        size: const Size(1200, 900),
        disableAnimations: true,
      );
      expect(find.text('Tab 已上屏'), findsOneWidget);

      final firstFeature = find.byKey(
        const ValueKey('ai-feature-card-desktop-predict'),
      );
      Focus.of(
        tester.element(
          find.descendant(of: firstFeature, matching: find.byType(Text)).first,
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      // Feature 1 (AI 错字修复) is now selected, showing its final step ("已修复").
      expect(find.text('已修复'), findsOneWidget);
      expect(find.text('Tab 已上屏'), findsNothing);

      // ArrowLeft on step 3 moves step selection to step 2 (shows "格试" and "格式").
      final lastStep = find.byKey(
        const ValueKey('demo-step-desktop-correction-3'),
      );
      Focus.of(
        tester.element(
          find.descendant(of: lastStep, matching: find.byType(Text)).first,
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.text('格试'), findsAtLeastNWidgets(1));
      expect(find.text('已修复'), findsNothing);
    },
  );

  testWidgets(
    'desktop AI copy reflects configured shortcuts and names menu when disabled',
    (tester) async {
      // macOS custom and disabled shortcuts in showcase specs, scene tag, and setup guide.
      final mac = _ShowcaseController(BridgePlatform.macOs)
        ..desktopAiAssistantHotkey = 'Control+Shift+k'
        ..desktopAiLiveTranslateHotkey = 'F8'
        ..desktopAiLivePolishHotkey = 'disabled';
      await _mount(
        tester,
        mac,
        size: const Size(1200, 1100),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpace.s16),
          child: Column(
            children: [
              AiSetupGuide(
                controller: mac,
                enablePrediction: () {},
                accessibility: const AiAccessibilityStep(
                  effective: false,
                  badgeLabel: '未授权',
                  badgeTone: Tone.warning,
                  description: 'test',
                ),
              ),
              AiFeatureShowcase(controller: mac),
            ],
          ),
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
      );
      await _drainTap(tester);
      // Step 0 shows custom shortcut tag and setup guide badge.
      expect(find.text('⌃⇧K'), findsNWidgets(2));
      expect(find.textContaining('按 F8 开启「边输边译」'), findsOneWidget);
      expect(find.textContaining('菜单栏输入法菜单开启「边输边润色」'), findsOneWidget);
      expect(find.textContaining('也可按 ⌃⇧K 打开完整浮窗'), findsOneWidget);
      expect(find.textContaining('⌃⌥A'), findsNothing);
      expect(find.textContaining('⌃⌥T'), findsNothing);
      expect(find.textContaining('⌃⌥P'), findsNothing);

      // Disable assistant too -> scene tag and setup guide name the menu instead.
      mac.desktopAiAssistantHotkey = 'disabled';
      mac.notifyListeners();
      await tester.pump();
      expect(find.text('输入法菜单'), findsOneWidget);
      expect(find.textContaining('在菜单栏输入法菜单选择「AI 润色与翻译」'), findsOneWidget);
      expect(find.text('⌃⇧K'), findsNothing);

      // Windows custom and all-disabled copy.
      final winCustom = showcaseFeaturesFor(
        BridgePlatform.windows,
        aiAssistantHotkey: 'F8',
        aiLiveTranslateHotkey: 'disabled',
        aiLivePolishHotkey: 'Control+Shift+p',
      ).firstWhere((s) => s.id == 'desktop-assistant');
      expect(winCustom.usage, contains('按 F8 打开「AI 润色与翻译」'));
      expect(winCustom.usage, contains('按 Ctrl+Shift+P 开启「边输边润色」'));
      expect(winCustom.usage, contains('「边输边译」可右键任务栏/托盘中的 KeyTao 输入法图标开启'));
      expect(winCustom.usage, isNot(contains('Ctrl+Alt+T')));
      expect(winCustom.stepDescriptions.first, contains('F8 / Ctrl+Shift+P'));

      final winOff = showcaseFeaturesFor(
        BridgePlatform.windows,
        aiAssistantHotkey: 'disabled',
        aiLiveTranslateHotkey: 'disabled',
        aiLivePolishHotkey: 'disabled',
      ).firstWhere((s) => s.id == 'desktop-assistant');
      expect(winOff.usage, contains('右键任务栏/托盘中的 KeyTao 输入法图标'));
      expect(winOff.usage, isNot(contains('Ctrl+Alt+')));
      expect(winOff.stepLabels.first, '右键菜单开启');
      expect(winOff.stepDescriptions.first, isNot(contains('Ctrl+Alt+')));

      // Linux custom key and disabled setup guide.
      final linux = _ShowcaseController(BridgePlatform.linux)
        ..desktopAiAssistantHotkey = 'Control+Alt+k';
      await _mount(
        tester,
        linux,
        size: const Size(1200, 900),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpace.s16),
          child: AiSetupGuide(controller: linux, enablePrediction: () {}),
        ),
      );
      expect(find.text('Ctrl+Alt+K'), findsOneWidget);
      linux.desktopAiAssistantHotkey = 'disabled';
      linux.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('Ctrl+Alt+K'), findsNothing);
      expect(
        find.textContaining('右键状态栏输入法图标，选择「AI 润色与翻译」'),
        findsOneWidget,
      );
    },
  );
}
