import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_buttons.dart';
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

  testWidgets('glass keys keep their own colour under the highlight', (
    tester,
  ) async {
    final look =
        (jsonDecode(
                  utf8.decode(
                    gzip.decode(
                      File('test/fixtures/themes.json.gz').readAsBytesSync(),
                    ),
                  ),
                )['themes']
                as List)
            .firstWhere((t) => t['id'] == 'keytao.liquid-glass')['light'];
    configureScreen(tester);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: FScaffold(
          childPad: false,
          child: MobileKeyboardPreview(
            theme: look as Map<String, dynamic>,
            schemeName: '键道6',
            layoutOverride: const {
              'rows': [
                [
                  {'label': 'a', 'value': 'a'},
                  {'label': '!', 'value': '!', 'style': 'accent'},
                ],
              ],
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    BoxDecoration face(String label) =>
        tester
                .widget<Container>(
                  find.byKey(ValueKey('keyboard-preview-key-$label')),
                )
                .decoration!
            as BoxDecoration;
    expect(face('!').color, isNot(face('a').color));
    for (final label in const ['a', '!']) {
      final colors = face(label).gradient!.colors;
      // The middle stop is clear, so the plain key colour shows there.
      expect(colors[1], face(label).color, reason: 'label "$label"');
      expect(colors.first, isNot(colors[1]), reason: 'label "$label"');
    }
  }, variant: platform);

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
      (theme) => theme['id'] == 'keytao.peach',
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

  test('row metrics follow contract A across gaps 0, 6, 20 and little room', () {
    // Gap 0: bar inset stays at least 4, row height uses full height.
    final g0 = computeMobileKeyboardRowMetrics(
      keyboardHeight: 238,
      barHeight: 50,
      rows: 4,
      configuredGap: 0,
      minKeyHeight: 36,
    );
    expect(g0.verticalGap, 0);
    expect(g0.barInset, 4);
    expect(g0.rowStart, 0);
    expect(g0.rowHeight, closeTo(59.5, 0.001));
    expect(g0.barItemHeight(50), 42);

    // Gap 6 at 238 and 340: start is 0, keys grow with height, gap stays 6.
    for (final h in [238.0, 340.0]) {
      final m = computeMobileKeyboardRowMetrics(
        keyboardHeight: h,
        barHeight: 50,
        rows: 4,
        configuredGap: 6,
        minKeyHeight: 36,
      );
      expect(m.verticalGap, 6);
      expect(m.barInset, 6);
      expect(m.rowStart, 0);
      expect(m.rowHeight, closeTo((h - 24) / 4, 0.001));
      expect(m.barInset + m.rowStart, closeTo(m.verticalGap, 0.001));
    }

    // Gap 20: bar inset clamps at (50 - 30) / 2 = 10, start absorbs the rest (10).
    final g20 = computeMobileKeyboardRowMetrics(
      keyboardHeight: 238,
      barHeight: 50,
      rows: 4,
      configuredGap: 20,
      minKeyHeight: 36,
    );
    expect(g20.verticalGap, 20);
    expect(g20.barInset, 10);
    expect(g20.rowStart, 10);
    expect(g20.rowHeight, closeTo(37.0, 0.001));
    expect(g20.barInset + g20.rowStart, closeTo(20, 0.001));
    expect(g20.rowStart + 4 * (g20.rowHeight + g20.verticalGap), closeTo(238, 0.001));

    // Little room: 160 with 4 rows -> gap 4, key 36.
    final tight4 = computeMobileKeyboardRowMetrics(
      keyboardHeight: 160,
      barHeight: 50,
      rows: 4,
      configuredGap: 6,
      minKeyHeight: 36,
    );
    expect(tight4.verticalGap, closeTo(4.0, 0.001));
    expect(tight4.barInset, closeTo(4.0, 0.001));
    expect(tight4.rowStart, 0);
    expect(tight4.rowHeight, closeTo(36.0, 0.001));
    expect(
      tight4.rowStart + 4 * (tight4.rowHeight + tight4.verticalGap),
      closeTo(160, 0.001),
    );

    // Little room: 160 with 5 rows -> gap 2, key 30.
    final tight5 = computeMobileKeyboardRowMetrics(
      keyboardHeight: 160,
      barHeight: 50,
      rows: 5,
      configuredGap: 6,
      minKeyHeight: 36,
    );
    expect(tight5.verticalGap, closeTo(2.0, 0.001));
    expect(tight5.barInset, closeTo(4.0, 0.001));
    expect(tight5.rowStart, 0);
    expect(tight5.rowHeight, closeTo(30.0, 0.001));
    expect(
      tight5.rowStart + 5 * (tight5.rowHeight + tight5.verticalGap),
      closeTo(160, 0.001),
    );

    // Little room: 238 with 5 rows and gap 20 -> gap 11.6, start 1.6, key 35.68.
    final large5 = computeMobileKeyboardRowMetrics(
      keyboardHeight: 238,
      barHeight: 50,
      rows: 5,
      configuredGap: 20,
      minKeyHeight: 36,
    );
    expect(large5.verticalGap, closeTo(11.6, 0.001));
    expect(large5.barInset, closeTo(10.0, 0.001));
    expect(large5.rowStart, closeTo(1.6, 0.001));
    expect(large5.rowHeight, closeTo(35.68, 0.01));
    expect(
      large5.rowStart + 5 * (large5.rowHeight + large5.verticalGap),
      closeTo(238, 0.001),
    );
  });

  testWidgets(
    'preview rows equalize toolbar gap and keep 9-key row key widths with a middle blank',
    (tester) async {
      configureScreen(tester);
      Future<void> pumpLayout(Map<String, dynamic> layout) async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.android,
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: theme,
                  schemeName: '键道6',
                  showCandidates: true,
                  fullHeight: true,
                  layoutOverride: layout,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      List<Map<String, dynamic>> keys(String letters, {int? gapRightAt}) => [
        for (final (i, ch) in letters.split('').indexed)
          {
            'label': ch,
            'value': ch,
            if (gapRightAt == i) 'gapRight': 1.0,
          },
      ];

      // Check toolbar-to-row0 gap equals row0-to-row1 gap for gaps 6 and 20 at heights 238 and 340.
      for (final (height, gap) in const [
        (238.0, 6.0),
        (340.0, 6.0),
        (238.0, 20.0),
        (238.0, 0.0),
      ]) {
        await pumpLayout({
          'height': height,
          'candidateBarHeight': 50.0,
          'verticalGap': gap,
          'horizontalGap': 4.0,
          'outerInset': 6.0,
          'rows': [
            keys('qwertyuiop'),
            keys('asdfghjkl'),
            keys('zxcvbnm'),
            [
              {'label': '空格', 'value': ' ', 'action': {'type': 'space'}, 'weight': 4.0},
            ],
          ],
        });
        final cand = tester.getRect(
          find.byKey(const ValueKey('mobile-candidate-preview-item-0')),
        );
        final qRect = tester.getRect(
          find.byKey(const ValueKey('keyboard-preview-key-q')),
        );
        final aRect = tester.getRect(
          find.byKey(const ValueKey('keyboard-preview-key-a')),
        );
        final spaceRect = tester.getRect(
          find.byKey(const ValueKey('keyboard-preview-key-空格')),
        );
        final boardRect = tester.getRect(surface);
        final topGap = qRect.top - cand.bottom;
        final betweenGap = aRect.top - qRect.bottom;
        if (gap >= 4) {
          expect(
            topGap,
            closeTo(betweenGap, 1.0),
            reason: 'height=$height gap=$gap top=$topGap between=$betweenGap',
          );
        }
        expect(spaceRect.bottom, lessThanOrEqualTo(boardRect.bottom + 0.5));
      }

      // 9-key row with a blank of 1 in the middle keeps the 10-key row's key width and spans the extra key width.
      await pumpLayout({
        'height': 238.0,
        'candidateBarHeight': 50.0,
        'verticalGap': 6.0,
        'horizontalGap': 4.0,
        'outerInset': 6.0,
        'rows': [
          keys('qwertyuiop'),
          keys('asdfghjkl', gapRightAt: 4),
          keys('zxcvbnm'),
          [
            {'label': '空格', 'value': ' ', 'action': {'type': 'space'}, 'weight': 4.0},
          ],
        ],
      });
      final q = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-q')));
      final p = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-p')));
      final a = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-a')));
      final g = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-g')));
      final h = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-h')));
      final l = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-l')));
      expect(a.width, closeTo(q.width, 0.2));
      expect(g.width, closeTo(q.width, 0.2));
      expect(h.left - g.right, closeTo(q.width + 4.0, 0.5));
      expect(l.right - a.left, closeTo(p.right - q.left - 4.0, 0.5));
    },
    variant: platform,
  );

  testWidgets(
    'toolbar language key and unlabelled mode keys show alphabetChinese/alphabetLatin icons',
    (tester) async {
      configureScreen(tester);
      for (final (ascii, expectedIcon) in const [
        (false, AppIcons.alphabetChinese),
        (true, AppIcons.alphabetLatin),
      ]) {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.android,
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: theme,
                  schemeName: '键道6',
                  asciiMode: ascii,
                  showToolbar: true,
                  showCandidates: false,
                  fullHeight: true,
                  layoutOverride: const {
                    'height': 238.0,
                    'candidateBarHeight': 50.0,
                    'verticalGap': 6.0,
                    'horizontalGap': 4.0,
                    'outerInset': 6.0,
                    'rows': [
                      [
                        {'label': '', 'action': {'type': 'mode', 'value': 'toggle'}},
                        {'label': '', 'action': {'type': 'mode', 'value': 'chinese'}},
                        {'label': '', 'action': {'type': 'mode', 'value': 'english'}},
                        {'label': '自定义', 'action': {'type': 'mode', 'value': 'toggle'}},
                      ],
                    ],
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final langIcon = tester.widget<Icon>(
          find.byKey(const ValueKey('mobile-toolbar-language')),
        );
        expect(langIcon.icon, expectedIcon);
        expect(langIcon.size, 22);
        expect(find.text('En'), findsNothing);
        // Toolbar + toggle mode key follow current state; explicit chinese/english keys always show their value icon.
        expect(find.byIcon(expectedIcon), findsNWidgets(3));
        expect(
          find.byIcon(ascii ? AppIcons.alphabetChinese : AppIcons.alphabetLatin),
          findsOneWidget,
        );
        expect(find.text('自定义'), findsOneWidget);
      }
    },
    variant: platform,
  );

  testWidgets(
    'rounded corners move key hints inward by the spec formula and hard-shadow sink drops its shadow',
    (tester) async {
      configureScreen(tester);
      final themes =
          jsonDecode(
                utf8.decode(
                  gzip.decode(
                    File('test/fixtures/themes.json.gz').readAsBytesSync(),
                  ),
                ),
              )['themes']
              as List;
      Map<String, dynamic> lightOf(String id) =>
          themes.firstWhere((theme) => theme['id'] == id)['light']
              as Map<String, dynamic>;

      // 1. Rounded-corner hint inset: peach (r=24) insets farther than keycap (r=6).
      Future<Offset> hintOffset(String id) async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.android,
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: lightOf(id),
                  schemeName: '键道6',
                  fullHeight: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final keyRect = tester.getRect(
          find.byKey(const ValueKey('keyboard-preview-key-q')),
        );
        final hintRect = tester.getRect(
          find.descendant(
            of: find.byKey(const ValueKey('keyboard-preview-key-q')),
            matching: find.text('1'),
          ),
        );
        return hintRect.topLeft - keyRect.topLeft;
      }

      final keycapHint = await hintOffset('keytao.keycap');
      final peachHint = await hintOffset('keytao.peach');
      expect(keycapHint.dx, closeTo(5.0, 0.25));
      expect(keycapHint.dy, closeTo(3.0, 0.25));
      expect(peachHint.dx, greaterThan(keycapHint.dx + 2.5));
      expect(peachHint.dy, greaterThan(keycapHint.dy + 1.0));

      // 2. Hard-shadow sink (keycap: shadowBlur=0, shadowOffsetY=4) moves down by 4px and hides shadow.
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              child: MobileKeyboardPreview(
                theme: lightOf('keytao.keycap'),
                schemeName: '键道6',
                fullHeight: true,
                editorPreview: true,
                onEditField: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final keyFinder = find.byKey(const ValueKey('keyboard-preview-key-q'));
      final beforeRect = tester.getRect(keyFinder);
      final beforeShadows =
          (tester.widget<Container>(keyFinder).decoration! as BoxDecoration)
              .boxShadow;
      expect(beforeShadows, isNotNull);
      expect(beforeShadows!.last.offset.dy, closeTo(4.0, 0.01));

      final gesture = await tester.startGesture(beforeRect.center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final pressedRect = tester.getRect(keyFinder);
      final pressedShadows =
          (tester.widget<Container>(keyFinder).decoration! as BoxDecoration)
              .boxShadow;
      expect(pressedRect.top - beforeRect.top, closeTo(4.0, 0.25));
      expect(pressedShadows, isNull);

      await gesture.up();
      await tester.pumpAndSettle();
    },
    variant: platform,
  );

  testWidgets(
    'visible toolbar-to-row0 gap equals row0-to-row1 gap on themes with keyInsetY',
    (tester) async {
      configureScreen(tester);
      final themes =
          (jsonDecode(
                    utf8.decode(
                      gzip.decode(
                        File('test/fixtures/themes.json.gz').readAsBytesSync(),
                      ),
                    ),
                  )['themes']
                  as List)
              .cast<Map<String, dynamic>>();
      for (final themeId in const ['keytao.keycap', 'keytao.material-you', 'keytao.liquid-glass']) {
        final look =
            themes.firstWhere((t) => t['id'] == themeId)['light']
                as Map<String, dynamic>;
        final insetY =
            (((look['mobile'] as Map)['keyboard'] as Map)['keyInsetY'] as num?)
                ?.toDouble() ??
            0.0;
        for (final (height, gap) in const [(238.0, 6.0), (340.0, 6.0), (238.0, 20.0)]) {
          final m = computeMobileKeyboardRowMetrics(
            keyboardHeight: height,
            barHeight: 50.0,
            rows: 4,
            configuredGap: gap,
            minKeyHeight: 36.0,
            keyInsetY: insetY,
          );
          final toolbarToRow0 = m.barInset + m.rowStart + insetY;
          final row0ToRow1 = m.verticalGap + 2 * insetY;
          expect(
            (toolbarToRow0 - row0ToRow1).abs(),
            lessThanOrEqualTo(0.01),
            reason: 'theme=$themeId insetY=$insetY height=$height gap=$gap',
          );

          await tester.pumpWidget(
            KeyTaoTheme(
              platform: BridgePlatform.android,
              home: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    showToolbar: true,
                    fullHeight: true,
                    layoutOverride: {
                      'height': height,
                      'candidateBarHeight': 50.0,
                      'verticalGap': gap,
                      'horizontalGap': 4.0,
                      'outerInset': 6.0,
                      'rows': [
                        [
                          {'label': 'q', 'value': 'q'},
                        ],
                        [
                          {'label': 'a', 'value': 'a'},
                        ],
                        [
                          {'label': 'z', 'value': 'z'},
                        ],
                        [
                          {'label': '空格', 'value': ' ', 'action': {'type': 'space'}},
                        ],
                      ],
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final boardTop = tester.getRect(surface).top;
          final toolbarBottom = boardTop + 50.0 - m.barInset;
          final qRect = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-q')));
          final aRect = tester.getRect(find.byKey(const ValueKey('keyboard-preview-key-a')));
          final visibleTopGap = qRect.top - toolbarBottom;
          final visibleBetweenGap = aRect.top - qRect.bottom;
          expect(
            (visibleTopGap - visibleBetweenGap).abs(),
            lessThanOrEqualTo(1.0),
            reason: 'widget theme=$themeId insetY=$insetY height=$height gap=$gap top=$visibleTopGap between=$visibleBetweenGap',
          );
        }
      }
    },
    variant: platform,
  );

  test('tabbed page metrics follow section D defaults, wide cells, and little room', () {
    final normal = computeMobileTabbedPageMetrics(
      totalHeight: 288,
      width: 390,
      barHeight: 50,
      configuredGap: 6,
      outerInset: 6,
      horizontalGap: 4,
      wideCells: false,
    );
    expect(normal.headerTop, 6);
    expect(normal.headerHeight, 38);
    expect(normal.bodyTop, 50);
    expect(normal.footerHeight, 44);
    expect(normal.footerTop, 238);
    expect(normal.bodyHeight, 182);
    expect(normal.columns, 8);
    expect(normal.cellHeight, 42);

    final wide = computeMobileTabbedPageMetrics(
      totalHeight: 288,
      width: 390,
      barHeight: 50,
      configuredGap: 6,
      outerInset: 6,
      horizontalGap: 4,
      wideCells: true,
    );
    expect(wide.columns, 4);

    final tablet = computeMobileTabbedPageMetrics(
      totalHeight: 320,
      width: 700,
      barHeight: 50,
      configuredGap: 6,
      outerInset: 6,
      horizontalGap: 4,
      wideCells: false,
    );
    expect(tablet.columns, 12);

    final tight = computeMobileTabbedPageMetrics(
      totalHeight: 140,
      width: 390,
      barHeight: 36,
      configuredGap: 6,
      outerInset: 6,
      horizontalGap: 4,
      wideCells: false,
    );
    expect(tight.headerHeight, greaterThanOrEqualTo(30));
    expect(tight.footerHeight, greaterThanOrEqualTo(36));
    expect(tight.bodyHeight, greaterThan(0));
    expect(tight.footerTop + tight.footerHeight, lessThanOrEqualTo(140.01));
  });

  testWidgets(
    'tabbed emoji and symbol pages match letters height and section D structure',
    (tester) async {
      configureScreen(tester);
      final tabbedLayout = {
        'height': 238.0,
        'candidateBarHeight': 50.0,
        'verticalGap': 6.0,
        'horizontalGap': 4.0,
        'outerInset': 6.0,
        'rows': [
          [
            {'label': 'q', 'value': 'q'},
            {'label': 'w', 'value': 'w'},
          ],
        ],
        'symbolRows': [
          [
            {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
            {'label': '颜文', 'action': {'type': 'keyboardMode', 'value': 'symbols_kaomoji'}},
            {'label': 'Emoji', 'action': {'type': 'keyboardMode', 'value': 'emoji:last'}},
          ],
          [
            {'label': '【', 'value': '【'},
            {'label': '', 'value': ''},
            {'label': '】', 'value': '】'},
          ],
          [
            {'label': '123', 'action': {'type': 'keyboardMode', 'value': 'numbers'}},
            {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
            {'label': '空格', 'action': {'type': 'space'}},
            {'label': '⌫', 'action': {'type': 'backspace'}},
            {'label': '↵', 'action': {'type': 'enter'}},
          ],
        ],
        'layers': {
          'symbols_kaomoji': [
            [
              {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
              {'label': '颜文', 'action': {'type': 'keyboardMode', 'value': 'symbols_kaomoji'}},
            ],
            [
              {'label': '(*^ω^*)', 'value': '(*^ω^*)'},
              {'label': '╮(╯_╰)╭', 'value': '╮(╯_╰)╭'},
            ],
            [
              {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
              {'label': '空格', 'action': {'type': 'space'}},
            ],
          ],
          'symbols_emoji_face': [
            [
              {'label': '最近', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_recent'}},
              {'label': '表情', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_face'}},
              {'label': '手势', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_hand'}},
            ],
            [
              {'label': '😂', 'value': '😂'},
              {'label': '😀', 'value': '😀'},
            ],
            [
              {'label': '符号', 'action': {'type': 'keyboardMode', 'value': 'symbols:last'}},
              {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
              {'label': '空格', 'action': {'type': 'space'}},
            ],
          ],
        },
      };

      Future<void> pumpLayer(
        String layer, {
        Map<String, dynamic>? layout,
        List<String> recent = const [],
      }) async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.android,
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: theme,
                  schemeName: '键道6',
                  layerName: layer,
                  showToolbar: true,
                  fullHeight: true,
                  recentEntries: recent,
                  layoutOverride: layout ?? tabbedLayout,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpLayer('letters');
      final lettersHeight = tester.getSize(surface).height;
      expect(lettersHeight, closeTo(288.0, 0.5));

      // Symbol page: same height, header filters out Emoji tab, skips empty filler, no recent label when empty.
      await pumpLayer('symbols');
      expect(tester.getSize(surface).height, closeTo(lettersHeight, 0.5));
      expect(find.byKey(const ValueKey('mobile-tabbed-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-tab-symbols')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-tab-symbols_kaomoji')), findsOneWidget);
      expect(find.text('Emoji'), findsNothing);
      expect(find.byKey(const ValueKey('mobile-tabbed-recent-label')), findsNothing);
      expect(find.byKey(const ValueKey('mobile-tabbed-cell-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-cell-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-cell-2')), findsNothing);
      expect(find.byKey(const ValueKey('mobile-tabbed-segment')), findsOneWidget);
      expect(find.byIcon(AppIcons.chevronLeft), findsOneWidget);
      expect(find.byIcon(AppIcons.search), findsOneWidget);

      // Emoji page: skips legacy 最近 tab, renders optional recent section when supplied.
      await pumpLayer('symbols_emoji_face', recent: const ['😂', '👍']);
      expect(tester.getSize(surface).height, closeTo(lettersHeight, 0.5));
      expect(find.byKey(const ValueKey('mobile-tabbed-tab-symbols_emoji_recent')), findsNothing);
      expect(find.byKey(const ValueKey('mobile-tabbed-tab-symbols_emoji_face')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-recent-label')), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-tabbed-recent-divider')), findsOneWidget);

      // Kaomoji uses 4 columns (cell width = 378 / 4 = 94.5) and fontSize 14.
      await pumpLayer('symbols_kaomoji');
      final kaomojiCell = tester.getSize(find.byKey(const ValueKey('mobile-tabbed-cell-0')));
      expect(kaomojiCell.width, closeTo((390 - 12) / 4, 0.5));
      expect(kaomojiCell.height, 42);
      final kaomojiText = tester.widget<Text>(find.text('(*^ω^*)'));
      expect(kaomojiText.style?.fontSize, 14);

      // Layout with only symbol page (no emoji layers) omits the 表情|符号 segment.
      final symbolsOnlyLayout = {
        ...tabbedLayout,
        'layers': const <String, dynamic>{},
      };
      await pumpLayer('symbols', layout: symbolsOnlyLayout);
      expect(find.byKey(const ValueKey('mobile-tabbed-segment')), findsNothing);

      // Plain untabbed symbol layer stays ordinary Contract A key rows.
      final plainSymbolsLayout = {
        'height': 238.0,
        'candidateBarHeight': 50.0,
        'verticalGap': 6.0,
        'horizontalGap': 4.0,
        'outerInset': 6.0,
        'rows': [
          [
            {'label': 'a', 'value': 'a'},
          ],
        ],
        'symbolRows': [
          [
            {'label': '!', 'value': '!'},
            {'label': '@', 'value': '@'},
          ],
          [
            {'label': '#', 'value': '#'},
          ],
        ],
      };
      await pumpLayer('symbols', layout: plainSymbolsLayout);
      expect(find.byKey(const ValueKey('mobile-tabbed-page')), findsNothing);
      expect(find.byKey(const ValueKey('keyboard-preview-key-!')), findsOneWidget);
    },
    variant: platform,
  );

  testWidgets(
    'edit icons use KeyTaoIcons across hints, slots, labels, press bubble, and toolbar while keeping typed symbols/words intact',
    (tester) async {
      configureScreen(tester);

      // Single canonical function handles VS15/VS16 and cut look-alikes.
      expect(editIconGlyphFor('\u2611'), '\u2611');
      expect(editIconGlyphFor('\u2611\uFE0F'), '\u2611');
      expect(editIconGlyphFor('\u2750\uFE0E'), '\u2750');
      expect(editIconGlyphFor('\u2702\uFE0F'), '\u2702');
      expect(editIconGlyphFor('\u2701'), '\u2702');
      expect(editIconGlyphFor('\u2704\uFE0F'), '\u2702');
      expect(editIconGlyphFor('\u25A3\uFE0F'), '\u25A3');
      expect(editIconGlyphFor('\u2702\uFE0F', isEditContext: false), isNull);
      expect(editIconGlyphFor('全选'), isNull);

      final editToolbar = [
        {'id': 'undo', 'action': {'type': 'edit', 'value': 'undo'}, 'enabled': true},
        {'id': 'redo', 'action': {'type': 'edit', 'value': 'redo'}, 'enabled': true},
        {'id': 'select_all', 'action': {'type': 'edit', 'value': 'selectAll'}, 'enabled': true},
        {'id': 'copy', 'action': {'type': 'edit', 'value': 'copy'}, 'enabled': true},
        {'id': 'cut', 'action': {'type': 'edit', 'value': 'cut'}, 'enabled': true},
        {'id': 'paste', 'action': {'type': 'edit', 'value': 'paste'}, 'enabled': true},
        {'id': 'own_undo', 'label': '撤', 'action': {'type': 'edit', 'value': 'undo'}, 'enabled': true},
        {'id': 'fwd', 'label': '向后删', 'action': {'type': 'edit', 'value': 'forwardDelete'}, 'enabled': true},
      ];

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              child: MobileKeyboardPreview(
                theme: theme,
                schemeName: '键道6',
                showToolbar: true,
                fullHeight: true,
                pressedKey: 'cut_btn',
                toolbarButtonsOverride: editToolbar,
                layoutOverride: const {
                  'height': 238.0,
                  'candidateBarHeight': 50.0,
                  'verticalGap': 6.0,
                  'horizontalGap': 4.0,
                  'outerInset': 6.0,
                  'rows': [
                    [
                      // Hint with variation selector U+FE0F and look-alike bottom hint.
                      {
                        'label': 'x',
                        'value': 'x',
                        'hint': '\u2702\uFE0F',
                        'bottomHint': '\u2701',
                        'longPress': {'type': 'edit', 'value': 'cut'},
                      },
                      // Slots across topLeft, topCenter, topRight, bottomCenter on a key with a non-typing command.
                      {
                        'label': 's',
                        'value': 's',
                        'longPress': {'type': 'edit', 'value': 'selectAll'},
                        'slots': {
                          'topLeft': '\u2611\uFE0F',
                          'topCenter': '\u2704',
                          'topRight': '\u2750\uFE0F',
                          'bottomCenter': '\u25A3',
                        },
                      },
                      // Key whose own action is edit with icon label -> bubble & label use KeyTaoIcons.
                      {
                        'label': '\u2702\uFE0F',
                        'value': 'cut_btn',
                        'action': {'type': 'edit', 'value': 'cut'},
                      },
                      // Rule 4: edit key with Chinese word keeps its word in system font.
                      {
                        'label': '全选',
                        'value': 'sel_word',
                        'action': {'type': 'edit', 'value': 'selectAll'},
                      },
                      // Rule 2: plain typed character key without edit action keeps system font.
                      {
                        'label': '\u2702\uFE0F',
                        'value': '\u2702\uFE0F',
                      },
                    ],
                  ],
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Press bubble of edit-action key draws AppIcons.scissors in KeyTaoIcons.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('keyboard-preview-bubble')),
          matching: find.byIcon(AppIcons.scissors),
        ),
        findsOneWidget,
      );

      // Key 'x' hints (✂️ with VS16 and look-alike ✁) both draw as normalized U+2702 in KeyTaoIcons.
      final xTexts = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(const ValueKey('keyboard-preview-key-x')),
              matching: find.byType(Text),
            ),
          )
          .where((t) => t.data == '\u2702')
          .toList();
      expect(xTexts, hasLength(2));
      for (final t in xTexts) {
        expect(t.style?.fontFamily, 'KeyTaoIcons');
        expect(t.style?.fontFamilyFallback, isEmpty);
      }

      // Slot key 's' draws all four edit icon slots in KeyTaoIcons.
      final sTexts = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(const ValueKey('keyboard-preview-key-s')),
              matching: find.byType(Text),
            ),
          )
          .where((t) => const {'\u2611', '\u2702', '\u2750', '\u25A3'}.contains(t.data))
          .toList();
      expect(sTexts, hasLength(4));
      for (final t in sTexts) {
        expect(t.style?.fontFamily, 'KeyTaoIcons');
        expect(t.style?.fontFamilyFallback, isEmpty);
      }

      // Plain typed '✂️' key (no edit action) stays untouched in system font (NOT KeyTaoIcons).
      final plainCutTexts = tester
          .widgetList<Text>(find.text('\u2702\uFE0F'))
          .toList();
      expect(plainCutTexts, hasLength(1));
      expect(plainCutTexts.single.style?.fontFamily, isNot('KeyTaoIcons'));

      // Edit key labelled '全选' keeps its word in system font.
      final wordEditText = tester.widget<Text>(find.text('全选'));
      expect(wordEditText.style?.fontFamily, isNot('KeyTaoIcons'));

      // All 6 toolbar edit actions render their exact Tabler icons; own label and other edit action keep words.
      expect(find.byIcon(AppIcons.arrowBackUp), findsOneWidget);
      expect(find.byIcon(AppIcons.arrowForwardUp), findsOneWidget);
      expect(find.byIcon(AppIcons.clipboardText), findsOneWidget);
      expect(find.byIcon(const IconData(0x2611, fontFamily: 'KeyTaoIcons')), findsOneWidget);
      expect(find.byIcon(const IconData(0x2750, fontFamily: 'KeyTaoIcons')), findsOneWidget);
      expect(find.byIcon(const IconData(0x2702, fontFamily: 'KeyTaoIcons')), findsNWidgets(3)); // toolbar + key + bubble
      expect(find.text('撤'), findsOneWidget);
      expect(find.text('向后删'), findsNothing);
      expect(find.byIcon(AppIcons.forwardDelete), findsOneWidget);
    },
    variant: platform,
  );

  testWidgets(
    'keyboard preview draws system icon signs with AppIcons while keeping typed symbols as text',
    (tester) async {
      configureScreen(tester);

      // Direct unit checks across all 13 Section H signs + 4 edit signs through iconForKeySign.
      const nonTypingKey = <String, dynamic>{
        'label': 'k',
        'action': {'type': 'reset'},
      };
      const typingKey = <String, dynamic>{
        'label': 'k',
        'value': 'k',
      };
      expect(iconForKeySign(nonTypingKey, '⌫'), AppIcons.backspace);
      expect(iconForKeySign(nonTypingKey, '⌫', filled: true), AppIcons.backspaceFilled);
      expect(iconForKeySign(nonTypingKey, '↵'), AppIcons.cornerDownLeft);
      expect(iconForKeySign(nonTypingKey, '↩'), AppIcons.cornerDownLeft);
      expect(iconForKeySign(nonTypingKey, '⏎'), AppIcons.cornerDownLeft);
      expect(iconForKeySign(nonTypingKey, '⇧'), AppIcons.arrowBigUp);
      expect(iconForKeySign(nonTypingKey, '⇧', filled: true), AppIcons.arrowBigUpFilled);
      expect(iconForKeySign(nonTypingKey, '⇪'), AppIcons.arrowBigUpLines);
      expect(iconForKeySign(nonTypingKey, '⇪', filled: true), AppIcons.arrowBigUpLinesFilled);
      expect(iconForKeySign(nonTypingKey, '🌐'), AppIcons.world);
      expect(iconForKeySign(nonTypingKey, '🌐\uFE0F'), AppIcons.world);
      expect(iconForKeySign(nonTypingKey, '▾'), AppIcons.chevronDown);
      expect(iconForKeySign(nonTypingKey, '⌄'), AppIcons.chevronDown);
      expect(iconForKeySign(nonTypingKey, '⌃'), AppIcons.chevronUp);
      expect(iconForKeySign(nonTypingKey, '×'), AppIcons.x);
      expect(iconForKeySign(nonTypingKey, '↻'), AppIcons.refresh);
      expect(iconForKeySign(nonTypingKey, '→'), AppIcons.arrowRight);
      expect(iconForKeySign(nonTypingKey, '\u2611'), AppIcons.selectAll);
      expect(iconForKeySign(nonTypingKey, '\u2750'), AppIcons.editCopy);
      expect(iconForKeySign(nonTypingKey, '\u2702\uFE0F'), AppIcons.scissors);
      expect(iconForKeySign(nonTypingKey, '\u25A3'), AppIcons.clipboardHint);
      expect(iconForKeySign(typingKey, '🌐'), isNull);
      expect(iconForKeySign(typingKey, '×'), isNull);
      expect(iconForKeySign(typingKey, '→'), isNull);
      expect(iconForKeySign(typingKey, '\u2702'), isNull);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              child: MobileKeyboardPreview(
                theme: theme,
                schemeName: '键道6',
                showToolbar: true,
                fullHeight: true,
                pressedKey: 'globe_btn',
                toolbarButtonsOverride: const [
                  {'id': 'close', 'label': '×', 'action': {'type': 'panel', 'value': 'close'}, 'enabled': true},
                  {'id': 'refresh', 'label': '↻', 'action': {'type': 'reset'}, 'enabled': true},
                  {'id': 'globe', 'label': '🌐', 'action': {'type': 'nextInputMethod'}, 'enabled': true},
                  {'id': 'down', 'label': '▾', 'action': {'type': 'dismissKeyboard'}, 'enabled': true},
                  {'id': 'up', 'label': '⌃', 'action': {'type': 'previousCandidatePage'}, 'enabled': true},
                  {'id': 'right', 'label': '→', 'action': {'type': 'nextCandidatePage'}, 'enabled': true},
                ],
                layoutOverride: const {
                  'height': 238.0,
                  'candidateBarHeight': 50.0,
                  'verticalGap': 6.0,
                  'horizontalGap': 4.0,
                  'outerInset': 6.0,
                  'rows': [
                    [
                      {'label': '⇪', 'action': {'type': 'shift'}},
                      {'label': '⌫', 'action': {'type': 'backspace'}},
                      {'label': '⏎', 'action': {'type': 'enter'}},
                      {'label': '🌐', 'value': 'globe_btn', 'action': {'type': 'nextInputMethod'}},
                      {'label': '⌄', 'action': {'type': 'dismissKeyboard'}},
                      {'label': '⌃', 'action': {'type': 'previousCandidatePage'}},
                      {'label': '×', 'action': {'type': 'panel', 'value': 'close'}},
                      {'label': '↻', 'action': {'type': 'reset'}},
                      {'label': '→', 'action': {'type': 'edit', 'value': 'cursorRight'}},
                    ],
                    [
                      // Typed symbol characters (no non-typing action) stay literal text.
                      {'label': '×', 'value': '×'},
                      {'label': '→', 'value': '→'},
                      {'label': '🌐', 'value': '🌐'},
                      // Non-typing gesture hint uses KeyTaoIcons; typed × hint stays text.
                      {'label': 'a', 'value': 'a', 'hint': '🌐', 'longPress': {'type': 'nextInputMethod'}},
                      {'label': 'b', 'value': 'b', 'hint': '×', 'swipeUp': {'type': 'input', 'value': '×'}},
                    ],
                  ],
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Press bubble on globe action key draws AppIcons.world, not system emoji.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('keyboard-preview-bubble')),
          matching: find.byIcon(AppIcons.world),
        ),
        findsOneWidget,
      );

      // Action keys + toolbar icons all resolve to AppIcons.
      expect(find.byIcon(AppIcons.arrowBigUpLines), findsOneWidget);
      expect(find.byIcon(AppIcons.backspace), findsOneWidget);
      expect(find.byIcon(AppIcons.cornerDownLeft), findsOneWidget);
      expect(find.byIcon(AppIcons.world), findsNWidgets(3)); // toolbar + key + bubble
      expect(find.byIcon(AppIcons.chevronDown), findsNWidgets(2)); // toolbar + key
      expect(find.byIcon(AppIcons.chevronUp), findsNWidgets(2)); // toolbar + key
      expect(find.byIcon(AppIcons.x), findsNWidgets(2)); // toolbar + key
      expect(find.byIcon(AppIcons.refresh), findsNWidgets(2)); // toolbar + key
      expect(find.byIcon(AppIcons.arrowRight), findsNWidgets(2)); // toolbar + key

      // Hint 🌐 on key 'a' renders through KeyTaoIcons (not system emoji).
      final aHintTexts = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(const ValueKey('keyboard-preview-key-a')),
              matching: find.byType(Text),
            ),
          )
          .where((t) => t.data == String.fromCharCode(AppIcons.world.codePoint))
          .toList();
      expect(aHintTexts, hasLength(1));
      expect(aHintTexts.single.style?.fontFamily, 'KeyTaoIcons');

      // Typed × / → / 🌐 keys and typed × hint stay literal text in system font.
      expect(find.text('×'), findsNWidgets(2));
      expect(find.text('→'), findsOneWidget);
      expect(find.text('🌐'), findsOneWidget);
    },
    variant: platform,
  );

  testWidgets(
    'unified sign-icon rule keeps typed signs as text across hints, labels, and toolbar while rendering non-typing icon signs',
    (tester) async {
      configureScreen(tester);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              child: MobileKeyboardPreview(
                theme: theme,
                schemeName: '键道6',
                showToolbar: true,
                fullHeight: true,
                toolbarButtonsOverride: const [
                  {
                    'id': 'tb_cut_icon',
                    'label': '✂',
                    'action': {'type': 'edit', 'value': 'cut'},
                    'enabled': true,
                  },
                  {
                    'id': 'tb_cut_text',
                    'label': '✂',
                    'action': {'type': 'input', 'value': '✂'},
                    'enabled': true,
                  },
                  {
                    'id': 'tb_x_text',
                    'label': '×',
                    'action': {'type': 'input', 'value': '×'},
                    'longPress': {'type': 'panel', 'value': 'close'},
                    'enabled': true,
                  },
                ],
                layoutOverride: const {
                  'height': 238.0,
                  'candidateBarHeight': 50.0,
                  'verticalGap': 6.0,
                  'horizontalGap': 4.0,
                  'outerInset': 6.0,
                  'rows': [
                    [
                      // Finding 1a: pure typing key with swipeUp typing 🌐 -> hint 🌐 stays text.
                      {
                        'label': 'g',
                        'value': 'g',
                        'hint': '🌐',
                        'swipeUp': {'type': 'input', 'value': '🌐'},
                      },
                      // Finding 1b: pure typing keys with hints ↻ / ▾ (no non-typing command) -> stay text.
                      {'label': 'r', 'value': 'r', 'hint': '↻'},
                      {'label': 'd', 'value': 'd', 'hint': '▾'},
                      // Finding 1c: key x with longPress cut AND swipeUp typing × -> hint × stays text.
                      {
                        'label': 'x',
                        'value': 'x',
                        'hint': '×',
                        'longPress': {'type': 'edit', 'value': 'cut'},
                        'swipeUp': {'type': 'input', 'value': '×'},
                      },
                      // Finding 1d: key c with longPress copy AND swipeDown typing → -> bottomHint → stays text.
                      {
                        'label': 'c',
                        'value': 'c',
                        'bottomHint': '→',
                        'longPress': {'type': 'edit', 'value': 'copy'},
                        'swipeDown': {'type': 'input', 'value': '→'},
                      },
                    ],
                    [
                      // Prompt case 1: key x2 with longPress cut and hint ✂ -> icon.
                      {
                        'label': 'x2',
                        'value': 'x',
                        'hint': '✂',
                        'longPress': {'type': 'edit', 'value': 'cut'},
                      },
                      // Prompt case 2: key with hint ✂ and swipe that types ✂ (even with another non-typing command + VS16) -> text.
                      {
                        'label': 'k',
                        'value': 'k',
                        'hint': '✂\uFE0F',
                        'longPress': {'type': 'edit', 'value': 'copy'},
                        'swipeUp': {'type': 'directInput', 'value': '✂'},
                      },
                      // Prompt case 3: key with hint 🌐 and action nextInputMethod -> icon.
                      {
                        'label': 'm',
                        'value': 'm',
                        'hint': '🌐',
                        'action': {'type': 'nextInputMethod'},
                      },
                      // Alternate typing ✂ keeps hint ✂ as text even with non-typing longPress.
                      {
                        'label': 'v',
                        'value': 'v',
                        'hint': '✂',
                        'longPress': {'type': 'edit', 'value': 'paste'},
                        'asciiAlternates': [
                          {'label': '✂', 'action': {'type': 'rimeInput', 'value': '✂'}},
                        ],
                      },
                    ],
                  ],
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      List<Text> keyTexts(String label) => tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(ValueKey('keyboard-preview-key-$label')),
              matching: find.byType(Text),
            ),
          )
          .toList();

      // Finding 1a/b/c/d: all typed or pure-typing hints stay regular text (NOT KeyTaoIcons).
      expect(
        keyTexts('g').where((t) => t.data == '🌐' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      expect(
        keyTexts('r').where((t) => t.data == '↻' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      expect(
        keyTexts('d').where((t) => t.data == '▾' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      expect(
        keyTexts('x').where((t) => t.data == '×' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      expect(
        keyTexts('c').where((t) => t.data == '→' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );

      // Prompt case 1: x2 with longPress cut + hint ✂ renders in KeyTaoIcons.
      expect(
        keyTexts('x2').where((t) => t.data == '\u2702' && t.style?.fontFamily == 'KeyTaoIcons'),
        hasLength(1),
      );
      // Prompt case 2: k with hint ✂️ + swipeUp typing ✂ stays literal text.
      expect(
        keyTexts('k').where((t) => t.data == '✂\uFE0F' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      // Prompt case 3: m with hint 🌐 + action nextInputMethod renders AppIcons.world in KeyTaoIcons.
      expect(
        keyTexts('m').where(
          (t) =>
              t.data == String.fromCharCode(AppIcons.world.codePoint) &&
              t.style?.fontFamily == 'KeyTaoIcons',
        ),
        hasLength(1),
      );
      // Alternate typing ✂ keeps hint ✂ as regular text.
      expect(
        keyTexts('v').where((t) => t.data == '✂' && t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(1),
      );
      // Direct rule checks: implicit tap & English variants & pure-typing slots.
      expect(
        iconForKeySign({
          'label': '×',
          'value': '×',
          'longPress': {'type': 'edit', 'value': 'cut'},
        }, '×'),
        isNull,
      );
      expect(
        iconForKeySign({
          'label': '×',
          'value': '×',
          'hint': '✂',
          'longPress': {'type': 'edit', 'value': 'cut'},
        }, '✂'),
        AppIcons.scissors,
      );
      expect(
        iconForKeySign({
          'label': 'a',
          'value': 'a',
          'asciiAction': {'type': 'input', 'value': '🌐\uFE0F'},
          'longPress': {'type': 'nextInputMethod'},
        }, '🌐'),
        isNull,
      );
      expect(
        iconForKeySign({
          'label': 's',
          'value': 's',
          'slots': {'topLeft': '☑', 'topRight': '✂'},
        }, '☑'),
        isNull,
      );

      // Toolbar preview & toolbar list follow the exact same rule.
      expect(find.byIcon(AppIcons.scissors), findsOneWidget);
      expect(
        tester
            .widgetList<Text>(find.text('✂'))
            .where((t) => t.style?.fontFamily != 'KeyTaoIcons'),
        hasLength(2), // key v hint + tb_cut_text
      );
      expect(
        tester
            .widgetList<Text>(find.text('✂'))
            .where((t) => t.style?.fontFamily == 'KeyTaoIcons'),
        hasLength(1), // key x2 hint
      );
      expect(find.text('×'), findsNWidgets(2)); // key x hint + tb_x_text
      expect(
        toolbarIcon({
          'id': 'tb_cut_icon',
          'label': '✂',
          'action': {'type': 'edit', 'value': 'cut'},
        }),
        AppIcons.scissors,
      );
      expect(
        toolbarIcon({
          'id': 'tb_cut_text',
          'label': '✂',
          'action': {'type': 'input', 'value': '✂'},
        }),
        AppIcons.typography,
      );
      expect(
        toolbarIcon({
          'id': 'tb_x_text',
          'label': '×',
          'action': {'type': 'input', 'value': '×'},
          'longPress': {'type': 'panel', 'value': 'close'},
        }),
        AppIcons.typography,
      );
    },
    variant: platform,
  );

  testWidgets('mobile keyboard preview reads functionCommands from theme for reset and globe keys', (tester) async {
    final baseTheme = jsonDecode(
      File('../crates/keytao-theme/tests/fixtures/default-ios-light.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final funcBg = themePreviewColor(
      baseTheme['mobile']['keyboard']['keyTypes']['function']['background'] as Map<String, dynamic>,
    );
    final charBg = themePreviewColor(
      baseTheme['mobile']['keyboard']['key']['background'] as Map<String, dynamic>,
    );
    expect(funcBg, isNot(equals(charBg)));

    final layout = <String, dynamic>{
      'id': 'test.function_commands',
      'name': 'Test',
      'height': 220.0,
      'rows': [
        [
          {'label': '一', 'value': 'h', 'rimeValue': 'h'},
          {'label': '重输', 'action': {'type': 'reset'}},
          {'label': '切', 'action': {'type': 'nextInputMethod'}},
          {'label': '球', 'action': {'type': 'keyboardPicker'}},
          {'label': '⌫', 'action': {'type': 'backspace'}},
        ],
      ],
    };

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: FScaffold(
          childPad: false,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: baseTheme,
              schemeName: '五笔画',
              layoutOverride: layout,
              asciiMode: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Color? backgroundFor(String label) {
      final textFinder = find.text(label);
      expect(textFinder, findsOneWidget, reason: 'missing key label $label');
      final containers = tester.widgetList<Container>(
        find.ancestor(of: textFinder, matching: find.byType(Container)),
      );
      for (final container in containers) {
        final decoration = container.decoration;
        if (decoration is BoxDecoration && decoration.color != null) {
          return decoration.color;
        }
      }
      return null;
    }

    expect(backgroundFor('一'), equals(charBg));
    expect(backgroundFor('重输'), equals(funcBg));
    expect(backgroundFor('切'), equals(funcBg));
    expect(backgroundFor('球'), equals(funcBg));
  });

  testWidgets('no key of a built-in keyboard lies on another one', (tester) async {
    final look = jsonDecode(
      File('../crates/keytao-theme/tests/fixtures/default-ios-light.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final layouts = {
      for (final line in File(
        '../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt',
      ).readAsLinesSync())
        if (line.split('\t') case [final name, final json] when name.endsWith(' preview'))
          name: jsonDecode(json) as Map<String, dynamic>,
    };
    final placed = <String>[];
    for (final MapEntry(key: name, value: layout) in layouts.entries) {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: FScaffold(
            childPad: false,
            child: SizedBox(
              width: 390,
              child: MobileKeyboardPreview(
                key: ValueKey(name),
                theme: look,
                schemeName: '',
                layoutOverride: layout,
                asciiMode: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Keyboards with tall keys place every key by itself in one stack.
      final surfaces = find.byWidgetPredicate(
        (w) => w is Stack && w.children.length > 11 && w.children.every((c) => c is Positioned),
      ).evaluate();
      if (surfaces.isEmpty) continue;
      placed.add(name);
      final keys = <Rect>[];
      surfaces.single.visitChildren((child) => keys.add(tester.getRect(find.byWidget((child.widget as Positioned).child))));
      for (final (index, a) in keys.indexed) {
        for (final b in keys.skip(index + 1)) {
          final both = a.intersect(b);
          expect(both.width > 0.5 && both.height > 0.5, isFalse, reason: '$name: $a and $b');
        }
      }
    }
    expect(placed, containsAll(['keytao.pinyin9 preview', 'keytao.japanese#main preview']));
  });

  testWidgets('mobile keyboard preview paints tone group as function key unless user defines keyGroups.tone', (tester) async {
    for (final fixture in [
      '../crates/keytao-theme/tests/fixtures/default-ios-light.json',
      '../crates/keytao-theme/tests/fixtures/default-ios-dark.json',
    ]) {
      final baseTheme = jsonDecode(File(fixture).readAsStringSync()) as Map<String, dynamic>;
      final funcBg = themePreviewColor(
        baseTheme['mobile']['keyboard']['keyTypes']['function']['background'] as Map<String, dynamic>,
      );
      final charBg = themePreviewColor(
        baseTheme['mobile']['keyboard']['key']['background'] as Map<String, dynamic>,
      );
      expect(funcBg, isNot(equals(charBg)));

      Future<Color?> pumpAndReadBg(Map<String, dynamic> layout, String label) async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.android,
            home: FScaffold(
              childPad: false,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: baseTheme,
                  schemeName: '注音',
                  layoutOverride: layout,
                  asciiMode: false,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final textFinder = find.text(label);
        expect(textFinder, findsOneWidget, reason: '$fixture missing key label $label');
        final containers = tester.widgetList<Container>(
          find.ancestor(of: textFinder, matching: find.byType(Container)),
        );
        for (final container in containers) {
          final decoration = container.decoration;
          if (decoration is BoxDecoration && decoration.color != null) {
            return decoration.color;
          }
        }
        return null;
      }

      final defaultToneLayout = <String, dynamic>{
        'id': 'keytao.bopomofo',
        'name': '注音',
        'height': 220.0,
        'rows': [
          [
            {'label': 'ㄅ', 'value': '1', 'rimeValue': '1'},
            {'label': 'ˇ', 'value': '3', 'rimeValue': '3', 'group': 'tone'},
          ],
        ],
      };
      expect(await pumpAndReadBg(defaultToneLayout, 'ㄅ'), equals(charBg), reason: fixture);
      expect(await pumpAndReadBg(defaultToneLayout, 'ˇ'), equals(funcBg), reason: fixture);

      final customToneLayout = <String, dynamic>{
        ...defaultToneLayout,
        'keyGroups': {
          'tone': {
            'light': {'background': '#FFEEAA'},
            'dark': {'background': '#334455'},
          },
        },
      };
      final isDark = (baseTheme['ui'] as Map<String, dynamic>)['effectiveColorScheme'] == 'dark';
      final expectedCustom = Color(isDark ? 0xFF334455 : 0xFFFFEEAA);
      expect(await pumpAndReadBg(customToneLayout, 'ˇ'), equals(expectedCustom), reason: fixture);
    }
  });

  test('flutter UI sources use AppIcons instead of Material/Cupertino icons or raw keyboard icon glyphs', () {
    final uiDir = Directory('lib/src/ui');
    final forbiddenIcons = RegExp(
      r'(?<![A-Za-z0-9_])(Icons|CupertinoIcons|FIcons)\.[A-Za-z0-9_]+|IconData\(',
    );
    final forbiddenGlyphs = RegExp(r'[⌫↵↩⏎⇧⇪🌐▾⌄⌃↻]');
    const allowedGlyphFiles = {
      'lib/src/ui/mobile_keyboard_preview.dart',
      'lib/src/ui/features/settings/switch_keys.dart',
      'lib/src/ui/features/ai/showcase_specs.dart',
      // Layout data; the preview painter draws these signs as icons.
      'lib/src/ui/features/skin/theme_thumbnail.dart',
    };
    final violations = <String>[];
    for (final entity in uiDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final rel = entity.path.replaceAll('\\', '/');
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (line.startsWith('//')) continue;
        if (rel != 'lib/src/ui/app_icons.dart' && forbiddenIcons.hasMatch(line)) {
          violations.add('$rel:${i + 1}: raw/system icon reference: $line');
        }
        if (!allowedGlyphFiles.contains(rel) && forbiddenGlyphs.hasMatch(line)) {
          violations.add('$rel:${i + 1}: raw keyboard icon character: $line');
        }
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });
}
