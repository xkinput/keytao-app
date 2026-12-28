import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase_scenes.dart';
import 'package:keytao/src/ui/features/ai/showcase_specs.dart';
import 'package:keytao/src/ui/features/input/scheme_filters.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/schema_logo.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import '../keyboard_fixture.dart';
import '../skin_fixture.dart';
import 'shots.dart';

final _outRoot =
    Platform.environment['README_SHOTS_DIR'] ?? '../target/readme-shots';

final _only = (Platform.environment['README_ONLY'] ?? '')
    .split(',')
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toSet();

bool _shouldRun(String name) => _only.isEmpty || _only.contains(name);

final _userRoot = (Directory('/tmp/keytao-readme-shots')..createSync()).path;
final _logoPath = File('assets/logo.png').absolute.path;
const _boundaryKey = ValueKey('readme-capture');

const _sampleAiInput = '明天开会改到下午三点，麻烦提前把材料发我看下';
const _sampleAiPolish = '明天的会改到下午三点了，麻烦提前把材料发给我看一下。';

const _sampleAdoption = <String, dynamic>{
  'today': {
    'wordCommits': 1386,
    'spaceWordCommits': 1180,
    'tabWordCommits': 94,
    'aiShownCount': 268,
    'aiAcceptedCount': 112,
    'aiAcceptedTabCount': 94,
    'aiAcceptedSpaceCount': 18,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 9,
    'aiCorrectionAcceptedCount': 6,
    'adoptionRate': 112 / 268,
    'correctionAdoptionRate': 6 / 9,
    'aiContributionRate': 112 / 1386,
  },
  'month': {
    'wordCommits': 31204,
    'spaceWordCommits': 26918,
    'tabWordCommits': 1873,
    'aiShownCount': 5842,
    'aiAcceptedCount': 2266,
    'aiAcceptedTabCount': 1873,
    'aiAcceptedSpaceCount': 393,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 130,
    'aiCorrectionAcceptedCount': 80,
    'adoptionRate': 2266 / 5842,
    'correctionAdoptionRate': 80 / 130,
    'aiContributionRate': 2266 / 31204,
  },
  'total': {
    'wordCommits': 126540,
    'spaceWordCommits': 108722,
    'tabWordCommits': 7514,
    'aiShownCount': 24310,
    'aiAcceptedCount': 9086,
    'aiAcceptedTabCount': 7514,
    'aiAcceptedSpaceCount': 1572,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 485,
    'aiCorrectionAcceptedCount': 290,
    'adoptionRate': 9086 / 24310,
    'correctionAdoptionRate': 290 / 485,
    'aiContributionRate': 9086 / 126540,
  },
};

SkinCore _createSkinCore() {
  final core = SkinCore()..current = 'keytao.standard';
  final standard = core.find('keytao.standard');
  for (final look in const ['light', 'dark']) {
    final key = standard.looks[look]['mobile']['keyboard']['key'] as Map;
    key['fontScale'] = 1.0;
    key['pressEffectColor'] = standard.looks[look]['ui']['accentColor'];
    standard.looks[look]['mobile']['keyboard']['backgroundTextureColor'] = {
      'red': look == 'dark' ? 238 : 22,
      'green': look == 'dark' ? 242 : 29,
      'blue': look == 'dark' ? 252 : 46,
      'alpha': 36,
    };
  }
  return core;
}

class _ReadmeController extends SkinController with KeyboardCalls {
  _ReadmeController(
    super.platform,
    super.core, {
    bool signedIn = true,
    bool withAi = false,
  }) : super(userRoot: _userRoot) {
    versions = ComponentVersionsDto(
      appVersion: '4.0.0',
      librimeVersion: '1.18.0',
      openccVersion: '1.4.2',
      dataDir: defaultDir,
    );
    logSettings = RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: '~/Library/keytao/log',
      files: [
        for (final (name, size) in const [
          ('keytao-runtime.log', 24),
          ('keytao-ime.log', 8),
        ])
          RuntimeLogFileInfoDto(name: name, size: BigInt.from(size * 1024)),
      ],
      fileCount: 2,
      totalBytes: BigInt.from(32 * 1024),
    );
    candidatePageSize = 6;
    candidatePreviewPageSize = 6;
    candidatePreviewPreedit = 'v';
    candidatePreviewCandidates = const [
      (text: '这', comment: ''),
      (text: '之', comment: ''),
      (text: '支', comment: ''),
      (text: '只能', comment: '~a'),
      (text: '服从', comment: '~c'),
      (text: '中国', comment: '~g'),
    ];
    activeSchemaLogoPath = _logoPath;
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '2026.09.26',
        active: true,
        hasPackageZip: true,
        supportsUserWords: true,
        logoPath: _logoPath,
      ),
      const InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '2026.11.30',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'txjx',
        version: '2026.12.02',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-flypy',
        source: 'local',
        displayName: '小鹤双拼',
        active: false,
        hasPackageZip: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-git-moran',
        source: 'git',
        displayName: '魔然',
        version: '2026.11.02',
        active: false,
        hasPackageZip: true,
        git: GitSchemeConfigDto(
          repoUrl: 'https://github.com/rimeinn/rime-moran',
          mode: 'release',
        ),
      ),
    ];
    isolatedPackages = [
      for (final (key, name, sId, sName) in const [
        ('keytao', '键道6', 'keytao', '键道6'),
        ('xmjd', '星猫键道·顶功', 'xmjd', '星猫键道·顶功'),
        ('txjx', '天行键', 'txjx', '天行键'),
        ('local-flypy', '小鹤双拼', 'double_pinyin_flypy', '小鹤双拼'),
        ('local-git-moran', '魔然', 'moran', '魔然'),
        ('rime_ice', '雾凇拼音', 'rime_ice', '雾凇拼音'),
      ])
        IsolatedPackageDto(
          packageKey: key,
          displayName: name,
          active: key == 'keytao',
          ready: true,
          schemas: [SchemaDto(id: sId, name: sName)],
        ),
    ];
    const notInstalledAddon = AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      englishAvailable: false,
    );
    for (final slot in rimeAddons.values) {
      slot.status = notInstalledAddon;
    }
    addon = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.09.26',
      englishAvailable: true,
    );
    wanxiang = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.09.26',
      variant: 'base',
      englishAvailable: false,
    );
    rimeAddons['rime_ice']!
      ..latestVersion = '2026.12.08'
      ..status = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.12.08',
        englishAvailable: false,
      );
    systemFonts = [
      for (final (display, family) in const [
        ('苹方-简', 'PingFang SC'),
        ('黑体-简', 'Heiti SC'),
        ('宋体-简', 'Songti SC'),
        ('楷体-简', 'Kaiti SC'),
        ('圆体-简', 'Yuanti SC'),
        ('冬青黑体', 'Hiragino Sans GB'),
        ('霞鹜文楷', 'LXGW WenKai'),
        ('思源黑体', 'Noto Sans CJK SC'),
      ])
        SystemFontFamilyDto(
          family: family,
          displayName: display,
          weights: const ['regular', 'medium', 'semibold', 'bold'],
        ),
    ];
    // Populate keyboard documents for the layout editor.
    for (final keyboard in keyboards) {
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      if (keyboard.id == 'keytao.keytao30') {
        layout['description'] = '键道 30 键布局，含分号与斜杠编码键和常用编辑滑键';
        layout['recommendedSchemas'] = const ['keytao', 'xmjd6', 'txjx'];
      }
      documents[keyboard.id] = jsonEncode({
        ...layout,
        'asciiRows': layout['rows'],
        ...keyboardLayers,
      });
    }
    if (signedIn) {
      accountUser = const AccountUserDto(
        id: 1,
        nickname: '键友',
        email: 'user@example.invalid',
      );
    }
    if (withAi) {
      cloudPredictionSettings = const CloudPredictionSettingsDto(
        enabled: true,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 650,
        digitSelect: false,
        contextChars: 48,
      );
      aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'ACTIVE',
          'tier': 'pro',
          'planName': '专业版 Pro',
          'expiresAt': '2027-06-18T00:00:00Z',
          'daysRemaining': 172,
          'canClaimTrial': false,
          'isUnlimited': false,
          'trialDays': 3,
          'trialPredictTotal': 300,
          'trialTransformTotal': 20,
          'plans': const [],
          'channels': const {'redeemCode': true},
          'adoption': _sampleAdoption,
          'usage': {
            'remaining': {
              'dailyPredict': 932,
              'dailyTransform': 68,
              'monthlyPredict': 19158,
              'monthlyTransform': 986,
            },
            'limits': {
              'dailyPredict': 1200,
              'dailyTransform': 80,
              'monthlyPredict': 25000,
              'monthlyTransform': 1200,
            },
            'bonus': {'predict': 0, 'transform': 0},
          },
        }),
      );
    }
  }

  @override
  BridgeInfo get info => BridgeInfo(
    platform: super.info.platform,
    appVersion: '4.0.0',
    userRoot: super.info.userRoot,
  );

  @override
  List<SchemeUpdateDto> get visibleSchemeUpdates => const [];

  @override
  bool shouldFetchRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    bool? addonInstalled,
  }) => false;

  @override
  Future<void> refreshAiEntitlement() async {}

  @override
  Future<AiTransformOutcome> runAiTransform({
    required String text,
    required bool translate,
    String style = 'natural',
    String targetLang = 'en',
  }) async => const AiTransformOutcome(result: _sampleAiPolish);
}

