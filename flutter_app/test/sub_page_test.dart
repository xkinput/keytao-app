import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _Controller extends ViewController {
  _Controller(super.platform);
  int lines = 1;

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
}
