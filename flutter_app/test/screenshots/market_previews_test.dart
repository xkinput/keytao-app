// Renders online market preview pictures (themes and keyboards) using the
// App's real Rust bridge and real preview widgets.
//
// Skipped unless MARKET_PREVIEWS=1. Requires an isolated temporary HOME
// (refuses to run against a real user HOME unless CI=true or
// MARKET_PREVIEWS_HOME matches HOME).
//
// Inputs:
//   MARKET_PREVIEWS=1
//   MARKET_PREVIEWS_WORK=<path to work.json: [{id, kind, hash}]>
//   MARKET_PREVIEWS_OUT=<output folder>
//   MARKET_PREVIEWS_HOME=<isolated temp HOME when CI != true>
//   MARKET_PREVIEWS_LOCAL_THEMES=<optional local-only proof fixture JSON>
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/main.dart' show hostPlatform;
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show logoAsset;
import 'package:keytao/src/rust/api/core.dart' as core;
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_pictures.dart';
import 'package:keytao/src/ui/features/market/market_share_support.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart' show Theme;

import 'shots.dart';

final _enabled = Platform.environment['MARKET_PREVIEWS'] == '1';
const _serif = 'Preview Songti';
const _mono = 'Preview Menlo';
const _frame = ValueKey('market-preview-frame');
const _panelKey = ValueKey('candidate-panel-preview');

// Real engine output of 键道6 (first stroke of `_strokes` in market_themes_test.dart).
const _samplePreedit = 'j';
const _sampleCandidates = <({String text, String comment})>[
  (text: '就', comment: '⎵'),
  (text: '及', comment: ''),
  (text: '鸡', comment: ''),
  (text: '继续', comment: '~a'),
  (text: '结果', comment: '~i'),
  (text: '进', comment: '~b'),
];

const _knownLoadedFamilies = <String>{
  '.AppleSystemUIFont',
  'CupertinoSystemText',
  'Avenir Next',
  'Helvetica Neue',
  'JetBrains Mono',
  'Georgia',
  'serif',
  '.AppleSystemUIFontMonospaced',
  'Menlo',
  'Consolas',
  'monospace',
  'PingFang SC',
  'Heiti SC',
  'Songti SC',
  'Kaiti SC',
  'Yuanti SC',
  'Hiragino Sans GB',
  'LXGW WenKai',
  'Noto Sans SC',
  'Noto Serif SC',
  'Noto Sans CJK SC',
  'Noto Serif CJK SC',
  'Microsoft YaHei',
  _serif,
  _mono,
};

final _customPictureIdPattern = RegExp(r'^custom-[0-9a-f]{64}$');
final _itemIdPattern = RegExp(r'^[A-Za-z0-9_-]{8,64}$');

String _requireIsolatedHome() {
  final home = (Platform.environment['HOME'] ?? '').trim();
  if (home.isEmpty || !home.startsWith('/')) {
    throw StateError('HOME must be an absolute temporary directory');
  }
  final homeDir = Directory(home);
  if (!homeDir.existsSync()) {
    throw StateError('HOME must be an existing temporary directory ($home)');
  }
  final normalized = homeDir
      .resolveSymbolicLinksSync()
      .replaceAll(RegExp(r'/+$'), '');
  final user =
      (Platform.environment['USER'] ?? Platform.environment['LOGNAME'] ?? '')
          .trim();
  final realHomes = <String>{
    if (user.isNotEmpty) '/Users/$user',
    if (user.isNotEmpty) '/home/$user',
    '/root',
  };
  if (realHomes.contains(normalized)) {
    throw StateError(
      'Refusing to run against the real user HOME ($normalized)',
    );
  }
  final isCi = Platform.environment['CI'] == 'true';
  final rawExplicitHome = (Platform.environment['MARKET_PREVIEWS_HOME'] ?? '')
      .trim();
  final explicitHome =
      rawExplicitHome.isNotEmpty && Directory(rawExplicitHome).existsSync()
          ? Directory(rawExplicitHome)
              .resolveSymbolicLinksSync()
              .replaceAll(RegExp(r'/+$'), '')
          : rawExplicitHome.replaceAll(RegExp(r'/+$'), '');
  if (!isCi && explicitHome != normalized) {
    throw StateError(
      'Refusing to run without CI=true or MARKET_PREVIEWS_HOME matching isolated HOME',
    );
  }
  for (final existing in [
    '$normalized/Library/keytao',
    '$normalized/Library/Rime',
    '$normalized/Library/Application Support/ink.rea.keytao-app',
  ]) {
    if (Directory(existing).existsSync()) {
      throw StateError(
        'Refusing to run when HOME already contains App data ($existing)',
      );
    }
  }
  return normalized;
}

