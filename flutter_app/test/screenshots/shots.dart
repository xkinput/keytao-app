import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart'
    show AddonStatusDto, RimeDictPreviewDto, WanxiangGrammarStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart'
    show SystemFontCatalog;
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import '../view_fixture.dart';
import 'measure.dart';
import 'parity.dart';

final shotsDirectory =
    Platform.environment['SCREENSHOTS_DIR'] ?? '../target/ui-shots';

/// The folder of the comparison with the prototype. With it only the states
/// that the prototype has are taken, with their measurements.
final parity = Platform.environment['PARITY'];
final shotsEnabled =
    parity != null || Platform.environment['SCREENSHOTS'] == '1';
final Map<String, String>? _areas = parity == null
    ? null
    : {
        for (final state in jsonDecode(
          File('$parity/ref/states.json').readAsStringSync(),
        ) as List)
          state['id'] as String: state['area'] as String,
      };
const _capture = ValueKey('screenshot');
const _latin = 'packages/forui/Inter';

/// What the prototype is measured with, and the App on macOS and iOS.
const _system = '.AppleSystemUIFont';

// Captured from the Rust core with an empty user directory.
final _library = jsonDecode(
  File('test/fixtures/input_library.json').readAsStringSync(),
) as Map<String, dynamic>;
final _standardTheme =
    ((jsonDecode(
              utf8.decode(
                gzip.decode(
                  File('test/fixtures/themes.json.gz').readAsBytesSync(),
                ),
              ),
            ) as Map<String, dynamic>)['themes']
            as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((theme) => theme['id'] == 'keytao.blank');

/// The core behind the pages. Extend it for calls that a page makes itself.
class ShotCore implements RustLibApi {
  static const words = [
    UserWordDto(id: 1, word: '测试词', code: 'csci'),
    UserWordDto(id: 2, word: '键道输入法', code: 'jdsf'),
    UserWordDto(id: 3, word: '魔法少女', code: 'mfsn'),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreGetThemeLibrary => Future.value([
          for (final theme in _library['themes'] as List)
            ThemeSummaryDto(
              id: theme['id'] as String,
              name: theme['name'] as String,
              builtIn: theme['builtIn'] as bool,
              category: theme['category'] as String,
              current: theme['current'] as bool,
              light: _colors(theme['light']),
              dark: _colors(theme['dark']),
            ),
        ]),
        #crateApiCoreListUserWords => Future.value(words),
        #crateApiCorePreviewRimeDictText => const RimeDictPreviewDto(
          validCount: 2,
          invalidCount: 1,
        ),
        #crateApiCoreCompareUserWords => Future.value([
          for (final word in words)
            word.id == 1
                ? ShotController.conflict
                : UserWordComparisonDto(
                    entry: word,
                    status: 'new',
                    words: const [],
                    codes: const [],
                  ),
        ]),
        #crateApiCoreListSystemFontFamilies => Future.value([
          for (final family in const ['PingFang SC', 'Songti SC', 'Kaiti SC'])
            SystemFontFamilyDto(
              family: family,
              displayName: family,
              weights: const ['regular', 'bold'],
            ),
        ]),
        // The layout of the preview, not the document with its comments.
        #crateApiCoreGetKeyboardDocument => Future.value(
          _document(invocation.namedArguments[#id] as String),
        ),
        #crateApiCoreDismissSchemeUpdate => Future<void>.value(),
        #crateApiCoreGetVoiceEngine => Future.value('sensevoice'),
        #crateApiCoreGetInputMemoryState => Future.value(
          const InputMemoryStateDto(
            enabled: true,
            localCount: 0,
            consent: 'none',
            otherAccount: false,
            syncing: false,
          ),
        ),
        #crateApiCoreGetCloudUsage => Future.value(
          const CloudUsageDto(
            tier: 'lite',
            themes: CloudUsageCountDto(used: 4, limit: 10),
            keyboards: CloudUsageCountDto(used: 2, limit: 10),
            schemes: CloudUsageCountDto(used: 3, limit: 10),
          ),
        ),
        #crateApiCoreListCloudItems => Future.value(const <CloudItemDto>[]),
        #crateApiCoreSyncInputMemory => Future.value(
          const InputMemoryStateDto(
            enabled: true,
            localCount: 0,
            consent: 'none',
            otherAccount: false,
            syncing: false,
          ),
        ),
        #crateApiCoreSyncCloudItems => Future.value(const <CloudItemDto>[]),
        #crateApiCoreSchemeDownloadSizes => Future.value(const <String, BigInt>{}),
        #crateApiCoreRemoteSchemeLogo => Future.value(null),
        #crateApiCoreKagiroiStatus => Future.value(
          const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          ),
        ),
        #crateApiCoreJaroomajiStatus => Future.value(
          const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          ),
        ),
        #crateApiCoreBopomofoStatus => Future.value(
          const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          ),
        ),
        _ => throw StateError('No screenshot data: ${invocation.memberName}'),
      };

  static KeyboardDocumentDto _document(String id) {
    final base = keyboardBaseId(id);
    final suffix = keyboardVariantId(id);
    final keyboard = (_library['keyboards'] as List).firstWhere(
      (keyboard) => keyboard['id'] == base,
    ) as Map<String, dynamic>;
    final rawVariants = (keyboard['variants'] as List?) ?? const [];
    Map<String, dynamic>? matchedVariant;
    if (rawVariants.isNotEmpty) {
      matchedVariant = rawVariants.cast<Map<String, dynamic>>().firstWhere(
        (v) => v['id'] == id || keyboardVariantId(v['id'] as String) == suffix,
        orElse: () => rawVariants.first as Map<String, dynamic>,
      );
    }
    return KeyboardDocumentDto(
      id: matchedVariant != null ? matchedVariant['id'] as String : base,
      name: keyboard['name'] as String,
      description: keyboard['description'] as String?,
      builtIn: keyboard['builtIn'] as bool,
      current: matchedVariant != null
          ? matchedVariant['current'] as bool
          : keyboard['current'] as bool,
      hasMnemonics: matchedVariant != null
          ? matchedVariant['hasMnemonics'] as bool
          : keyboard['hasMnemonics'] as bool,
      recommendedSchemas:
          ((matchedVariant?['recommendedSchemas'] ??
                      keyboard['recommendedSchemas'])
                  as List)
              .cast(),
      layoutJson: jsonEncode(matchedVariant?['layout'] ?? keyboard['layout']),
    );
  }

  static ThemePreviewColorsDto _colors(dynamic colors) => ThemePreviewColorsDto(
    background: colors['background'] as String,
    foreground: colors['foreground'] as String,
    accent: colors['accent'] as String,
  );
}

