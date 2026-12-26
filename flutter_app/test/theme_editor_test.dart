import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/candidate_panel_preview.dart';
import 'package:keytao/src/ui/color_picker.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_editor.dart';
import 'package:keytao/src/ui/theme_library.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _ThemeEditorController extends ViewController {
  _ThemeEditorController(this.accent) : super(BridgePlatform.macOs);

  final Object? accent;

  @override
  Future<Map<String, dynamic>> getThemeEditor() async {
    final snapshot = await super.getThemeEditor();
    snapshot['source'] = {
      'version': 3,
      'meta': {'id': 'keytao.default', 'name': 'Default'},
    };
    for (final variant in ['resolvedLight', 'resolvedDark']) {
      snapshot[variant]['ui']['accentColor'] = accent;
    }
    return snapshot;
  }
}

class _MobileOpacityController extends ViewController {
  _MobileOpacityController() : super(BridgePlatform.android);

  @override
  Future<Map<String, dynamic>> getThemeEditor() async {
    final snapshot = await super.getThemeEditor();
    for (final variant in ['resolvedLight', 'resolvedDark']) {
      final keyboard = snapshot[variant]['mobile']['keyboard'];
      keyboard['backgroundOpacity'] = 0.5;
      keyboard['keyTypes']['backspace'] = <String, dynamic>{};
      keyboard['keyTypes']['function']['background'] = {
        'red': 1,
        'green': 2,
        'blue': 3,
        'alpha': 160,
      };
    }
    return snapshot;
  }

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final theme = super.resolveThemeEditorPreview(source: source, dark: dark);
    theme['mobile']['keyboard']['keyTypes']['function']['background'] = {
      'red': 1,
      'green': 2,
      'blue': 3,
      'alpha': 80,
    };
    return theme;
  }
}

class _DragThemeEditorController extends ViewController {
  _DragThemeEditorController() : super(BridgePlatform.macOs);

  final writes = <(String, Object?)>[];
  Completer<void>? saveGate;
  int loads = 0;
  int previewResolutions = 0;

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    previewResolutions++;
    return super.resolveThemeEditorPreview(source: source, dark: dark);
  }

  @override
  Future<Map<String, dynamic>> getThemeEditor() {
    loads++;
    return super.getThemeEditor();
  }

  @override
  Future<Map<String, dynamic>> updateThemeEditor({
    required String target,
    required String path,
    Object? value,
  }) async {
    writes.add((path, value));
    await saveGate?.future;
    return getThemeEditor();
  }
}

class _PaddingThemeEditorController extends ViewController {
  _PaddingThemeEditorController() : super(BridgePlatform.macOs);

  static const initial = {
    'paddingTop': 2.0,
    'paddingBottom': 7.0,
    'paddingLeft': 31.0,
    'paddingRight': 12.0,
  };
  final padding = Map.of(initial);
  final writes = <(String, Object?)>[];

  @override
  Future<Map<String, dynamic>> getThemeEditor() async {
    final snapshot = await super.getThemeEditor();
    final source = snapshot['source'] as Map<String, dynamic>;
    final pc = source['pc'] as Map<String, dynamic>;
    source['pc'] = <String, dynamic>{
      ...pc,
      'panel': {...pc['panel'] as Map<String, dynamic>, ...padding},
    };
    for (final dark in [false, true]) {
      snapshot[dark ? 'resolvedDark' : 'resolvedLight'] =
          resolveThemeEditorPreview(source: source, dark: dark);
    }
    return snapshot;
  }

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final theme = super.resolveThemeEditorPreview(source: source, dark: dark);
    final panel = theme['panel'] as Map<String, dynamic>;
    for (final side in initial.keys) {
      final value =
          source[dark ? 'dark' : 'light']?['pc']?['panel']?[side] ??
          source['pc']?['panel']?[side];
      if (value != null) panel[side] = value;
    }
    return theme;
  }

  @override
  Future<Map<String, dynamic>> updateThemeEditor({
    required String target,
    required String path,
    Object? value,
  }) async {
    writes.add((path, value));
    final edits = path == 'pc.panel.padding'
        ? value as Map<String, Object?>
        : {path.split('.').last: value};
    for (final entry in edits.entries) {
      if (entry.value case final num value) {
        padding[entry.key] = value.toDouble();
      } else {
        padding.remove(entry.key);
      }
    }
    return getThemeEditor();
  }
}

