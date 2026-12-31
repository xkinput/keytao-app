import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show AppPage;
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart' show HandwritingModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/about/licences.dart';
import 'package:keytao/src/ui/features/keyboard/key_commands.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_section.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';

import 'keyboard_fixture.dart';
import 'screenshots/shots.dart' show loadShotFonts;
import 'view_fixture.dart';

String _loadGoldenHandwritingJson() {
  final lines = File(
    '../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt',
  ).readAsLinesSync();
  for (final line in lines) {
    if (line.startsWith('keytao.handwriting yaml\t')) {
      return line.substring('keytao.handwriting yaml\t'.length);
    }
  }
  throw StateError('keytao.handwriting yaml entry missing from golden file');
}

Map<String, dynamic> _lightTheme() {
  final controller = ViewController(BridgePlatform.android);
  final resolved = controller.resolveCandidatePanelPreview(
    colorScheme: UiColorSchemeDto.light,
    accentColor: '#3B73D9',
    fontSize: 20,
    systemDark: false,
  );
  controller.dispose();
  return resolved;
}

Future<void> _capturePng(
  WidgetTester tester,
  Finder finder,
  String outPath,
) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(finder);
  final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2.0));
  final bytes = await tester.runAsync(
    () => image!.toByteData(format: ui.ImageByteFormat.png),
  );
  image!.dispose();
  final file = File(outPath);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!.buffer.asUint8List());
}