/// The number and symbol rows that every keyboard of the core comes with.
final keyboardLayers = _library['layers'] as Map<String, dynamic>;

/// The App in daily use: a few schemes, all keyboards, no account.
class ShotController extends ViewController {
  ShotController(super.platform)
    : super(
        appVersion: '3.0.4',
        keyboardLayoutJson: jsonEncode(
          (_library['keyboards'] as List).firstWhere(_isCurrent)['layout'],
        ),
      ) {
    appUpdate = null;
    candidatePreviewPageSize = 5;
    uiSettings = ImeUiSettingsDto(
      colorScheme: UiColorSchemeDto.auto,
      effectiveColorScheme: EffectiveColorSchemeDto.light,
      orientation: PanelOrientationDto.horizontal,
      embeddedComposition: false,
      hideCandidatePanel: false,
      showTrayModeIndicator: true,
      candidatePanelMaxWidth: 640,
      effectiveEmbeddedComposition: false,
      accentColor: uiSettings!.accentColor,
      backgroundColor: '',
      fontSize: 17,
      themeExists: true,
      themePath: '~/Library/Rime/keytao/theme.yaml',
      message: '',
    );
    versions = ComponentVersionsDto(
      appVersion: '3.0.4',
      librimeVersion: '1.18.0',
      openccVersion: '1.4.2',
      dataDir: defaultDir,
    );
    libjd = const LibjdStatusDto(available: true, installedVersion: '0.14.0');
    androidSettings = patchAndroidSettings(androidSettings!, const {
      'englishMode': 'schema',
      'keySoundEnabled': false,
      'keyboardHeightDp': 238,
      'candidateBarHeightDp': 50,
    });
    desktopSchemaEnglishSwitchKeys = const ['Shift_L'];
    desktopSchemaSwitcherHotkeys = const ['Control+grave'];
    windowsIme = windowsImeOf('registered');
    linuxIme = const LinuxImeStatusDto(
      kdeSession: true,
      kdeConfigured: true,
      running: true,
      managedPid: 2184,
      command: '/usr/bin/keytao-ime',
      kdeNativeProcesses: 1,
      fallbackProcesses: 2,
      message: '',
    );
    deploySteps
      ..clear()
      ..addAll(const [
        DeployStep('键道6', DeployStepState.ok),
        DeployStep('Easy English', DeployStepState.ok),
      ]);
    logSettings = RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: '/Users/rea/Library/keytao/log',
      files: [
        for (final (name, size) in const [
          ('keytao-runtime.log', 24),
          ('keytao-ime.log', 8),
          ('keytao-app.log', 6),
        ])
          RuntimeLogFileInfoDto(name: name, size: BigInt.from(size * 1024)),
      ],
      fileCount: 3,
      totalBytes: BigInt.from(38 * 1024),
    );
    operationLogs
      ..clear()
      ..addAll(_operations);
    activeSchemaLogoPath = _logo;
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: local!.version,
        active: true,
        hasPackageZip: true,
        logoPath: _logo,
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
    schemaSwitches = [
      for (final (name, title, toggle, off, on) in const [
        ('ascii_mode', '中英文', false, '中文', '西文'),
        ('full_shape', '全半角', false, '半角', '全角'),
        ('traditional', '简繁', false, '简体', '繁體'),
      ])
        SchemaSwitchDto(
          schemaId: 'keytao',
          name: name,
          states: [off, on],
          options: const [],
          value: 0,
          title: title,
          toggle: toggle,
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
    keyboards = [
      for (final keyboard in _keyboards)
        () {
          final isCurrent = _isCurrent(keyboard);
          final rawVariants = (keyboard['variants'] as List?) ?? const [];
          final variants = [
            for (final (index, v) in rawVariants.indexed)
              KeyboardVariantSummaryDto(
                id: v['id'] as String,
                name: v['name'] as String,
                current: isCurrent && index == 0,
                hasMnemonics: v['hasMnemonics'] as bool,
                recommendedSchemas: (v['recommendedSchemas'] as List).cast(),
                previewLayoutJson: jsonEncode(v['layout']),
              ),
          ];
          return KeyboardSummaryDto(
            id: keyboard['id'] as String,
            name: keyboard['name'] as String,
            description: keyboard['description'] as String?,
            builtIn: keyboard['builtIn'] as bool,
            current: isCurrent,
            hasMnemonics: keyboard['hasMnemonics'] as bool,
            recommendedSchemas: (keyboard['recommendedSchemas'] as List).cast(),
            previewLayoutJson: jsonEncode(keyboard['layout']),
            variants: variants,
          );
        }(),
    ];
    recommendedKeyboards = resolveRecommendedKeyboards(keyboards, 'keytao');
  }

  static WindowsImeStatusDto windowsImeOf(String state) => WindowsImeStatusDto(
    packaged: true,
    registered: state == 'registered',
    registeredDll: state == 'registered',
    profileEnabled: state != 'repair_failed',
    registrationBusy: false,
    registrationState: state,
    runtimeDir: r'C:\Program Files\KeyTao\ime\keytao_tsf.dll',
    registeredPath: switch (state) {
      'registered' => r'C:\Program Files\KeyTao\ime\keytao_tsf.dll',
      'partial' => r'C:\Program Files (x86)\KeyTao\ime\keytao_tsf.dll',
      _ => null,
    },
    profileStatus: '',
    message: '',
  );

  static const _operations = [
    '08:12:30 [INSTALL] Easy English 已写入用户目录',
    '08:12:31 [MERGED] default.custom.yaml',
    '08:12:31 [MERGED] keytao.custom.yaml',
    '08:12:33 [RENAMED] user.yaml → user.yaml.bak',
    '08:12:38 [DEPLOY] Easy English 部署完成',
    '08:12:46 [DEPLOY] 键道6 部署完成',
    '09:40:52 [MERGED] default.custom.yaml',
    '09:40:58 [DEPLOY] Easy English 部署完成',
    '09:41:04 [WARN] 自造词 2 条编码无法识别，已跳过',
    '09:41:06 [DEPLOY] 键道6 部署完成',
    '09:52:13 [ERROR] 下载 keytao-extended 失败：连接超时',
    '09:53:28 [INSTALL] 键道6 词组 已写入用户目录',
    '09:53:29 [MERGED] keytao.extended.dict.yaml',
    '09:53:40 [DEPLOY] 键道6 词组 部署完成',
  ];
  static const conflict = UserWordComparisonDto(
    entry: UserWordDto(id: 1, word: '测试词', code: 'csci'),
    status: 'code_taken',
    words: ['测试'],
    codes: [],
  );

  /// In the built-in order of the store.
  static final List<dynamic> _keyboards = List<dynamic>.of(
    _library['keyboards'] as List,
  );
  static final _logo = File('assets/logo.png').absolute.path;
  static bool _isCurrent(dynamic keyboard) =>
      keyboard['id'] == 'keytao.keytao26';

  void signIn() => accountUser = const AccountUserDto(
    id: 1,
    nickname: '键友',
    email: 'rime@example.invalid',
  );

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    previewAccent = accentColor;
    final dark =
        colorScheme == UiColorSchemeDto.dark ||
        (colorScheme == UiColorSchemeDto.auto && systemDark);
    final theme = jsonDecode(
      jsonEncode(_standardTheme[dark ? 'dark' : 'light']),
    ) as Map<String, dynamic>;
    (theme['ui'] as Map<String, dynamic>)['colorScheme'] = colorScheme.name;
    final accent = int.parse(accentColor.substring(1, 7), radix: 16);
    theme['ui']['accentColor'] = {
      'red': (accent >> 16) & 255,
      'green': (accent >> 8) & 255,
      'blue': accent & 255,
      'alpha': 255,
    };
    if (cornerRadius != null) {
      final radius = cornerRadius.clamp(0, 28).toDouble();
      theme['panel']['cornerRadius'] = radius;
      theme['mobile']['keyboard']['key']['cornerRadius'] = radius / 2;
    }
    if (backgroundColor.isNotEmpty) {
      final rgb = int.parse(backgroundColor.substring(1, 7), radix: 16);
      final background = theme['panel']['background'] as Map<String, dynamic>;
      background['red'] = (rgb >> 16) & 255;
      background['green'] = (rgb >> 8) & 255;
      background['blue'] = rgb & 255;
    }
    final baseSize = (theme['font']['size'] as num).toDouble();
    final scale = fontSize / baseSize;
    if ((scale - 1).abs() > 0.001) {
      final font = theme['font'] as Map<String, dynamic>;
      font['size'] = fontSize;
      for (final field in ['labelSize', 'commentSize', 'preeditSize']) {
        font[field] = (font[field] as num) * scale;
      }
      for (final entry in {
        'panel': [
          'paddingX',
          'paddingY',
          'paddingTop',
          'paddingRight',
          'paddingBottom',
          'paddingLeft',
          'gap',
          'preeditGap',
        ],
        'candidate': ['paddingX', 'paddingY', 'inlineGap', 'minHeight'],
        'navigation': ['buttonSize'],
      }.entries) {
        final section = theme[entry.key] as Map<String, dynamic>;
        for (final field in entry.value) {
          section[field] = (section[field] as num) * scale;
        }
      }
    }
    // Tests have no system font: a theme without its own shows squares.
    if (!isMobile) theme['font']['effectiveFamily'] ??= _system;
    return theme;
  }
}

