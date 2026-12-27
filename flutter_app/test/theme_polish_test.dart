import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_library.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _CategoryApi implements RustLibApi {
  _CategoryApi(this.themes);
  final List<ThemeSummaryDto> themes;

  @override
  Future<List<ThemeSummaryDto>> crateApiCoreGetThemeLibrary() async => themes;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected bridge call: ${invocation.memberName}');
}

void main() {
  testWidgets('ThemeLibrarySection groups themes into 纯色 / 图片 / DIY', (
    tester,
  ) async {
    const preview = ThemePreviewColorsDto(
      background: '#F4F5F7FF',
      foreground: '#181A1FFF',
      accent: '#3B73D9FF',
    );
    final api = _CategoryApi(const [
      ThemeSummaryDto(
        id: 'keytao.default',
        name: '默认',
        builtIn: true,
        category: 'solid',
        current: false,
        light: preview,
        dark: preview,
      ),
      ThemeSummaryDto(
        id: 'keytao.sample-image',
        name: '示例图片',
        builtIn: true,
        category: 'image',
        current: false,
        light: preview,
        dark: preview,
      ),
      ThemeSummaryDto(
        id: 'keytao.nebula',
        name: '星云',
        builtIn: true,
        category: 'diy',
        current: true,
        light: preview,
        dark: preview,
      ),
    ]);
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    final controller = ViewController(BridgePlatform.macOs);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(child: ThemeLibrarySection(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    Finder action(String label) => find.byWidgetPredicate(
      (widget) => widget is Icon && widget.semanticLabel == label,
    );

    // The active built-in opens the DIY tab automatically.
    expect(find.byKey(const ValueKey('theme-category-bar')), findsOneWidget);
    expect(action('星云 主题操作'), findsOneWidget);
    expect(action('重命名'), findsNothing);
    expect(find.text('默认'), findsNothing);
    expect(find.text('示例图片'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('theme-category-solid')));
    await tester.pumpAndSettle();
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('示例图片'), findsNothing);
    expect(action('星云 主题操作'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('theme-category-image')));
    await tester.pumpAndSettle();
    expect(find.text('示例图片'), findsOneWidget);
    expect(find.text('默认'), findsNothing);
    expect(action('星云 主题操作'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('theme-category-diy')));
    await tester.pumpAndSettle();
    await tester.tap(action('星云 主题操作'));
    await tester.pumpAndSettle();
    expect(find.text('移出主题库'), findsOneWidget);
    expect(find.text('删除'), findsNothing);
    expect(find.text('重命名'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('Mobile header uses a short Star button while desktop keeps GitHub Star', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mobController = ViewController(BridgePlatform.ios);
    addTearDown(mobController.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: AppShell(controller: mobController),
      ),
    );
    await tester.pumpAndSettle();
    final mobStar = find.bySemanticsLabel('在 GitHub 为 KeyTao App 点 Star');
    expect(mobStar, findsOneWidget);
    expect(find.text('Star'), findsOneWidget);
    expect(find.text('GitHub Star'), findsNothing);
    // Large enough for a finger, and inside the 56 of the header.
    expect(tester.getSize(mobStar).height, inInclusiveRange(44, 56));

    tester.view.physicalSize = const Size(1000, 800);
    final pcController = ViewController(BridgePlatform.macOs);
    addTearDown(pcController.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: AppShell(controller: pcController),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('GitHub Star'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