void main() {
  late String hwLayoutJson;
  late Map<String, dynamic> theme;

  setUpAll(() async {
    hwLayoutJson = _loadGoldenHandwritingJson();
    theme = _lightTheme();
    if ((Platform.environment['HANDWRITING_SHOT_DIR'] ?? '').isNotEmpty) {
      TestWidgetsFlutterBinding.ensureInitialized();
      await loadShotFonts();
    }
  });

  test('commandTypes includes handwriting label', () {
    expect(commandTypes['handwriting'], '手写区');
  });

  testWidgets('handwriting preview draws quiet bordered field with pencil hint', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final shotDir = Platform.environment['HANDWRITING_SHOT_DIR'];
    const captureKey = ValueKey('hw-preview-shot');
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: FScaffold(
          childPad: false,
          child: Center(
            child: RepaintBoundary(
              key: captureKey,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: theme,
                  layoutJsonOverride: hwLayoutJson,
                  schemeName: '键道6',
                  showCandidates: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final padFinder = find.byKey(const ValueKey('keyboard-preview-key-手写'));
    expect(padFinder, findsOneWidget);
    final padContainer = tester.widget<Container>(padFinder);
    final decoration = padContainer.decoration! as BoxDecoration;
    expect(decoration.border, isNotNull);
    expect(
      find.descendant(of: padFinder, matching: find.byIcon(AppIcons.pencil)),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('keyboard-preview-key-？')), findsOneWidget);
    expect(find.byKey(const ValueKey('keyboard-preview-key-！')), findsOneWidget);
    expect(find.byKey(const ValueKey('keyboard-preview-key-123')), findsOneWidget);

    if (shotDir != null && shotDir.isNotEmpty) {
      await _capturePng(
        tester,
        find.byKey(captureKey),
        '$shotDir/handwriting-preview.png',
      );
    }
  });

  testWidgets('deleting handwriting area in preview does not crash', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final layout = Map<String, dynamic>.from(jsonDecode(hwLayoutJson) as Map);
    final rows = (layout['rows'] as List)
        .map((r) => List<dynamic>.from(r as List))
        .toList();
    rows[0].removeAt(0);
    layout['rows'] = rows;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: FScaffold(
          childPad: false,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: theme,
              layoutJsonOverride: jsonEncode(layout),
              schemeName: '键道6',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('keyboard-preview-key-手写')), findsNothing);
    expect(find.byKey(const ValueKey('keyboard-preview-key-？')), findsOneWidget);
  });

  testWidgets(
    'library shows handwriting card after stroke and editor warns on deleting last pad',
    (tester) async {
      final shotDir = Platform.environment['HANDWRITING_SHOT_DIR'];
      final c = KeyboardController(BridgePlatform.android);
      final customJson = jsonEncode({
        ...jsonDecode(hwLayoutJson) as Map<String, dynamic>,
        'id': 'my.handwriting',
        'name': '我的手写',
        'builtIn': false,
      });
      c.keyboards = [
        KeyboardSummaryDto(
          id: 'keytao.stroke',
          name: '笔画',
          description: '五笔画',
          builtIn: true,
          current: false,
          hasMnemonics: false,
          recommendedSchemas: const ['stroke'],
          previewLayoutJson: sampleLayoutJson(id: 'keytao.stroke', name: '笔画'),
        ),
        KeyboardSummaryDto(
          id: 'keytao.handwriting',
          name: '手写',
          description: '手写键盘，支持单字与连写，适配任意输入方案，切英文使用标准 26 键',
          builtIn: true,
          current: true,
          hasMnemonics: false,
          recommendedSchemas: const [],
          previewLayoutJson: hwLayoutJson,
        ),
        KeyboardSummaryDto(
          id: 'my.handwriting',
          name: '我的手写',
          description: '手写副本',
          builtIn: false,
          current: false,
          hasMnemonics: false,
          recommendedSchemas: const [],
          previewLayoutJson: customJson,
        ),
      ];
      c.documents['keytao.handwriting'] = hwLayoutJson;
      c.documents['my.handwriting'] = customJson;

      tester.view.physicalSize = const Size(900, 1100);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const libCaptureKey = ValueKey('hw-library-shot');
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: FScaffold(
            childPad: false,
            child: RepaintBoundary(
              key: libCaptureKey,
              child: KeyboardLibraryPage(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final strokeCard = byKey('keyboard-library-card-keytao.stroke');
      final hwCard = byKey('keyboard-library-card-keytao.handwriting');
      expect(strokeCard, findsOneWidget);
      expect(hwCard, findsOneWidget);
      expect(
        byKey('keyboard-recommended-keytao.handwriting'),
        findsNothing,
      );

      if (shotDir != null && shotDir.isNotEmpty) {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            home: FScaffold(
              childPad: false,
              child: RepaintBoundary(
                key: libCaptureKey,
                child: KeyboardLibraryPage(controller: c),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await _capturePng(
          tester,
          find.byKey(libCaptureKey),
          '$shotDir/handwriting-card.png',
        );
      }

      // Open editor on editable copy via the real library flow, select the
      // writing area, verify delete warning, and confirm deletion without crash.
      await openSections(tester, c, const Size(1200, 860));
      await press(tester, byKey('keyboard-library-more-button'));
      await press(tester, byKey('keyboard-edit-my.handwriting'));
      expect(byKey('keyboard-detail-page'), findsOneWidget);

      await press(tester, byKey('keyboard-editable-key-0-0'));
      await press(tester, button('删键'));
      expect(find.textContaining('唯一的手写区'), findsOneWidget);

      await pressText(tester, '删键');
      expect(find.byKey(const ValueKey('keyboard-preview-key-手写')), findsNothing);
    },
  );

  test('app search indexes handwriting under keyboard schemes', () {
    final c = KeyboardController(BridgePlatform.android);
    addTearDown(c.dispose);
    final entries = buildSearchIndex(c);
    final groups = filterSearchEntries(
      entries,
      '手写',
      isPhone: true,
      fromSkin: false,
    );
    expect(
      groups.expand((g) => g.entries).any((e) => e.id == 'page:skin-keyboards'),
      isTrue,
    );
  });

  testWidgets('bundledLicences loads PP-OCRv6 / RTen and Unicode CLDR texts cleanly', (
    tester,
  ) async {
    final entry = bundledLicences.firstWhere(
      (item) => item.$1 == 'PP-OCRv6 / RTen',
    );
    expect(entry.$2, 'Apache-2.0 · MIT');
    final parts = await tester.runAsync(() => entry.$3());
    expect(parts, hasLength(2));
    expect(parts![0].text, contains('PP-OCRv6'));
    expect(parts[0].text, contains('Apache License'));
    expect(parts[1].text, contains('RTen'));

    final unicodeEntry = bundledLicences.firstWhere(
      (item) => item.$1 == 'Unicode CLDR',
    );
    expect(unicodeEntry.$2, 'Unicode-3.0');
    final unicodeParts = await tester.runAsync(() => unicodeEntry.$3());
    expect(unicodeParts, hasLength(1));
    expect(unicodeParts![0].text, contains('Unicode, Inc.'));
  });

  test('layoutHasHandwritingKey detects handwriting keys and rejects others', () {
    expect(layoutHasHandwritingKey(hwLayoutJson), isTrue);
    expect(
      layoutHasHandwritingKey(
        sampleLayoutJson(id: 'keytao.qwerty26', name: '标准 26 键'),
      ),
      isFalse,
    );
    expect(
      layoutHasHandwritingKey(
        jsonEncode({
          'layers': {
            'main': {
              'rows': [
                {
                  'keys': [
                    {'action': {'type': 'handwriting'}},
                  ],
                },
              ],
            },
          },
        }),
      ),
      isTrue,
    );
    expect(layoutHasHandwritingKey('not-json'), isFalse);
  });

  testWidgets(
    'Android switch to handwriting keyboard triggers on-demand download with progress and cancel',
    (tester) async {
      final api = _HandwritingBridgeApi(
        hwLayoutJson: hwLayoutJson,
        themeJson: jsonEncode(theme),
        platform: BridgePlatform.android,
      );
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: _bridgeInfo(BridgePlatform.android),
        android: const _ReadyAndroidHost(),
      )..keyboards = api.keyboards;
      addTearDown(c.dispose);

      final gate = Completer<HandwritingModelStatusDto>();
      api.downloadGate = gate;

      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: FScaffold(
            childPad: false,
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SingleChildScrollView(
                child: KeyboardSection(controller: c, boardsOnly: true),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to handwriting keyboard via the real AppController flow.
      final switched = await c.applyKeyboardProfile('keytao.handwriting');
      expect(switched, isTrue);
      expect(
        c.keyboards.firstWhere((k) => k.id == 'keytao.handwriting').current,
        isTrue,
      );

      // Let ensureHandwritingModelForKeyboard reach downloadHandwritingModel.
      await tester.pump();
      await tester.pump();
      expect(api.calls, contains('handwritingModelStatus'));
      expect(api.calls, contains('downloadHandwritingModel'));
      expect(c.isDownloadingHandwritingModel, isTrue);

      // Emit a live progress tick and verify AppProgress renders it.
      c.receiveInstallProgressForTest(
        const InstallProgressDto(
          stage: 'handwriting-model-download',
          percent: 43,
          message: '正在下载手写识别 2.4 / 5.6 MB',
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('handwriting-model-downloading-banner')),
        findsOneWidget,
      );
      expect(find.text('正在下载手写识别 2.4 / 5.6 MB'), findsOneWidget);
      expect(find.text('43%'), findsOneWidget);

      // Tap Cancel -> calls cancelHandwritingModelDownload and completes missing.
      await tester.tap(
        find.byKey(const ValueKey('handwriting-model-cancel-button')),
      );
      await tester.pump();
      expect(api.calls, contains('cancelHandwritingModelDownload'));
      gate.complete(api.missingStatus());
      await tester.pumpAndSettle();

      expect(c.isDownloadingHandwritingModel, isFalse);
      expect(c.handwritingModelError, isNull);
      expect(
        find.byKey(const ValueKey('handwriting-model-missing-banner')),
        findsOneWidget,
      );

      // Tap Download to complete successfully.
      api.downloadGate = null;
      await tester.tap(
        find.byKey(const ValueKey('handwriting-model-download-button')),
      );
      await tester.pumpAndSettle();

      expect(c.isHandwritingModelReady, isTrue);
      expect(c.showHandwritingModelBanner, isFalse);
      expect(
        find.byKey(const ValueKey('handwriting-model-downloading-banner')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('handwriting-model-missing-banner')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'iOS switch to custom handwriting keyboard succeeds even when download fails and offers retry',
    (tester) async {
      final api = _HandwritingBridgeApi(
        hwLayoutJson: hwLayoutJson,
        themeJson: jsonEncode(theme),
        platform: BridgePlatform.ios,
        failNextDownloadWith: '网络异常，请重试',
      );
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final c = AppController(info: _bridgeInfo(BridgePlatform.ios))
        ..keyboards = api.keyboards;
      addTearDown(c.dispose);

      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          home: FScaffold(
            childPad: false,
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => KeyboardLibraryPage(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to custom copy containing a handwriting key.
      final switched = await c.applyKeyboardProfile('my.handwriting');
      expect(switched, isTrue);
      expect(
        c.keyboards.firstWhere((k) => k.id == 'my.handwriting').current,
        isTrue,
      );
      await tester.pumpAndSettle();

      // Failure shows reason and 重试, while keyboard stayed switched.
      expect(
        find.byKey(const ValueKey('handwriting-model-error-banner')),
        findsOneWidget,
      );
      expect(find.text('手写模型下载失败'), findsOneWidget);
      expect(find.text('网络异常，请重试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // Tap 重试 -> downloads cleanly and clears the banner.
      await tester.tap(
        find.byKey(const ValueKey('handwriting-model-retry-button')),
      );
      await tester.pumpAndSettle();

      expect(c.isHandwritingModelReady, isTrue);
      expect(c.handwritingModelError, isNull);
      expect(
        find.byKey(const ValueKey('handwriting-model-error-banner')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'iOS keytao://ime/handwriting deep-link opens keyboard page, shows banner, starts download, and refreshes on resume',
    (tester) async {
      final api = _HandwritingBridgeApi(
        hwLayoutJson: hwLayoutJson,
        themeJson: jsonEncode(theme),
        platform: BridgePlatform.ios,
      );
      final gate = Completer<HandwritingModelStatusDto>();
      api.downloadGate = gate;
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final c = AppController(info: _bridgeInfo(BridgePlatform.ios))
        ..keyboards = api.keyboards;
      addTearDown(c.dispose);

      expect(c.handleLuaActionUrl('keytao://ime/handwriting'), isTrue);
      expect(c.pendingRoute?.kind, PendingAppRouteKind.handwritingModel);
      expect(c.pendingRoute?.page, AppPage.skin);

      // Drain route via openHandwritingModelDownload as AppShell does.
      final route = c.takePendingRoute();
      expect(route?.kind, PendingAppRouteKind.handwritingModel);
      unawaited(c.openHandwritingModelDownload());
      await tester.pump();
      await tester.pump();

      expect(api.calls, contains('handwritingModelStatus'));
      expect(api.calls, contains('downloadHandwritingModel'));
      expect(c.isDownloadingHandwritingModel, isTrue);
      expect(c.showHandwritingModelBanner, isTrue);

      // Finish download and verify refreshHandwritingModelStatus re-reads status on resume.
      gate.complete(api.readyStatus());
      await tester.pumpAndSettle();
      expect(c.isHandwritingModelReady, isTrue);

      api.calls.clear();
      await c.refreshHandwritingModelStatus();
      expect(api.calls, contains('handwritingModelStatus'));
    },
  );

  testWidgets('Desktop platforms never download handwriting models', (
    tester,
  ) async {
    for (final platform in const [
      BridgePlatform.macOs,
      BridgePlatform.windows,
      BridgePlatform.linux,
    ]) {
      final api = _HandwritingBridgeApi(
        hwLayoutJson: hwLayoutJson,
        themeJson: jsonEncode(theme),
        platform: platform,
      );
      RustLib.initMock(api: api);

      final c = AppController(info: _bridgeInfo(platform))
        ..keyboards = api.keyboards;

      final switched = await c.applyKeyboardProfile('keytao.handwriting');
      expect(switched, isTrue);
      await tester.pumpAndSettle();

      expect(c.supportsHandwritingModel, isFalse);
      expect(c.showHandwritingModelBanner, isFalse);
      expect(api.calls, isNot(contains('handwritingModelStatus')));
      expect(api.calls, isNot(contains('downloadHandwritingModel')));
      expect(await c.downloadHandwritingModel(), isFalse);

      c.dispose();
      RustLib.dispose();
    }
  });
}

BridgeInfo _bridgeInfo(BridgePlatform platform) => BridgeInfo(
  platform: platform,
  appVersion: '4.0.0-test',
  userRoot: '/tmp/keytao-hw-test',
  desktopVoiceSupported: false,
);

class _ReadyAndroidHost extends AndroidHost {
  const _ReadyAndroidHost();

  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => {
    'granted': true,
    'writable': true,
  };
}

class _HandwritingBridgeApi implements RustLibApi {
  _HandwritingBridgeApi({
    required String hwLayoutJson,
    required this.themeJson,
    required this.platform,
    this.failNextDownloadWith,
  }) : keyboards = [
         KeyboardSummaryDto(
           id: 'keytao.qwerty26',
           name: '标准 26 键',
           description: '标准 26 键',
           builtIn: true,
           current: true,
           hasMnemonics: false,
           recommendedSchemas: const [],
           previewLayoutJson: sampleLayoutJson(
             id: 'keytao.qwerty26',
             name: '标准 26 键',
           ),
         ),
         KeyboardSummaryDto(
           id: 'keytao.handwriting',
           name: '手写',
           description: '手写键盘',
           builtIn: true,
           current: false,
           hasMnemonics: false,
           recommendedSchemas: const [],
           previewLayoutJson: hwLayoutJson,
         ),
         KeyboardSummaryDto(
           id: 'my.handwriting',
           name: '我的手写',
           description: '自定义手写',
           builtIn: false,
           current: false,
           hasMnemonics: false,
           recommendedSchemas: const [],
           previewLayoutJson: jsonEncode({
             ...jsonDecode(hwLayoutJson) as Map<String, dynamic>,
             'id': 'my.handwriting',
             'name': '我的手写',
             'builtIn': false,
           }),
         ),
       ] {
    modelStatus = missingStatus();
  }

  final String themeJson;
  final BridgePlatform platform;
  final List<String> calls = [];
  List<KeyboardSummaryDto> keyboards;
  late HandwritingModelStatusDto modelStatus;
  Completer<HandwritingModelStatusDto>? downloadGate;
  String? failNextDownloadWith;

  BigInt get _size => platform == BridgePlatform.ios
      ? BigInt.from(1244425)
      : BigInt.from(5633895);

  String get _id =>
      platform == BridgePlatform.ios ? 'handwriting-tiny' : 'handwriting-small';

  String get _fileName => platform == BridgePlatform.ios
      ? 'ppocrv6-tiny.onnx'
      : 'ppocrv6-small.onnx';

  HandwritingModelStatusDto missingStatus() => HandwritingModelStatusDto(
    state: 'missing',
    id: _id,
    fileName: _fileName,
    size: _size,
    done: BigInt.zero,
    total: _size,
  );

  HandwritingModelStatusDto readyStatus() => HandwritingModelStatusDto(
    state: 'ready',
    id: _id,
    fileName: _fileName,
    size: _size,
    done: _size,
    total: _size,
    path: '/tmp/keytao-hw-test/$_fileName',
  );

  @override
  Future<KeyboardSummaryDto> crateApiCoreApplyKeyboard({
    required String id,
  }) async {
    calls.add('applyKeyboard:$id');
    keyboards = [
      for (final board in keyboards)
        KeyboardSummaryDto(
          id: board.id,
          name: board.name,
          description: board.description,
          builtIn: board.builtIn,
          current: board.id == id,
          hasMnemonics: board.hasMnemonics,
          recommendedSchemas: board.recommendedSchemas,
          previewLayoutJson: board.previewLayoutJson,
          variants: board.variants,
        ),
    ];
    return keyboards.firstWhere((k) => k.id == id);
  }

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      keyboards;

  @override
  Future<ActiveKeyboardStatusDto> crateApiCoreGetActiveKeyboardStatus() async {
    final active = keyboards.firstWhere((k) => k.current);
    return ActiveKeyboardStatusDto(id: active.id, name: active.name);
  }

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async => null;

  @override
  Future<AndroidImeInputSettingsDto>
  crateApiCoreGetAndroidImeInputSettings() async =>
      const AndroidImeInputSettingsDto(
        hapticsEnabled: true,
        hapticIntensity: 42,
        enterKeyBehavior: 'system',
        keyPreviewEnabled: true,
        longPressDelayMs: 300,
        keyboardHeightScale: 100,
        deleteSpeed: 'standard',
        englishMode: 'ascii',
        backspaceGestureMode: 'immediate',
        keyboardHeightDp: 266,
        candidateBarHeightDp: 52,
        swipeThresholdDp: 34,
        keySoundEnabled: true,
        keySoundVolume: 100,
        keyHintVisible: true,
        mnemonicHintsEnabled: false,
        flickKeysEnabled: true,
        numberRowEnabled: false,
        candidateFontScale: 1,
        doubleSpacePeriodEnabled: true,
        embeddedComposition: false,
        symbolAutoReturn: false,
        phrases: ['谢谢'],
        clipboardHistoryEnabled: true,
        clipboardHistoryLimit: 50,
        clipboardSuggestionEnabled: true,
        clipboardSuggestionTimeoutSec: 30,
        clipboardReturnAfterPaste: true,
        clipboardHideSensitive: true,
        floatingPortraitEnabled: false,
        floatingPortraitScale: 88,
        floatingLandscapeEnabled: true,
        floatingLandscapeScale: 72,
        configPath: '/tmp/keytao-hw-test/android.json',
        message: '',
      );

  @override
  String crateApiCoreResolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required String backgroundColor,
    required double fontSize,
    double? cornerRadius,
    required bool systemDark,
  }) => themeJson;

  @override
  Future<HandwritingModelStatusDto> crateApiCoreHandwritingModelStatus() async {
    calls.add('handwritingModelStatus');
    return modelStatus;
  }

  @override
  Future<HandwritingModelStatusDto>
  crateApiCoreDownloadHandwritingModel() async {
    calls.add('downloadHandwritingModel');
    if (downloadGate case final gate?) {
      modelStatus = await gate.future;
      return modelStatus;
    }
    if (failNextDownloadWith case final err?) {
      failNextDownloadWith = null;
      modelStatus = HandwritingModelStatusDto(
        state: 'failed',
        id: _id,
        fileName: _fileName,
        size: _size,
        done: BigInt.zero,
        total: _size,
        error: err,
      );
      return modelStatus;
    }
    modelStatus = readyStatus();
    return modelStatus;
  }

  @override
  Future<void> crateApiCoreCancelHandwritingModelDownload() async {
    calls.add('cancelHandwritingModelDownload');
  }

  @override
  Future<HandwritingModelStatusDto>
  crateApiCoreDeleteHandwritingModel() async {
    calls.add('deleteHandwritingModel');
    modelStatus = missingStatus();
    return modelStatus;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Unexpected bridge call: ${invocation.memberName}');
}