/// One window in one mode, with the App in it.
class Shots {
  Shots._(this.tester, this.device, this.size, this.platform, this.brightness);
  final WidgetTester tester;
  final String device;
  final Size size;

  /// Of the window. [open] takes a controller for any other one.
  final BridgePlatform platform;
  final Brightness brightness;
  bool get phone => size.width < 600;

  /// Starts the App with [c] on [page], in a higher window for all of a page.
  Future<void> open(
    AppController c, {
    AppPage page = AppPage.input,
    double? height,
    Widget? home,
  }) async {
    tester.view.physicalSize = Size(size.width, height ?? size.height);
    await tester.pumpWidget(const SizedBox());
    // Its futures belong to the zone of the test before.
    rootBundle.clear();
    addTearDown(c.dispose);
    // Before the App asks for them: what is read in the test zone never ends.
    await tester.runAsync(() async {
      final context = tester.element(find.byType(SizedBox));
      await Future.wait([
        precacheImage(const AssetImage(logoAsset), context),
        precacheImage(FileImage(File(ShotController._logo)), context),
      ]);
    });
    c.activePage = page;
    await tester.pumpWidget(
      RepaintBoundary(
        key: _capture,
        child: KeyTaoTheme(
          platform: c.info.platform,
          scheme: brightness == Brightness.dark
              ? UiColorSchemeDto.dark
              : UiColorSchemeDto.light,
          home: home ?? AppShell(controller: c),
        ),
      ),
    );
    await settle();
  }

