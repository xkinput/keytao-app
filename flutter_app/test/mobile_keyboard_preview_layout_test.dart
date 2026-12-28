import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';

import 'view_fixture.dart';

void main() {
  final surface = find.byKey(const ValueKey('mobile-keyboard-preview'));
  final platform = TargetPlatformVariant.only(TargetPlatform.android);
  late Map<String, dynamic> theme;
  late ScrollController pageScroll;

  Future<void> pumpPreview(
    WidgetTester tester, {
    double? width,
    String previewKey = 'preview',
    String candidatePrefix = '候选词',
    bool showCandidates = true,
  }) async {
    final preview = CandidatePanelPreview(
      key: ValueKey(previewKey),
      theme: theme,
      keyboard: true,
      showPreedit: false,
      showKeyboardCandidates: showCandidates,
      candidates: [
        for (var index = 0; index < 8; index++)
          (text: '$candidatePrefix $index', comment: 'comment $index'),
      ],
      onEditField: (_) {},
    );
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.android,
        home: FScaffold(
          childPad: false,
          child: SingleChildScrollView(
            key: const PageStorageKey('page'),
            controller: pageScroll,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (width == null)
                  preview
                else
                  Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(width: width, child: preview),
                  ),
                const SizedBox(height: 2000),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void configureScreen(WidgetTester tester) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    pageScroll = ScrollController();
    addTearDown(pageScroll.dispose);
    final controller = ViewController(BridgePlatform.android);
    addTearDown(controller.dispose);
    theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
  }

  testWidgets('phone keyboard keeps its natural ratio in both slots', (
    tester,
  ) async {
    configureScreen(tester);
    for (final slotWidth in [390.0, 300.0]) {
      await pumpPreview(tester, width: slotWidth == 390 ? null : slotWidth);
      final size = tester.getSize(surface);
      final rect = tester.getRect(surface);
      final reason = '$slotWidth px slot';
      expect(size.width, 390, reason: reason);
      expect(
        rect.width / rect.height,
        closeTo(size.width / size.height, 0.01),
        reason: reason,
      );
      expect(rect.width, closeTo(slotWidth, 0.5), reason: reason);
    }
  }, variant: platform);

  testWidgets('phone preview starts candidates at the leading inset', (
    tester,
  ) async {
    configureScreen(tester);
    final bar = find.byKey(const ValueKey('mobile-candidate-bar-preview'));
    final chip = find.byKey(const ValueKey('mobile-candidate-preview-item-0'));
    double inset() {
      final barBox = tester.renderObject<RenderBox>(bar);
      final chipBox = tester.renderObject<RenderBox>(chip);
      return barBox.globalToLocal(chipBox.localToGlobal(Offset.zero)).dx;
    }

    await pumpPreview(tester);
    final initialInset = inset();
    await tester.drag(bar, const Offset(-200, 0));
    await tester.pumpAndSettle();
    final draggedInset = inset();

    pageScroll.jumpTo(300);
    await tester.pumpAndSettle();
    await pumpPreview(tester, previewKey: 'remounted');
    final remountedInset = inset();
    await pumpPreview(tester, previewKey: 'remounted', candidatePrefix: '新候选词');
    final updatedInset = inset();

    pageScroll.jumpTo(0);
    await pumpPreview(tester, previewKey: 'toolbar', showCandidates: false);
    pageScroll.jumpTo(300);
    await tester.pumpAndSettle();
    await pumpPreview(
      tester,
      previewKey: 'toolbar-remounted',
      showCandidates: false,
    );
    final toolbarPositions = tester
        .stateList<ScrollableState>(
          find.descendant(of: surface, matching: find.byType(Scrollable)),
        )
        .where(
          (state) =>
              axisDirectionToAxis(state.axisDirection) == Axis.horizontal,
        )
        .map((state) => state.position.pixels)
        .toList();
    expect(pageScroll.offset, 300);
    expect(
      [initialInset, draggedInset, remountedInset, updatedInset],
      everyElement(closeTo(8, 0.01)),
      reason: 'initial, dragged, remounted, and updated leading insets',
    );
    expect(toolbarPositions, isNotEmpty);
    expect(toolbarPositions, everyElement(0));
  }, variant: platform);

  testWidgets(
    'punctuation labels use default key background unless style is accent',
    (tester) async {
      configureScreen(tester);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: FScaffold(
            childPad: false,
            child: MobileKeyboardPreview(
              theme: theme,
              schemeName: '键道6',
              layoutOverride: const {
                'rows': [
                  [
                    {'label': 'a', 'value': 'a'},
                    {'label': ',', 'value': ','},
                    {'label': '.', 'value': '.'},
                    {'label': '，', 'value': '，'},
                    {'label': '。', 'value': '。'},
                    {'label': '!', 'value': '!', 'style': 'accent'},
                  ],
                ],
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Color? keyColor(String label) =>
          (tester
                      .widget<Container>(
                        find.byKey(ValueKey('keyboard-preview-key-$label')),
                      )
                      .decoration
                  as BoxDecoration?)
              ?.color;

      final plainColor = keyColor('a');
      final accentColor = keyColor('!');
      expect(plainColor, isNotNull);
      expect(accentColor, isNotNull);
      expect(accentColor, isNot(plainColor));
      for (final label in const [',', '.', '，', '。']) {
        expect(keyColor(label), plainColor, reason: 'label "$label"');
      }
    },
    variant: platform,
  );

  testWidgets('the default look keeps its own bubble, arrow and selection', (
    tester,
  ) async {
    final themes =
        jsonDecode(
              utf8.decode(
                gzip.decode(
                  File('test/fixtures/themes.json.gz').readAsBytesSync(),
                ),
              ),
            )['themes']
            as List;
    final look = themes.firstWhere(
      (theme) => theme['id'] == 'keytao.standard',
    )['light'];
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.android,
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: look as Map<String, dynamic>,
              schemeName: '键道6',
              showCandidates: true,
              candidates: const [(text: '这', comment: 'zhè')],
              pressedKey: 'g',
              shifted: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bubble = tester.widget<Container>(
      find.byKey(const ValueKey('keyboard-preview-bubble')),
    );
    expect((bubble.decoration! as BoxDecoration).gradient, isNotNull);
    expect((bubble.child! as Text).data, 'G');
    expect(find.text('换行'), findsNothing);
    expect(find.byIcon(AppIcons.cornerDownLeft), findsOneWidget);

    // A solid color beside the gradient would dim it, because both are translucent.
    final decorations = tester
        .widgetList<Container>(find.byType(Container))
        .map((container) => container.decoration)
        .whereType<BoxDecoration>()
        .where((decoration) => decoration.gradient != null);
    expect(decorations.length, greaterThan(30));
    for (final decoration in decorations) {
      expect(decoration.color?.a ?? 1, 1);
    }
    // Only the theme editor outlines a key.
    final pressed = tester.widget<Container>(
      find.byKey(const ValueKey('keyboard-preview-key-g')),
    );
    expect((pressed.foregroundDecoration! as BoxDecoration).border, isNull);
    for (final hint in const ['☑', '✂', '❐', '▣']) {
      final finder = find.text(hint);
      expect(finder, findsOneWidget, reason: 'built-in edit hint $hint');
      final text = tester.widget<Text>(finder);
      expect(
        text.style?.fontFamily,
        'KeyTaoIcons',
        reason: 'edit hint $hint uses KeyTaoIcons',
      );
    }
    expect(
      tester.widget<Text>(find.text('#')).style?.fontFamily,
      isNot('KeyTaoIcons'),
      reason: 'plain hints stay on the regular font',
    );
  }, variant: platform);

  test('a gradient can fill a box without a size', () {
    final gradient = themePreviewGradient({
      'backgroundGradient': [
        for (final red in [0, 128, 255])
          {'red': red, 'green': 0, 'blue': 0, 'alpha': 255},
      ],
      'backgroundGradientAngle': 135,
    })!;
    for (final size in const [Size.zero, Size(0, 40), Size(40, 0)]) {
      expect(() => gradient.createShader(Offset.zero & size), returnsNormally);
    }
  });
}
