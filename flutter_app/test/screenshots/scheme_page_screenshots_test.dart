import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/app/controller.dart' show formatLogBytes;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart'
    show AddonStatusDto, WanxiangGrammarStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/system_font_picker.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import '../view_fixture.dart';

final _directory =
    Platform.environment['SCREENSHOTS_DIR'] ?? '../target/scheme-shots';
late Uint8List _cjkFontBytes;
const _cjkFamily = 'SchemeScreenshotCjk';
const _captureKey = ValueKey('scheme-page-screenshot');

class _SchemeScreenshotController extends ViewController {
  _SchemeScreenshotController(super.platform) {
    activePage = AppPage.input;
    appUpdate = null;
    activeSchemaLogoPath = File('assets/logo.png').absolute.path;
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: local!.version,
        active: true,
        hasPackageZip: true,
        logoPath: activeSchemaLogoPath,
      ),
      const InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '2026.09.26',
        active: false,
        hasPackageZip: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-custom',
        source: 'local',
        displayName: '小鹤双拼',
        active: false,
        hasPackageZip: true,
      ),
    ];
    schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: 'xmjd',
        installedVersion: '2026.09.26',
        latestVersion: '2026.09.28',
        hasUpdate: true,
      ),
    ];
    dismissedSchemeUpdates = {'xmjd': '2026.09.28'};
    schemaSwitches = [
      for (final (name, off, on) in [
        ('ascii_mode', '中文', '西文'),
        ('full_shape', '半角', '全角'),
        ('traditional', '简体', '繁體'),
      ])
        SchemaSwitchDto(
          schemaId: 'keytao',
          name: name,
          states: [off, on],
          options: const [],
          value: 0,
        ),
    ];
    wanxiang = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.09.26',
      variant: 'base',
      englishAvailable: false,
    );
    wanxiangGrammar = WanxiangGrammarStatusDto(
      available: true,
      installed: false,
      version: '',
      size: BigInt.from(390786092),
      enabledPackages: const [],
    );
    final rimeIceStatus = rimeAddons['rime_ice']!.status;
    for (final slot in rimeAddons.values) {
      slot.status = rimeIceStatus;
    }
  }

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    final theme = super.resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    );
    if (Platform.environment['SCREENSHOTS'] != '1') return theme;
    (theme['font'] as Map<String, dynamic>)
      ..['family'] = _cjkFamily
      ..['effectiveFamily'] = _cjkFamily;
    return theme;
  }

  @override
  Future<Uint8List> loadSystemFontBytes({required String family}) async =>
      _cjkFontBytes;
}

Future<void> _loadFonts() async {
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest) {
    final loader = FontLoader(entry['family'] as String);
    for (final font in entry['fonts'] as List) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
  for (final path in [
    '/System/Library/Fonts/PingFang.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Songti.ttc',
  ]) {
    final file = File(path);
    if (!file.existsSync()) continue;
    try {
      _cjkFontBytes = await file.readAsBytes();
      await (FontLoader(
        _cjkFamily,
      )..addFont(Future.value(ByteData.sublistView(_cjkFontBytes)))).load();
      return;
    } on Object catch (_) {
      // Try the next system font when this collection cannot be loaded.
    }
  }
  throw StateError('No macOS CJK font could be loaded for screenshots.');
}