void _installChannelMocks(WidgetTester tester) {
  const window = MethodChannel('ink.rea.keytao/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (
    call,
  ) async {
    if (call.method == 'resolveSystemFontFamily') {
      return (call.arguments as Map)['family'];
    }
    if (call.method == 'checkImeAccessibilityStatus') {
      return const {
        'installed': true,
        'trusted': true,
        'effective': true,
        'needsRestart': false,
      };
    }
    return null;
  });
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      window,
      null,
    ),
  );
}

Future<void> _settle(WidgetTester tester, [int steps = 10]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _precacheCommonImages(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() async {
    final context = tester.element(find.byType(SizedBox));
    await Future.wait([
      precacheImage(const AssetImage(logoAsset), context),
      precacheImage(FileImage(File(_logoPath)), context),
    ]);
    for (final id in themeBackgroundPresets.keys) {
      final image = themeBackgroundImage(_userRoot, id)!;
      if (context.mounted) {
        await precacheImage(image, context);
      }
      if (context.mounted) {
        await precacheImage(ResizeImage(image, width: 320), context);
      }
    }
  });
}

Future<Uint8List> _capturePngBytes(
  WidgetTester tester, {
  required double pixelRatio,
  Key key = _boundaryKey,
}) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  return (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    image.dispose();
    return data.buffer.asUint8List();
  }))!;
}

void _writePng(String relativePath, Uint8List bytes) {
  final file = File('$_outRoot/$relativePath');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes, flush: true);
}

int _fnv1a64(Uint8List bytes) {
  var hash = 0xcbf29ce484222325;
  for (var i = 0; i < bytes.length; i += 4) {
    hash ^= bytes[i];
    hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
  }
  return hash;
}

Future<void> _mountApp(
  WidgetTester tester, {
  required _ReadmeController controller,
  required Size logicalSize,
  required double pixelRatio,
  required Brightness brightness,
  AppPage page = AppPage.input,
  Widget? home,
}) async {
  debugDefaultTargetPlatformOverride = controller.isMobile
      ? TargetPlatform.iOS
      : TargetPlatform.macOS;
  tester.view
    ..devicePixelRatio = pixelRatio
    ..physicalSize = Size(
      logicalSize.width * pixelRatio,
      logicalSize.height * pixelRatio,
    );
  tester.platformDispatcher
    ..platformBrightnessTestValue = brightness
    ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: false,
    );
  await tester.pumpWidget(const SizedBox());
  rootBundle.clear();
  await _precacheCommonImages(tester);
  controller.activePage = page;
  await tester.pumpWidget(
    RepaintBoundary(
      key: _boundaryKey,
      child: KeyTaoTheme(
        platform: controller.info.platform,
        scheme: brightness == Brightness.dark
            ? UiColorSchemeDto.dark
            : UiColorSchemeDto.light,
        home: home ?? AppShell(controller: controller),
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _cleanupWidgetTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 5));
  debugDefaultTargetPlatformOverride = null;
}