ExternalLibrary _testBridgeLibrary() {
  final dir = '${Directory.current.path}/build/native_assets';
  if (Platform.isMacOS) {
    DynamicLibrary.open(
      '${Directory.current.path}/../vendor/librime/macos-universal/lib/librime.1.dylib',
    );
    return ExternalLibrary.open('$dir/macos/libkeytao_app_bridge.dylib');
  }
  if (Platform.isLinux) {
    return ExternalLibrary.open('$dir/linux/libkeytao_app_bridge.so');
  }
  if (Platform.isWindows) {
    return ExternalLibrary.open('$dir/windows/keytao_app_bridge.dll');
  }
  throw UnsupportedError('No host test library for ${Platform.operatingSystem}');
}

Future<ByteData> _ttcFace(String path, int index) async {
  final bytes = ByteData.sublistView(await File(path).readAsBytes());
  bytes.setUint32(12, bytes.getUint32(12 + 4 * index));
  return bytes;
}

Future<void> _loadPreviewFonts() async {
  const symbols = '/System/Library/Fonts/Apple Symbols.ttf';
  if (File(symbols).existsSync()) {
    await (FontLoader('Apple Color Emoji')..addFont(_ttcFace(symbols, 0)))
        .load()
        .catchError((_) {});
  }
  const songti = '/System/Library/Fonts/Supplemental/Songti.ttc';
  if (File(songti).existsSync()) {
    for (final family in const [_serif, 'Songti SC']) {
      await (FontLoader(family)
            ..addFont(_ttcFace(songti, 6))
            ..addFont(_ttcFace(songti, 1)))
          .load()
          .catchError((_) {});
    }
  }
  const menlo = '/System/Library/Fonts/Menlo.ttc';
  if (File(menlo).existsSync()) {
    for (final family in const [_mono, 'Menlo']) {
      await (FontLoader(family)
            ..addFont(_ttcFace(menlo, 0))
            ..addFont(_ttcFace(menlo, 1)))
          .load()
          .catchError((_) {});
    }
  }
  // Characters of users' key hints that the fonts of the App do not have.
  for (final (family, file) in _symbolFonts) {
    final path = '/System/Library/Fonts/Supplemental/$file';
    if (File(path).existsSync()) {
      await (FontLoader(family)..addFont(
            File(path).readAsBytes().then(ByteData.sublistView),
          ))
          .load()
          .catchError((_) {});
    }
  }
  await loadShotFonts();
}

/// A system finds these by itself, a Flutter test does not.
const _symbolFonts = [
  ('Arial Unicode MS', 'Arial Unicode.ttf'),
  ('STIX Two Math', 'STIXTwoMath.otf'),
];

String _resolveFontFamily(String? raw) {
  final family = (raw ?? '').trim();
  if (family.isEmpty) return '.AppleSystemUIFont';
  if (family.contains('Songti')) return _serif;
  if (family.contains('Menlo') ||
      family.contains('Consolas') ||
      family.contains('Mono')) {
    return _mono;
  }
  if (_knownLoadedFamilies.contains(family)) return family;
  return '.AppleSystemUIFont';
}

