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
        // Unlabelled mode key also uses the alphabet icon; labelled mode key keeps its label.
        expect(find.byIcon(expectedIcon), findsNWidgets(2));
        expect(find.text('自定义'), findsOneWidget);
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
}