Future<void> _captureAppStill(
  WidgetTester tester, {
  required String name,
  required Brightness brightness,
  required BridgePlatform platform,
  required Size logicalSize,
  required double pixelRatio,
  required AppPage page,
  bool withAi = false,
  void Function(_ReadmeController c)? prepare,
  Future<void> Function(_ReadmeController c)? afterOpen,
}) async {
  final core = _createSkinCore();
  RustLib.initMock(api: core);
  final controller = _ReadmeController(platform, core, withAi: withAi);
  prepare?.call(controller);
  try {
    await _mountApp(
      tester,
      controller: controller,
      logicalSize: logicalSize,
      pixelRatio: pixelRatio,
      brightness: brightness,
      page: page,
    );
    await afterOpen?.call(controller);
    FocusManager.instance.primaryFocus?.unfocus();
    await _settle(tester, 6);
    expect(tester.takeException(), isNull, reason: '$name ${brightness.name}');
    final bytes = await _capturePngBytes(tester, pixelRatio: pixelRatio);
    _writePng('stills/$name-${brightness.name}.png', bytes);
    await _cleanupWidgetTree(tester);
  } finally {
    controller.dispose();
    RustLib.dispose();
  }
}

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    final backgroundsLink = Link('$_userRoot/theme-backgrounds');
    if (backgroundsLink.existsSync()) backgroundsLink.deleteSync();
    backgroundsLink.createSync(
      Directory('../docs/themes/recipes/theme-backgrounds').absolute.path,
    );
    Directory(_outRoot).createSync(recursive: true);
  });

  group('readme stills', () {
    for (final brightness in Brightness.values) {
      testWidgets('desktop & library (${brightness.name})', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 1. desktop (1280x800, 2x)
        await _captureAppStill(
          tester,
          name: 'desktop',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.input,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('workbench-trial-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, '一套输入法，五个系统保持一致体验');
              await _settle(tester, 4);
            }
          },
        );

        // 2. library (1280x800, 2x) — clean scroll to 方案库
        await _captureAppStill(
          tester,
          name: 'library',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.input,
          afterOpen: (_) async {
            final scrollable = tester.state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(PageScaffold).hitTestable(),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            final filters = find.byType(SchemeFilters);
            if (filters.evaluate().isNotEmpty) {
              final top = tester.getTopLeft(filters).dy;
              final target = (scrollable.position.pixels + top - 128).clamp(
                0.0,
                scrollable.position.maxScrollExtent,
              );
              scrollable.position.jumpTo(target);
              await _settle(tester, 6);
            }
          },
        );
      }, skip: !shotsEnabled || !_shouldRun('stills'));

      testWidgets('phone, keyboard & candidate (${brightness.name})', (
        tester,
      ) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 3. phone (390x844, 3x)
        await _captureAppStill(
          tester,
          name: 'phone',
          brightness: brightness,
          platform: BridgePlatform.ios,
          logicalSize: const Size(390, 844),
          pixelRatio: 3,
          page: AppPage.input,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('workbench-trial-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, '测试输入');
              await _settle(tester, 4);
            }
          },
        );

        // 4. keyboard alone (390 wide, 3x)
        {
          final core = _createSkinCore();
          RustLib.initMock(api: core);
          final c = _ReadmeController(BridgePlatform.ios, core);
          try {
            const scale = 3.0;
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            tester.view
              ..devicePixelRatio = scale
              ..physicalSize = const Size(420 * scale, 480 * scale);
            tester.platformDispatcher
              ..platformBrightnessTestValue = brightness
              ..accessibilityFeaturesTestValue =
                  const FakeAccessibilityFeatures(disableAnimations: false);
            await _precacheCommonImages(tester);
            final theme = core.resolve(
              core.find('keytao.standard').source,
              brightness == Brightness.dark,
            );
            await tester.pumpWidget(
              KeyTaoTheme(
                platform: BridgePlatform.ios,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: ColoredBox(
                  color: const Color(0x00000000),
                  child: Center(
                    child: RepaintBoundary(
                      key: _boundaryKey,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          width: 390,
                          child: CandidatePanelPreview(
                            userRoot: _userRoot,
                            fontCatalog: SystemFontCatalog.forController(c),
                            theme: theme,
                            orientation: PanelOrientationDto.horizontal,
                            showPreedit: false,
                            candidateCount: 6,
                            candidates: c.candidatePreviewCandidates,
                            keyboard: true,
                            showKeyboardCandidates: true,
                            editorPreview: true,
                            keyboardSettings: c.androidSettings,
                            spaceVoiceAvailable: false,
                            keyboardSchemeName: '键道6',
                            keyboardLogo: SchemaLogo(controller: c, size: 28),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await _settle(tester, 6);
            expect(tester.takeException(), isNull);
            final bytes = await _capturePngBytes(tester, pixelRatio: scale);
            _writePng('stills/keyboard-${brightness.name}.png', bytes);
            await _cleanupWidgetTree(tester);
          } finally {
            c.dispose();
            RustLib.dispose();
          }
        }

        // 5. candidate alone (content size, 3x)
        {
          final core = _createSkinCore();
          RustLib.initMock(api: core);
          final c = _ReadmeController(BridgePlatform.macOs, core);
          try {
            const scale = 3.0;
            debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
            tester.view
              ..devicePixelRatio = scale
              ..physicalSize = const Size(900 * scale, 260 * scale);
            tester.platformDispatcher
              ..platformBrightnessTestValue = brightness
              ..accessibilityFeaturesTestValue =
                  const FakeAccessibilityFeatures(disableAnimations: false);
            await _precacheCommonImages(tester);
            final theme = core.resolve(
              core.find('keytao.standard').source,
              brightness == Brightness.dark,
            );
            (theme['font'] as Map)['effectiveFamily'] ??= '.AppleSystemUIFont';
            await tester.pumpWidget(
              KeyTaoTheme(
                platform: BridgePlatform.macOs,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: ColoredBox(
                  color: const Color(0x00000000),
                  child: Center(
                    child: RepaintBoundary(
                      key: _boundaryKey,
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: UnconstrainedBox(
                          child: CandidatePanelPreview(
                            userRoot: _userRoot,
                            fontCatalog: SystemFontCatalog.forController(c),
                            theme: theme,
                            orientation: PanelOrientationDto.horizontal,
                            maxPanelWidth: 680,
                            showPreedit: true,
                            preedit: 'v',
                            candidateCount: 6,
                            candidates: c.candidatePreviewCandidates,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await _settle(tester, 6);
            expect(tester.takeException(), isNull);
            final bytes = await _capturePngBytes(tester, pixelRatio: scale);
            _writePng('stills/candidate-${brightness.name}.png', bytes);
            await _cleanupWidgetTree(tester);
          } finally {
            c.dispose();
            RustLib.dispose();
          }
        }
      }, skip: !shotsEnabled || !_shouldRun('stills'));

      testWidgets('skin, editors & ai (${brightness.name})', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 6. skin (1280x800, 2x) — show built-in colorful theme library
        await _captureAppStill(
          tester,
          name: 'skin',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          prepare: (c) => openSkin(c, SkinTab.theme),
          afterOpen: (_) async {
            final builtInTab = find.textContaining(RegExp(r'^内置 \d'));
            if (builtInTab.evaluate().isNotEmpty) {
              await tester.tap(builtInTab.last, warnIfMissed: false);
              await _settle(tester, 8);
            }
          },
        );

        // 7. editor-desktop (1280x800, 2x)
        await _captureAppStill(
          tester,
          name: 'editor-desktop',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          prepare: (c) => openSkin(c, SkinTab.theme),
          afterOpen: (_) async {
            await tester.tap(find.bySemanticsLabel('编辑主题').last);
            await _settle(tester, 8);
            // Switch editor preview to mobile keyboard on PC to demonstrate
            // cross-platform editing preview.
            final mobileBtn = find.text('移动端');
            if (mobileBtn.evaluate().isNotEmpty) {
              await tester.tap(mobileBtn.last, warnIfMissed: false);
              await _settle(tester, 8);
            }
            if (brightness == Brightness.dark) {
              final darkBtn = find.text('深色');
              if (darkBtn.evaluate().isNotEmpty) {
                await tester.tap(darkBtn.last, warnIfMissed: false);
                await _settle(tester, 8);
              }
            }
            final bgCategory = find.text('全局与按键');
            if (bgCategory.evaluate().isNotEmpty) {
              await tester.tap(bgCategory.last, warnIfMissed: false);
              await _settle(tester, 6);
            }
          },
        );

        // 8. editor-phone (390x844, 3x)
        await _captureAppStill(
          tester,
          name: 'editor-phone',
          brightness: brightness,
          platform: BridgePlatform.ios,
          logicalSize: const Size(390, 844),
          pixelRatio: 3,
          page: AppPage.skin,
          prepare: (c) {
            c.core.phone = true;
            openSkin(c, SkinTab.theme);
          },
          afterOpen: (_) async {
            await tester.tap(find.bySemanticsLabel('编辑主题').last);
            await _settle(tester, 8);
            if (brightness == Brightness.dark) {
              final darkBtn = find.text('深色');
              if (darkBtn.evaluate().isNotEmpty) {
                await tester.tap(darkBtn.last, warnIfMissed: false);
                await _settle(tester, 8);
              }
            }
          },
        );

        // 9. layout-editor (1280x800, 2x) — one key selected
        await _captureAppStill(
          tester,
          name: 'layout-editor',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          prepare: (c) => openSkin(c, SkinTab.keyboard),
          afterOpen: (c) async {
            final ctx = tester.element(find.byType(PageScaffold).last);
            unawaited(openKeyboardEditor(ctx, c, id: 'keytao.keytao30'));
            await _settle(tester, 8);
            final keyTarget = find.byKey(
              const ValueKey('keyboard-editable-key-1-1'),
            );
            if (keyTarget.evaluate().isNotEmpty) {
              await tester.tap(keyTarget.first);
              await _settle(tester, 6);
            }
          },
        );

        // 10. ai (1280x800, 2x) — signed-in Pro, prediction ON, workbench result
        await _captureAppStill(
          tester,
          name: 'ai',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.ai,
          withAi: true,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('ai-workbench-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, _sampleAiInput);
              await _settle(tester, 4);
              await tester.tap(
                find.byKey(const ValueKey('ai-workbench-submit')),
              );
              await _settle(tester, 8);
            }
          },
        );
      }, skip: !shotsEnabled || !_shouldRun('stills'));
    }
  });

  group('readme hero', () {
    for (final brightness in Brightness.values) {
      testWidgets('compose hero (${brightness.name})', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        _installChannelMocks(tester);

        final dark = brightness == Brightness.dark;
        final mode = brightness.name;
        final desktopBytes = File(
          '$_outRoot/stills/desktop-$mode.png',
        ).readAsBytesSync();
        final phoneBytes = File(
          '$_outRoot/stills/phone-$mode.png',
        ).readAsBytesSync();
        final candidateBytes = File(
          '$_outRoot/stills/candidate-$mode.png',
        ).readAsBytesSync();
        final logoBytes = File(_logoPath).readAsBytesSync();

        const logical = Size(1140, 720);
        const scale = 2.0; // 2280 x 1440 exact
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view
          ..devicePixelRatio = scale
          ..physicalSize = Size(logical.width * scale, logical.height * scale);
        tester.platformDispatcher.platformBrightnessTestValue = brightness;

        final desktopImg = MemoryImage(desktopBytes);
        final phoneImg = MemoryImage(phoneBytes);
        final candidateImg = MemoryImage(candidateBytes);
        final logoImg = MemoryImage(logoBytes);

        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          final ctx = tester.element(find.byType(SizedBox));
          await Future.wait([
            precacheImage(desktopImg, ctx),
            precacheImage(phoneImg, ctx),
            precacheImage(candidateImg, ctx),
            precacheImage(logoImg, ctx),
          ]);
        });

        await tester.pumpWidget(
          RepaintBoundary(
            key: _boundaryKey,
            child: KeyTaoTheme(
              platform: BridgePlatform.macOs,
              scheme: dark ? UiColorSchemeDto.dark : UiColorSchemeDto.light,
              home: _HeroStage(
                dark: dark,
                logo: logoImg,
                desktop: desktopImg,
                phone: phoneImg,
                candidate: candidateImg,
              ),
            ),
          ),
        );
        await _settle(tester, 4);
        expect(tester.takeException(), isNull);
        final bytes = await _capturePngBytes(tester, pixelRatio: scale);
        _writePng(
          dark ? 'hero/showcase-dark.png' : 'hero/showcase.png',
          bytes,
        );
        await _cleanupWidgetTree(tester);
      }, skip: !shotsEnabled || !_shouldRun('hero'));
    }
  });

  group('readme animations', () {
    testWidgets('press-effects animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _createSkinCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.ios, core);
      try {
        const size = Size(720, 408);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        const combos = [
          (
            body: 'bounce',
            bodyLabel: '回弹',
            overlay: 'ring',
            overlayLabel: '光环',
            neighbors: 'avoid',
            neighborsLabel: '避让',
            accent: '#2563EB',
          ),
          (
            body: 'jelly',
            bodyLabel: '果冻',
            overlay: 'confetti',
            overlayLabel: '彩纸',
            neighbors: 'domino',
            neighborsLabel: '多米诺',
            accent: '#E11D48',
          ),
          (
            body: 'glow',
            bodyLabel: '光晕',
            overlay: 'stars',
            overlayLabel: '星星',
            neighbors: 'shrink',
            neighborsLabel: '收缩',
            accent: '#7C3AED',
          ),
          (
            body: 'ripple',
            bodyLabel: '涟漪',
            overlay: 'wave',
            overlayLabel: '波纹',
            neighbors: 'shake',
            neighborsLabel: '晃动',
            accent: '#0D9488',
          ),
        ];

        // Typing "shur" ("输入") across central keys so neighbors & bursts
        // remain well inside the keyboard frame.
        const strokes = [
          (
            key: (1, 1), // s
            candidates: [
              (text: '是', comment: ''),
              (text: '时', comment: ''),
              (text: '说', comment: ''),
              (text: '上', comment: ''),
              (text: '十', comment: ''),
            ],
          ),
          (
            key: (1, 5), // h
            candidates: [
              (text: '输', comment: ''),
              (text: '事', comment: ''),
              (text: '手', comment: ''),
              (text: '书', comment: ''),
              (text: '数', comment: ''),
            ],
          ),
          (
            key: (0, 6), // u
            candidates: [
              (text: '输入', comment: ''),
              (text: '书本', comment: ''),
              (text: '数据', comment: ''),
              (text: '熟悉', comment: ''),
              (text: '舒服', comment: ''),
            ],
          ),
          (
            key: (0, 3), // r
            candidates: [
              (text: '输入法', comment: ''),
              (text: '输入', comment: ''),
              (text: '自然', comment: ''),
              (text: '舒畅', comment: ''),
              (text: '书房', comment: ''),
            ],
          ),
        ];

        final state = ValueNotifier<_PressDemoState>(
          _PressDemoState(
            comboIndex: 0,
            bodyLabel: combos[0].bodyLabel,
            overlayLabel: combos[0].overlayLabel,
            neighborsLabel: combos[0].neighborsLabel,
            accent: combos[0].accent,
            theme: _themeWithPressFx(
              core,
              body: combos[0].body,
              overlay: combos[0].overlay,
              neighbors: combos[0].neighbors,
              accent: combos[0].accent,
            ),
            candidates: strokes[0].candidates,
            demoNonce: 0,
            focusedKey: strokes[0].key,
          ),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            scheme: UiColorSchemeDto.light,
            home: RepaintBoundary(
              key: _boundaryKey,
              child: ValueListenableBuilder<_PressDemoState>(
                valueListenable: state,
                builder: (context, s, _) => _PressFxStage(
                  controller: c,
                  state: s,
                  comboCount: combos.length,
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 4);

        const step = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/press-effects');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;
        var nonce = 0;

        Future<void> captureFrame() async {
          final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
          hashes.add(_fnv1a64(bytes));
          final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
          File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
          frameIndex++;
        }

        for (var ci = 0; ci < combos.length; ci++) {
          final combo = combos[ci];
          final theme = _themeWithPressFx(
            core,
            body: combo.body,
            overlay: combo.overlay,
            neighbors: combo.neighbors,
            accent: combo.accent,
          );
          for (var si = 0; si < strokes.length; si++) {
            final stroke = strokes[si];
            nonce++;
            state.value = _PressDemoState(
              comboIndex: ci,
              bodyLabel: combo.bodyLabel,
              overlayLabel: combo.overlayLabel,
              neighborsLabel: combo.neighborsLabel,
              accent: combo.accent,
              theme: theme,
              candidates: stroke.candidates,
              demoNonce: nonce,
              focusedKey: stroke.key,
            );
            // Trigger didUpdateWidget + post-frame demoPress.
            await tester.pump();
            // 9 frames x 40ms = 360ms per key; last key of combo settles 14 frames (560ms).
            final ticks = si == strokes.length - 1 ? 14 : 9;
            for (var t = 0; t < ticks; t++) {
              await tester.pump(step);
              await captureFrame();
            }
          }
        }

        expect(tester.takeException(), isNull);
        // Prove animations actually moved across frames.
        // ignore: avoid_print
        print(
          'press-effects: captured $frameIndex frames, ${hashes.length} distinct',
        );
        expect(hashes.length, greaterThan(60));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('press-effects'));

    testWidgets('theme-editing animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _createSkinCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.macOs, core);
      try {
        const size = Size(740, 476);
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        final baseSource =
            jsonDecode(jsonEncode(core.find('keytao.standard').source))
                as Map<String, dynamic>;

        Map<String, dynamic> buildResolved(_ThemeEditFrame f) {
          final src = jsonDecode(jsonEncode(baseSource)) as Map<String, dynamic>;
          final common = Map<String, dynamic>.from(
            (src['common'] as Map?) ?? const {},
          );
          common['accentColor'] = f.accent;
          common['cornerRadius'] = f.radius;
          src['common'] = common;
          final look = core.resolve(src, false);

          // Corner radius on both PC panel/candidate and mobile keys.
          (look['panel'] as Map)['cornerRadius'] = f.radius;
          (look['candidate'] as Map)['cornerRadius'] = (f.radius * 0.65).clamp(
            2.0,
            16.0,
          );
          final kb = (look['mobile'] as Map)['keyboard'] as Map;
          final key = kb['key'] as Map;
          key['cornerRadius'] = (f.radius * 0.6).clamp(2.0, 18.0);

          // Key shadow depth & blur.
          key['shadowOffsetY'] = f.shadowOffsetY;
          key['shadowBlur'] = f.shadowBlur;
          key['shadowColor'] = {
            'red': 15,
            'green': 23,
            'blue': 42,
            'alpha': f.shadowAlpha,
          };

          // Font size on both PC candidates and mobile keys.
          final font = look['font'] as Map;
          font['effectiveFamily'] ??= '.AppleSystemUIFont';
          final basePcSize = (font['size'] as num).toDouble();
          final scale = f.fontSize / basePcSize;
          font['size'] = f.fontSize;
          font['labelSize'] = ((font['labelSize'] as num) * scale).toDouble();
          font['commentSize'] = ((font['commentSize'] as num) * scale)
              .toDouble();
          font['preeditSize'] = ((font['preeditSize'] as num) * scale)
              .toDouble();
          key['fontScale'] = f.keyFontScale;
          ((look['mobile'] as Map)['candidateBar'] as Map)['fontScale'] =
              f.keyFontScale;

          // Background picture on both desktop panel and mobile keyboard.
          if (f.backgroundId != null) {
            (look['panel'] as Map)['backgroundImage'] = f.backgroundId;
            (look['panel'] as Map)['background'] = {
              'red': 255,
              'green': 255,
              'blue': 255,
              'alpha': 220,
            };
            kb['backgroundImage'] = f.backgroundId;
            kb['backgroundOpacity'] = 0.88;
            kb['background'] = {
              'red': 240,
              'green': 246,
              'blue': 255,
              'alpha': 235,
            };
            key['background'] = {
              'red': 255,
              'green': 255,
              'blue': 255,
              'alpha': 218,
            };
          }
          return look;
        }

        // Build smooth keyframe timeline covering all 5 edits from MANIFEST.md.
        final frames = <_ThemeEditFrame>[];

        void hold(_ThemeEditFrame f, int count) {
          for (var i = 0; i < count; i++) {
            frames.add(f);
          }
        }

        void tween(_ThemeEditFrame a, _ThemeEditFrame b, int count) {
          for (var i = 1; i <= count; i++) {
            final t = _smoothstep(i / count);
            frames.add(
              _ThemeEditFrame(
                stepIndex: b.stepIndex,
                label: b.label,
                detail: b.detail,
                accent: _lerpHex(a.accent, b.accent, t),
                radius: _lerpDouble(a.radius, b.radius, t),
                shadowOffsetY: _lerpDouble(a.shadowOffsetY, b.shadowOffsetY, t),
                shadowBlur: _lerpDouble(a.shadowBlur, b.shadowBlur, t),
                shadowAlpha: _lerpDouble(
                  a.shadowAlpha.toDouble(),
                  b.shadowAlpha.toDouble(),
                  t,
                ).round(),
                fontSize: _lerpDouble(a.fontSize, b.fontSize, t),
                keyFontScale: _lerpDouble(a.keyFontScale, b.keyFontScale, t),
                backgroundId: t >= 0.5 ? b.backgroundId : a.backgroundId,
                sliderValue: _lerpDouble(a.sliderValue, b.sliderValue, t),
              ),
            );
          }
        }

        const start = _ThemeEditFrame(
          stepIndex: 0,
          label: '强调色',
          detail: '#2563EB · 默认蓝',
          accent: '#2563EB',
          radius: 12,
          shadowOffsetY: 1,
          shadowBlur: 1,
          shadowAlpha: 38,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.25,
        );
        const accentTeal = _ThemeEditFrame(
          stepIndex: 0,
          label: '强调色',
          detail: '#0F766E · 青瓷绿',
          accent: '#0F766E',
          radius: 12,
          shadowOffsetY: 1,
          shadowBlur: 1,
          shadowAlpha: 38,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.55,
        );
        const accentRose = _ThemeEditFrame(
          stepIndex: 0,
          label: '强调色',
          detail: '#DB2777 · 樱莓红',
          accent: '#DB2777',
          radius: 12,
          shadowOffsetY: 1,
          shadowBlur: 1,
          shadowAlpha: 38,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.85,
        );
        const radiusBig = _ThemeEditFrame(
          stepIndex: 1,
          label: '圆角',
          detail: '24 px',
          accent: '#DB2777',
          radius: 24,
          shadowOffsetY: 1,
          shadowBlur: 1,
          shadowAlpha: 38,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.9,
        );
        const radiusMid = _ThemeEditFrame(
          stepIndex: 1,
          label: '圆角',
          detail: '14 px',
          accent: '#DB2777',
          radius: 14,
          shadowOffsetY: 1,
          shadowBlur: 1,
          shadowAlpha: 38,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.5,
        );
        const shadowDeep = _ThemeEditFrame(
          stepIndex: 2,
          label: '按键阴影',
          detail: '偏移 4 px · 模糊 8 px',
          accent: '#DB2777',
          radius: 14,
          shadowOffsetY: 4,
          shadowBlur: 8,
          shadowAlpha: 135,
          fontSize: 17,
          keyFontScale: 1.0,
          backgroundId: null,
          sliderValue: 0.92,
        );
        const fontLarge = _ThemeEditFrame(
          stepIndex: 3,
          label: '字号',
          detail: '22 号 · 键帽 122%',
          accent: '#DB2777',
          radius: 14,
          shadowOffsetY: 3.5,
          shadowBlur: 6,
          shadowAlpha: 110,
          fontSize: 22,
          keyFontScale: 1.22,
          backgroundId: null,
          sliderValue: 0.85,
        );
        const fontSettle = _ThemeEditFrame(
          stepIndex: 3,
          label: '字号',
          detail: '18 号 · 键帽 106%',
          accent: '#0F766E',
          radius: 14,
          shadowOffsetY: 3.0,
          shadowBlur: 5,
          shadowAlpha: 95,
          fontSize: 18,
          keyFontScale: 1.06,
          backgroundId: null,
          sliderValue: 0.48,
        );
        const bgDune = _ThemeEditFrame(
          stepIndex: 4,
          label: '背景图',
          detail: '沙丘 · 双端同步生效',
          accent: '#B45309',
          radius: 14,
          shadowOffsetY: 2.5,
          shadowBlur: 5,
          shadowAlpha: 85,
          fontSize: 18,
          keyFontScale: 1.06,
          backgroundId: 'dune-light',
          sliderValue: 0.7,
        );
        const bgInk = _ThemeEditFrame(
          stepIndex: 4,
          label: '背景图',
          detail: '雾山 · 双端同步生效',
          accent: '#2563EB',
          radius: 14,
          shadowOffsetY: 2.5,
          shadowBlur: 5,
          shadowAlpha: 85,
          fontSize: 18,
          keyFontScale: 1.06,
          backgroundId: 'ink-mist',
          sliderValue: 1.0,
        );

        hold(start, 8);
        tween(start, accentTeal, 12);
        hold(accentTeal, 7);
        tween(accentTeal, accentRose, 12);
        hold(accentRose, 6);
        tween(accentRose, radiusBig, 14);
        hold(radiusBig, 8);
        tween(radiusBig, radiusMid, 10);
        tween(radiusMid, shadowDeep, 14);
        hold(shadowDeep, 10);
        tween(shadowDeep, fontLarge, 14);
        hold(fontLarge, 9);
        tween(fontLarge, fontSettle, 10);
        hold(bgDune, 16);
        hold(bgInk, 18);

        final current = ValueNotifier<_ThemeEditFrame>(frames.first);
        addTearDown(current.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.macOs,
            scheme: UiColorSchemeDto.light,
            home: RepaintBoundary(
              key: _boundaryKey,
              child: ValueListenableBuilder<_ThemeEditFrame>(
                valueListenable: current,
                builder: (context, f, _) => _ThemeEditingStage(
                  controller: c,
                  frame: f,
                  resolvedTheme: buildResolved(f),
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 4);

        final outDir = Directory('$_outRoot/demo/theme-editing');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        for (var i = 0; i < frames.length; i++) {
          current.value = frames[i];
          await tester.pump(const Duration(milliseconds: 40));
          final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
          hashes.add(_fnv1a64(bytes));
          final name = 'frame_${i.toString().padLeft(4, '0')}.png';
          File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
        }

        expect(tester.takeException(), isNull);
        // ignore: avoid_print
        print(
          'theme-editing: captured ${frames.length} frames, ${hashes.length} distinct',
        );
        expect(hashes.length, greaterThan(45));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('theme-editing'));

    testWidgets('ai animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _createSkinCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.ios, core, withAi: true);
      try {
        const size = Size(720, 436);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        final allMobile = showcaseFeaturesFor(BridgePlatform.ios);
        ShowcaseFeatureSpec pick(ShowcaseDemoKind kind) =>
            allMobile.firstWhere((f) => f.demo == kind);

        // Order from MANIFEST.md: 联想, 纠错, 翻译 (边输边译), 润色
        final sequence = [
          (tag: '联想', spec: pick(ShowcaseDemoKind.mobilePredict)),
          (tag: '纠错', spec: pick(ShowcaseDemoKind.mobileCorrection)),
          (tag: '翻译', spec: pick(ShowcaseDemoKind.mobileLiveTranslate)),
          (tag: '润色', spec: pick(ShowcaseDemoKind.mobileTransform)),
        ];

        final resolvedTheme = core.resolve(
          core.find('keytao.standard').source,
          false,
        );

        final state = ValueNotifier<_AiAnimState>(
          const _AiAnimState(featureIndex: 0, step: 0, progress: 0),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            scheme: UiColorSchemeDto.light,
            home: RepaintBoundary(
              key: _boundaryKey,
              child: ValueListenableBuilder<_AiAnimState>(
                valueListenable: state,
                builder: (context, s, _) => _AiShowcaseStage(
                  controller: c,
                  sequence: sequence,
                  state: s,
                  resolvedTheme: resolvedTheme,
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 4);

        const stepDuration = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/ai');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;
        const stepFrames = [10, 12, 14, 14]; // 50 frames (2.0s) per feature

        for (var fi = 0; fi < sequence.length; fi++) {
          for (var si = 0; si < 4; si++) {
            final count = stepFrames[si];
            for (var k = 0; k < count; k++) {
              state.value = _AiAnimState(
                featureIndex: fi,
                step: si,
                progress: (k + 1) / count,
              );
              await tester.pump(stepDuration);
              final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
              hashes.add(_fnv1a64(bytes));
              final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
              File(
                '${outDir.path}/$name',
              ).writeAsBytesSync(bytes, flush: true);
              frameIndex++;
            }
          }
        }

        expect(tester.takeException(), isNull);
        // ignore: avoid_print
        print(
          'ai: captured $frameIndex frames, ${hashes.length} distinct',
        );
        expect(hashes.length, greaterThan(80));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('ai'));
  });
}

Map<String, dynamic> _themeWithPressFx(
  SkinCore core, {
  required String body,
  required String overlay,
  required String neighbors,
  required String accent,
}) {
  final src =
      jsonDecode(jsonEncode(core.find('keytao.standard').source))
          as Map<String, dynamic>;
  final common = Map<String, dynamic>.from((src['common'] as Map?) ?? const {});
  common['accentColor'] = accent;
  src['common'] = common;
  final resolved = core.resolve(src, false);
  final key = ((resolved['mobile'] as Map)['keyboard'] as Map)['key'] as Map;
  key['pressEffect'] = body;
  key['pressOverlay'] = overlay;
  key['pressNeighbors'] = neighbors;
  key['pressDuration'] = 200;
  key['pressEffectColor'] = _hexRgba(accent);
  return resolved;
}

Map<String, int> _hexRgba(String hex) {
  final v = int.parse(hex.substring(1).padRight(8, 'F'), radix: 16);
  return {
    'red': (v >> 24) & 255,
    'green': (v >> 16) & 255,
    'blue': (v >> 8) & 255,
    'alpha': v & 255,
  };
}

double _smoothstep(double t) => t * t * (3 - 2 * t);
double _lerpDouble(double a, double b, double t) => a + (b - a) * t;

String _lerpHex(String a, String b, double t) {
  final ca = _hexRgba(a);
  final cb = _hexRgba(b);
  int mix(String k) =>
      (ca[k]! + (cb[k]! - ca[k]!) * t).round().clamp(0, 255);
  return '#${mix('red').toRadixString(16).padLeft(2, '0')}'
          '${mix('green').toRadixString(16).padLeft(2, '0')}'
          '${mix('blue').toRadixString(16).padLeft(2, '0')}'
      .toUpperCase();
}

// ---------------------------------------------------------------------------
// Hero composition (1140 x 720 logical -> 2280 x 1440 @ 2x)
// ---------------------------------------------------------------------------

class _HeroStage extends StatelessWidget {
  const _HeroStage({
    required this.dark,
    required this.logo,
    required this.desktop,
    required this.phone,
    required this.candidate,
  });

  final bool dark;
  final ImageProvider logo;
  final ImageProvider desktop;
  final ImageProvider phone;
  final ImageProvider candidate;

  @override
  Widget build(BuildContext context) {
    final bgTop = dark ? const Color(0xFF0D1321) : const Color(0xFFF2F6FC);
    final bgMid = dark ? const Color(0xFF131D31) : const Color(0xFFE7EFFA);
    final bgBot = dark ? const Color(0xFF0E1626) : const Color(0xFFEDF2FA);
    final titleColor = dark ? const Color(0xFFF3F6FC) : const Color(0xFF0F172A);
    final subtitleColor = dark
        ? const Color(0xFF9FB0CB)
        : const Color(0xFF475569);
    final frameBorder = dark
        ? const Color(0x38CBD5E1)
        : const Color(0x280F172A);
    final shadowColor = dark
        ? const Color(0xA6000000)
        : const Color(0x260F172A);
    final glowColor = dark
        ? const Color(0x223B82F6)
        : const Color(0x1E2563EB);

    return Container(
      width: 1140,
      height: 720,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [bgTop, bgMid, bgBot],
          stops: const [0, 0.52, 1],
        ),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Subtle ambient glow behind the desktop and phone windows.
          Positioned(
            left: 160,
            top: -120,
            width: 680,
            height: 680,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [glowColor, glowColor.withValues(alpha: 0)],
                ),
              ),
            ),
          ),
          Positioned(
            right: -60,
            bottom: -140,
            width: 520,
            height: 520,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    (dark
                        ? const Color(0x1E0EA5E9)
                        : const Color(0x180284C7)),
                    const Color(0x00000000),
                  ],
                ),
              ),
            ),
          ),

          // Header wordmark (readable at 840 px GitHub width, no version number).
          Positioned(
            left: 52,
            top: 34,
            right: 52,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 58,
                  height: 58,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: [
                      BoxShadow(
                        color: shadowColor,
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Image(
                      image: logo,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                ),
                const SizedBox(width: 18),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'KeyTao 输入法',
                      style: TextStyle(
                        fontSize: 38,
                        height: 1.12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.4,
                        color: titleColor,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '一套输入法，五个系统',
                      style: TextStyle(
                        fontSize: 19,
                        height: 1.25,
                        fontWeight: FontWeight.w500,
                        color: subtitleColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Main desktop window (straight, crisp shadow & subtle border).
          Positioned(
            left: 52,
            top: 132,
            width: 848,
            height: 530,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: frameBorder, width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: shadowColor,
                    blurRadius: 42,
                    offset: const Offset(0, 20),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(15),
                child: Image(
                  image: desktop,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
          ),

          // Phone overlapping the desktop window on the right.
          Positioned(
            right: 48,
            top: 108,
            width: 266,
            height: 576,
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: dark
                    ? const Color(0xFF1E2635)
                    : const Color(0xFFFFFFFF),
                borderRadius: BorderRadius.circular(32),
                border: Border.all(color: frameBorder, width: 1.4),
                boxShadow: [
                  BoxShadow(
                    color: shadowColor,
                    blurRadius: 44,
                    offset: const Offset(-6, 22),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(26),
                child: Image(
                  image: phone,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
          ),

          // Desktop candidate panel floating cleanly in front.
          Positioned(
            left: 112,
            bottom: 30,
            height: 112,
            child: Image(
              image: candidate,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.high,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Animation 1: Press effects stage (720 x 408)
// ---------------------------------------------------------------------------

class _PressDemoState {
  const _PressDemoState({
    required this.comboIndex,
    required this.bodyLabel,
    required this.overlayLabel,
    required this.neighborsLabel,
    required this.accent,
    required this.theme,
    required this.candidates,
    required this.demoNonce,
    required this.focusedKey,
  });

  final int comboIndex;
  final String bodyLabel;
  final String overlayLabel;
  final String neighborsLabel;
  final String accent;
  final Map<String, dynamic> theme;
  final List<({String text, String comment})> candidates;
  final int demoNonce;
  final (int, int) focusedKey;
}

class _PressFxStage extends StatelessWidget {
  const _PressFxStage({
    required this.controller,
    required this.state,
    required this.comboCount,
  });

  final _ReadmeController controller;
  final _PressDemoState state;
  final int comboCount;

  @override
  Widget build(BuildContext context) {
    final accent = Color(
      int.parse(state.accent.substring(1), radix: 16) | 0xFF000000,
    );
    return Container(
      width: 720,
      height: 408,
      padding: const EdgeInsets.all(10),
      color: const Color(0xFF1B2333),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFFF4F7FC),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFFD6E0EE)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
        child: Column(
          children: [
            Row(
              children: [
                _fxChip('键帽特效', state.bodyLabel, accent),
                const SizedBox(width: 8),
                _fxChip('叠加特效', state.overlayLabel, accent),
                const SizedBox(width: 8),
                _fxChip('邻键特效', state.neighborsLabel, accent),
                const Spacer(),
                Row(
                  spacing: 6,
                  children: [
                    for (var i = 0; i < comboCount; i++)
                      Container(
                        width: i == state.comboIndex ? 18 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: i == state.comboIndex
                              ? accent
                              : const Color(0xFFCBD5E1),
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Center(
                child: Container(
                  width: 390,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x220F172A),
                        blurRadius: 24,
                        offset: Offset(0, 10),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                        size: const Size(390, 844),
                        disableAnimations: false,
                      ),
                      child: CandidatePanelPreview(
                        userRoot: _userRoot,
                        fontCatalog: SystemFontCatalog.forController(
                          controller,
                        ),
                        theme: state.theme,
                        orientation: PanelOrientationDto.horizontal,
                        showPreedit: false,
                        candidateCount: 5,
                        candidates: state.candidates,
                        keyboard: true,
                        showKeyboardCandidates: true,
                        editorPreview: true,
                        pressFxDemoNonce: state.demoNonce,
                        focusedPreviewKey: state.focusedKey,
                        keyboardSettings: controller.androidSettings,
                        spaceVoiceAvailable: false,
                        keyboardSchemeName: '键道6',
                        keyboardLogo: SchemaLogo(
                          controller: controller,
                          size: 28,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _fxChip(String label, String value, Color accent) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      color: const Color(0xFFFFFFFF),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: accent.withValues(alpha: 0.28)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ',
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: Color(0xFF64748B),
          ),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: accent,
          ),
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------------------
// Animation 2: Theme editing stage (740 x 476)
// ---------------------------------------------------------------------------

class _ThemeEditFrame {
  const _ThemeEditFrame({
    required this.stepIndex,
    required this.label,
    required this.detail,
    required this.accent,
    required this.radius,
    required this.shadowOffsetY,
    required this.shadowBlur,
    required this.shadowAlpha,
    required this.fontSize,
    required this.keyFontScale,
    required this.backgroundId,
    required this.sliderValue,
  });

  final int stepIndex;
  final String label;
  final String detail;
  final String accent;
  final double radius;
  final double shadowOffsetY;
  final double shadowBlur;
  final int shadowAlpha;
  final double fontSize;
  final double keyFontScale;
  final String? backgroundId;
  final double sliderValue;
}

class _ThemeEditingStage extends StatelessWidget {
  const _ThemeEditingStage({
    required this.controller,
    required this.frame,
    required this.resolvedTheme,
  });

  final _ReadmeController controller;
  final _ThemeEditFrame frame;
  final Map<String, dynamic> resolvedTheme;

  static const _steps = ['强调色', '圆角', '按键阴影', '字号', '背景图'];

  @override
  Widget build(BuildContext context) {
    final accent = Color(
      int.parse(frame.accent.substring(1), radix: 16) | 0xFF000000,
    );
    return Container(
      width: 740,
      height: 476,
      padding: const EdgeInsets.all(10),
      color: const Color(0xFF1B2333),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFFF4F7FC),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFFD6E0EE)),
        ),
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Step pills + active control bar
            Row(
              children: [
                for (var i = 0; i < _steps.length; i++) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: i == frame.stepIndex
                          ? accent
                          : const Color(0xFFFFFFFF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: i == frame.stepIndex
                            ? accent
                            : const Color(0xFFDCE4F0),
                      ),
                    ),
                    child: Text(
                      _steps[i],
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: i == frame.stepIndex
                            ? const Color(0xFFFFFFFF)
                            : const Color(0xFF475569),
                      ),
                    ),
                  ),
                  if (i < _steps.length - 1) const SizedBox(width: 6),
                ],
                const Spacer(),
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: accent,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  frame.detail,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF1E293B),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            // Mini slider bar reflecting live edit progress
            SizedBox(
              height: 4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    const ColoredBox(color: Color(0xFFE2E8F0)),
                    FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: frame.sliderValue.clamp(0.05, 1.0),
                      child: ColoredBox(color: accent),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            // Desktop candidate preview
            Container(
              height: 92,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: const Color(0xFFFFFFFF),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Row(
                children: [
                  const SizedBox(
                    width: 64,
                    child: Text(
                      'PC 候选',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: CandidatePanelPreview(
                          userRoot: _userRoot,
                          fontCatalog: SystemFontCatalog.forController(
                            controller,
                          ),
                          theme: resolvedTheme,
                          orientation: PanelOrientationDto.horizontal,
                          maxPanelWidth: 560,
                          showPreedit: true,
                          preedit: 'v',
                          candidateCount: 5,
                          candidates: controller.candidatePreviewCandidates,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // Mobile keyboard preview
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFFFFF),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 64,
                      child: Text(
                        '手机键盘',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF64748B),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.contain,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: SizedBox(
                              width: 390,
                              child: MediaQuery(
                                data: MediaQuery.of(
                                  context,
                                ).copyWith(size: const Size(390, 844)),
                                child: CandidatePanelPreview(
                                  userRoot: _userRoot,
                                  fontCatalog: SystemFontCatalog.forController(
                                    controller,
                                  ),
                                  theme: resolvedTheme,
                                  orientation: PanelOrientationDto.horizontal,
                                  showPreedit: false,
                                  candidateCount: 5,
                                  candidates:
                                      controller.candidatePreviewCandidates,
                                  keyboard: true,
                                  showKeyboardCandidates: true,
                                  editorPreview: true,
                                  keyboardSettings: controller.androidSettings,
                                  spaceVoiceAvailable: false,
                                  keyboardSchemeName: '键道6',
                                  keyboardLogo: SchemaLogo(
                                    controller: controller,
                                    size: 28,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Animation 3: AI four functions stage (720 x 436)
// ---------------------------------------------------------------------------

class _AiAnimState {
  const _AiAnimState({
    required this.featureIndex,
    required this.step,
    required this.progress,
  });

  final int featureIndex;
  final int step;
  final double progress;
}

class _AiShowcaseStage extends StatelessWidget {
  const _AiShowcaseStage({
    required this.controller,
    required this.sequence,
    required this.state,
    required this.resolvedTheme,
  });

  final _ReadmeController controller;
  final List<({String tag, ShowcaseFeatureSpec spec})> sequence;
  final _AiAnimState state;
  final Map<String, dynamic> resolvedTheme;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tokens = ShowcaseThemeTokens.fromResolved(
      resolvedTheme,
      palette: palette,
      userRoot: _userRoot,
    );
    final active = sequence[state.featureIndex];

    return Container(
      width: 720,
      height: 436,
      padding: const EdgeInsets.all(10),
      color: const Color(0xFF1B2333),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFFF4F7FC),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFFD6E0EE)),
        ),
        padding: const EdgeInsets.all(16),
        child: Row(
          spacing: 16,
          children: [
            // Left: 4-function menu + step progress
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    spacing: 8,
                    children: [
                      Icon(
                        AppIcons.sparkles,
                        size: 18,
                        color: palette.accentUi,
                      ),
                      const Text(
                        'KeyTao AI 输入助手',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  for (var i = 0; i < sequence.length; i++) ...[
                    _featureRow(
                      context,
                      tag: sequence[i].tag,
                      spec: sequence[i].spec,
                      selected: i == state.featureIndex,
                      step: state.step,
                      progress: state.progress,
                    ),
                    if (i < sequence.length - 1) const SizedBox(height: 8),
                  ],
                  const Spacer(),
                  Text(
                    active.spec.stepLabels[state.step],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: palette.accentUi,
                    ),
                  ),
                ],
              ),
            ),
            // Right: real ShowcaseDemoScene (390 x 386) scaled slightly to fit 376px height
            Center(
              child: SizedBox(
                width: 378,
                height: 374,
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: ShowcaseDemoScene(
                    controller: controller,
                    spec: active.spec,
                    step: state.step,
                    tokens: tokens,
                    animate: true,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _featureRow(
    BuildContext context, {
    required String tag,
    required ShowcaseFeatureSpec spec,
    required bool selected,
    required int step,
    required double progress,
  }) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: selected ? const Color(0xFFFFFFFF) : const Color(0x88FFFFFF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: selected
              ? palette.accentUi.withValues(alpha: 0.45)
              : const Color(0xFFE2E8F0),
          width: selected ? 1.4 : 1,
        ),
        boxShadow: selected
            ? const [
                BoxShadow(
                  color: Color(0x120F172A),
                  blurRadius: 12,
                  offset: Offset(0, 4),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6,
        children: [
          Row(
            spacing: 8,
            children: [
              Icon(
                spec.icon,
                size: 16,
                color: selected ? palette.accentUi : const Color(0xFF64748B),
              ),
              Expanded(
                child: Text(
                  spec.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? const Color(0xFF0F172A)
                        : const Color(0xFF475569),
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: selected
                      ? palette.accentUi.withValues(alpha: 0.12)
                      : const Color(0xFFE2E8F0),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  tag,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: selected
                        ? palette.accentUi
                        : const Color(0xFF64748B),
                  ),
                ),
              ),
            ],
          ),
          if (selected)
            Row(
              spacing: 4,
              children: [
                for (var s = 0; s < 4; s++)
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: SizedBox(
                        height: 3.5,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            const ColoredBox(color: Color(0xFFE2E8F0)),
                            FractionallySizedBox(
                              alignment: Alignment.centerLeft,
                              widthFactor: s < step
                                  ? 1.0
                                  : s == step
                                  ? math.max(0.08, progress)
                                  : 0.0,
                              child: ColoredBox(color: palette.accentUi),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