Map<String, dynamic> _normalizeLookFonts(Map<String, dynamic> look) {
  final copy = jsonDecode(jsonEncode(look)) as Map<String, dynamic>;
  final font = copy['font'];
  if (font is Map<String, dynamic>) {
    final family = '${font['effectiveFamily'] ?? font['family'] ?? ''}';
    font['effectiveFamily'] = _resolveFontFamily(family);
    font['effectiveFile'] = null;
  }
  return copy;
}

class _PreviewController extends AppController {
  _PreviewController(BridgeInfo info) : super(info: info);

  @override
  String? get currentSchemaName => '键道6';

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) => _normalizeLookFonts(
    super.resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    ),
  );
}

class _WorkItem {
  const _WorkItem({
    required this.id,
    required this.kind,
    required this.hash,
  });

  final String id;
  final MarketKindDto kind;
  final String hash;
}

class _LoadedTarget {
  const _LoadedTarget({
    required this.id,
    required this.kind,
    required this.hash,
    required this.loaded,
    this.pictureDirs = const [],
  });

  final String id;
  final MarketKindDto kind;
  final String hash;
  final MarketLoadedItemDto loaded;
  final List<String> pictureDirs;
}

String _classifyMarketError(Object error) {
  if (error is MarketErrorDto) {
    return switch (error.code) {
      MarketErrorCodeDto.offline ||
      MarketErrorCodeDto.unavailable ||
      MarketErrorCodeDto.rateLimited ||
      MarketErrorCodeDto.notFound ||
      MarketErrorCodeDto.pictureMissing => 'later',
      MarketErrorCodeDto.invalid ||
      MarketErrorCodeDto.tooLarge ||
      MarketErrorCodeDto.needsAppUpdate ||
      MarketErrorCodeDto.textRejected ||
      MarketErrorCodeDto.forbidden ||
      MarketErrorCodeDto.unauthorized ||
      MarketErrorCodeDto.limitReached ||
      MarketErrorCodeDto.notDownloaded ||
      MarketErrorCodeDto.ownItem => 'invalid',
    };
  }
  return 'later';
}

Set<String> _backgroundIdsIn(List<Map<String, dynamic>> looks) {
  final ids = <String>{};
  for (final look in looks) {
    for (final raw in [
      (look['panel'] as Map?)?['backgroundImage'],
      ((look['mobile'] as Map?)?['keyboard'] as Map?)?['backgroundImage'],
    ]) {
      if (raw is String && raw.isNotEmpty) {
        ids.add(raw);
      }
    }
  }
  return ids;
}

List<String> _keyboardLayersIn(String previewLayoutJson) {
  final decoded = jsonDecode(previewLayoutJson);
  if (decoded is! Map<String, dynamic>) return const [];
  bool hasRows(String field) =>
      decoded[field] is List && (decoded[field] as List).isNotEmpty;
  return [
    if (hasRows('rows')) 'letters',
    if (hasRows('numberRows')) 'numbers',
    if (hasRows('symbolRows')) 'symbols',
  ];
}

void _copyBundledBackgrounds(String userRoot) {
  final source = Directory('../crates/keytao-theme/backgrounds');
  if (!source.existsSync()) return;
  final dest = Directory('$userRoot/theme-backgrounds')
    ..createSync(recursive: true);
  for (final entity in source.listSync()) {
    if (entity is File) {
      final name = entity.uri.pathSegments.last;
      entity.copySync('${dest.path}/$name');
    }
  }
}