Future<void> _capture(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_captureKey),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    try {
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      expect(png.lengthInBytes, greaterThan(10000));
      await Directory(_directory).create(recursive: true);
      await File('$_directory/$name.png').writeAsBytes(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

FTypeface _withScreenshotFont(FTypeface typeface) => typeface.copyWith(
  xs3: typeface.xs3.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xs2: typeface.xs2.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xs: typeface.xs.copyWith(fontFamilyFallback: const [_cjkFamily]),
  sm: typeface.sm.copyWith(fontFamilyFallback: const [_cjkFamily]),
  md: typeface.md.copyWith(fontFamilyFallback: const [_cjkFamily]),
  lg: typeface.lg.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl: typeface.xl.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl2: typeface.xl2.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl3: typeface.xl3.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl4: typeface.xl4.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl5: typeface.xl5.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl6: typeface.xl6.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl7: typeface.xl7.copyWith(fontFamilyFallback: const [_cjkFamily]),
  xl8: typeface.xl8.copyWith(fontFamilyFallback: const [_cjkFamily]),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final screenshots = Platform.environment['SCREENSHOTS'] == '1';
  setUpAll(() async {
    if (screenshots) await _loadFonts();
  });

  for (final device in [
    (
      name: 'desktop-light-1440x900',
      size: const Size(1440, 900),
      platform: BridgePlatform.macOs,
      brightness: Brightness.light,
    ),
    (
      name: 'desktop-dark-1440x900',
      size: const Size(1440, 900),
      platform: BridgePlatform.macOs,
      brightness: Brightness.dark,
    ),
    (
      name: 'phone-light-390x844',
      size: const Size(390, 844),
      platform: BridgePlatform.android,
      brightness: Brightness.light,
    ),
  ]) {
    testWidgets('scheme page fits ${device.name}', (tester) async {
      final controller = _SchemeScreenshotController(device.platform);
      addTearDown(controller.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = device.size;
      tester.platformDispatcher.platformBrightnessTestValue = device.brightness;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await tester.pumpWidget(const SizedBox(key: _captureKey));
      await tester.runAsync(() async {
        final context = tester.element(find.byKey(_captureKey));
        await precacheImage(
          FileImage(File(controller.activeSchemaLogoPath!)),
          context,
          onError: (error, stack) => Error.throwWithStackTrace(error, stack!),
        );
        await precacheImage(const AssetImage(logoAsset), context);
        if (screenshots) {
          await SystemFontCatalog.forController(controller).load(_cjkFamily);
        }
      });
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KeyTaoTheme(
            platform: controller.info.platform,
            scheme: controller.uiSettings!.colorScheme,
            home: Builder(
              builder: (context) {
                final theme = context.theme;
                final fallback = screenshots ? const [_cjkFamily] : null;
                return FTheme(
                  platform: context.platformVariant,
                  data: FThemeData(
                    colors: theme.colors,
                    touch: context.platformVariant.touch,
                    style: theme.style,
                    typography: screenshots
                        ? FTypography(
                            display: _withScreenshotFont(
                              theme.typography.display,
                            ),
                            body: _withScreenshotFont(theme.typography.body),
                          )
                        : theme.typography,
                  ),
                  child: Theme(
                    data: Theme.of(context).copyWith(
                      textTheme: Theme.of(context).textTheme
                          .apply(fontFamilyFallback: fallback),
                    ),
                    child: Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (_) => AppShell(controller: controller),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(_captureKey)), device.size);
      expect(find.text('方案库'), findsOneWidget);
      final schemeShelf = find.byKey(const ValueKey('scheme-shelf'));
      final modelShelf = find.byKey(const ValueKey('model-shelf'));
      final cards = [
        for (final key in [
          ...schemes.keys,
          'easy_en',
          'wanxiang',
          'local-custom',
        ])
          find.byKey(ValueKey('shelf-scheme-$key')),
      ];
      final rowPositions = <double>{};
      for (final card in cards) {
        expect(
          find.descendant(of: schemeShelf, matching: card),
          findsOneWidget,
        );
        rowPositions.add(tester.getTopLeft(card).dy);
        expect(tester.getSize(card).width, tester.getSize(cards.first).width);
      }
      expect(rowPositions, hasLength(2));
      expect(
        tester.getTopLeft(modelShelf).dy,
        greaterThan(tester.getBottomLeft(schemeShelf).dy),
      );
      expect(tester.takeException(), isNull);
      await Scrollable.ensureVisible(tester.element(modelShelf), alignment: .4);
      await tester.pumpAndSettle();
      expect(controller.effectiveGrammarModels, hasLength(4));
      final viewport = tester.getRect(find.byKey(_captureKey));
      for (final model in controller.effectiveGrammarModels) {
        final title = find.descendant(
          of: modelShelf,
          matching: find.text(model.shortName),
        );
        final size = find.descendant(
          of: modelShelf,
          matching: find.text(formatLogBytes(model.size)),
        );
        expect(title, findsOneWidget);
        expect(size, findsOneWidget);
        if (device.platform == BridgePlatform.macOs) {
          expect(viewport.contains(tester.getBottomRight(title)), isTrue);
          expect(viewport.contains(tester.getTopLeft(size)), isTrue);
        }
      }
      expect(tester.takeException(), isNull);
      if (screenshots) {
        await _capture(tester, '${device.name}-scrolled');
        if (device.platform == BridgePlatform.android) {
          final scrollable = find
              .descendant(of: modelShelf, matching: find.byType(Scrollable))
              .first;
          final position = tester.state<ScrollableState>(scrollable).position;
          position.jumpTo(position.maxScrollExtent);
          await tester.pumpAndSettle();
          await _capture(tester, '${device.name}-models-end');
        }
      }
      if (screenshots) {
        final page = find.byKey(PageStorageKey(controller.activePage.id));
        final scrollable = find
            .descendant(of: page, matching: find.byType(Scrollable))
            .first;
        tester.state<ScrollableState>(scrollable).position.jumpTo(0);
        await tester.pumpAndSettle();
        await _capture(tester, device.name);
      }
      final addScheme = find.byKey(const ValueKey('add-scheme-button'));
      await tester.ensureVisible(addScheme);
      await tester.tap(addScheme);
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget);
      expect(find.byKey(const ValueKey('add-custom-scheme')), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (screenshots) await _capture(tester, '${device.name}-add-scheme');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
