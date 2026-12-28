import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/current_scheme.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/schema_logo.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, deployedLocal;
import 'scheme_menu.dart';
import 'view_fixture.dart';

Future<File> _writeSolidPng(
  Directory dir,
  String name, {
  required Color fill,
  bool transparentBorder = true,
  int size = 32,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final paint = Paint()..color = fill;
  if (transparentBorder) {
    canvas.drawRect(
      Rect.fromLTWH(size / 4, size / 4, size / 2, size / 2),
      paint,
    );
  } else {
    canvas.drawRect(Rect.fromLTWH(0, 0, size.toDouble(), size.toDouble()), paint);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(size, size);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(data!.buffer.asUint8List());
  return file;
}

class _LogoController extends ViewController {
  _LogoController({
    BridgePlatform platform = BridgePlatform.macOs,
    super.userRoot,
  }) : super(platform) {
    appUpdate = null;
  }

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }

  @override
  Future<void> refreshSchemas() async {}

  @override
  Future<bool> selectSchema(String schemaId) async {
    currentSchemaId = schemaId;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> selectPackageSchema(String packageKey, String schemaId) async {
    isolatedPackages = [
      for (final pkg in isolatedPackages)
        IsolatedPackageDto(
          packageKey: pkg.packageKey,
          displayName: pkg.displayName,
          active: pkg.packageKey == packageKey,
          ready: pkg.ready,
          engine: pkg.engine,
          schemas: pkg.schemas,
        ),
    ];
    final target = isolatedPackages.firstWhere((p) => p.packageKey == packageKey);
    schemas = target.schemas;
    currentSchemaId = schemaId;
    final logo = effectiveSchemeLogoPath(packageKey);
    activeSchemaLogoPath = logo;
    local = LocalSchemaDto(
      installed: true,
      deployed: true,
      version: local?.version,
      installedScheme: packageKey,
      schemas: [for (final s in target.schemas) s.id],
    );
    notifyListeners();
    return true;
  }
}

class _LogoRefreshCore extends FakeCore {
  _LogoRefreshCore() {
    local = deployedLocal;
  }

  String current = 'keytao';
  String? activeLogo;

  @override
  Future<SchemaListDto> crateApiCoreGetSchemas() async => SchemaListDto(
    current: current,
    schemas: const [
      SchemaDto(id: 'keytao', name: '键道6'),
      SchemaDto(id: 'rime_ice', name: '雾凇拼音'),
    ],
  );

  @override
  Future<String?> crateApiCoreActiveSchemaLogoPath() async => activeLogo;
}

Future<void> _pumpCard(
  WidgetTester tester,
  _LogoController c, {
  Size size = const Size(1200, 820),
  UiColorSchemeDto scheme = UiColorSchemeDto.light,
  bool fullInputPage = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      scheme: scheme,
      home: ListenableBuilder(
        listenable: c,
        builder: (_, _) => FScaffold(
          child: fullInputPage
              ? InputPage(controller: c)
              : Center(child: CurrentSchemeCard(controller: c)),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _menuRow(String label) =>
    find.ancestor(of: menuLine(label), matching: find.byType(Pressable)).first;

Future<void> _settleImages(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 80)),
  );
  await tester.pumpAndSettle();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 80)),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(SchemaLogo.resetCache);

  testWidgets(
    'current scheme heading shows logo before name (24-28px, 8px gap, centered on name, card radius) and works for keytao without changing cards',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-heading-logo-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final keytaoLogo = await tester.runAsync(
        () => _writeSolidPng(dir, 'keytao.png', fill: const Color(0xFF3B73D9)),
      );
      final c = _LogoController(userRoot: dir.path)
        ..activeSchemaLogoPath = keytaoLogo!.path
        ..schemas = const [SchemaDto(id: 'keytao', name: '键道6')]
        ..currentSchemaId = 'keytao'
        ..installedPackages = [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
            logoPath: keytaoLogo.path,
          ),
        ]
        ..isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'keytao',
            displayName: '键道6',
            active: true,
            ready: true,
            schemas: [SchemaDto(id: 'keytao', name: '键道6')],
          ),
        ];
      addTearDown(c.dispose);
      await _pumpCard(tester, c, fullInputPage: true);
      await _settleImages(tester);

      final selector = find.byKey(const ValueKey('current-schema-selector'));
      final headingLogo = find.descendant(
        of: selector,
        matching: find.byType(SchemaLogo),
      );
      expect(headingLogo, findsOneWidget);

      final clipFinder = find.descendant(
        of: headingLogo,
        matching: find.byType(ClipRRect),
      );
      expect(clipFinder, findsOneWidget);
      final logoRect = tester.getRect(clipFinder);
      final nameRect = tester.getRect(
        find.descendant(of: selector, matching: find.text('键道6')),
      );
      final versionRect = tester.getRect(find.text('v2026.09.26'));

      expect(logoRect.width, inInclusiveRange(24.0, 28.0));
      expect(logoRect.height, inInclusiveRange(24.0, 28.0));
      expect(nameRect.left - logoRect.right, closeTo(AppSpace.s8, 0.5));
      expect(logoRect.center.dy, closeTo(nameRect.center.dy, 1.0));
      expect(
        (logoRect.center.dy - nameRect.center.dy).abs(),
        lessThan((logoRect.center.dy - versionRect.center.dy).abs()),
      );

      final clip = tester.widget<ClipRRect>(clipFinder);
      expect(clip.borderRadius, BorderRadius.circular(AppRadius.sm));

      // Scheme card for keytao stays a text mark (IconTile.text), unchanged.
      final keytaoCard = find.byKey(const ValueKey('scheme-package-keytao'));
      expect(
        find.descendant(of: keytaoCard, matching: find.byType(SchemaLogo)),
        findsNothing,
      );
      expect(
        find.descendant(of: keytaoCard, matching: find.byType(IconTile)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'current scheme heading shows no logo, no stand-in, and no extra gap when logo is missing or broken',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-missing-broken-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final corrupt = File('${dir.path}/corrupt.png')
        ..writeAsStringSync('not a valid png file');
      final missingPath = '${dir.path}/does-not-exist.png';

      // 1. Missing logo (null).
      final c = _LogoController(userRoot: dir.path)
        ..activeSchemaLogoPath = null
        ..schemas = const [SchemaDto(id: 'local_only', name: '小鹤双拼')]
        ..currentSchemaId = 'local_only'
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'local-flypy',
            displayName: '小鹤双拼',
            active: true,
            hasPackageZip: true,
          ),
        ]
        ..isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'local-flypy',
            displayName: '小鹤双拼',
            active: true,
            ready: true,
            schemas: [SchemaDto(id: 'local_only', name: '小鹤双拼')],
          ),
        ];
      addTearDown(c.dispose);
      await _pumpCard(tester, c);

      final selector = find.byKey(const ValueKey('current-schema-selector'));
      final baselineNameLeft = tester
          .getTopLeft(find.descendant(of: selector, matching: find.text('小鹤双拼')))
          .dx;
      expect(
        find.descendant(of: selector, matching: find.byType(SchemaLogo)),
        findsNothing,
      );
      expect(
        find.descendant(of: selector, matching: find.byType(Image)),
        findsNothing,
      );
      expect(
        find.descendant(of: selector, matching: find.byType(IconTile)),
        findsNothing,
      );

      // 2. Non-existent file path.
      c.update(() => c.activeSchemaLogoPath = missingPath);
      await tester.pumpAndSettle();
      expect(
        tester
            .getTopLeft(find.descendant(of: selector, matching: find.text('小鹤双拼')))
            .dx,
        closeTo(baselineNameLeft, 0.5),
      );
      expect(
        find.descendant(of: selector, matching: find.byType(Image)),
        findsNothing,
      );

      // 3. Corrupt file bytes (invalid header -> dropped immediately on frame 0).
      c.update(() => c.activeSchemaLogoPath = corrupt.path);
      await tester.pumpAndSettle();
      expect(
        tester
            .getTopLeft(find.descendant(of: selector, matching: find.text('小鹤双拼')))
            .dx,
        closeTo(baselineNameLeft, 0.5),
      );
      expect(
        find.descendant(of: selector, matching: find.byType(IconTile)),
        findsNothing,
      );

      // 4. Truncated PNG (valid PNG magic header, fails async image decode).
      final truncatedPng = File('${dir.path}/truncated.png')
        ..writeAsBytesSync(const [
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        ]);
      await tester.runAsync(() async {
        final ctx = tester.element(selector);
        await precacheImage(
          FileImage(truncatedPng),
          ctx,
          onError: (_, _) {},
        );
      });
      c.update(() => c.activeSchemaLogoPath = truncatedPng.path);
      await _settleImages(tester);
      expect(
        tester
            .getTopLeft(find.descendant(of: selector, matching: find.text('小鹤双拼')))
            .dx,
        closeTo(baselineNameLeft, 0.5),
      );
      expect(
        find.descendant(of: selector, matching: find.byType(IconTile)),
        findsNothing,
      );
    },
  );

  testWidgets(
    'scheme menu with mixed logos aligns all names to same x, shows 20px logos, per-schema icons, package fallback, and keeps check mark (desktop and phone)',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-menu-mixed-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final logoDir = Directory('${dir.path}/.keytao-logo')..createSync();
      final iceMainLogo = await tester.runAsync(
        () => _writeSolidPng(logoDir, 'rime_ice.png', fill: const Color(0xFF2B8CBE)),
      );
      final iceFlypyLogo = await tester.runAsync(
        () => _writeSolidPng(
          logoDir,
          'double_pinyin_flypy.png',
          fill: const Color(0xFF2E9E6E),
        ),
      );
      final xmjdLogo = await tester.runAsync(
        () => _writeSolidPng(dir, 'xmjd.png', fill: const Color(0xFF8B5CF6)),
      );

      for (final (platform, size, isPhone) in const [
        (BridgePlatform.macOs, Size(1200, 820), false),
        (BridgePlatform.ios, Size(390, 844), true),
      ]) {
        final c = _LogoController(platform: platform, userRoot: dir.path)
          ..activeSchemaLogoPath = iceMainLogo!.path
          ..schemas = const [
            SchemaDto(id: 'rime_ice', name: '雾凇拼音'),
            SchemaDto(id: 'double_pinyin_flypy', name: '小鹤双拼'),
          ]
          ..currentSchemaId = 'rime_ice'
          ..installedPackages = [
            InstalledPackageDto(
              schemeKey: 'rime_ice',
              active: true,
              hasPackageZip: true,
              logoPath: iceMainLogo.path,
            ),
            InstalledPackageDto(
              schemeKey: 'xmjd',
              active: false,
              hasPackageZip: true,
              logoPath: xmjdLogo!.path,
            ),
            const InstalledPackageDto(
              schemeKey: 'local-nologo',
              displayName: '无图标方案',
              active: false,
              hasPackageZip: true,
            ),
          ]
          ..isolatedPackages = const [
            IsolatedPackageDto(
              packageKey: 'rime_ice',
              displayName: '雾凇拼音',
              active: true,
              ready: true,
              schemas: [
                SchemaDto(id: 'rime_ice', name: '雾凇拼音'),
                SchemaDto(id: 'double_pinyin_flypy', name: '小鹤双拼'),
              ],
            ),
            IsolatedPackageDto(
              packageKey: 'xmjd',
              displayName: '星猫键道',
              active: false,
              ready: true,
              schemas: [
                SchemaDto(id: 'xmjd6', name: '星猫键道'),
                SchemaDto(id: 'xmjd6_dz', name: '星猫单字'),
              ],
            ),
            IsolatedPackageDto(
              packageKey: 'local-nologo',
              displayName: '无图标方案',
              active: false,
              ready: true,
              schemas: [SchemaDto(id: 'local_nologo', name: '无图标方案')],
            ),
          ];
        addTearDown(c.dispose);
        await _pumpCard(tester, c, size: size);
        await tester.tap(find.byKey(const ValueKey('current-schema-selector')));
        await _settleImages(tester);

        if (isPhone) {
          expect(find.byType(DialogPane), findsOneWidget);
        }

        final iceRow = _menuRow('雾凇拼音');
        final flypyRow = _menuRow('小鹤双拼');
        final xmjdRow = _menuRow('星猫键道');
        final xmjdDzRow = _menuRow('星猫单字');
        final noLogoRow = _menuRow('无图标方案');

        // Logo size is 20px.
        final iceImg = tester.widget<Image>(
          find.descendant(of: iceRow, matching: find.byType(Image)),
        );
        expect((iceImg.image as FileImage).file.path, iceMainLogo.path);
        expect(
          tester.getSize(find.descendant(of: iceRow, matching: find.byType(Image))),
          const Size(20, 20),
        );

        // Second schema of active package uses its own distinct per-schema icon.
        final flypyImg = tester.widget<Image>(
          find.descendant(of: flypyRow, matching: find.byType(Image)),
        );
        expect((flypyImg.image as FileImage).file.path, iceFlypyLogo!.path);

        // Inactive multi-schema package falls back to its package logo for all its schemas.
        for (final row in [xmjdRow, xmjdDzRow]) {
          final img = tester.widget<Image>(
            find.descendant(of: row, matching: find.byType(Image)),
          );
          expect((img.image as FileImage).file.path, xmjdLogo.path);
        }

        // Entry without logo has no Image/SchemaLogo, but aligns text at same x!
        expect(
          find.descendant(of: noLogoRow, matching: find.byType(Image)),
          findsNothing,
        );
        expect(
          find.descendant(of: noLogoRow, matching: find.byType(SchemaLogo)),
          findsNothing,
        );
        final iceTextX = tester.getTopLeft(menuLine('雾凇拼音')).dx;
        final noLogoTextX = tester.getTopLeft(menuLine('无图标方案')).dx;
        expect(noLogoTextX, closeTo(iceTextX, 0.5));

        // Check mark stays at trailing end of active entry.
        final checkFinder = find.descendant(of: iceRow, matching: find.byType(Icon));
        expect(checkFinder, findsOneWidget);
        expect(tester.getTopLeft(checkFinder).dx, greaterThan(iceTextX));

        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'scheme menu without any logos (or only broken logo) has no leading space and looks as today',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-menu-nologo-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final corrupt = File('${dir.path}/broken.png')..writeAsStringSync('bad');

      final c = _LogoController(userRoot: dir.path)
        ..activeSchemaLogoPath = null
        ..schemas = const [SchemaDto(id: 'a', name: '方案甲')]
        ..currentSchemaId = 'a'
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'pkg_a',
            displayName: '方案甲',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'pkg_b',
            displayName: '方案乙',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'pkg_a',
            displayName: '方案甲',
            active: true,
            ready: true,
            schemas: [SchemaDto(id: 'a', name: '方案甲')],
          ),
          IsolatedPackageDto(
            packageKey: 'pkg_b',
            displayName: '方案乙',
            active: false,
            ready: true,
            schemas: [SchemaDto(id: 'b', name: '方案乙')],
          ),
        ];
      addTearDown(c.dispose);
      await _pumpCard(tester, c);
      await tester.tap(find.byKey(const ValueKey('current-schema-selector')));
      await tester.pumpAndSettle();

      final rowA = _menuRow('方案甲');
      final noLogoLeft = tester.getTopLeft(menuLine('方案甲')).dx;
      final lineLeft = tester.getTopLeft(rowA).dx;
      // Normal horizontal padding (8px on pointer) with no 20px gutter.
      expect(noLogoLeft - lineLeft, closeTo(AppSpace.s8, 1.0));
      expect(
        find.descendant(of: rowA, matching: find.byType(SchemaLogo)),
        findsNothing,
      );

      // Close menu, assign a broken logo to pkg_a only, reopen -> collapses to no gutter.
      await closeMenu(tester);
      c.update(() {
        c.activeSchemaLogoPath = corrupt.path;
        c.installedPackages = [
          InstalledPackageDto(
            schemeKey: 'pkg_a',
            displayName: '方案甲',
            active: true,
            hasPackageZip: true,
            logoPath: corrupt.path,
          ),
          const InstalledPackageDto(
            schemeKey: 'pkg_b',
            displayName: '方案乙',
            active: false,
            hasPackageZip: true,
          ),
        ];
      });
      await tester.tap(find.byKey(const ValueKey('current-schema-selector')));
      await _settleImages(tester);

      final rowABroken = _menuRow('方案甲');
      final brokenLeft = tester.getTopLeft(menuLine('方案甲')).dx;
      expect(brokenLeft - tester.getTopLeft(rowABroken).dx, closeTo(AppSpace.s8, 1.0));
    },
  );

  testWidgets(
    'switching active scheme replaces logo immediately without flashing old logo or shifting name',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-scheme-switch-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final logoA = await tester.runAsync(
        () => _writeSolidPng(dir, 'a.png', fill: const Color(0xFF3B73D9)),
      );
      final logoB = await tester.runAsync(
        () => _writeSolidPng(dir, 'b.png', fill: const Color(0xFF157A42)),
      );

      final c = _LogoController(userRoot: dir.path)
        ..activeSchemaLogoPath = logoA!.path
        ..schemas = const [SchemaDto(id: 'keytao', name: '键道6')]
        ..currentSchemaId = 'keytao'
        ..installedPackages = [
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: true,
            hasPackageZip: true,
            logoPath: logoA.path,
          ),
          InstalledPackageDto(
            schemeKey: 'rime_ice',
            active: false,
            hasPackageZip: true,
            logoPath: logoB!.path,
          ),
        ]
        ..isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'keytao',
            displayName: '键道6',
            active: true,
            ready: true,
            schemas: [SchemaDto(id: 'keytao', name: '键道6')],
          ),
          IsolatedPackageDto(
            packageKey: 'rime_ice',
            displayName: '雾凇拼音',
            active: false,
            ready: true,
            schemas: [SchemaDto(id: 'rime_ice', name: '雾凇拼音')],
          ),
        ];
      addTearDown(c.dispose);
      await _pumpCard(tester, c);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      final selector = find.byKey(const ValueKey('current-schema-selector'));
      final nameXBefore = tester
          .getTopLeft(find.descendant(of: selector, matching: find.text('键道6')))
          .dx;
      final imgBefore = tester.widget<Image>(
        find.descendant(of: selector, matching: find.byType(Image)),
      );
      expect((imgBefore.image as FileImage).file.path, logoA.path);

      // Open menu and pick 雾凇拼音.
      await tester.tap(selector);
      await tester.pumpAndSettle();
      await tester.tap(menuLine('雾凇拼音'));
      // Check immediately on the first pump after state change (no old logo flash, no x shift).
      await tester.pump();
      final imgAfterImmediate = tester.widget<Image>(
        find.descendant(of: selector, matching: find.byType(Image)),
      );
      expect((imgAfterImmediate.image as FileImage).file.path, logoB.path);
      expect(imgAfterImmediate.gaplessPlayback, isFalse);
      final nameXImmediate = tester
          .getTopLeft(find.descendant(of: selector, matching: find.text('雾凇拼音')))
          .dx;
      expect(nameXImmediate, closeTo(nameXBefore, 0.5));

      await _settleImages(tester);
      final nameXSettled = tester
          .getTopLeft(find.descendant(of: selector, matching: find.text('雾凇拼音')))
          .dx;
      expect(nameXSettled, closeTo(nameXBefore, 0.5));
    },
  );

  testWidgets(
    'single dark-color logo adapts in dark mode and stays original in light mode',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-dark-mono-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final blackLogo = await tester.runAsync(
        () => _writeSolidPng(dir, 'mono.png', fill: const Color(0xFF000000)),
      );

      final c = _LogoController(userRoot: dir.path)
        ..activeSchemaLogoPath = blackLogo!.path
        ..schemas = const [SchemaDto(id: 'mono', name: '墨色方案')]
        ..currentSchemaId = 'mono'
        ..installedPackages = [
          InstalledPackageDto(
            schemeKey: 'mono',
            displayName: '墨色方案',
            active: true,
            hasPackageZip: true,
            logoPath: blackLogo.path,
          ),
        ]
        ..isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'mono',
            displayName: '墨色方案',
            active: true,
            ready: true,
            schemas: [SchemaDto(id: 'mono', name: '墨色方案')],
          ),
        ];
      addTearDown(c.dispose);

      final colorLogo = File('assets/logo.png').absolute;
      // Precache in the real async zone before Image widgets request them
      // (a FileImage read started inside FakeAsync never completes in tests).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        final ctx = tester.element(find.byType(SizedBox));
        await precacheImage(FileImage(blackLogo), ctx);
        await precacheImage(FileImage(colorLogo), ctx);
      });

      // Light mode: no tint needed.
      await _pumpCard(tester, c, scheme: UiColorSchemeDto.light);
      await _settleImages(tester);
      final selector = find.byKey(const ValueKey('current-schema-selector'));
      final lightImg = tester.widget<Image>(
        find.descendant(of: selector, matching: find.byType(Image)),
      );
      expect(lightImg.color, isNull);

      // Dark mode: single dark color is lifted to dark ink for readability
      // in BOTH the heading and the scheme card simultaneously.
      await _pumpCard(
        tester,
        c,
        scheme: UiColorSchemeDto.dark,
        fullInputPage: true,
      );
      await _settleImages(tester);
      final darkImg = tester.widget<Image>(
        find.descendant(of: selector, matching: find.byType(Image)),
      );
      expect(darkImg.color, isNotNull);
      expect(darkImg.color!.computeLuminance(), greaterThan(0.5));
      expect(darkImg.colorBlendMode, BlendMode.srcIn);
      final cardLogoImgs = tester.widgetList<Image>(
        find.descendant(
          of: find.byKey(const ValueKey('scheme-package-mono')),
          matching: find.byType(Image),
        ),
      );
      for (final img in cardLogoImgs) {
        expect(img.color, isNotNull);
        expect(img.color!.computeLuminance(), greaterThan(0.5));
      }

      // Colorful logo in dark mode keeps its original colors (no monochrome tint).
      c.update(() => c.activeSchemaLogoPath = colorLogo.path);
      await _settleImages(tester);
      final colorfulDarkImg = tester.widget<Image>(
        find.descendant(of: selector, matching: find.byType(Image)),
      );
      expect(colorfulDarkImg.color, isNull);
    },
  );

  test('refreshSchemas refreshes activeSchemaLogoPath on external schema change', () async {
    final api = _LogoRefreshCore()..activeLogo = '/tmp/keytao.png';
    RustLib.initMock(api: api);
    final c = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: 'test',
        userRoot: '/tmp/user-root',
      ),
    )..local = deployedLocal;
    addTearDown(() async {
      c.dispose();
      await api.events.close();
      RustLib.dispose();
    });

    await c.refreshSchemas();
    expect(c.activeSchemaLogoPath, '/tmp/keytao.png');

    api
      ..current = 'rime_ice'
      ..activeLogo = '/tmp/rime_ice.png';
    await c.refreshSchemas();
    expect(c.activeSchemaLogoPath, '/tmp/rime_ice.png');
  });
}
