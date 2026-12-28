import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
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

class _FakeAndroidHost extends AndroidHost {
  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => {
    'granted': true,
    'writable': true,
  };
}

class _HideController extends AppController {
  _HideController(BridgePlatform platform)
    : super(
        info: BridgeInfo(
          platform: platform,
          appVersion: '1.2.1-alpha.42',
          userRoot: '/tmp/keytao-test',
        ),
        android: _FakeAndroidHost(),
      );
  final hidden = <String>{};

  @override
  bool get storageReady => true;

  @override
  Set<String> hiddenThemePresets() => {...hidden};

  @override
  Future<void> setThemePresetHidden(String id, {required bool hidden}) async {
    if (hidden) {
      this.hidden.add(id);
    } else {
      this.hidden.remove(id);
    }
  }
}

class _HideFallbackApi extends _CategoryApi {
  _HideFallbackApi(super.themes, this.applied);
  final List<String> applied;

  @override
  Future<void> crateApiCoreApplyTheme({required String id}) async {
    applied.add(id);
  }

  @override
  Future<ImeUiSettingsDto> crateApiCoreGetImeUiSettings() async =>
      const ImeUiSettingsDto(
        colorScheme: UiColorSchemeDto.auto,
        effectiveColorScheme: EffectiveColorSchemeDto.light,
        orientation: PanelOrientationDto.horizontal,
        embeddedComposition: false,
        hideCandidatePanel: false,
        showTrayModeIndicator: true,
        effectiveEmbeddedComposition: false,
        accentColor: '#3B73D9',
        accentColorOverride: null,
        fontSize: 16,
        cornerRadius: 12,
        backgroundColor: '#FFFFFF',
        themeExists: true,
        themePath: null,
        message: '',
      );

  @override
  Future<ThemeAdjustmentsDto> crateApiCoreGetThemeAdjustments() async =>
      const ThemeAdjustmentsDto();
}

void main() {
  testWidgets(
    'ThemeLibrarySection shows 纯色 and 定制 on one page without group tabs',
    (tester) async {
      const preview = ThemePreviewColorsDto(
        background: '#F4F5F7FF',
        foreground: '#181A1FFF',
        accent: '#3B73D9FF',
      );
      final api = _CategoryApi([
        const ThemeSummaryDto(
          id: 'keytao.blank',
          name: '留白',
          builtIn: true,
          category: 'solid',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'keytao.peach',
          name: '蜜桃',
          builtIn: true,
          category: 'solid',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'keytao.phosphor',
          name: '荧屏',
          builtIn: true,
          category: 'solid',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'keytao.flow',
          name: '流光',
          builtIn: true,
          category: 'custom',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'keytao.ridge',
          name: '远山',
          builtIn: true,
          category: 'custom',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'my.nebula',
          name: '星云',
          builtIn: false,
          category: 'custom',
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
        await tester.ensureVisible(finder.last);
        await tester.pumpAndSettle();
        await tester.tap(finder.hitTestable().last);
        await tester.pumpAndSettle();
      }

      // No group tabs; both headings and all themes appear on one page.
      expect(find.byKey(const ValueKey('theme-groups')), findsNothing);
      expect(find.text('纯色'), findsOneWidget);
      expect(find.text('定制'), findsOneWidget);
      for (final name in ['留白', '蜜桃', '荧屏', '流光', '远山']) {
        expect(find.text(name), findsOneWidget);
      }
      expect(byLabel('星云 主题操作'), findsOneWidget);

      // 纯色 heading is above 定制, and own themes stand under 定制 after built-ins.
      expect(
        tester.getTopLeft(find.text('纯色')).dy,
        lessThan(tester.getTopLeft(find.text('定制')).dy),
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('theme-keytao.flow'))).dy,
        lessThanOrEqualTo(
          tester.getTopLeft(find.byKey(const ValueKey('theme-my.nebula'))).dy,
        ),
      );

      await tap(byLabel('留白 主题操作'));
      expect(find.text('移出主题库'), findsOneWidget);
      expect(find.text('删除'), findsNothing);
      expect(find.text('重命名'), findsNothing);
      await tester.tapAt(const Offset(5, 595));
      await tester.pumpAndSettle();

      await tap(byLabel('星云 主题操作'));
      expect(find.text('移出主题库'), findsNothing);
      expect(find.text('删除'), findsOneWidget);
      expect(find.text('重命名'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('hiding the active built-in theme falls back to the platform default', (
    tester,
  ) async {
    const preview = ThemePreviewColorsDto(
      background: '#FFFFFF',
      foreground: '#111111',
      accent: '#3B73D9',
    );
    for (final (platform, hasPalette, expectedFallback, expectedName) in const [
      (BridgePlatform.macOs, false, 'keytao.macos', 'macOS'),
      (BridgePlatform.windows, false, 'keytao.windows', 'Windows 11'),
      (BridgePlatform.linux, false, 'keytao.gnome', 'GNOME'),
      (BridgePlatform.ios, false, 'keytao.liquid-glass', '液态玻璃'),
      (BridgePlatform.android, true, 'keytao.material-you', 'Material You'),
      (BridgePlatform.android, false, 'keytao.flow', '流光'),
    ]) {
      final applied = <String>[];
      final api = _HideFallbackApi([
        const ThemeSummaryDto(
          id: 'keytao.blank',
          name: '留白',
          builtIn: true,
          category: 'solid',
          current: false,
          light: preview,
          dark: preview,
        ),
        const ThemeSummaryDto(
          id: 'keytao.peach',
          name: '蜜桃',
          builtIn: true,
          category: 'solid',
          current: true,
          light: preview,
          dark: preview,
        ),
        ThemeSummaryDto(
          id: expectedFallback,
          name: expectedName,
          builtIn: true,
          category: 'custom',
          current: false,
          light: preview,
          dark: preview,
        ),
        if (platform == BridgePlatform.android && hasPalette)
          const ThemeSummaryDto(
            id: 'keytao.flow',
            name: '流光',
            builtIn: true,
            category: 'custom',
            current: false,
            light: preview,
            dark: preview,
          ),
      ], applied);
      RustLib.initMock(api: api);
      final controller = _HideController(platform);
      controller.uiSettings = await api.crateApiCoreGetImeUiSettings();
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: platform,
          home: FScaffold(
            child: SingleChildScrollView(
              child: ThemeLibrarySection(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final menu = byLabel('蜜桃 主题操作').last;
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('移出主题库').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('将切换到$expectedName主题'), findsOneWidget);
      await tester.tap(find.widgetWithText(AppButton, '移出主题库'));
      await tester.pumpAndSettle();
      expect(controller.hidden, {'keytao.peach'});
      expect(applied, [expectedFallback], reason: '$platform palette=$hasPalette');

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      RustLib.dispose();
    }
  });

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