Future<({String status, _LoadedTarget? target})> _fetchAndLoadWorkItem(
  _WorkItem work,
  String userRoot,
) async {
  try {
    final item = await marketGetItem(id: work.id);
    if (item.kind != work.kind ||
        item.contentHash.toLowerCase() != work.hash ||
        item.status == MarketItemStatusDto.hidden) {
      return (status: 'later', target: null);
    }
    final loaded = await marketLoad(item: item);
    if (loaded.contentHash.toLowerCase() != work.hash) {
      return (status: 'later', target: null);
    }
    final pictureDirs = <String>[];
    if (item.kind == MarketKindDto.theme && marketItemHasValidPictures(item)) {
      final pics = await marketLoadPictures(item: item, full: true);
      if (pics.dir.isNotEmpty) {
        pictureDirs.add(pics.dir);
      }
      final light = decodePreviewTheme(loaded.lightPreviewJson);
      final dark = decodePreviewTheme(loaded.darkPreviewJson);
      if (light == null || dark == null) {
        return (status: 'invalid', target: null);
      }
      for (final bgId in _backgroundIdsIn([light, dark])) {
        if (!_customPictureIdPattern.hasMatch(bgId)) continue;
        final resolved = themeBackgroundImage(
          userRoot,
          bgId,
          fallbackDirs: pictureDirs,
        );
        if (resolved == null || !resolved.file.existsSync()) {
          return (status: 'later', target: null);
        }
      }
    }
    return (
      status: 'ok',
      target: _LoadedTarget(
        id: work.id,
        kind: work.kind,
        hash: work.hash,
        loaded: loaded,
        pictureDirs: pictureDirs,
      ),
    );
  } catch (error) {
    return (status: _classifyMarketError(error), target: null);
  }
}

/// Test-only helper for local proof fixtures (when the public market has no
/// themes yet). Resolves local theme JSON via the real Rust bridge and returns
/// the same [_LoadedTarget] passed to [_renderTarget].
Future<_LoadedTarget> _loadLocalThemeTarget(Map<String, dynamic> spec) async {
  final id = spec['id'] as String;
  final themePath = spec['themePath'] as String;
  final picturesDir = (spec['picturesDir'] as String?) ?? '';
  final rawJson = await File(themePath).readAsString();
  final hash = sha256.convert(utf8.encode(rawJson)).toString();
  final light = core.resolveThemeEditorPreview(sourceJson: rawJson, dark: false);
  final dark = core.resolveThemeEditorPreview(sourceJson: rawJson, dark: true);
  return _LoadedTarget(
    id: id,
    kind: MarketKindDto.theme,
    hash: hash,
    loaded: MarketLoadedItemDto(
      kind: MarketKindDto.theme,
      contentHash: hash,
      fromCache: false,
      lightPreviewJson: light,
      darkPreviewJson: dark,
      pictureCacheDir: picturesDir.isEmpty ? null : picturesDir,
    ),
    pictureDirs: [if (picturesDir.isNotEmpty) picturesDir],
  );
}