void main() {
  testWidgets(
    'an inherited function key exposes local alpha while preview uses the scaled alpha',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 1600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final controller = _MobileOpacityController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: FScaffold(child: ThemeEditorSection(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      final group = find.byKey(
        const ValueKey(('theme-group', 'mobile.keyTypes')),
      );
      final button = find
          .descendant(of: group, matching: find.text('功能键'))
          .first;
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      final control = find.byKey(
        const ValueKey((
          'theme-control',
          'mobile.keyboard.keyTypes.backspace.background',
        )),
      );
      final swatch = tester.widget<ThemeColorSwatch>(
        find.descendant(of: control, matching: find.byType(ThemeColorSwatch)),
      );
      expect(swatch.value, '#010203A0');
      final key = tester.widget<Container>(
        find.byKey(const ValueKey('keyboard-preview-key-⌫')),
      );
      expect((key.decoration as BoxDecoration).color, const Color(0x50010203));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('padding locks keep existing values and save linked moves once', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1150, 1100);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = _PaddingThemeEditorController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(child: ThemeEditorSection(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('面板'));
    await tester.pumpAndSettle();

    Finder lock(String axis) =>
        find.byKey(ValueKey('theme-padding-lock-$axis'));
    Finder field(String side) =>
        find.byKey(ValueKey(('theme-control', 'pc.panel.$side')));
    double displayed(String side) => double.parse(
      tester
          .widgetList<Text>(
            find.descendant(of: field(side), matching: find.byType(Text)),
          )
          .last
          .data!,
    );
    Map<String, double> displayedAll() => {
      for (final side in _PaddingThemeEditorController.initial.keys)
        side: displayed(side),
    };
    Future<TestGesture> move(String side, double limit) async {
      final slider = find.descendant(
        of: field(side),
        matching: find.byType(FSlider),
      );
      await tester.ensureVisible(slider);
      await tester.pumpAndSettle();
      expect(slider.hitTestable(), findsOneWidget);
      final bounds = tester.getRect(slider);
      final thumb = tester
          .element(slider)
          .theme
          .sliderStyles
          .horizontal
          .thumbSize;
      Offset point(double fraction) => Offset(
        bounds.left + thumb / 2 + (bounds.width - thumb) * fraction,
        bounds.center.dy,
      );
      final start = displayed(side).clamp(0.0, limit) / limit;
      final end = start < .5 ? .93 : .07;
      final drag = await tester.startGesture(point(start));
      await drag.moveTo(point((start + end) / 2));
      await tester.pump();
      final preview = find.byType(CandidatePanelPreview);
      final previewBeforeMove = tester.widget<CandidatePanelPreview>(preview);
      await drag.moveTo(point(end));
      await tester.pump();
      expect(
        tester.widget<CandidatePanelPreview>(preview),
        same(previewBeforeMove),
      );
      return drag;
    }

    expect(displayedAll(), _PaddingThemeEditorController.initial);
    await tester.tap(lock('vertical'));
    await tester.pumpAndSettle();
    await tester.tap(lock('all'));
    await tester.pumpAndSettle();
    expect(displayedAll(), _PaddingThemeEditorController.initial);
    expect(controller.writes, isEmpty);
    expect(tester.widget<FButton>(lock('vertical')).onPress, isNull);
    await tester.tap(lock('all'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: lock('vertical'),
        matching: find.byIcon(AppIcons.lockOpen),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: lock('horizontal'),
        matching: find.byIcon(AppIcons.lock),
      ),
      findsOneWidget,
    );

    final horizontal = await move('paddingRight', 32);
    final right = displayed('paddingRight');
    expect(right, isNot(12));
    expect(displayed('paddingLeft'), right);
    expect(displayed('paddingTop'), 2);
    expect(controller.writes, isEmpty);
    await tester.pump(const Duration(milliseconds: 90));
    final panel = tester
        .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
        .theme['panel'];
    expect(panel['paddingLeft'], right);
    expect(panel['paddingRight'], right);
    await horizontal.up();
    await tester.pumpAndSettle();
    expect(controller.writes.single.$1, 'pc.panel.padding');
    expect(controller.writes.single.$2, {
      'paddingLeft': right,
      'paddingRight': right,
    });

    final vertical = await move('paddingTop', 28);
    final top = displayed('paddingTop');
    expect(displayed('paddingBottom'), 7);
    await vertical.up();
    await tester.pumpAndSettle();
    expect(controller.writes.last, ('pc.panel.paddingTop', top));

    await tester.tap(lock('all'));
    await tester.pumpAndSettle();
    final all = await move('paddingLeft', 28);
    final value = displayed('paddingLeft');
    expect(value, lessThanOrEqualTo(28));
    expect(displayedAll().values, everyElement(value));
    await all.up();
    await tester.pumpAndSettle();
    expect(controller.writes, hasLength(3));
    expect(controller.writes.last.$1, 'pc.panel.padding');
    expect(controller.writes.last.$2, displayedAll());

    await tester.tap(
      find.descendant(
        of: field('paddingTop'),
        matching: find.byIcon(AppIcons.arrowBackUp),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.writes, hasLength(4));
    expect(controller.writes.last.$2, {
      for (final side in _PaddingThemeEditorController.initial.keys) side: null,
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone editor pins its preview and reveals the tapped field', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = ViewController(BridgePlatform.android);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.android,
        home: FScaffold(
          child: ThemeEditorSection(
            controller: controller,
            header: const Text('主题库'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final scroll = find.byKey(const ValueKey('theme-editor-scroll'));
    final preview = find.byKey(const ValueKey('theme-sticky-preview'));
    Finder expectFocused(String path) {
      final field = find.byKey(ValueKey(('theme-control', path)));
      final focus = find.descendant(
        of: field,
        matching: find.byKey(const ValueKey('theme-field-focus')),
      );
      expect(Focus.of(tester.element(focus)).hasPrimaryFocus, isTrue);
      expect(
        tester.getTopLeft(field).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(preview).dy),
      );
      return field;
    }

    final mobileHeight = tester.getSize(preview).height;
    await tester.tap(find.byKey(const ValueKey('keyboard-preview-key-空格')));
    await tester.pumpAndSettle();
    expectFocused('mobile.keyboard.keyTypes.space.foreground');
    await tester.drag(scroll, const Offset(0, 1200));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PC'));
    await tester.pumpAndSettle();
    expect(tester.getSize(preview).height, lessThan(mobileHeight));

    await tester.drag(scroll, const Offset(0, -310));
    await tester.pumpAndSettle();
    expect(find.text('PC').hitTestable(), findsNothing);
    expect(find.text('主题库').hitTestable(), findsNothing);
    expect(tester.getTopLeft(preview).dy, tester.getTopLeft(scroll).dy);

    const path = 'pc.font.commentSize';
    final comment = find.byKey(const ValueKey(('theme-preview-edit', path)));
    await tester.tap(comment.first);
    await tester.pumpAndSettle();
    expectFocused(path);
    expect(
      tester
          .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
          .highlightPath,
      path,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('groups survive dragging, saves, reloads, layout and tabs', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 1100);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = _DragThemeEditorController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(child: ThemeEditorSection(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    final fontGroup = find.ancestor(
      of: find.text('字体'),
      matching: find.byType(FAccordion),
    );
    final sliderField = find.descendant(
      of: fontGroup,
      matching: find.byKey(const ValueKey(('theme-control', 'pc.font.size'))),
    );
    final slider = find.descendant(
      of: sliderField,
      matching: find.byType(FSlider),
    );
    String? sliderLabel() => tester
        .widgetList<Text>(
          find.descendant(of: sliderField, matching: find.byType(Text)),
        )
        .last
        .data;
    void expectExpanded() {
      expect(
        tester
            .widget<FCollapsible>(
              find.descendant(
                of: fontGroup,
                matching: find.byType(FCollapsible),
              ),
            )
            .value,
        1,
      );
    }

    await tester.tap(find.text('字体'));
    await tester.pumpAndSettle();
    expectExpanded();
    await tester.ensureVisible(slider);
    final element = tester.element(slider);
    String? highlightedPath() => tester
        .widget<CandidatePanelPreview>(
          find.byWidgetPredicate(
            (widget) => widget is CandidatePanelPreview && !widget.keyboard,
          ),
        )
        .highlightPath;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(slider));
    await tester.pumpAndSettle();
    expect(highlightedPath(), 'pc.font.size');
    await mouse.moveTo(Offset.zero);
    await mouse.removePointer();
    await tester.pumpAndSettle();
    expect(highlightedPath(), isNull);
    var bounds = tester.getRect(slider);
    final drag = await tester.startGesture(
      Offset(bounds.left + bounds.width * 8 / 26, bounds.center.dy),
    );
    final beforeDrag = controller.previewResolutions;
    final initialLabel = sliderLabel();
    await drag.moveBy(const Offset(24, 0));
    await tester.pump(const Duration(milliseconds: 35));
    await drag.moveBy(const Offset(10, 0));
    await tester.pump(const Duration(milliseconds: 60));
    expect(sliderLabel(), isNot(initialLabel));
    expect(controller.previewResolutions, beforeDrag);
    await tester.pump(const Duration(milliseconds: 20));
    expect(controller.previewResolutions, beforeDrag + 1);
    await tester.pumpAndSettle();
    expect(highlightedPath(), 'pc.font.size');
    expectExpanded();
    expect(tester.element(slider), same(element));
    tester.view.physicalSize = const Size(850, 1100);
    await tester.pumpAndSettle();
    expectExpanded();
    expect(tester.element(slider), same(element));
    bounds = tester.getRect(slider);
    final beforeRelease = controller.previewResolutions;
    await drag.moveTo(Offset(bounds.right - 1, bounds.center.dy));
    expectExpanded();
    expect(controller.writes, isEmpty);
    controller.saveGate = Completer<void>();
    await drag.up();
    await tester.pump(const Duration(milliseconds: 300));
    expectExpanded();
    expect(controller.writes, [('pc.font.size', 36.0)]);
    expect(controller.previewResolutions, beforeRelease + 1);
    controller.saveGate!.complete();
    await tester.pumpAndSettle();
    expectExpanded();

    final loads = controller.loads;
    controller.uiSettings = null;
    controller.notifyListeners();
    await tester.pumpAndSettle();
    expect(controller.loads, greaterThan(loads));
    expectExpanded();
    for (final width in [950.0, 850.0, 1100.0]) {
      tester.view.physicalSize = Size(width, 1100);
      await tester.pumpAndSettle();
      expectExpanded();
    }
    await tester.tap(find.text('移动端'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PC'));
    await tester.pumpAndSettle();
    expectExpanded();
    await tester.tap(find.text('字体'));
    await tester.pumpAndSettle();
    controller.notifyListeners();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FCollapsible>(
            find.descendant(of: fontGroup, matching: find.byType(FCollapsible)),
          )
          .value,
      0,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final accent in <Object?>[null, 'invalid']) {
    testWidgets('unset or invalid accent stays unset: $accent', (tester) async {
      final controller = _ThemeEditorController(accent);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(child: ThemeEditorSection(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        tester
            .widget<Semantics>(
              find.byWidgetPredicate(
                (widget) =>
                    widget is Semantics && widget.properties.label == '选择强调色',
              ),
            )
            .properties
            .value,
        '',
      );
      expect(find.byType(CandidatePanelPreview), findsOneWidget);
      expect(find.byType(MobileKeyboardPreview), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'verticalFullWidth stretches vertical highlight box to widest candidate and toggles in ThemeEditor',
    (tester) async {
      final controller = _DragThemeEditorController();
      addTearDown(controller.dispose);
      final baseTheme = controller.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        cornerRadius: null,
        backgroundColor: '',
        fontSize: 20,
        systemDark: false,
      );
      const sampleCandidates = [
        (text: '这', comment: ''),
        (text: '之', comment: ''),
        (text: '只能服从中国', comment: '~a'),
      ];

      // Default verticalFullWidth: false -> first candidate is narrower than longest candidate.
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: baseTheme,
              orientation: PanelOrientationDto.vertical,
              showPreedit: false,
              candidates: sampleCandidates,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final shortWidthOff = tester
          .getSize(find.byKey(const ValueKey('candidate-preview-item-0')))
          .width;
      final longWidthOff = tester
          .getSize(find.byKey(const ValueKey('candidate-preview-item-2')))
          .width;
      expect(shortWidthOff, lessThan(longWidthOff));

      // Enabled verticalFullWidth: true -> highlight box matches widest candidate.
      final fullWidthTheme = Map<String, dynamic>.from(baseTheme);
      fullWidthTheme['candidate'] = {
        ...(baseTheme['candidate'] as Map<String, dynamic>),
        'verticalFullWidth': true,
      };
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: fullWidthTheme,
              orientation: PanelOrientationDto.vertical,
              showPreedit: false,
              candidates: sampleCandidates,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final shortWidthOn = tester
          .getSize(find.byKey(const ValueKey('candidate-preview-item-0')))
          .width;
      final longWidthOn = tester
          .getSize(find.byKey(const ValueKey('candidate-preview-item-2')))
          .width;
      expect(shortWidthOn, closeTo(longWidthOn, 0.5));

      // ThemeEditorSection exposes the toggle and writes pc.candidate.verticalFullWidth.
      await tester.binding.setSurfaceSize(const Size(900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(child: ThemeEditorSection(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('候选'));
      await tester.pumpAndSettle();
      final toggleSwitch = find.byWidgetPredicate(
        (w) => w is FSwitch && w.semanticsLabel == '竖排高亮等宽',
      );
      await tester.ensureVisible(toggleSwitch);
      await tester.pumpAndSettle();
      await tester.tap(toggleSwitch);
      await tester.pumpAndSettle();
      expect(controller.writes, contains(('pc.candidate.verticalFullWidth', true)));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile theme editor previews press effects live on key tap, edit, and demo button',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 1400);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final controller = _DragThemeEditorController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(child: ThemeEditorSection(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to mobile tab inside the Theme Editor.
      await tester.tap(find.text('移动端'));
      await tester.pumpAndSettle();

      // Verify press-FX preview keys are mounted on the mobile preview keyboard.
      final fxKey = find.byKey(const ValueKey('keyboard-fx-preview-key-1-4'));
      expect(fxKey, findsOneWidget);

      // Expand 动效与按键特效 group and verify demo button and motion duration controls are present.
      final groupTitle = find.text('动效与按键特效');
      await tester.ensureVisible(groupTitle);
      await tester.tap(groupTitle);
      await tester.pumpAndSettle();

      final demoButton = find.byKey(
        const ValueKey('theme-preview-press-fx-demo'),
      );
      expect(demoButton, findsOneWidget);
      expect(find.text('按键过渡'), findsOneWidget);
      expect(find.text('面板切换'), findsOneWidget);
      expect(find.text('标签切换'), findsOneWidget);
      expect(find.text('弹窗入场'), findsOneWidget);

      // Tapping demo button runs press + release animation cleanly with zero exceptions.
      await tester.ensureVisible(demoButton);
      await tester.tap(demoButton);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();

      // Tapping a letter key (g) triggers visible press feedback without shifting the tab bar,
      // focuses THAT exact key (not hardcoded q), and tapping another same-type key (h)
      // only switches focusedPreviewKey without resetting active field or scrolling back.
      final mobileTabBefore = tester.getRect(find.text('移动端'));
      final gKey = find.byKey(const ValueKey('keyboard-preview-key-g'));
      final hKey = find.byKey(const ValueKey('keyboard-preview-key-h'));
      final qKey = find.byKey(const ValueKey('keyboard-preview-key-q'));
      final gIdleColor =
          (tester.widget<Container>(gKey).decoration as BoxDecoration?)?.color;
      await tester.tap(gKey);
      await tester.pump(const Duration(milliseconds: 50));
      final gPressedColor =
          (tester.widget<Container>(gKey).decoration as BoxDecoration?)?.color;
      expect(gPressedColor, isNot(gIdleColor));
      expect(tester.getRect(find.text('移动端')), mobileTabBefore);
      await tester.pumpAndSettle();
      // Close 按键特效 so key-type focus applies, then tap g and h to verify focused key follows tap!
      await tester.tap(groupTitle);
      await tester.pumpAndSettle();
      await tester.tap(gKey);
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('移动端')), mobileTabBefore);
      expect(
        tester
            .widget<MobileKeyboardPreview>(find.byType(MobileKeyboardPreview))
            .focusedPreviewKey,
        (1, 4),
      );
      expect(
        (tester.widget<Container>(qKey).foregroundDecoration as BoxDecoration?)
            ?.border,
        isNull,
      );
      // Focus a different field in the same ordinary-key category (pressedBackground),
      // then tap h: highlightPath stays on pressedBackground while focus moves to h.
      final keyDetailsTitle = find.text('按键细节');
      await tester.ensureVisible(keyDetailsTitle);
      await tester.tap(keyDetailsTitle);
      await tester.pumpAndSettle();
      final pressedBgControl = find.byKey(
        const ValueKey(('theme-control', 'mobile.keyboard.key.pressedBackground')),
      );
      await tester.ensureVisible(pressedBgControl);
      await tester.tap(find.descendant(of: pressedBgControl, matching: find.text('按下底色')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MobileKeyboardPreview>(find.byType(MobileKeyboardPreview))
            .highlightPath,
        'mobile.keyboard.key.pressedBackground',
      );
      await tester.tap(hKey);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MobileKeyboardPreview>(find.byType(MobileKeyboardPreview))
            .focusedPreviewKey,
        (1, 5),
      );
      expect(
        tester
            .widget<MobileKeyboardPreview>(find.byType(MobileKeyboardPreview))
            .highlightPath,
        'mobile.keyboard.key.pressedBackground',
      );
      expect(
        (tester.widget<Container>(qKey).foregroundDecoration as BoxDecoration?)
            ?.border,
        isNull,
      );
      expect(tester.getRect(find.text('移动端')), mobileTabBefore);

      // Re-open 按键特效 and test changing pressOverlay & pressEffect.
      await tester.ensureVisible(groupTitle);
      await tester.tap(groupTitle);
      await tester.pumpAndSettle();

      // Changing pressOverlay to charFly (even without custom pressEffectColor) triggers live preview cleanly.
      final overlayControl = find.byKey(
        const ValueKey(('theme-control', 'mobile.keyboard.key.pressOverlay')),
      );
      await tester.ensureVisible(overlayControl);
      await tester.tap(
        find.descendant(of: overlayControl, matching: find.text('无')).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('飞字').last);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();

      // Changing pressEffect to glow (even without custom pressEffectColor) triggers live preview cleanly.
      final bodyControl = find.byKey(
        const ValueKey(('theme-control', 'mobile.keyboard.key.pressEffect')),
      );
      await tester.ensureVisible(bodyControl);
      await tester.tap(
        find.descendant(of: bodyControl, matching: find.text('下沉')).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('光晕').last);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();

      expect(
        controller.writes,
        contains(('mobile.keyboard.key.pressOverlay', 'charFly')),
      );
      expect(
        controller.writes,
        contains(('mobile.keyboard.key.pressEffect', 'glow')),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop theme editor dialog collapses theme library by default and avoids red row border on hover',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(960, 720);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final controller = ViewController(BridgePlatform.windows);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.windows,
          home: FScaffold(
            child: Builder(
              builder: (context) => FButton(
                onPress: () =>
                    showThemeEditorDialog(context, controller: controller),
                child: const Text('打开编辑'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();

      // Theme library starts collapsed so editing controls get generous vertical room.
      expect(find.byKey(const ValueKey('theme-library-toggle')), findsOneWidget);
      expect(find.byType(ThemeLibrarySection), findsNothing);
      expect(find.text('Fixture'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('theme-editor-desktop-toolbar')),
        findsOneWidget,
      );
      final scrollView = find.byType(SingleChildScrollView).first;
      expect(tester.getSize(scrollView).height, greaterThanOrEqualTo(360));

      // Hovering a control row highlights the preview without drawing a raw red border on the row.
      final bgField = find.byKey(
        const ValueKey(('theme-control', 'pc.panel.background')),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(bgField));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
            .highlightPath,
        'pc.panel.background',
      );
      final rowDecorations = tester
          .widgetList<AnimatedContainer>(
            find.descendant(
              of: bgField,
              matching: find.byType(AnimatedContainer),
            ),
          )
          .map((w) => w.decoration)
          .whereType<BoxDecoration>();
      for (final decoration in rowDecorations) {
        final border = decoration.border;
        if (border is Border) {
          expect(border.top.color, isNot(const Color(0xFFE02020)));
        }
      }
      await mouse.removePointer();
      await tester.pumpAndSettle();

      // Expanding the library strip mounts ThemeLibrarySection cleanly.
      await tester.tap(find.byKey(const ValueKey('theme-library-toggle')));
      await tester.pumpAndSettle();
      expect(find.byType(ThemeLibrarySection), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('theme-library-toggle')));
      await tester.pumpAndSettle();
      expect(find.byType(ThemeLibrarySection), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'vertical pagination sits top-right beside preedit when non-embedded, bottom when embedded, and respects 4 hide toggles',
    (tester) async {
      final controller = ViewController(BridgePlatform.macOs);
      addTearDown(controller.dispose);
      final base =
          (await controller.getThemeEditor())['resolvedLight']
              as Map<String, dynamic>;
      Map<String, dynamic> themeWith({
        required bool vertical,
        bool hideHorizontal = false,
        bool hideHorizontalEmbedded = false,
        bool hideVertical = false,
        bool hideVerticalEmbedded = false,
      }) {
        final copy = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
        (copy['panel'] as Map<String, dynamic>)['orientation'] = vertical
            ? 'vertical'
            : 'horizontal';
        final nav = copy['navigation'] as Map<String, dynamic>;
        nav['hideHorizontal'] = hideHorizontal;
        nav['hideHorizontalEmbedded'] = hideHorizontalEmbedded;
        nav['hideVertical'] = hideVertical;
        nav['hideVerticalEmbedded'] = hideVerticalEmbedded;
        return copy;
      }

      // 1. Vertical + non-embedded (showPreedit: true): › sits at top-right beside preedit, above candidate 0.
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: true),
              editorPreview: true,
              showPreedit: true,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final nextTopRight = tester.getRect(find.text('›'));
      final firstCand = tester.getRect(
        find.byKey(const ValueKey('candidate-preview-item-0')),
      );
      final preeditRect = tester.getRect(find.text('f'));
      expect(nextTopRight.bottom, lessThanOrEqualTo(firstCand.top + 1));
      expect(nextTopRight.left, greaterThan(preeditRect.right));

      // 2. Vertical + embedded (showPreedit: false): › sits at the bottom below the last candidate.
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: true),
              editorPreview: true,
              showPreedit: false,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final nextBottom = tester.getRect(find.text('›'));
      final lastCand = tester.getRect(
        find.byKey(const ValueKey('candidate-preview-item-2')),
      );
      expect(nextBottom.top, greaterThanOrEqualTo(lastCand.bottom - 1));

      // 3. Respects all 4 independent hide toggles.
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: true, hideVertical: true),
              editorPreview: true,
              showPreedit: true,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('›'), findsNothing);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: true, hideVerticalEmbedded: true),
              editorPreview: true,
              showPreedit: false,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('›'), findsNothing);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: false, hideHorizontal: true),
              editorPreview: true,
              showPreedit: true,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('›'), findsNothing);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: themeWith(vertical: false, hideHorizontalEmbedded: true),
              editorPreview: true,
              showPreedit: false,
              candidateCount: 3,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('›'), findsNothing);
    },
  );

  testWidgets(
    'desktop theme editor exposes both horizontal and vertical candidate padding and persists embedded toggle',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(980, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final embeddedCalls = <bool>[];
      final controller = _EmbeddedRecordingController(
        BridgePlatform.macOs,
        onSaveEmbedded: (value) async {
          embeddedCalls.add(value);
          return true;
        },
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: Builder(
              builder: (context) => FButton(
                onPress: () =>
                    showThemeEditorDialog(context, controller: controller),
                child: const Text('打开编辑'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();

      // Expand 候选 group to verify both paddingX and paddingY controls exist.
      final layoutGroup = find.text('候选');
      await tester.ensureVisible(layoutGroup);
      await tester.tap(layoutGroup);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(('theme-control', 'pc.candidate.paddingX'))),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(('theme-control', 'pc.candidate.paddingY'))),
        findsOneWidget,
      );
      expect(find.text('候选左右内间距'), findsOneWidget);
      expect(find.text('候选上下内间距'), findsOneWidget);

      // Expand 翻页按钮 group and toggle 非内嵌 -> 内嵌; must persist via saveEmbedded(true).
      final navGroup = find.text('翻页按钮');
      await tester.ensureVisible(navGroup);
      await tester.tap(navGroup);
      await tester.pumpAndSettle();

      final modeDropdown = find.text('非内嵌');
      await tester.ensureVisible(modeDropdown);
      await tester.tap(modeDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('内嵌').last);
      await tester.pumpAndSettle();

      expect(embeddedCalls, [true]);
      expect(controller.uiSettings?.effectiveEmbeddedComposition, isTrue);
    },
  );
}

class _EmbeddedRecordingController extends ViewController {
  _EmbeddedRecordingController(
    super.platform, {
    required this.onSaveEmbedded,
  });

  final Future<bool> Function(bool value) onSaveEmbedded;

  @override
  Future<bool> saveEmbedded(bool value) async {
    final ok = await onSaveEmbedded(value);
    if (ok && uiSettings != null) {
      final current = uiSettings!;
      uiSettings = ImeUiSettingsDto(
        colorScheme: current.colorScheme,
        effectiveColorScheme: current.effectiveColorScheme,
        orientation: current.orientation,
        embeddedComposition: value,
        hideCandidatePanel: current.hideCandidatePanel,
        showTrayModeIndicator: current.showTrayModeIndicator,
        effectiveEmbeddedComposition: value,
        accentColor: current.accentColor,
        cornerRadius: current.cornerRadius,
        backgroundColor: current.backgroundColor,
        fontSize: current.fontSize,
        themeExists: current.themeExists,
        themePath: current.themePath,
        message: current.message,
      );
      notifyListeners();
    }
    return ok;
  }
}
