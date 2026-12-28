import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/skin/theme_library.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart' show byLabel;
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
  testWidgets(
    'ThemeLibrarySection groups themes into KeyTao 与系统 / 内置 / 图片 / 我的',
    (tester) async {
      const preview = ThemePreviewColorsDto(
        background: '#F4F5F7FF',
        foreground: '#181A1FFF',
        accent: '#3B73D9FF',
      );
      final api = _CategoryApi([
        const ThemeSummaryDto(
          id: 'keytao.standard',
          name: 'KeyTao 默认',
          builtIn: true,
          category: 'solid',
          current: false,
          light: preview,
          dark: preview,
        ),
        for (final (id, name) in [
          ('keytao.material-you', 'Material You'),
          ('keytao.system', '系统默认'),
          ('keytao.windows', 'Windows'),
          ('keytao.default', '默认（旧版）'),
          ('keytao.windows11', 'Windows 11'),
        ])
          ThemeSummaryDto(
            id: id,
            name: name,
            builtIn: true,
            category: 'solid',
            current: false,
            light: preview,
            dark: preview,
          ),
        const ThemeSummaryDto(
          id: 'keytao.sample-image',
          name: '示例图片',
          builtIn: true,
          category: 'image',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'my.nebula',
          name: '星云',
          builtIn: false,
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
          home: FScaffold(
            child: SingleChildScrollView(
              child: ThemeLibrarySection(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> tap(Finder finder) async {
        await tester.tap(finder.hitTestable());
        await tester.pumpAndSettle();
      }

      // The group of the current theme is open.
      expect(byLabel('星云 主题操作'), findsOneWidget);
      expect(find.text('KeyTao 默认'), findsNothing);
      expect(find.text('示例图片'), findsNothing);

      await tap(find.text('KeyTao 与系统 4'));
      for (final name in ['KeyTao 默认', 'Material You', '系统默认', 'Windows']) {
        expect(find.text(name), findsOneWidget);
      }
      expect(find.text('Windows 11'), findsNothing);
      await tap(find.text('内置 2'));
      expect(find.text('默认（旧版）'), findsOneWidget);
      expect(find.text('Windows 11'), findsOneWidget);
      expect(find.text('KeyTao 默认'), findsNothing);
      await tap(find.text('KeyTao 与系统 4'));
      expect(find.text('KeyTao 默认'), findsOneWidget);
      expect(find.text('示例图片'), findsNothing);
      expect(byLabel('星云 主题操作'), findsNothing);
      await tap(byLabel('KeyTao 默认 主题操作'));
      expect(find.text('移出主题库'), findsOneWidget);
      expect(find.text('删除'), findsNothing);
      expect(find.text('重命名'), findsNothing);
      await tester.tapAt(const Offset(5, 595));
      await tester.pumpAndSettle();

      await tap(find.text('图片 1'));
      expect(find.text('示例图片'), findsOneWidget);
      expect(find.text('KeyTao 默认'), findsNothing);
      expect(byLabel('星云 主题操作'), findsNothing);

      await tap(find.text('我的 1'));
      await tap(byLabel('星云 主题操作'));
      expect(find.text('移出主题库'), findsNothing);
      expect(find.text('删除'), findsOneWidget);
      expect(find.text('重命名'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mobile header uses a short Star button while desktop keeps GitHub Star',
    (tester) async {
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
    },
  );
}