  /// Progress and skeletons never settle.
  Future<void> settle() async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  /// What a page reads from the assets.
  Future<void> load() async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 1)),
    );
    await settle();
  }

  Future<void> tap(Finder finder) async {
    // A long list is built as it comes into view.
    for (var end = false; finder.evaluate().isEmpty && !end;) {
      end = scroll.pixels >= scroll.maxScrollExtent;
      scroll.jumpTo(min(scroll.pixels + 300, scroll.maxScrollExtent));
      await settle();
    }
    if (finder.hitTestable().evaluate().isEmpty) {
      await tester.ensureVisible(finder);
      await settle();
    }
    await tester.tap(finder);
    await settle();
  }

  /// Of the page in front.
  ScrollPosition get scroll => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(PageScaffold).hitTestable(),
              matching: find.byType(Scrollable),
            )
            .first,
      )
      .position;

  /// Writes `<device>-<name>-<light|dark>.png`, or for the comparison
  /// `<area>/<state>.<width>.<light|dark>.png` and its measurements.
  ///
  /// What goes by itself is shown by [last], just before the picture.
  Future<void> shoot(String name, {Finder? last}) async {
    if (parity != null) {
      final state = _state(name);
      if (state == null) return settle();
      final json = jsonDecode(_reference(state).readAsStringSync()) as Map;
      // As high as the page of the prototype: a longer one is cut off there.
      final height = ((json['size'] as List).last as num).toDouble();
      final window = tester.view.physicalSize;
      if (height != window.height) {
        tester.view.physicalSize = Size(size.width, height);
        await settle();
        if (height > window.height) scroll.jumpTo(0);
      }
      // The prototype is measured at rest, without a focus ring.
      final focus = FocusManager.instance.primaryFocus;
      focus?.unfocus();
      await settle();
      await _press(last);
      expect(tester.takeException(), isNull, reason: '$device $name');
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_capture),
      );
      final path =
          '$parity/app/${_areas![state]}/$state.${size.width.round()}'
          '.${brightness.name}';
      Directory(path).parent.createSync(recursive: true);
      await _write(boundary, path);
      final seen = measure(find.byKey(_capture).evaluate().single, boundary);
      File('$path.json').writeAsStringSync(jsonEncode(seen));
      // What the App never shows: a failure of these tests, and squares, as a
      // family that is not there has them for some characters.
      expect(
        (seen['texts']! as List).map((text) => (text as Map)['t']),
        everyElement(isNot(contains('No screenshot data'))),
        reason: '$device $name',
      );
      expect(
        (seen['fonts']! as List)
            .toSet()
            .difference(_loaded)
            .difference(SystemFontCatalog.loadedFontAliases),
        isEmpty,
        reason: '$device $name',
      );
      if (height != window.height) {
        tester.view.physicalSize = window;
      }
      if (focus?.context?.mounted == true) focus!.requestFocus();
      await settle();
      return;
    }
    await settle();
    await _press(last);
    expect(tester.takeException(), isNull, reason: '$device $name');
    await _write(
      tester.renderObject(find.byKey(_capture)),
      '$shotsDirectory/$device-$name-${brightness.name}',
    );
  }

  Future<void> _press(Finder? last) async {
    if (last == null) return;
    await tester.tap(last);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> _write(RenderRepaintBoundary boundary, String path) =>
      tester.runAsync(() async {
        final image = await boundary.toImage();
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        image.dispose();
        await File('$path.png').writeAsBytes(png.buffer.asUint8List());
      });

  /// What the prototype calls the state [name], if it has it at this width.
  String? _state(String name) {
    final state =
        parityStates[name] ?? name.replaceFirst(RegExp(r'-full$'), '');
    return _areas!.containsKey(state) && _reference(state).existsSync()
        ? state
        : null;
  }

  File _reference(String state) => File(
    '$parity/ref/${_areas![state]}/$state.${size.width.round()}'
    '.${brightness.name}.json',
  );

  /// The page in front from its top to its end.
  Future<void> shootFull(String name) async {
    if (parity != null) return shoot(name);
    scroll.jumpTo(0);
    await settle();
    // Below a navigation bar, or while it is built lazily, the end moves.
    for (var i = 0; i < 4 && scroll.maxScrollExtent > 0; i++) {
      final view = tester.view.physicalSize;
      tester.view.physicalSize = Size(
        view.width,
        view.height + scroll.maxScrollExtent.ceil(),
      );
      await settle();
    }
    await shoot(name);
    tester.view.physicalSize = size;
    await settle();
  }
}