Future<Map<String, List<int>>> _renderTarget(
  WidgetTester tester,
  _PreviewController app,
  _LoadedTarget target,
  String outDir,
) async {
  final itemOut = Directory('$outDir/${target.id}')..createSync(recursive: true);
  final files = <String, List<int>>{};

  Future<void> capture(String name) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final err = tester.takeException();
    if (err != null) {
      throw StateError('Widget exception while drawing ${target.id}/$name: $err');
    }
    final size = await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_frame),
      );
      final image = await boundary.toImage(pixelRatio: 2);
      final width = image.width;
      final height = image.height;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (data == null) {
        throw StateError('Failed to encode PNG for ${target.id}/$name');
      }
      File('${itemOut.path}/$name.png')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(data.buffer.asUint8List());
      return <int>[width, height];
    });
    files[name] = size!;
  }

  Widget stage(
    Widget child, {
    UiColorSchemeDto scheme = UiColorSchemeDto.light,
    bool wrapFrame = true,
  }) => KeyTaoTheme(
    platform: BridgePlatform.macOs,
    scheme: scheme,
    glass: false,
    home: Align(
      alignment: Alignment.topLeft,
      child: Builder(
        builder: (context) => Theme(
          data: Theme.of(context).copyWith(
            textTheme: Theme.of(context).textTheme.apply(
              fontFamilyFallback: [
                ...appFontFallback(context),
                for (final (family, _) in _symbolFonts) family,
              ],
            ),
          ),
          child: wrapFrame ? RepaintBoundary(key: _frame, child: child) : child,
        ),
      ),
    ),
  );

  tester.view
    ..devicePixelRatio = 2
    ..physicalSize = const Size(1600, 1600);

  if (target.kind == MarketKindDto.theme) {
    final rawLight = decodePreviewTheme(target.loaded.lightPreviewJson);
    final rawDark = decodePreviewTheme(target.loaded.darkPreviewJson);
    if (rawLight == null || rawDark == null) {
      throw StateError('Invalid theme preview JSON for ${target.id}');
    }
    final sides = (
      light: _normalizeLookFonts(rawLight),
      dark: _normalizeLookFonts(rawDark),
    );

    // Precache every background image across the CoverResizeImage step grid
    // before mounting any preview widgets.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.maximumSizeBytes = 1 << 30;
      resetThemeBackgroundImageCacheForTest();
      final context = tester.element(find.byType(SizedBox));
      await precacheImage(const AssetImage(logoAsset), context);
      final bgIds = _backgroundIdsIn([sides.light, sides.dark]);
      for (final bgId in bgIds) {
        final image = themeBackgroundImage(
          app.info.userRoot,
          bgId,
          fallbackDirs: target.pictureDirs,
        );
        if (image == null || !image.file.existsSync()) continue;
        if (!context.mounted) return;
        await precacheImage(image, context);
        for (final width in const [320, 480, 640, 960, 1280]) {
          for (final height in const [240, 320, 480, 640, 960]) {
            if (!context.mounted) return;
            await precacheImage(
              CoverResizeImage(image, minWidth: width, minHeight: height),
              context,
            );
          }
        }
      }
    });

    // 1. Card: 360 logical wide at the App's ratio (720x592 at 2x).
    await tester.pumpWidget(
      stage(
        SizedBox(
          width: 360,
          child: ThemeThumbnail.resolved(
            controller: app,
            looks: sides,
            backgroundFallbackDirs: target.pictureDirs,
          ),
        ),
      ),
    );
    await capture('card');

    // 2. PC candidate panel (light & dark): transparent background, tightly
    // around the panel with room for its whole shadow (plus 8 inside
    // buildMarketCandidatePreview), maximum width 620 logical.
    for (final (name, look, scheme) in [
      ('pc-light', sides.light, UiColorSchemeDto.light),
      ('pc-dark', sides.dark, UiColorSchemeDto.dark),
    ]) {
      Widget buildPanel() => Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        child: buildMarketCandidatePreview(
          controller: app,
          theme: look,
          preedit: _samplePreedit,
          backgroundFallbackDirs: target.pictureDirs,
        ),
      );

      // Measure natural width under maxWidth 620 without IntrinsicWidth.
      await tester.pumpWidget(
        stage(
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: buildPanel(),
          ),
          scheme: scheme,
          wrapFrame: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final measureErr = tester.takeException();
      if (measureErr != null) {
        throw StateError(
          'Widget exception while measuring ${target.id}/$name: $measureErr',
        );
      }
      final panelSize = tester.getSize(find.byKey(_panelKey));
      final tightWidth = (panelSize.width + 64).ceilToDouble().clamp(
        64.0,
        620.0,
      );

      await tester.pumpWidget(
        stage(
          SizedBox(width: tightWidth, child: buildPanel()),
          scheme: scheme,
        ),
      );
      await capture(name);
    }

    // 3. Phone keyboard preview (light & dark): 390 logical wide.
    for (final (name, look, scheme) in [
      ('phone-light', sides.light, UiColorSchemeDto.light),
      ('phone-dark', sides.dark, UiColorSchemeDto.dark),
    ]) {
      await tester.pumpWidget(
        stage(
          SizedBox(
            width: 390,
            child: buildMarketThemeKeyboardPreview(
              controller: app,
              theme: look,
              backgroundFallbackDirs: target.pictureDirs,
            ),
          ),
          scheme: scheme,
        ),
      );
      await capture(name);
    }
  } else if (target.kind == MarketKindDto.keyboard) {
    final kb = target.loaded.keyboardPreview;
    if (kb == null || kb.previewLayoutJson.isEmpty) {
      throw StateError('Missing keyboard preview payload for ${target.id}');
    }
    final layers = _keyboardLayersIn(kb.previewLayoutJson);
    if (layers.isEmpty) {
      throw StateError('Keyboard ${target.id} has no drawable layers');
    }

    // 1. Card: 360 logical wide at the App's ratio via MarketLoadedThumb.
    await tester.pumpWidget(
      stage(
        SizedBox(
          width: 360,
          child: MarketLoadedThumb(
            controller: app,
            kind: MarketKindDto.keyboard,
            loaded: target.loaded,
            loading: false,
          ),
        ),
        scheme: UiColorSchemeDto.light,
      ),
    );
    await capture('card');

    // 2. Layers (letters, numbers, symbols that exist), light & dark, 390 wide.
    for (final layer in layers) {
      for (final dark in const [false, true]) {
        final suffix = dark ? 'dark' : 'light';
        await tester.pumpWidget(
          stage(
            Builder(
              builder: (context) => PhoneFrame(
                child: MobileKeyboardPreview(
                  key: ValueKey('market-kb-${target.id}-$layer-$dark'),
                  userRoot: app.info.userRoot,
                  theme: keyboardPreviewTheme(context, app, dark: dark),
                  schemeName: keyboardSchemeName(app),
                  layoutJsonOverride: kb.previewLayoutJson,
                  layerName: layer,
                  spaceVoiceAvailable: app.previewSpaceVoiceAvailable,
                  mnemonicHintsOverride: kb.hasMnemonics,
                  showToolbar: false,
                  fullHeight: true,
                ),
              ),
            ),
            scheme: dark ? UiColorSchemeDto.dark : UiColorSchemeDto.light,
          ),
        );
        await capture('$layer-$suffix');
      }
    }
  } else {
    throw StateError('Unsupported preview kind ${target.kind} for ${target.id}');
  }

  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 50));
  return files;
}

