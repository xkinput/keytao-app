import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart' show FScaffold;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' as core;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/ui/features/skin/editor/field_tile.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_editor_page.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_view.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/features/skin/theme_library.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';
import 'view_fixture.dart';

/// Multiplies like the core: the opacity of the keyboard is part of every
/// colour that the previews get.
class _OpacityController extends SkinController {
  _OpacityController(super.platform, super.core);

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final look = super.resolveThemeEditorPreview(source: source, dark: dark);
    final opacity =
        (jsonAt(source, 'mobile.keyboard.backgroundOpacity') as num?) ?? 1;
    look['mobile']['keyboard']['keyTypes']
      ..['backspace'] = <String, dynamic>{}
      ..['function']['background'] = {
        'red': 1,
        'green': 2,
        'blue': 3,
        'alpha': (160 * opacity).round(),
      };
    return look;
  }
}

/// Opens the editor from the skin page of the whole App.
Future<SkinController> _edit(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1200, 1000),
  double textScale = 1,
  void Function(SkinController app)? setUp,
  SkinController Function(BridgePlatform, SkinCore) create = SkinController.new,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final core = SkinCore();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  final app = create(platform, core)..activePage = AppPage.skin;
  addTearDown(app.dispose);
  setUp?.call(app);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      home: AppShell(controller: app),
    ),
  );
  await _settle(tester);
  unawaited(
    showThemeEditorDialog(
      tester.element(find.byType(SkinPage)),
      controller: app,
    ),
  );
  await _settle(tester);
  return app;
}

/// Pages with a skeleton or progress never settle.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  if (finder.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(finder.last);
    await _settle(tester);
  }
  await tester.tap(finder.hitTestable().last);
  await _settle(tester);
}

Future<void> _open(WidgetTester tester, String category) async {
  // Narrow windows have a list instead of the card.
  if (byLabel('设置分类').evaluate().isNotEmpty) {
    await _tap(tester, byLabel('设置分类'));
  }
  await _tap(tester, find.text(category));
}

bool _isOn(WidgetTester tester, String label) => tester
    .widget<AppSwitch>(
      find.byWidgetPredicate(
        (widget) => widget is AppSwitch && widget.label == label,
      ),
    )
    .value;

/// 保存 is on.
bool _dirty(WidgetTester tester) =>
    tester.widget<AppButton>(find.widgetWithText(AppButton, '保存')).onPress !=
    null;

CandidatePanelPreview _preview(WidgetTester tester) =>
    tester.widget(find.byType(CandidatePanelPreview).last);

/// Holds the thumb of [slider] at [value].
Future<TestGesture> _drag(
  WidgetTester tester,
  String slider,
  double value,
) async {
  final track = find.descendant(
    of: sliderOf(slider),
    matching: find.byType(Slider),
  );
  if (track.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(track);
    await _settle(tester);
  }
  final box = tester.getRect(track), widget = tester.widget<Slider>(track);
  Offset at(double value) => Offset(
    box.left + box.width * (value - widget.min) / (widget.max - widget.min),
    box.center.dy,
  );
  final drag = await tester.startGesture(at(widget.value));
  await drag.moveTo(at((widget.value + value) / 2));
  await tester.pump();
  await drag.moveTo(at(value));
  await tester.pump();
  return drag;
}