/// Runs [body] in a phone, a medium and a desktop window, light and dark.
/// Skipped without `SCREENSHOTS=1`.
void shots(Future<void> Function(Shots s) body, {ShotCore Function()? core}) {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await (_fonts ??= loadShotFonts());
    if (parity == null) {
      await Directory(shotsDirectory).create(recursive: true);
    }
  });

  for (final (device, size, platform) in const [
    ('phone-390', Size(390, 844), BridgePlatform.ios),
    ('medium-700', Size(700, 860), BridgePlatform.macOs),
    ('desktop-1200', Size(1200, 820), BridgePlatform.macOs),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets('$device ${brightness.name}', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        RustLib.initMock(api: core?.call() ?? ShotCore());
        addTearDown(RustLib.dispose);
        const window = MethodChannel('ink.rea.keytao/window');
        final messenger = tester.binding.defaultBinaryMessenger
          ..setMockMethodCallHandler(
            window,
            (call) async {
              if (call.method != 'resolveSystemFontFamily') return null;
              final family = (call.arguments as Map)['family'] as String?;
              if (parity == null || family == null) return family;
              return switch (family) {
                'Menlo' || 'Consolas' || 'Maple Mono' => 'Menlo',
                _ => _system,
              };
            },
          );
        addTearDown(() => messenger.setMockMethodCallHandler(window, null));
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final dispatcher = tester.platformDispatcher
          ..platformBrightnessTestValue = brightness;
        addTearDown(dispatcher.clearPlatformBrightnessTestValue);
        if (parity != null) {
          dispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
        }
        await body(Shots._(tester, device, size, platform, brightness));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        debugDisableShadows = true;
      }, skip: !shotsEnabled);
    }
  }
}