void main() {
  testWidgets(
    'draws market preview pictures using the real bridge and App widgets',
    (tester) async {
      final home = _requireIsolatedHome();
      final outDir = (Platform.environment['MARKET_PREVIEWS_OUT'] ?? '').trim();
      final workPath = (Platform.environment['MARKET_PREVIEWS_WORK'] ?? '').trim();
      final localThemesPath =
          (Platform.environment['MARKET_PREVIEWS_LOCAL_THEMES'] ?? '').trim();
      if (outDir.isEmpty) {
        throw StateError('MARKET_PREVIEWS_OUT is required');
      }
      if (workPath.isEmpty && localThemesPath.isEmpty) {
        throw StateError(
          'MARKET_PREVIEWS_WORK or MARKET_PREVIEWS_LOCAL_THEMES is required',
        );
      }

      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);

      const windowChannel = MethodChannel('ink.rea.keytao/window');
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(windowChannel, (call) async {
          if (call.method != 'resolveSystemFontFamily') return null;
          final family = (call.arguments as Map?)?['family'] as String?;
          return _resolveFontFamily(family);
        });
      addTearDown(() => messenger.setMockMethodCallHandler(windowChannel, null));

      final runRoot = Directory('$home/market-previews-run')
        ..createSync(recursive: true);

      late final _PreviewController app;
      final loadedWork = <({_WorkItem work, String status, _LoadedTarget? target})>[];
      final localTargets = <_LoadedTarget>[];

      await tester.runAsync(() async {
        await _loadPreviewFonts();
        if (!RustLib.instance.initialized) {
          await RustLib.init(externalLibrary: _testBridgeLibrary());
        }
        final info = await core.initCore(
          config: BridgeConfig(
            dataDir: '${runRoot.path}/data',
            cacheDir: '${runRoot.path}/cache',
            resourceDir: '${runRoot.path}/resources',
            appVersion: 'market-previews',
            platform: hostPlatform(),
          ),
        );
        var probe = Directory(info.userRoot);
        final tail = <String>[];
        while (!probe.existsSync() && probe.parent.path != probe.path) {
          tail.add(probe.uri.pathSegments.where((s) => s.isNotEmpty).last);
          probe = probe.parent;
        }
        final resolvedUserRoot = [
          probe.resolveSymbolicLinksSync().replaceAll(RegExp(r'/+$'), ''),
          ...tail.reversed,
        ].join('/');
        if (!resolvedUserRoot.startsWith('$home/')) {
          throw StateError(
            'Refusing to run with userRoot outside isolated HOME: ${info.userRoot}',
          );
        }
        Directory(info.userRoot).createSync(recursive: true);
        _copyBundledBackgrounds(info.userRoot);

        app = _PreviewController(info);
        app.keyboards = await core.getKeyboardLibrary();
        app.uiSettings = await core.getImeUiSettings();
        app.candidatePreviewPreedit = _samplePreedit;
        app.candidatePreviewCandidates = _sampleCandidates;
        app.candidatePageSize = 5;
        app.activeSchemaLogoPath = null;

        if (workPath.isNotEmpty) {
          final rawList =
              jsonDecode(await File(workPath).readAsString()) as List<dynamic>;
          for (final raw in rawList) {
            final map = raw as Map<String, dynamic>;
            final id = map['id'] as String;
            final kindStr = map['kind'] as String;
            final hash = (map['hash'] as String).toLowerCase();
            if (!_itemIdPattern.hasMatch(id)) continue;
            final kind = switch (kindStr) {
              'theme' => MarketKindDto.theme,
              'keyboard' => MarketKindDto.keyboard,
              _ => null,
            };
            if (kind == null) continue;
            final work = _WorkItem(id: id, kind: kind, hash: hash);
            final fetched = await _fetchAndLoadWorkItem(work, info.userRoot);
            loadedWork.add((
              work: work,
              status: fetched.status,
              target: fetched.target,
            ));
          }
        }

        if (localThemesPath.isNotEmpty) {
          final rawLocal =
              jsonDecode(await File(localThemesPath).readAsString())
                  as List<dynamic>;
          for (final raw in rawLocal) {
            localTargets.add(
              await _loadLocalThemeTarget(raw as Map<String, dynamic>),
            );
          }
        }
      });

      addTearDown(() {
        app.dispose();
        if (RustLib.instance.initialized) {
          RustLib.dispose();
        }
      });

      final results = <String, Map<String, dynamic>>{};
      Directory(outDir).createSync(recursive: true);

      for (final entry in loadedWork) {
        final kindStr = entry.work.kind.name;
        if (entry.status != 'ok' || entry.target == null) {
          results[entry.work.id] = {
            'status': entry.status,
            'kind': kindStr,
            'hash': entry.work.hash,
          };
          continue;
        }
        try {
          final files = await _renderTarget(tester, app, entry.target!, outDir);
          results[entry.work.id] = {
            'status': 'ok',
            'kind': kindStr,
            'hash': entry.work.hash,
            'files': files,
          };
        } catch (_) {
          // One bad item never stops the others.
          tester.takeException();
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(milliseconds: 50));
          final partialDir = Directory('$outDir/${entry.work.id}');
          if (partialDir.existsSync()) {
            partialDir.deleteSync(recursive: true);
          }
          results[entry.work.id] = {
            'status': 'invalid',
            'kind': kindStr,
            'hash': entry.work.hash,
          };
        }
      }

      for (final target in localTargets) {
        final files = await _renderTarget(tester, app, target, outDir);
        results[target.id] = {
          'status': 'ok',
          'kind': target.kind.name,
          'hash': target.hash,
          'files': files,
        };
      }

      await tester.runAsync(() async {
        File('$outDir/result.json').writeAsStringSync(
          '${const JsonEncoder.withIndent('  ').convert({'items': results})}\n',
        );
      });
    },
    skip: !_enabled,
  );
}