void main() {
  testWidgets('nothing is written before 保存, then a built-in theme becomes one '
      'own theme with every change', (tester) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    await _open(tester, '候选');
    await _tap(tester, byLabel('竖排高亮等宽'));
    await _tap(tester, find.text('深色'));
    await _open(tester, '模式提示');
    await _tap(tester, byLabel('阴影'));
    expect(app.core.calls, isEmpty);
    expect(byLabel('面板，已改 1'), findsOneWidget);

    await _tap(tester, find.text('保存'));
    expect(app.core.calls, [
      'update light pc.panel.shadow false',
      'update light pc.candidate.verticalFullWidth true',
      'update dark pc.modeHint.shadow false',
    ]);
    final own = app.core.themes.where((theme) => !theme.builtIn).single;
    expect(app.core.current, own.id);
    expect(own.source['light']['pc']['panel']['shadow'], isFalse);
    expect(own.source['light']['pc']['candidate']['verticalFullWidth'], isTrue);
    expect(own.source['dark']['pc']['modeHint']['shadow'], isFalse);
    expect(find.textContaining('已保存为我的主题'), findsOneWidget);
    expect(_dirty(tester), isFalse);
  });

  testWidgets('changes that cannot be written stay in the editor', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    await _open(tester, '候选');
    await _tap(tester, byLabel('竖排高亮等宽'));
    app.core.failAfter = 1;
    await _tap(tester, find.text('保存'));
    expect(find.text('写入失败'), findsOneWidget);
    expect(byLabel('面板，已改'), findsNothing);
    expect(byLabel('候选，已改 1'), findsOneWidget);
    app.core.failAfter = null;
    await _tap(tester, find.text('保存'));
    expect(find.text('写入失败'), findsNothing);
    expect(app.core.theme.source['light']['pc'], {
      ...app.core.theme.source['light']['pc'] as Map,
      'panel': containsPair('shadow', false),
      'candidate': containsPair('verticalFullWidth', true),
    });
  });

  testWidgets('leaving with changes asks, also from the navigation', (
    tester,
  ) async {
    final app = await _edit(tester);
    const question = '保存对主题的修改？';
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));

    await _tap(tester, byLabel('返回'));
    expect(find.text(question), findsOneWidget);
    await _tap(tester, find.text('取消'));
    expect(find.byType(ThemeEditorPage), findsOneWidget);
    expect(byLabel('面板，已改 1'), findsOneWidget);

    // Nothing moves before the question is answered.
    await _tap(tester, find.text('关于 KeyTao'));
    expect(app.activePage, AppPage.skin);
    expect(find.byType(ThemeEditorPage), findsOneWidget);
    expect(find.text(question), findsOneWidget);
    await _tap(tester, find.text('取消'));
    expect(app.activePage, AppPage.skin);
    expect(find.byType(ThemeEditorPage), findsOneWidget);
    expect(byLabel('面板，已改 1'), findsOneWidget);
    expect(app.core.calls, isEmpty);

    // A failed save keeps the page, which says why.
    app.core.failAfter = 0;
    await _tap(tester, find.text('关于 KeyTao'));
    await _tap(tester, find.text('保存'));
    expect(app.activePage, AppPage.skin);
    expect(find.text('写入失败'), findsOneWidget);
    expect(byLabel('面板，已改 1'), findsOneWidget);

    app.core
      ..failAfter = null
      ..calls.clear();
    await _tap(tester, find.text('关于 KeyTao'));
    await _tap(tester, find.text('保存'));
    expect(app.activePage, AppPage.about);
    expect(find.byType(ThemeEditorPage), findsNothing);
    expect(app.core.calls, ['update light pc.panel.shadow false']);
  });

  testWidgets('放弃修改 leaves the theme as it is', (tester) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    await _tap(tester, byLabel('主题，更多'));
    await _tap(tester, find.text('放弃修改'));
    expect(byLabel('面板，已改'), findsNothing);
    expect(_isOn(tester, '面板阴影'), isTrue);

    await _tap(tester, byLabel('面板阴影'));
    await _tap(tester, byLabel('返回'));
    await _tap(tester, find.text('放弃修改'));
    expect(find.byType(ThemeEditorPage), findsNothing);
    expect(app.core.calls, isEmpty);
  });

  testWidgets('a draft is written to its own theme after another was applied', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    app.core.current = 'keytao.peach';
    app.activeThemeId = 'keytao.peach';
    app.uiSettings = null;
    app.notifyListeners();
    await _settle(tester);
    expect(byLabel('面板，已改 1'), findsOneWidget);
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, [
      'apply keytao.blank',
      'update light pc.panel.shadow false',
    ]);
  });

  testWidgets('a theme.yaml that was edited by hand can be shared', (
    tester,
  ) async {
    final app = await _edit(
      tester,
      setUp: (app) => app.core.editByHand('pc.panel.borderWidth', 3),
    );
    await _tap(tester, byLabel('主题，更多'));
    await _tap(tester, find.text('导出文件'));
    // The library knows only the theme that it was made from.
    expect(app.shared, ['${app.core.find('keytao.blank').name}.json']);
  });

  testWidgets('a theme.yaml that was edited by hand can be renamed', (
    tester,
  ) async {
    late final String own;
    final app = await _edit(
      tester,
      setUp: (app) {
        own = app.core.current = app.core.fork(app.core.theme).id;
        app.core.editByHand('pc.panel.borderWidth', 3);
      },
    );
    await _tap(tester, byLabel('主题，更多'));
    await _tap(tester, byLabel('重命名'));
    await tester.enterText(find.byType(EditableText).last, '晨雾');
    await _tap(tester, find.widgetWithText(AppButton, '保存'));
    expect(app.core.calls, ['rename $own 晨雾']);
    expect(app.core.theme.name, '晨雾');
  });

  testWidgets('a theme of the App keeps its name after a hand edit', (
    tester,
  ) async {
    final app = await _edit(
      tester,
      setUp: (app) => app.core.editByHand('pc.panel.borderWidth', 3),
    );
    await _tap(tester, byLabel('主题，更多'));
    await _tap(tester, byLabel('重命名'));
    expect(find.text('主题名'), findsNothing);
    expect(find.text('内置主题不能重命名'), findsOneWidget);
    expect(app.core.calls, isEmpty);
  });

  testWidgets('a failure comes into view', (tester) async {
    await _edit(
      tester,
      size: const Size(900, 680),
      setUp: (app) => app.core.editByHand('pc.panel.borderWidth', 3),
    );
    await _tap(tester, find.text('移动端'));
    await _open(tester, '按键细节');
    final position = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(ThemeEditorPage),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    for (var time = 0; time < 2; time++) {
      position.jumpTo(position.maxScrollExtent);
      await _settle(tester);
      expect(position.pixels, greaterThan(100));
      await _tap(tester, byLabel('主题，更多'));
      await _tap(tester, byLabel('重命名'));
      expect(find.text('内置主题不能重命名').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('a theme.yaml that was edited by hand can be edited and saved', (
    tester,
  ) async {
    final app = await _edit(
      tester,
      setUp: (app) => app.core.editByHand('pc.panel.borderWidth', 3),
    );
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, ['update light pc.panel.shadow false']);
    expect(app.core.theme.builtIn, isFalse);
    expect(app.core.theme.source['pc']['panel']['borderWidth'], 3);
    expect(app.core.theme.source['light']['pc']['panel']['shadow'], isFalse);
    expect(_dirty(tester), isFalse);
  });

  testWidgets('a hand edit is kept when it comes while the editor is open', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    app.core.editByHand('pc.panel.borderWidth', 3);
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, ['update light pc.panel.shadow false']);
    expect(app.core.theme.source['pc']['panel']['borderWidth'], 3);
  });

  testWidgets('hand edits are not lost after another theme was applied', (
    tester,
  ) async {
    final app = await _edit(
      tester,
      setUp: (app) => app.core.editByHand('pc.panel.borderWidth', 3),
    );
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    unawaited(
      app.themeLibraryAction(
        () => core.applyTheme(id: 'keytao.peach'),
        refresh: true,
        appliedThemeId: 'keytao.peach',
      ),
    );
    await _settle(tester);
    final own = app.core.themes.singleWhere((theme) => !theme.builtIn);
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, [
      'apply keytao.peach',
      'apply ${own.id}',
      'update light pc.panel.shadow false',
    ]);
    expect(app.core.current, own.id);
    expect(own.source['pc']['panel']['borderWidth'], 3);
    expect(own.source['light']['pc']['panel']['shadow'], isFalse);
  });

  testWidgets('a draft whose theme is gone is not written to another one', (
    tester,
  ) async {
    late final String own;
    final app = await _edit(
      tester,
      setUp: (app) => own = app.core.current = app.core.fork(app.core.theme).id,
    );
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    app.core
      ..themes.removeWhere((theme) => theme.id == own)
      ..current = 'keytao.blank';
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, ['apply $own']);
    expect(find.textContaining('No such file'), findsOneWidget);
    expect(byLabel('面板，已改 1'), findsOneWidget);
  });

  testWidgets('保存 in the question waits like the one of the page', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    await _tap(tester, byLabel('面板阴影'));
    void saving(bool value) {
      app.savingTheme = value;
      app.notifyListeners();
    }

    // The one of the page is below it.
    bool on() =>
        tester
            .widget<AppButton>(find.widgetWithText(AppButton, '保存').last)
            .onPress !=
        null;
    saving(true);
    await _tap(tester, byLabel('返回'));
    expect(find.text('保存对主题的修改？'), findsOneWidget);
    expect(on(), isFalse);
    saving(false);
    await _settle(tester);
    expect(on(), isTrue);
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, ['update light pc.panel.shadow false']);
    expect(find.byType(ThemeEditorPage), findsNothing);
  });

  testWidgets('changes are saved or dropped before the theme is shared', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '面板');
    Future<void> share() async {
      await _tap(tester, byLabel('主题，更多'));
      await _tap(tester, find.text('导出文件'));
    }

    await _tap(tester, byLabel('面板阴影'));
    await share();
    await _tap(tester, find.text('取消'));
    expect(app.shared, isEmpty);
    expect(byLabel('面板，已改 1'), findsOneWidget);
    await share();
    await _tap(tester, find.text('保存'));
    // Saving made it a theme of the user.
    expect(app.core.theme.builtIn, isFalse);
    expect(app.shared, ['${app.core.theme.name}.json']);
    await share();
    expect(app.shared, hasLength(2));
  });

  testWidgets(
    'editing target controls preview colors independently of appearance',
    (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final app = await _edit(tester);
      Object? look(String part) => _preview(tester).theme['panel'][part];
      Object? background() => look('background');
      final light = background();
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await _settle(tester);
      expect(background(), light);
      await _tap(tester, find.text('深色'));
      final dark = background();
      expect(dark, isNot(light));
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await _settle(tester);
      expect(background(), dark);
      await _tap(tester, find.text('浅色'));
      expect(background(), light);

      // A colour shows while it is picked and goes with 取消.
      await _open(tester, '面板');
      Object? border() => look('borderColor');
      final old = border();
      for (final button in ['取消', '应用']) {
        await _tap(tester, byLabel('面板边框'));
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('theme-color-popup')),
            matching: find.byType(EditableText),
          ),
          '#102030FF',
        );
        await tester.pump(const Duration(milliseconds: 80));
        const picked = {'red': 16, 'green': 32, 'blue': 48, 'alpha': 255};
        expect(border(), picked);
        expect(_dirty(tester), isFalse);
        await _tap(tester, find.text(button));
        expect(border(), button == '应用' ? picked : old);
        expect(_dirty(tester), button == '应用');
      }
      expect(app.core.calls, isEmpty);
    },
  );

  testWidgets('恢复默认 takes a value out of the theme', (tester) async {
    final app = await _edit(
      tester,
      setUp: (app) {
        final own = app.core.fork(app.core.theme);
        app.core
          ..current = app.activeThemeId = own.id
          ..put('pc.panel.borderWidth', 3);
      },
    );
    await _open(tester, '面板');
    expect(byLabel('面板圆角：恢复默认'), findsNothing);
    await _tap(tester, byLabel('边框宽度：恢复默认'));
    expect(byLabel('边框宽度：恢复默认'), findsNothing);
    await _tap(tester, find.text('保存'));
    expect(app.core.calls, ['update light pc.panel.borderWidth null']);
    expect(find.textContaining('已保存「'), findsOneWidget);
  });

  testWidgets(
    'an inherited function key exposes local alpha while preview uses the scaled alpha',
    (tester) async {
      await _edit(
        tester,
        platform: BridgePlatform.android,
        size: const Size(390, 844),
        create: _OpacityController.new,
        setUp: (app) => app.core.put('mobile.keyboard.backgroundOpacity', .5),
      );
      await _open(tester, '功能键');
      final cell = byLabel('退格键底色');
      expect(
        tester
            .widget<ThemeColorSwatch>(
              find.descendant(
                of: cell,
                matching: find.byType(ThemeColorSwatch),
              ),
            )
            .value,
        '#010203A0',
      );
      final key = tester.widget<Container>(
        find.byKey(const ValueKey('keyboard-preview-key-⌫')).last,
      );
      expect((key.decoration as BoxDecoration).color, const Color(0x50010203));
    },
  );

  test('a theme without keyTypes.shift shows the character colour for shift', () {
    final view = ThemeView(
      <String, dynamic>{},
      'light',
      ({required source, required dark}) => {
        'mobile': {
          'keyboard': {
            'key': {'background': '#111111FF'},
            'keyTypes': {
              'character': {'background': '#223344FF'},
              'function': {'background': '#AABBCCFF'},
              'shift': <String, dynamic>{},
            },
          },
        },
      },
    );
    expect(
      view.color('mobile.keyboard.keyTypes.shift.background', mobile: true),
      '#223344FF',
    );
  });

  testWidgets(
    'editing function and enter backgrounds clears built-in gradients in live preview before save',
    (tester) async {
      await _edit(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
        setUp: (app) => app.selectTheme('keytao.peach'),
      );
      await _open(tester, '功能键');

      Future<void> pick(String label, String hex) async {
        await _tap(tester, byLabel(label));
        final input = find.descendant(
          of: find.byKey(const ValueKey('theme-color-popup')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(input, hex);
        await _settle(tester);
        await _tap(tester, find.text('应用'));
      }

      await pick('功能键底色', '#CFE7E2FF');
      await pick('回车底色', '#0F9F8FFF');

      final types =
          _preview(tester).theme['mobile']['keyboard']['keyTypes'] as Map;
      expect(types['function']['backgroundGradient'], isEmpty);
      expect(types['enter']['backgroundGradient'], isEmpty);
      expect(
        types['function']['background'],
        const {'red': 207, 'green': 231, 'blue': 226, 'alpha': 255},
      );
      expect(
        types['enter']['background'],
        const {'red': 15, 'green': 159, 'blue': 143, 'alpha': 255},
      );

      final fnKey = tester.widget<Container>(
        find.byKey(const ValueKey('keyboard-preview-key-123')).last,
      );
      final fnDeco = fnKey.decoration as BoxDecoration;
      expect(fnDeco.gradient, isNull);
      expect(fnDeco.color, const Color(0xFFCFE7E2));

      final enter = tester.widget<Container>(
        find
            .byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.key is ValueKey<String> &&
                  const {
                    'keyboard-preview-key-换行',
                    'keyboard-preview-key-发送',
                    'keyboard-preview-key-↵',
                  }.contains((w.key! as ValueKey<String>).value),
            )
            .last,
      );
      final enterDeco = enter.decoration as BoxDecoration;
      expect(enterDeco.gradient, isNull);
      expect(enterDeco.color, const Color(0xFF0F9F8F));
    },
  );

  testWidgets('linked sides move together and are saved at once', (
    tester,
  ) async {
    const start = {
      'paddingTop': 2.0,
      'paddingBottom': 7.0,
      'paddingLeft': 31.0,
      'paddingRight': 12.0,
    };
    final app = await _edit(
      tester,
      setUp: (app) =>
          start.forEach((side, value) => app.core.put('pc.panel.$side', value)),
    );
    Map<String, Object?> shown() {
      final panel = _preview(tester).theme['panel'] as Map;
      return {for (final side in start.keys) side: panel[side]};
    }

    await _open(tester, '面板');
    await _tap(tester, byLabel('上下联动'));
    await _tap(tester, byLabel('四边联动'));
    expect(sliderOf('四边'), findsOneWidget);
    expect(tester.widget<Pressable>(byLabel('上下联动')).onPress, isNull);
    await _tap(tester, byLabel('四边联动'));
    // Linking changes no value.
    expect(shown(), start);
    expect(valueOf(tester, '上'), 2);
    expect(valueOf(tester, '下'), 7);

    final drag = await _drag(tester, '左右', 20);
    final value = valueOf(tester, '左右');
    expect(value, closeTo(20, 1));
    await tester.pump(const Duration(milliseconds: 90));
    expect(shown(), {...start, 'paddingLeft': value, 'paddingRight': value});
    await drag.up();
    await _settle(tester);
    await (await _drag(tester, '上', 20)).up();
    await _settle(tester);
    final top = valueOf(tester, '上');
    expect(valueOf(tester, '下'), 7);

    await _tap(tester, find.text('保存'));
    expect(app.core.calls, [
      'update light pc.panel.padding '
          '${jsonEncode({'paddingTop': top, 'paddingLeft': value, 'paddingRight': value})}',
    ]);
  });

  testWidgets('phone editor pins its preview and reveals the tapped field', (
    tester,
  ) async {
    await _edit(
      tester,
      platform: BridgePlatform.android,
      size: const Size(390, 800),
    );
    final stage = find.byType(PreviewStage).last;
    void expectOpened(Finder field) {
      expect(
        tester.getTopLeft(field).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(stage).dy),
      );
      expect(field.hitTestable(), findsOneWidget);
    }

    final height = tester.getSize(stage).height;
    await tester.tap(
      find.byKey(const ValueKey('keyboard-preview-key-空格')).last,
    );
    await _settle(tester);
    expectOpened(byLabel('空格字色'));
    expect(
      tester
          .widget<MobileKeyboardPreview>(
            find.byType(MobileKeyboardPreview).last,
          )
          .highlightPath,
      'mobile.keyboard.keyTypes.space.foreground',
    );
    await tester.drag(byLabel('空格字色'), const Offset(0, 1200));
    await _settle(tester);
    await _tap(tester, find.text('PC'));
    // Switching the platform moves nothing.
    expect(tester.getSize(stage).height, height);

    const path = 'pc.font.commentSize';
    await tester.tap(
      find.byKey(const ValueKey(('theme-preview-edit', path))).first,
    );
    await _settle(tester);
    expectOpened(sliderOf('注释字号'));
    expect(_preview(tester).highlightPath, path);
    expect(find.text('PC').hitTestable(), findsNothing);
  });

  testWidgets('a slider follows the finger and the preview every 80 ms', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _open(tester, '字体');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(sliderOf('候选字号')));
    await _settle(tester);
    expect(_preview(tester).highlightPath, 'pc.font.size');
    await mouse.moveTo(Offset.zero);
    await mouse.removePointer();
    await _settle(tester);
    expect(_preview(tester).highlightPath, isNull);

    num shown() => _preview(tester).theme['font']['size'] as num;
    final before = shown();
    final drag = await _drag(tester, '候选字号', 30);
    expect(valueOf(tester, '候选字号'), closeTo(30, 1));
    expect(shown(), before);
    // It also follows while the finger keeps moving.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 30));
      await drag.moveBy(const Offset(1, 0));
    }
    await tester.pump();
    expect(shown(), closeTo(30, 1));
    expect(_preview(tester).highlightPath, 'pc.font.size');
    expect(find.text('保存'), findsOneWidget);
    expect(byLabel('字体，已改'), findsNothing);
    await drag.up();
    await _settle(tester);
    expect(byLabel('字体，已改 1'), findsOneWidget);
    expect(app.core.calls, isEmpty);
  });

  testWidgets('category and changes survive a reload, a resize and the other '
      'platform', (tester) async {
    final app = await _edit(tester);
    await _open(tester, '字体');
    await (await _drag(tester, '序号字号', 20)).up();
    await _settle(tester);
    final value = valueOf(tester, '序号字号');
    app.uiSettings = null;
    app.notifyListeners();
    await _settle(tester);
    expect(valueOf(tester, '序号字号'), value);
    for (final width in [950.0, 700.0, 390.0, 1200.0]) {
      tester.view.physicalSize = Size(width, 1000);
      await _settle(tester);
      expect(valueOf(tester, '序号字号'), value);
    }
    await _tap(tester, find.text('移动端'));
    expect(find.byType(MobileKeyboardPreview), findsWidgets);
    await _tap(tester, find.text('PC'));
    expect(valueOf(tester, '序号字号'), value);
    expect(byLabel('字体，已改 1'), findsOneWidget);
  });

  for (final accent in <Object?>[null, 'invalid']) {
    testWidgets('unset or invalid accent stays unset: $accent', (tester) async {
      await _edit(
        tester,
        setUp: (app) {
          for (final look in ['light', 'dark']) {
            (app.core.theme.source[look]?['common'] as Map?)?.remove(
              'accentColor',
            );
            app.core.theme.looks[look]['ui']['accentColor'] = accent;
          }
        },
      );
      await _open(tester, '全局与布局');
      expect(byLabel('强调色，默认'), findsOneWidget);
    });
  }

  testWidgets(
    'verticalFullWidth stretches vertical highlight box to widest candidate and toggles in ThemeEditor',
    (tester) async {
      final controller = ViewController(BridgePlatform.macOs);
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

      await tester.pumpWidget(const SizedBox());
      await _edit(tester);
      await _open(tester, '候选');
      await _tap(tester, byLabel('竖排高亮等宽'));
      expect(_preview(tester).theme['candidate']['verticalFullWidth'], isTrue);
    },
  );

  testWidgets(
    'mobile theme editor previews press effects live on key tap, edit, and demo button',
    (tester) async {
      final app = await _edit(tester);
      await _tap(tester, find.text('移动端'));
      expect(
        find.byKey(const ValueKey('keyboard-fx-preview-key-1-4')),
        findsOneWidget,
      );
      await _open(tester, '动效与特效');
      for (final field in ['按键过渡', '面板切换', '标签切换', '弹窗入场']) {
        expect(sliderOf(field), findsOneWidget);
      }
      MobileKeyboardPreview board() =>
          tester.widget(find.byType(MobileKeyboardPreview).last);
      Finder key(String name) =>
          find.byKey(ValueKey('keyboard-preview-key-$name')).last;
      Color? color(String name) =>
          (tester.widget<Container>(key(name)).decoration as BoxDecoration?)
              ?.color;

      final played = board().pressFxDemoNonce;
      await _tap(tester, byLabel('试按预览'));
      expect(board().pressFxDemoNonce, played + 1);

      // A key only plays its effect here and opens no other category.
      final idle = color('g');
      await tester.tap(key('g'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(color('g'), isNot(idle));
      await _settle(tester);
      expect(sliderOf('按键过渡'), findsOneWidget);
      expect(board().focusedPreviewKey, (1, 4));

      // Elsewhere it opens its colours. Another key of the same kind only
      // changes which key is marked.
      await _open(tester, '功能键');
      await _tap(tester, key('g'));
      expect(byLabel('按键字色'), findsOneWidget);
      final marked = board().highlightPath;
      await _tap(tester, key('h'));
      expect(board().focusedPreviewKey, (1, 5));
      expect(board().highlightPath, marked);

      await _open(tester, '动效与特效');
      for (final (field, option, path, value) in [
        ('叠加特效', '飞字', 'pressOverlay', 'charFly'),
        ('键帽特效', '光晕', 'pressEffect', 'glow'),
      ]) {
        final before = board().pressFxDemoNonce;
        await _tap(tester, byLabel(field));
        await _tap(tester, find.text(option));
        expect(board().pressFxDemoNonce, greaterThan(before));
        expect(
          _preview(tester).theme['mobile']['keyboard']['key'][path],
          value,
        );
      }
      await _tap(tester, find.text('利落'));
      await _tap(tester, find.text('保存'));
      expect(app.core.calls, [
        'update light mobile.keyboard.key.pressOverlay "charFly"',
        'update light mobile.keyboard.key.pressEffect "glow"',
        'update light mobile.keyboard.key.pressDuration 60.0',
        'update light mobile.keyboard.motion.keyPressDuration 65.0',
        'update light mobile.keyboard.motion.panelTransitionDuration 140.0',
        'update light mobile.keyboard.motion.tabSwitchDuration 115.0',
        'update light mobile.keyboard.motion.popupEnterDuration 90.0',
      ]);
    },
  );

  testWidgets('the editor opens the library, renames and exports', (
    tester,
  ) async {
    final app = await _edit(tester);
    await _tap(tester, byLabel('主题，更多'));
    // Themes of the App keep their name.
    expect(tester.widget<Pressable>(byLabel('重命名')).onPress, isNull);
    await _tap(tester, find.text('切换主题'));
    expect(find.byType(ThemeLibrarySection), findsOneWidget);
    await _tap(tester, byLabel('应用主题 蜜桃'));
    expect(app.core.calls, ['apply ${app.core.current}']);
    await _tap(tester, find.text('完成'));
    expect(find.byType(ThemeLibrarySection), findsNothing);
    expect(find.text('蜜桃'), findsWidgets);
    expect(_dirty(tester), isFalse);
  });

  testWidgets('the editor shows the new name of a theme', (tester) async {
    final app = await _edit(
      tester,
      setUp: (app) =>
          app.core.current = app.core.fork(app.core.theme, name: '海盐').id,
    );
    await _tap(tester, byLabel('主题，更多'));
    await _tap(tester, byLabel('重命名'));
    await tester.enterText(find.byType(EditableText).last, '晨雾');
    await _tap(tester, find.widgetWithText(AppButton, '保存'));
    expect(app.core.calls, ['rename ${app.core.current} 晨雾']);
    expect(find.text('海盐'), findsNothing);
    expect(find.text('晨雾'), findsWidgets);
  });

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

  testWidgets('翻页预览模式 changes the preview and not the setting', (tester) async {
    final app = await _edit(tester);
    await _open(tester, '候选');
    expect(sliderOf('候选左右内间距'), findsOneWidget);
    expect(sliderOf('候选上下内间距'), findsOneWidget);
    await _open(tester, '翻页按钮');
    final embedded = app.uiSettings!.effectiveEmbeddedComposition;
    expect(_preview(tester).showPreedit, !embedded);
    await _tap(tester, find.text(embedded ? '非内嵌' : '内嵌'));
    expect(_preview(tester).showPreedit, embedded);
    expect(app.uiSettings!.effectiveEmbeddedComposition, embedded);
    expect(app.core.calls, isEmpty);
  });

  testWidgets('search finds settings of every category', (tester) async {
    await _edit(tester);
    await tester.enterText(find.byType(EditableText).last, '圆角');
    await _settle(tester);
    for (final slider in ['圆角', '面板圆角', '高亮圆角']) {
      expect(sliderOf(slider), findsOneWidget);
    }
    await tester.enterText(find.byType(EditableText).last, '没有这一项');
    await _settle(tester);
    expect(find.text('没有匹配的设置'), findsOneWidget);
    await _tap(tester, find.text('清除搜索'));
    expect(byLabel('面板背景'), findsOneWidget);
  });

  testWidgets('a setting without effect on this system says so', (
    tester,
  ) async {
    await _edit(
      tester,
      setUp: (app) => app.core.unsupported = 'pc.candidate.separatorVisible',
    );
    await _open(tester, '候选');
    final tile = find.widgetWithText(ThemeFieldTile, '显示候选分隔线');
    await tester.ensureVisible(tile);
    expect(
      find.descendant(of: tile, matching: find.text('本平台不支持')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<AppSwitch>(
            find.descendant(of: tile, matching: find.byType(AppSwitch)),
          )
          .onChanged,
      isNull,
    );
    expect(find.text('本平台不支持'), findsOneWidget);
  });

  testWidgets('a theme that cannot be read can be read again', (tester) async {
    final app = await _edit(tester, setUp: (app) => app.editorError = '格式不正确');
    expect(find.text('主题读取失败'), findsOneWidget);
    expect(find.text('保存'), findsNothing);
    app.editorError = null;
    await _tap(tester, find.text('重试'));
    expect(find.text('主题读取失败'), findsNothing);
    expect(byLabel('面板背景'), findsOneWidget);
  });

  for (final width in [320.0, 390.0, 700.0, 840.0, 900.0, 1200.0]) {
    testWidgets('恢复默认 takes no room from the options at $width', (
      tester,
    ) async {
      await _edit(
        tester,
        platform: width < 600 ? BridgePlatform.ios : BridgePlatform.windows,
        size: Size(width, 900),
      );
      await _tap(tester, find.text('PC'));
      await _open(tester, '背景与材质');
      await _tap(tester, find.text('液态玻璃'));
      expect(byLabel('背景材质：恢复默认'), findsOneWidget);
      expect(cutSegments(tester), isEmpty);
      expect(smallestSegments(tester), greaterThan(.9));

      await _tap(tester, find.text('移动端'));
      await _open(tester, '动效与特效');
      await _tap(tester, find.text('利落'));
      expect(cutSegments(tester), isEmpty);
      expect(smallestSegments(tester), greaterThan(.9));
    });
  }

  for (final (width, scale) in [
    // 900 is the first size of the window on macOS.
    for (final width in [320.0, 390.0, 700.0, 840.0, 900.0, 1000.0, 1440.0])
      for (final scale in [1.0, 1.5]) (width, scale),
  ]) {
    testWidgets('every category fits $width wide with text of $scale', (
      tester,
    ) async {
      await _edit(
        tester,
        platform: width < 600 ? BridgePlatform.ios : BridgePlatform.windows,
        size: Size(width, 900),
        textScale: scale,
      );
      for (final (platform, categories) in const [
        ('PC', ['背景与材质', '全局与布局', '字体', '面板', '候选', '翻页按钮', '模式提示']),
        ('移动端', ['背景与纹理', '全局与按键', '字体', '功能键', '按键细节', '动效与特效', '候选栏', '工具栏']),
      ]) {
        await _tap(tester, find.text(platform));
        for (final category in categories) {
          await _open(tester, category);
          expect(tester.takeException(), isNull, reason: category);
          expect(cutSegments(tester), isEmpty, reason: category);
          if (scale == 1) {
            expect(smallestSegments(tester), greaterThan(.9), reason: category);
          }
        }
      }
    });
  }
}