Future<void>? _fonts;
final _loaded = <String>{};

/// The fonts of the App in a test. The files of the comparison folder, if
/// there is one, are the ones that the pictures of the prototype use too.
/// macOS keeps PingFang out of reach and its Hiragino file starts with a light
/// face, so titles look thin without them.
Future<void> loadShotFonts() async {
  final folder = parity == null ? null : '$parity/fonts';
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest) {
    final family = entry['family'] as String;
    // Windows asks for the other two first. A font that is missing there gives
    // squares, although a later one has the character.
    for (final name in [
      family,
      if (family == _latin) ...['Microsoft YaHei UI', 'Segoe UI Emoji'],
    ]) {
      await _load(name, [
        if (folder != null && family == _latin)
          // The prototype has one font for all systems.
          _read(['$folder/latin.ttf'])
        else
          for (final font in entry['fonts'] as List)
            rootBundle.load(font['asset'] as String),
      ]);
    }
  }
  const system = '/System/Library/Fonts';
  Future<ByteData> file(String own, String fallback) =>
      _read([if (folder != null) '$folder/$own', '$system/$fallback']);
  final latin = file('latin.ttf', 'SFNS.ttf');
  final mono = file('mono.ttf', 'SFNSMono.ttf');
  for (final family in const [
    '.AppleSystemUIFont',
    'CupertinoSystemText',
    // Prototype font picker Latin faces and mobile serif fallback.
    'Avenir Next',
    'Helvetica Neue',
    'JetBrains Mono',
    'Georgia',
    'serif',
  ]) {
    await _load(family, [latin]);
  }
  // The last two stand behind the first one and have no Chinese either.
  for (final family in const [
    '.AppleSystemUIFontMonospaced',
    'Menlo',
    'Consolas',
    'monospace',
  ]) {
    await _load(family, [mono]);
  }
  await _load('Apple Color Emoji', [
    _read(['$system/Apple Color Emoji.ttc']),
  ]);
  // What the App falls back to on Apple systems, Windows, Linux and Android,
  // and what the list of system fonts shows. Load regular and bold CJK faces
  // so font-weight changes render visibly on Chinese text in screenshots.
  final cjkFolder = [
    ?folder,
    if (Platform.environment['FONT_DIR'] case final dir? when dir.isNotEmpty)
      dir,
    '../../../.agent-runs/redesign/parity/fonts',
  ].where((dir) => File('$dir/cjk-400.otf').existsSync()).firstOrNull;
  final cjk = cjkFolder != null
      ? [
          for (final weight in const [400, 600, 700])
            _read(['$cjkFolder/cjk-$weight.otf']),
        ]
      : [
          _read(['$system/PingFang.ttc', '$system/Hiragino Sans GB.ttc']),
          if (File('$system/STHeiti Medium.ttc').existsSync())
            _read(['$system/STHeiti Medium.ttc']),
        ];
  for (final family in const [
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
    'Noto Color Emoji',
  ]) {
    await _load(family, cjk);
  }
  // The rest stands behind these and is asked for a rare sign only.
  for (final family in BridgePlatform.values.expand(platformFontFallback)) {
    if (!_loaded.contains(family)) {
      await _load(family, [latin]);
    }
  }
}

Future<void> _load(String family, List<Future<ByteData>> files) async {
  _loaded.add(family);
  final loader = FontLoader(family);
  files.forEach(loader.addFont);
  await loader.load();
}

Uint8List? _shotLatinBytes;
Uint8List? _shotMonoBytes;

Future<Uint8List> loadShotFontBytes({bool mono = false}) async {
  final folder = parity == null ? null : '$parity/fonts';
  if (mono) {
    return _shotMonoBytes ??= [
      if (folder != null) '$folder/mono.ttf',
      '/System/Library/Fonts/SFNSMono.ttf',
    ].map(File.new).firstWhere((file) => file.existsSync()).readAsBytesSync();
  }
  if (folder != null && File('$folder/latin.ttf').existsSync()) {
    return _shotLatinBytes ??= File('$folder/latin.ttf').readAsBytesSync();
  }
  return _shotLatinBytes ??= Uint8List.sublistView(
    await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
  );
}

Future<ByteData> _read(List<String> paths) async => ByteData.sublistView(
  await paths
      .map(File.new)
      .firstWhere((file) => file.existsSync())
      .readAsBytes(),
);
