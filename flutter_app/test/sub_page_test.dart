import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show AppPage;
import 'package:keytao/src/platform/window_actions.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _Controller extends ViewController {
  _Controller(super.platform);
  int lines = 1, retries = 0;

  @override
  Future<void> retryStartup() async {
    retries++;
    startupError = null;
    notifyListeners();
  }

  void fail(String message) {
    startupError = message;
    notifyListeners();
  }

  void grow([int by = 3]) {
    lines += by;
    notifyListeners();
  }
}

Future<_Controller> _mount(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.android,
  Size size = const Size(700, 1100),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final controller = _Controller(platform);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    KeyTaoApp(
      controller: controller,
      initialOnboarding: const OnboardingDto(completed: true),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

/// Opens [page] above everything that is open.
Future<void> _open(
  WidgetTester tester,
  AppController controller,
  WidgetBuilder page,
) async {
  openSubPage(
    tester.element(find.byType(AppShell, skipOffstage: false)),
    controller,
    page,
  ).ignore();
  await tester.pumpAndSettle();
}

Widget _upper(BuildContext _) =>
    const PageScaffold(title: 'B', children: [Text('上层')]);

/// A box of a height, which tells when it is laid out.
class _Probe extends LeafRenderObjectWidget {
  const _Probe(this.height, this.onLayout);
  final double height;
  final VoidCallback onLayout;

  @override
  _RenderProbe createRenderObject(BuildContext context) =>
      _RenderProbe(height, onLayout);

  @override
  void updateRenderObject(BuildContext context, _RenderProbe renderObject) =>
      renderObject.height = height;
}

class _RenderProbe extends RenderBox {
  _RenderProbe(this._height, this.onLayout);
  double _height;
  final VoidCallback onLayout;

  set height(double value) {
    if (value == _height) return;
    _height = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    onLayout();
    size = constraints.constrain(Size(20, _height));
  }
}

/// An editor whose text counts as unsaved while it is not empty.
class _Editor extends StatelessWidget {
  const _Editor(this.text);
  final TextEditingController text;

  @override
  Widget build(BuildContext context) => LeaveGuard(
    dirty: () => text.text.isNotEmpty,
    ask: () async =>
        await showAppDialog<bool>(
          context,
          builder: (context) => DialogPane(
            title: '放弃修改？',
            actions: [
              AppButton('取消', onPress: () => Navigator.pop(context, false)),
              AppButton('放弃', onPress: () => Navigator.pop(context, true)),
            ],
            child: const SizedBox(),
          ),
        ) ??
        false,
    child: PageScaffold(
      title: '编辑',
      onBack: () => Navigator.maybePop(context),
      children: [AppTextField(label: '内容', controller: text)],
    ),
  );
}

void main() {
  group('a page below another one', () {
    // The crash of rendering/object.dart: a page that nobody sees was laid
    // out, the next change of its semantics found no geometry.
    testWidgets('may change its height without a crash', (tester) async {
      final controller = await _mount(tester);
      await _open(
        tester,
        controller,
        (context) => PageScaffold(
          title: 'A',
          children: [
            SettingGroup(
              title: '组',
              children: [
                for (var i = 0; i < controller.lines; i++)
                  SettingTile(
                    label: '行 $i',
                    description: i > 0
                        ? null
                        : [
                                for (var n = 0; n < controller.lines; n++)
                                  '第 $n 个工具按钮的名称',
                              ].join('、') *
                              2,
                    control: AppSwitch(
                      label: '行 $i',
                      value: true,
                      onChanged: (_) {},
                    ),
                  ),
              ],
            ),
            SettingGroup(
              title: '下面',
              children: [
                for (var i = 0; i < 20; i++)
                  SettingTile(
                    label: '后 $i',
                    control: AppSwitch(
                      label: '后 $i',
                      value: true,
                      onChanged: (_) {},
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
      await _open(tester, controller, _upper);
      expect(find.text('上层'), findsOneWidget);

      controller.grow();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('行 3'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('is neither built nor laid out, and shows the last state '
        'when it comes back', (tester) async {
      final controller = await _mount(tester);
      var builds = 0, layouts = 0, own = 0;
      late StateSetter change;
      await _open(tester, controller, (context) {
        builds++;
        MediaQuery.sizeOf(context);
        return PageScaffold(
          title: 'A',
          children: [
            Text('行数 ${controller.lines}'),
            StatefulBuilder(
              builder: (context, setState) {
                change = setState;
                return Text('自己 $own');
              },
            ),
            _Probe(controller.lines * 10, () => layouts++),
          ],
        );
      });
      await _open(tester, controller, _upper);
      builds = layouts = 0;
      controller.grow();
      change(() => own = 7);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(720, 1000);
      await tester.pumpAndSettle();
      controller.grow();
      await tester.pumpAndSettle();
      expect((builds, layouts), (0, 0));
      expect(find.text('自己 0', skipOffstage: false), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('行数 7'), findsOneWidget);
      expect(find.text('自己 7'), findsOneWidget);
      expect(builds, greaterThan(0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('goes away with the ones above it', (tester) async {
      final controller = await _mount(tester);
      await _open(tester, controller, _upper);
      await _open(tester, controller, _upper);
      await _open(tester, controller, _upper);
      controller.grow();
      await tester.pumpAndSettle();
      closeSubPages(controller);
      await tester.pumpAndSettle();
      expect(find.text('上层', skipOffstage: false), findsNothing);
      expect(find.byKey(const PageStorageKey('ime')), findsOneWidget);

      // The whole App, too.
      await _open(tester, controller, _upper);
      await _open(tester, controller, _upper);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('keeps the keyboard focus, and an open menu does no harm', (
      tester,
    ) async {
      final controller = await _mount(
        tester,
        platform: BridgePlatform.macOs,
        size: const Size(1000, 800),
      );
      await _open(
        tester,
        controller,
        (context) => PageScaffold(
          title: 'A',
          children: [
            AppButton(
              '打开',
              onPress: () => openSubPage(context, controller, _upper),
            ),
            AppMenuButton(
              label: '更多',
              groups: [
                [MenuEntry('一项', onPress: () {})],
              ],
            ),
          ],
        ),
      );
      final button = find.widgetWithText(AppButton, '打开');
      FocusNode focus() => Focus.of(tester.element(find.text('打开')));
      focus().requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(button, findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(button, findsOneWidget);
      expect(focus().hasPrimaryFocus, isTrue);

      await tester.tap(find.bySemanticsLabel('更多'));
      await tester.pumpAndSettle();
      expect(find.text('一项'), findsOneWidget);
      await _open(tester, controller, _upper);
      controller.grow();
      await tester.pumpAndSettle();
      showToast(tester.element(find.text('上层')), '完成');
      await tester.pumpAndSettle();
      expect(find.text('完成'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(button, findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });

  testWidgets('Tab goes through the sidebar, then the page, and never below '
      'it', (tester) async {
    final controller = await _mount(
      tester,
      platform: BridgePlatform.macOs,
      size: const Size(1000, 800),
    );
    Future<List<String>> tab(
      int times, [
      LogicalKeyboardKey key = LogicalKeyboardKey.tab,
    ]) async {
      final seen = <String>[];
      for (var i = 0; i < times; i++) {
        await tester.sendKeyEvent(key);
        await tester.pump();
        final context = primaryFocus!.context!;
        final at = context.findRenderObject()! as RenderBox;
        final route = ModalRoute.of(context)!;
        seen.add(
          !route.isCurrent
              ? 'below'
              : at.localToGlobal(at.size.center(Offset.zero)).dx < 200
              ? 'sidebar'
              : 'page',
        );
      }
      return seen;
    }

    /// Where the focus went, without repetitions.
    List<String> places(List<String> seen) => [
      for (final (i, place) in seen.indexed)
        if (i == 0 || seen[i - 1] != place) place,
    ];

    expect(places(await tab(10)), ['sidebar', 'page']);
    await _open(
      tester,
      controller,
      (context) => PageScaffold(
        title: 'A',
        onBack: () => Navigator.maybePop(context),
        children: [
          for (var i = 0; i < 9; i++) AppButton('按钮 $i', onPress: () {}),
        ],
      ),
    );
    final seen = await tab(40);
    expect(seen, isNot(contains('below')));
    expect(seen, containsAll(['sidebar', 'page']));
    // One side after the other, not line by line. A round has 18 stops.
    expect(places(seen).length, inInclusiveRange(3, 6));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    expect(await tab(40), isNot(contains('below')));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    for (final arrow in [
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowRight,
    ]) {
      expect(await tab(12, arrow), isNot(contains('below')));
    }
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final (platform, size) in [
    (BridgePlatform.android, const Size(390, 800)),
    (BridgePlatform.macOs, const Size(1000, 800)),
  ]) {
    testWidgets('a failed start shows on every page of ${platform.name}', (
      tester,
    ) async {
      final controller = await _mount(tester, platform: platform, size: size);
      const message = 'bridge unavailable';
      final error = find.text(message).hitTestable();

      controller.selectPage(AppPage.library);
      await tester.pumpAndSettle();
      controller.fail(message);
      await tester.pumpAndSettle();
      expect(error, findsOneWidget);
      await tester.tap(find.text('重试启动').hitTestable());
      await tester.pumpAndSettle();
      expect(controller.retries, 1);
      expect(error, findsNothing);
      expect(find.byKey(const PageStorageKey('library')), findsOneWidget);

      // What was typed above the main pages is still there.
      final text = TextEditingController();
      addTearDown(text.dispose);
      await _open(tester, controller, (_) => _Editor(text));
      await tester.enterText(find.byType(EditableText), '新内容');
      final field = tester.state(find.byType(EditableText));
      controller.fail(message * 80);
      await tester.pumpAndSettle();
      controller.fail(message);
      await tester.pumpAndSettle();
      expect(error, findsOneWidget);
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('新内容').hitTestable(), findsOneWidget);
      expect(tester.state(find.byType(EditableText)), same(field));
      await tester.tap(find.text('重试启动').hitTestable());
      await tester.pumpAndSettle();
      expect(error, findsNothing);
      expect(tester.state(find.byType(EditableText)), same(field));
      expect(controller.retries, 2);

      // 输入 says it itself.
      text.clear();
      await tester.binding.handlePopRoute();
      controller.selectPage(AppPage.input);
      controller.fail(message);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  group('unsaved work', () {
    Future<void> answer(WidgetTester tester, String label) async {
      expect(find.text('放弃修改？'), findsOneWidget);
      await tester.tap(find.widgetWithText(AppButton, label));
      await tester.pumpAndSettle();
    }

    late TextEditingController text;
    setUp(() => text = TextEditingController());
    tearDown(() => text.dispose());

    Future<_Controller> edit(
      WidgetTester tester, {
      BridgePlatform platform = BridgePlatform.macOs,
      Size size = const Size(1000, 800),
      bool change = true,
    }) async {
      final controller = await _mount(tester, platform: platform, size: size);
      await _open(tester, controller, (_) => _Editor(text));
      if (change) {
        await tester.enterText(find.byType(EditableText), '新内容');
        await tester.pumpAndSettle();
      }
      return controller;
    }

    void expectKept(AppController controller, [AppPage page = AppPage.input]) {
      expect(find.text('放弃修改？'), findsNothing);
      expect(find.text('新内容'), findsOneWidget);
      expect(controller.activePage, page);
    }

    void expectLeft(AppController controller, AppPage page) {
      expect(find.byType(LeaveGuard, skipOffstage: false), findsNothing);
      expect(controller.activePage, page);
    }

    testWidgets('asks before the sidebar leaves it', (tester) async {
      final controller = await edit(tester);
      final skin = find.byKey(const ValueKey('nav-skin')).hitTestable();
      await tester.tap(skin);
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expectKept(controller);
      // Also for the page below, and for code.
      await tester.tap(find.byKey(const ValueKey('nav-ime')).hitTestable());
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expectKept(controller);
      final left = goToPage(controller, AppPage.library);
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expect(await left, isFalse);
      expectKept(controller);

      await tester.tap(skin);
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      expectLeft(controller, AppPage.skin);
      expect(tester.takeException(), isNull);
    });

    testWidgets('asks before the ways back leave it', (tester) async {
      final controller = await edit(
        tester,
        platform: BridgePlatform.android,
        size: const Size(390, 800),
      );
      final ways = {
        'system': () => tester.binding.handlePopRoute(),
        'button': () => tester.tap(find.bySemanticsLabel('返回')),
        'escape': () async {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          // Escape alone leaves no page. A page that listens to it does this.
          expectKept(controller);
          await Navigator.maybePop(tester.element(find.text('新内容')));
        },
      };
      for (final MapEntry(key: name, value: leave) in ways.entries) {
        await leave();
        await tester.pumpAndSettle();
        expect(find.text('放弃修改？'), findsOneWidget, reason: name);
        await answer(tester, '取消');
        expectKept(controller);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      expectLeft(controller, AppPage.input);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('asks before the window closes', (tester) async {
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        (call) async {
          if (call.method == 'closeWindow') calls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowActionChannel,
          null,
        ),
      );
      final controller = await edit(tester);
      closeCurrentWindow().ignore();
      await tester.pumpAndSettle();
      // Asked again, there is still one question.
      closeCurrentWindow().ignore();
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expectKept(controller);
      expect(calls, isEmpty);

      // The button of the window on Windows and Linux, and ⌘Q.
      var exit = tester.binding.handleRequestAppExit();
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expect(await exit, AppExitResponse.cancel);
      expectKept(controller);
      exit = tester.binding.handleRequestAppExit();
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      expect(await exit, AppExitResponse.exit);
      expect(find.byType(LeaveGuard), findsNothing);

      // Nothing unsaved: nothing is asked, and nothing closes on the way.
      await _open(tester, controller, _upper);
      expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
      await closeCurrentWindow();
      await tester.pumpAndSettle();
      expect(calls, ['closeWindow']);
      expect(find.text('上层'), findsOneWidget);
    });

    testWidgets('is asked about while another page covers it, and one no '
        'keeps all pages', (tester) async {
      final controller = await edit(tester, change: false);
      final upper = TextEditingController(text: '上面');
      addTearDown(upper.dispose);
      await _open(tester, controller, (_) => _Editor(upper));
      // The page below is not built any more, but its work counts.
      text.text = '新内容';
      await tester.pumpAndSettle();
      final left = goToPage(controller, AppPage.skin);
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      await answer(tester, '取消');
      expect(await left, isFalse);
      expect(controller.activePage, AppPage.input);
      expect(find.text('上面'), findsOneWidget);
      expect(find.byType(LeaveGuard, skipOffstage: false), findsNWidgets(2));

      goToPage(controller, AppPage.skin).ignore();
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      await answer(tester, '放弃');
      expectLeft(controller, AppPage.skin);
    });

    testWidgets('stays when the App itself changes the main page', (
      tester,
    ) async {
      final controller = await edit(tester);
      controller.selectPage(AppPage.library);
      await tester.pumpAndSettle();
      await answer(tester, '取消');
      expectKept(controller, AppPage.library);
      await tester.tap(find.byKey(const ValueKey('nav-library')).hitTestable());
      await tester.pumpAndSettle();
      await answer(tester, '放弃');
      expectLeft(controller, AppPage.library);
    });

    testWidgets('without it everything leaves at once', (tester) async {
      final controller = await edit(tester, change: false);
      var left = false;
      goToPage(controller, AppPage.skin).then((value) => left = value).ignore();
      // Not a moment later: callers open the next page right after it.
      expect(left, isTrue);
      expect(controller.activePage, AppPage.skin);
      await tester.pumpAndSettle();
      expectLeft(controller, AppPage.skin);
    });

    testWidgets('asks before a dialog with it closes', (tester) async {
      for (final size in const [Size(390, 844), Size(1000, 800)]) {
        await _mount(tester, size: size);
        text.text = '新内容';
        showAppDialog<void>(
          tester.element(find.byType(AppShell)),
          builder: (context) => LeaveGuard(
            dirty: () => text.text.isNotEmpty,
            ask: () => confirm(context, title: '放弃修改？', ok: '放弃'),
            child: DialogPane(
              title: '表单',
              actions: [
                AppButton('关闭', onPress: () => Navigator.maybePop(context)),
              ],
              child: const SizedBox(height: 200),
            ),
          ),
        ).ignore();
        await tester.pumpAndSettle();
        final pane = find.text('表单');
        final place = tester.getRect(pane);
        final ways = {
          'button': () => tester.tap(find.text('关闭')),
          'beside': () => tester.tapAt(const Offset(20, 20)),
          'back': () => tester.binding.handlePopRoute(),
          if (size.width < 600)
            'drag': () => tester.fling(pane, const Offset(0, 420), 2000),
        };
        for (final MapEntry(key: name, value: leave) in ways.entries) {
          await leave();
          await tester.pumpAndSettle();
          expect(find.text('放弃修改？'), findsOneWidget, reason: '$name $size');
          await answer(tester, '取消');
          expect(tester.getRect(pane), place, reason: '$name $size');
        }
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        await answer(tester, '放弃');
        expect(pane, findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('stays when the question fails', (tester) async {
      final controller = await _mount(tester);
      await _open(
        tester,
        controller,
        (_) => LeaveGuard(
          dirty: () => true,
          ask: () async => throw StateError('not saved'),
          child: const PageScaffold(title: '编辑', children: []),
        ),
      );
      expect(
        await tester.binding.handleRequestAppExit(),
        AppExitResponse.cancel,
      );
      expect(tester.takeException(), isStateError);
      expect(await goToPage(controller, AppPage.skin), isFalse);
      expect(tester.takeException(), isStateError);
      expect(controller.activePage, AppPage.input);
    });
  });
}
