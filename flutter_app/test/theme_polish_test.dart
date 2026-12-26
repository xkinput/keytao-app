import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_library.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance() + 0.05;
  final y = b.computeLuminance() + 0.05;
  return x >= y ? x / y : y / x;
}

Map<String, dynamic> _rgba(int r, int g, int b, [int a = 255]) => {
  'red': r,
  'green': g,
  'blue': b,
  'alpha': a,
};

Map<String, dynamic> _skin({
  required bool dark,
  Map<String, dynamic>? uiBg,
  required Map<String, dynamic> accent,
  required Map<String, dynamic> panelBg,
  required Map<String, dynamic> candidateFg,
  required Map<String, dynamic> commentFg,
  required Map<String, dynamic> selectedBg,
  required Map<String, dynamic> kbBg,
  required Map<String, dynamic> keyBg,
  required Map<String, dynamic> keyFg,
  required Map<String, dynamic> toolbarFg,
}) => {
  'ui': {
    'effectiveColorScheme': dark ? 'dark' : 'light',
    'accentColor': accent,
    'backgroundColor': ?uiBg,
  },
  'panel': {'background': panelBg, 'borderColor': _rgba(180, 184, 194)},
  'candidate': {
    'background': _rgba(0, 0, 0, 0),
    'foreground': candidateFg,
    'labelColor': commentFg,
    'commentColor': commentFg,
    'selectedBackground': selectedBg,
    'selectedLabelColor': accent,
  },
  'mobile': {
    'keyboard': {
      'background': kbBg,
      'key': {
        'background': keyBg,
        'foreground': keyFg,
        'hintForeground': commentFg,
        'borderColor': _rgba(180, 184, 194),
      },
      'toolbar': {'foreground': toolbarFg},
    },
  },
};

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
  test('AppPalette.fromSkin preserves light cards, dark elevation, and hierarchy', () {
    // 1. Black-keycap light skin: black keycaps on light alabaster canvas must never turn App cards dark.
    final blackKeycapLight = _skin(
      dark: false,
      uiBg: _rgba(0xE4, 0xE5, 0xEC),
      accent: _rgba(0x6F, 0x1F, 0x28),
      panelBg: _rgba(0xE8, 0xE9, 0xEF),
      candidateFg: _rgba(0x20, 0x22, 0x28),
      commentFg: _rgba(0x4E, 0x50, 0x5A),
      selectedBg: _rgba(0x63, 0x1C, 0x25),
      kbBg: _rgba(0xE0, 0xE1, 0xE8),
      keyBg: _rgba(0x23, 0x25, 0x2A),
      keyFg: _rgba(0xD3, 0xD4, 0xDA),
      toolbarFg: _rgba(0x22, 0x24, 0x2A),
    );
    for (final mobile in [true, false]) {
      final res = AppPalette.fromSkin(
        blackKeycapLight,
        Brightness.light,
        mobile: mobile,
      );
      final p = res.palette;
      expect(p.ground.computeLuminance(), greaterThan(0.6));
      expect(
        p.surface.computeLuminance(),
        greaterThan(p.ground.computeLuminance() + 0.04),
      );
      expect(_contrast(p.ink, p.surface), greaterThanOrEqualTo(7.0));
      expect(_contrast(p.ink, p.controlSurface), greaterThanOrEqualTo(7.0));
      expect(_contrast(p.muted, p.surface), greaterThanOrEqualTo(4.5));
      expect(p.ink, isNot(p.muted));
      expect(p.ink, isNot(p.unselected));
    }

    // 2. Liquid Glass light PC: dark floating desktop glass panel must never turn Light App dark.
    final liquidGlassLight = _skin(
      dark: false,
      uiBg: _rgba(0xEC, 0xF1, 0xF9),
      accent: _rgba(0x32, 0x64, 0xD0),
      panelBg: _rgba(0x2B, 0x36, 0x4B, 205),
      candidateFg: _rgba(0xFF, 0xFF, 0xFF),
      commentFg: _rgba(0xEA, 0xF2, 0xFF),
      selectedBg: _rgba(0x23, 0x4C, 0x8B, 204),
      kbBg: _rgba(0xDB, 0xE6, 0xF8, 140),
      keyBg: _rgba(0xF7, 0xFB, 0xFF, 120),
      keyFg: _rgba(0x17, 0x26, 0x3F),
      toolbarFg: _rgba(0x18, 0x26, 0x3D),
    );
    final pcLight = AppPalette.fromSkin(
      liquidGlassLight,
      Brightness.light,
      mobile: false,
    );
    expect(pcLight.palette.ground.computeLuminance(), greaterThan(0.75));
    expect(_contrast(pcLight.accent, pcLight.palette.surface), greaterThan(4.5));
    expect(
      _contrast(pcLight.palette.ink, pcLight.palette.surface),
      greaterThanOrEqualTo(7.0),
    );
    expect(pcLight.palette.ink, isNot(pcLight.palette.muted));

    // 3. Dark mode must always elevate cards visibly above ground.
    final blackKeycapDark = _skin(
      dark: true,
      uiBg: _rgba(0x26, 0x28, 0x2E),
      accent: _rgba(0xE6, 0xB1, 0xA5),
      panelBg: _rgba(0x26, 0x28, 0x2E),
      candidateFg: _rgba(0xEC, 0xEE, 0xF2),
      commentFg: _rgba(0xC8, 0xCB, 0xD4),
      selectedBg: _rgba(0x67, 0x24, 0x2E),
      kbBg: _rgba(0x36, 0x38, 0x40),
      keyBg: _rgba(0x23, 0x25, 0x2A),
      keyFg: _rgba(0xD3, 0xD4, 0xDA),
      toolbarFg: _rgba(0xE4, 0xE6, 0xEC),
    );
    final mobDark = AppPalette.fromSkin(
      blackKeycapDark,
      Brightness.dark,
      mobile: true,
    );
    expect(
      mobDark.palette.surface.computeLuminance(),
      greaterThan(mobDark.palette.ground.computeLuminance() + 0.008),
    );
    expect(_contrast(mobDark.palette.ink, mobDark.palette.surface), greaterThan(7.0));
  });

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

  testWidgets('Mobile header uses compact Star pill while desktop keeps GitHub Star', (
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
    expect(tester.getSize(mobStar).height, lessThanOrEqualTo(36));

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
