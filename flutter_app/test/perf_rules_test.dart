import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart'
    show LogicalKeyboardKey, MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart' show AiTransformOutcome;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' as core;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_view.dart';
import 'package:keytao/src/ui/features/library/library_widgets.dart' show TickBox;
import 'package:keytao/src/ui/features/library/user_word_row.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart'
    show quickAddChannel;
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/search_reveal.dart';
import 'package:keytao/src/ui/features/skin/editor/field_tile.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_draft.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_fields.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_view.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_ink_text.dart';
import 'package:material_ui/material_ui.dart';

import 'screenshots/shots.dart' show ShotController, ShotCore;
import 'skin_fixture.dart' show SkinController, SkinCore;

void _useMock(RustLibApi api) {
  if (RustLib.instance.initialized) RustLib.dispose();
  RustLib.initMock(api: api);
}

const _noAppUpdate = AppUpdateDto(
  hasUpdate: false, latestVersion: '1.0.0', currentVersion: '1.0.0', releaseUrl: '',
  tagName: 'v1.0.0', runtime: 'macos', channel: 'stable', currentRuntime: 'macos', notes: '',
);
const _keytaoPkg = InstalledPackageDto(
  schemeKey: 'keytao', version: '1.0', active: true, inUse: true,
  hasPackageZip: true, supportsUserWords: true, source: 'official',
);
const _editedKbSettings = AndroidImeInputSettingsDto(
  hapticsEnabled: false, hapticIntensity: 0, enterKeyBehavior: 'default', keyPreviewEnabled: true,
  longPressDelayMs: 300, keyboardHeightScale: 125, deleteSpeed: 'normal', englishMode: 'auto',
  backspaceGestureMode: 'off', keyboardHeightDp: 296, candidateBarHeightDp: 40, swipeThresholdDp: 24.0,
  keySoundEnabled: false, keySoundVolume: 50, keyHintVisible: true, mnemonicHintsEnabled: false,
  flickKeysEnabled: true, numberRowEnabled: true, candidateFontScale: 1.0, doubleSpacePeriodEnabled: true,
  embeddedComposition: false, symbolAutoReturn: true, phrases: [], clipboardHistoryEnabled: false,
  clipboardHistoryLimit: 20, clipboardSuggestionEnabled: false, clipboardSuggestionTimeoutSec: 60,
  clipboardReturnAfterPaste: false, clipboardHideSensitive: true, floatingPortraitEnabled: false,
  floatingPortraitScale: 100, floatingLandscapeEnabled: false, floatingLandscapeScale: 100, message: '',
);

AccountUserDto _user(int id, String name) =>
    AccountUserDto(id: id, name: name, email: '${name.toLowerCase()}@example.com', badges: const []);
Widget _themed(BridgePlatform platform, Widget home) =>
    KeyTaoTheme(platform: platform, scheme: UiColorSchemeDto.light, home: home);
void _setView(WidgetTester tester, Size size) {
  tester.view..devicePixelRatio = 1.0..physicalSize = size;
  addTearDown(tester.view.reset);
}
Future<void> _cycleHideResume(WidgetTester tester, {VoidCallback? whileHidden}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 120));
  whileHidden?.call();
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpAndSettle();
}

class _PerfCore extends ShotCore {
  _PerfCore({
    this.comparisons = const [],
    this.installedPackages = const [],
    this.schemas = const [SchemaDto(id: 'keytao', name: '键道6')],
    this.localSchema = const LocalSchemaDto(
      installed: true, deployed: false, buildAvailable: false,
      version: '1.0', schemas: ['keytao'], installedScheme: 'keytao',
    ),
  });

  List<UserWordComparisonDto> comparisons;
  List<InstalledPackageDto> installedPackages;
  List<SchemaDto> schemas;
  String currentSchema = 'keytao';
  LocalSchemaDto localSchema;
  List<SchemaSwitchDto> switches = const [];
  ActiveKeyboardStatusDto activeKeyboardStatus = const ActiveKeyboardStatusDto(
    id: 'keytao.qwerty26', name: '26 键',
  );
  Completer<List<SchemeUpdateDto>>? updatesGate;
  Completer<AppUpdateDto>? appUpdateGate;
  int appUpdateCalls = 0;

  @override
  dynamic noSuchMethod(Invocation inv) => switch (inv.memberName) {
    #crateApiCoreListUserWords => Future.value([for (final c in comparisons) c.entry]),
    #crateApiCoreCompareUserWords => Future.value(List<UserWordComparisonDto>.of(comparisons)),
    #crateApiCoreAccountPendingWords => Future.value('[]'),
    #crateApiCoreContributionEnabled => Future.value(false),
    #crateApiCorePrepareQuickAddDeploy => Future<void>.value(),
    #crateApiCoreLookupUserWord => Future.value(UserWordComparisonDto(
      entry: UserWordDto(id: 0, word: inv.namedArguments[#word] as String, code: inv.namedArguments[#code] as String),
      status: 'new', words: const [], codes: const [],
    )),
    #crateApiCoreDeleteUserWord => () {
      comparisons = comparisons.where((c) => c.entry.id != inv.namedArguments[#id] as int).toList();
      return Future<void>.value();
    }(),
    #crateApiCoreAddUserWord => () {
      final nextId = comparisons.fold<int>(0, (m, c) => math.max(m, c.entry.id)) + 1;
      comparisons = [
        UserWordComparisonDto(
          entry: UserWordDto(id: nextId, word: inv.namedArguments[#word] as String, code: inv.namedArguments[#code] as String),
          status: 'new', words: const [], codes: const [],
        ),
        ...comparisons,
      ];
      return Future.value(const UserWordMutationDto(alreadyExists: false));
    }(),
    #crateApiCoreUpdateUserWord => () {
      final id = inv.namedArguments[#id] as int;
      comparisons = [
        for (final c in comparisons)
          if (c.entry.id == id)
            UserWordComparisonDto(
              entry: UserWordDto(id: c.entry.id, word: inv.namedArguments[#word] as String, code: inv.namedArguments[#code] as String, remove: c.entry.remove),
              status: c.status, words: c.words, codes: c.codes,
            )
          else c,
      ];
      return Future.value(const UserWordMutationDto(alreadyExists: false));
    }(),
    #crateApiCoreGetSchemas => Future.value(SchemaListDto(current: currentSchema, schemas: schemas)),
    #crateApiCoreGetSchemaSwitches => Future.value([
      for (final s in switches)
        SchemaSwitchDto(schemaId: s.schemaId, name: s.name, states: List<String>.of(s.states), options: List<String>.of(s.options), value: s.value, title: s.title, toggle: s.toggle),
    ]),
    #crateApiCoreCheckLocalSchema => Future.value(LocalSchemaDto(
      installed: localSchema.installed, deployed: localSchema.deployed, buildAvailable: localSchema.buildAvailable,
      version: localSchema.version, schemas: List<String>.of(localSchema.schemas),
      installedScheme: localSchema.installedScheme, installedSchemeVersion: localSchema.installedSchemeVersion,
      deployWarning: localSchema.deployWarning,
    )),
    #crateApiCoreListInstalledPackages => Future.value(installedPackages),
    #crateApiCoreIsolatedPackages => Future.value(const <IsolatedPackageDto>[]),
    #crateApiCoreInputEngineEnabled => Future.value(true),
    #crateApiCoreLibjdStatus => Future.value(const LibjdStatusDto(available: false)),
    #crateApiCoreActiveSchemaLogoPath => Future.value(null),
    #crateApiCoreGetActiveKeyboardStatus => Future.value(activeKeyboardStatus),
    #crateApiCoreGetKeyboardLibrary => Future.value(const <KeyboardSummaryDto>[]),
    #crateApiCoreGetRecommendedKeyboardForSchema => Future<KeyboardSummaryDto?>.value(null),
    #crateApiCoreGetDesktopEnglishSwitchKey => Future.value(const core.DesktopEnglishSwitchKeyDto(key: 'shift', schemaKeys: [])),
    #crateApiCoreGetDesktopSwitcherHotkey => Future.value(const core.DesktopSwitcherHotkeyDto(key: 'schema', schemaKeys: [])),
    #crateApiCoreGetDesktopAiShortcuts => Future.value(const core.DesktopAiShortcutsDto(assistant: '', liveTranslate: '', livePolish: '')),
    #crateApiCoreCheckSchemeUpdates => updatesGate?.future ?? Future.value(const <SchemeUpdateDto>[]),
    #crateApiCoreCheckAppUpdate => () {
      appUpdateCalls++;
      return appUpdateGate?.future ?? Future.value(_noAppUpdate);
    }(),
    _ => super.noSuchMethod(inv),
  };
}

class _TestController extends ShotController {
  _TestController(super.platform);
  Completer<AiTransformOutcome>? transformGate;

  @override
  Future<bool> deployActivePackage({
    String? schemeKey, String? dictionaryPackage, String? dictionarySchema,
  }) async => true;

  @override
  Future<AiTransformOutcome> runAiTransform({
    required String text, required bool translate,
    String style = 'natural', String targetLang = 'en',
  }) => transformGate?.future ?? Future.value(AiTransformOutcome(result: '结果：$text'));
}

class _FailingDraftController extends SkinController {
  _FailingDraftController(super.platform, super.core);
  bool failPreview = false;

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source, required bool dark,
  }) => failPreview
      ? throw StateError('invalid live value')
      : super.resolveThemeEditorPreview(source: source, dark: dark);
}

class _ManyThemesCore extends SkinCore {
  _ManyThemesCore(int count) {
    final json = jsonEncode(themes.first.source);
    extraThemes = {
      for (var i = 0; i < count; i++)
        'test.theme.$i': ThemeExportDto(
          id: 'test.theme.$i', fileName: 'test.theme.$i.json',
          json: json, shareString: 'SHARE-$i', useFile: false,
        ),
    };
  }
  late final Map<String, ThemeExportDto> extraThemes;

  @override
  dynamic noSuchMethod(Invocation inv) {
    if (inv.memberName == #crateApiCoreExportTheme) {
      final extra = extraThemes[inv.namedArguments[#id] as String];
      if (extra != null) return Future.value(extra);
    }
    return super.noSuchMethod(inv);
  }
}

class _SyncErrorImageProvider extends ImageProvider<Object> {
  @override
  Future<Object> obtainKey(ImageConfiguration configuration) =>
      _SyncErrorFuture<Object>(StateError('sync obtainKey failure'));

  @override
  ImageStreamCompleter loadImage(Object key, ImageDecoderCallback decode) =>
      throw UnimplementedError();
}

class _SyncErrorFuture<T> implements Future<T> {
  _SyncErrorFuture(this.error);
  final Object error;

  @override
  Future<R> then<R>(FutureOr<R> Function(T) onValue, {Function? onError}) {
    if (onError != null) {
      final result = onError is Function(Object, StackTrace)
          ? onError(error, StackTrace.empty)
          : (onError as Function(Object))(error);
      return Future<R>.value(result as FutureOr<R>);
    }
    return Future<R>.error(error);
  }

  @override
  Stream<T> asStream() => Stream<T>.error(error);
  @override
  Future<T> catchError(Function onError, {bool Function(Object)? test}) =>
      Future<T>.error(error).catchError(onError, test: test);
  @override
  Future<T> timeout(Duration timeLimit, {FutureOr<T> Function()? onTimeout}) =>
      Future<T>.error(error);
  @override
  Future<T> whenComplete(FutureOr<void> Function() action) =>
      Future<T>.error(error).whenComplete(action);
}

List<UserWordComparisonDto> _generateRandomWords(int count, int seed) {
  final rng = math.Random(seed);
  const pool = [
    '词', '自造词', '键盘布局优化', '输入法皮肤编辑器主题颜色自定义',
    '这是一条很长很长用来测试多行折行高度精确计算的中文词条示例文本',
    'KeyTao PrefixSum Sliver Exact Height Verification MultiLine Entry',
    '中英混排 Mixed Text 1234567890 测试折行与徽章换行高度是否完全一致',
    '极长不间断词条测试折行边界高度精度验证示例一二三四五六七八九十零壹贰叁肆伍陆柒捌玖拾',
  ];
  const statuses = ['new', 'existing', 'code_taken', 'word_has_code'];
  return List.generate(count, (i) {
    final base = pool[rng.nextInt(pool.length)];
    final word = rng.nextInt(3) == 0 ? '$base $base #$i' : '$base#$i';
    final remove = rng.nextInt(12) == 0;
    return UserWordComparisonDto(
      entry: UserWordDto(
        id: i + 1, word: word, code: 'c${i.toString().padLeft(4, '0')}', remove: remove,
      ),
      status: remove ? 'existing' : statuses[rng.nextInt(statuses.length)],
      words: const [], codes: const [],
    );
  });
}

Future<({int diffPixels, int maxChannelDiff})> _diffKeys(GlobalKey aKey, GlobalKey bKey) async {
  final m = math.max;
  final imgA = await (aKey.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 1.0);
  final imgB = await (bKey.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 1.0);
  try {
    final a = (await imgA.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    final b = (await imgB.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    if (a.length != b.length) return (diffPixels: -1, maxChannelDiff: 255);
    var diffPx = 0, maxCh = 0;
    for (var i = 0; i < a.length; i += 4) {
      final d = m(m((a[i] - b[i]).abs(), (a[i + 1] - b[i + 1]).abs()), m((a[i + 2] - b[i + 2]).abs(), (a[i + 3] - b[i + 3]).abs()));
      if (d > maxCh) maxCh = d;
      if (d > 2) diffPx++;
    }
    return (diffPixels: diffPx, maxChannelDiff: maxCh);
  } finally {
    imgA.dispose();
    imgB.dispose();
  }
}

Future<File> _writeSolidPng(Directory dir, String name, int w, int h) async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xFF336699));
  final pic = rec.endRecording();
  final img = await pic.toImage(w, h);
  pic.dispose();
  try {
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return File('${dir.path}/$name')..writeAsBytesSync(data!.buffer.asUint8List());
  } finally {
    img.dispose();
  }
}

Future<ui.Image> _resolveProviderImage(ImageProvider provider) {
  final completer = Completer<ui.Image>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (info, _) {
      stream.removeListener(listener);
      if (!completer.isCompleted) completer.complete(info.image);
    },
    onError: (Object err, StackTrace? st) {
      stream.removeListener(listener);
      if (!completer.isCompleted) completer.completeError(err, st);
    },
  );
  stream.addListener(listener);
  return completer.future;
}

Widget _staticVsInteractive(
  GlobalKey keyA, GlobalKey keyB, {
  required Map<String, dynamic> look, required String layoutJson,
  bool mnemonics = false, AndroidImeInputSettingsDto? settings,
}) => Directionality(
  textDirection: TextDirection.ltr,
  child: Column(
    children: [
      for (final (key, isStatic) in [(keyA, false), (keyB, true)])
        RepaintBoundary(
          key: key,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: look, schemeName: '键道6', layoutJsonOverride: layoutJson,
              mnemonicHintsOverride: mnemonics, keyboardSettings: settings,
              showToolbar: false, fullHeight: true, staticPaint: isStatic,
            ),
          ),
        ),
    ],
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    if (RustLib.instance.initialized) RustLib.dispose();
  });

  test('ThemeView defers plain resolution until field values are read', () {
    var resolves = 0;
    final source = <String, dynamic>{'pc': {'font': {'size': 20}}, 'mobile': {'keyboard': {'backgroundOpacity': 0.8}}};
    final clone = copyJson(source);
    (clone['pc'] as Map)['font']['size'] = 14;
    expect((source['pc'] as Map)['font']['size'], 20);
    final view = ThemeView(source, 'light', ({required Map<String, dynamic> source, required bool dark}) {
      resolves++;
      return {'font': {'size': (source['pc'] as Map?)?['font']?['size'] ?? 16}, 'ui': {'accentColor': '#3B73D9'}};
    });
    expect((view.look['font']['size'], resolves), (20, 1));
    expect((view.value('common.accentColor', mobile: false), resolves), ('#3B73D9', 2));
    expect((view.value('common.accentColor', mobile: false), resolves), ('#3B73D9', 2));
  });

  testWidgets('banners update live on progressListenable with 0 controller notifies', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs)
      ..appUpdate = const AppUpdateDto(hasUpdate: true, latestVersion: '4.1.0', currentVersion: '4.0.0', releaseUrl: 'https://example.com', installMode: 'package')
      ..appUpdateBusy = true
      ..schemeUpdates = const [SchemeUpdateDto(schemeKey: 'keytao', installedVersion: '1.0', latestVersion: '2.0', hasUpdate: true)]
      ..installingSchemeKey = 'keytao';
    addTearDown(c.dispose);
    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'app_update_downloading', percent: 10, message: '应用下载 10%'));
    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'downloading', percent: 15, message: '方案下载 15%'));
    await tester.pumpWidget(_themed(BridgePlatform.macOs, Scaffold(body: PageNotices(controller: c))));
    await tester.pump();
    expect(find.text('应用下载 10%'), findsOneWidget);
    expect(find.text('方案下载 15%'), findsOneWidget);

    var notifies = 0;
    c.addListener(() => notifies++);
    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'app_update_downloading', percent: 55, message: '应用下载 55%'));
    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'downloading', percent: 65, message: '方案下载 65%'));
    await tester.pump();
    expect(notifies, 0);
    expect(find.text('应用下载 55%'), findsOneWidget);
    expect(find.text('方案下载 65%'), findsOneWidget);
  });

  test('value-diff polls skip identical fresh DTO lists and detect XOR-colliding swaps', () async {
    final api = _PerfCore()
      ..switches = const [SchemaSwitchDto(schemaId: 'keytao', name: 'ascii_mode', states: ['中文', '西文'], options: [], value: 0, title: '中英文', toggle: false)];
    _useMock(api);
    final c = ShotController(BridgePlatform.macOs)
      ..local = api.localSchema
      ..installedPackages = const []
      ..isolatedPackages = const []
      ..libjd = const LibjdStatusDto(available: false)
      ..schemeUpdates = const [];
    addTearDown(c.dispose);
    await c.refreshSchemas();
    var notifies = 0;
    c.addListener(() => notifies++);
    await c.refreshLiveSchemaSwitchesForTest();
    await c.refreshSchemas();
    expect(notifies, 0);

    const swapped = LocalSchemaDto(installed: false, deployed: true, buildAvailable: false, version: '1.0', schemas: ['keytao'], installedScheme: 'keytao');
    expect(swapped.hashCode, equals(api.localSchema.hashCode));
    api.localSchema = swapped;
    await c.refreshSchemas();
    expect(notifies, 1);

    api.switches = const [SchemaSwitchDto(schemaId: 'keytao', name: 'ascii_mode', states: ['中文', '西文'], options: [], value: 1, title: '中英文', toggle: false)];
    await c.refreshLiveSchemaSwitchesForTest();
    expect(notifies, 2);
  });

  testWidgets('switching to dirtied hidden page flushes VisibleListenableBuilder cleanly', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    _setView(tester, const Size(1200, 800));
    await tester.pumpWidget(_themed(BridgePlatform.macOs, AppShell(controller: c)));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    c.skinRevision++;
    c.notifyListeners();
    await tester.pump();

    final errors = <FlutterErrorDetails>[];
    final prev = FlutterError.onError;
    FlutterError.onError = errors.add;
    try {
      c.selectPage(AppPage.skin);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    } finally {
      FlutterError.onError = prev;
    }
    expect(errors, isEmpty);
  });

  testWidgets('UserWordsPage _filterCacheKey updates ticks and submit count on sign-in while open', (tester) async {
    _useMock(_PerfCore(comparisons: const [
      UserWordComparisonDto(entry: UserWordDto(id: 1, word: '测试词条', code: 'csct'), status: 'new', words: [], codes: []),
      UserWordComparisonDto(entry: UserWordDto(id: 2, word: '键道词条', code: 'jdct'), status: 'new', words: [], codes: []),
    ]));
    final c = ShotController(BridgePlatform.macOs)
      ..accountUser = null
      ..installedPackages = const [_keytaoPkg];
    addTearDown(c.dispose);
    _setView(tester, const Size(1200, 800));

    await tester.pumpWidget(_themed(BridgePlatform.macOs, UserWordsPage(controller: c, schemeKey: 'keytao')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择 测试词条'), findsNothing);

    c.accountUser = _user(42, 'tester');
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择 测试词条'), findsOneWidget);
    expect(find.text('检测并提交（2）'), findsOneWidget);
  });

  test('ThemeDraft.cancel after failed live show clears error and notifies', () async {
    final api = SkinCore();
    _useMock(api);
    final c = _FailingDraftController(BridgePlatform.macOs, api);
    addTearDown(c.dispose);
    final draft = ThemeDraft(c);
    addTearDown(draft.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(draft.view, isNotNull);
    var notifies = 0;
    draft.addListener(() => notifies++);

    c.failPreview = true;
    draft.show({'common.cornerRadius': 999});
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(draft.error, isNotNull);
    expect(notifies, 1);

    c.failPreview = false;
    draft.cancel();
    expect(draft.error, isNull);
    expect(notifies, greaterThan(1));
  });

  testWidgets('ThemeDraft.show live opacity drag updates sibling color cell with 0 page notifies', (tester) async {
    final api = SkinCore();
    _useMock(api);
    final c = SkinController(BridgePlatform.macOs, api);
    addTearDown(c.dispose);
    final draft = ThemeDraft(c);
    addTearDown(draft.dispose);
    await tester.pump();
    await tester.pump();
    _setView(tester, const Size(1280, 800));

    await tester.pumpWidget(_themed(
      BridgePlatform.macOs,
      Scaffold(body: SizedBox(width: 400, child: ThemeFieldTile(
        draft: draft, field: const ThemeField.color('背景色', 'common.backgroundColor'),
      ))),
    ));
    await tester.pump();

    var pageNotifies = 0;
    draft.addListener(() => pageNotifies++);
    draft.show({'common.backgroundColor': '#33669980'});
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(pageNotifies, 0);
    expect(find.text('#33669980'), findsOneWidget);
  });

  testWidgets('Frame-1 search jump into unmounted SettingsPage mounts and highlights', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    _setView(tester, const Size(1200, 800));

    await tester.pumpWidget(_themed(BridgePlatform.macOs, AppShell(controller: c)));
    expect(find.text('输入与快捷键'), findsNothing);

    c.selectPage(AppPage.settings);
    SearchReveal.of(c).request(page: AppPage.settings.heading, label: AppStrings.englishMode);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('输入与快捷键'), findsOneWidget);
    expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
  });

  testWidgets('imageCache bounds and hide-time release preserve pages, typed text, and scroll', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    _setView(tester, const Size(1200, 800));

    await tester.pumpWidget(KeyTaoApp(controller: c, initialOnboarding: const OnboardingDto(completed: true)));
    await tester.pumpAndSettle();

    final cache = PaintingBinding.instance.imageCache;
    expect(cache.maximumSize, lessThanOrEqualTo(appImageCacheMaxEntries));
    expect(cache.maximumSizeBytes, lessThanOrEqualTo(appImageCacheMaxBytes));

    await tester.enterText(find.byKey(const ValueKey('workbench-trial-input')), '保留的试打文字');
    await tester.pump();
    ScrollPosition inputPos() => tester.state<ScrollableState>(
      find.descendant(of: find.byKey(const PageStorageKey('ime')), matching: find.byType(Scrollable)).first,
    ).position;
    if (inputPos().maxScrollExtent > 50) {
      inputPos().jumpTo(50);
      await tester.pump();
    }
    final savedOffset = inputPos().pixels;

    c.selectPage(AppPage.settings);
    await tester.pumpAndSettle();
    await _cycleHideResume(tester, whileHidden: () {
      expect(find.byKey(const ValueKey('page-slide-ime'), skipOffstage: false), findsOneWidget);
      expect(find.byKey(const ValueKey('page-slide-settings'), skipOffstage: false), findsOneWidget);
      expect(MarketState.maybeOf(c)?.cachedPreviewCount ?? 0, 0);
    });

    c.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    expect(find.text('保留的试打文字'), findsOneWidget);
    expect(inputPos().pixels, closeTo(savedOffset, 1.0));
  });

  test('background scheme update check stays quiet while user refreshSchemeLibrary notifies', () async {
    final api = _PerfCore();
    _useMock(api);
    final c = ShotController(BridgePlatform.macOs)
      ..installedPackages = const []
      ..schemeUpdates = const [];
    addTearDown(c.dispose);

    final bgObs = <bool>[];
    void bgListener() => bgObs.add(c.schemeLibraryRefreshing);
    c.addListener(bgListener);
    api.updatesGate = Completer<List<SchemeUpdateDto>>();
    final bgPending = c.refreshSchemeUpdates(retryMissingAddonVersions: false);
    expect(c.schemeLibraryRefreshing, isFalse);
    api.updatesGate!.complete(const []);
    await bgPending;
    expect(bgObs, isNot(contains(true)));
    c.removeListener(bgListener);

    final userObs = <bool>[];
    c.addListener(() => userObs.add(c.schemeLibraryRefreshing));
    api.updatesGate = Completer<List<SchemeUpdateDto>>();
    final userPending = c.refreshSchemeLibrary();
    expect(c.schemeLibraryRefreshing, isTrue);
    expect(userObs, contains(true));
    api.updatesGate!.complete(const []);
    await userPending;
    expect(c.schemeLibraryRefreshing, isFalse);
    expect(userObs.last, isFalse);
  });

  test('R3-Proof 5: checkAppUpdateNow joins and promotes an in-flight silent check', () async {
    final api = _PerfCore();
    final gate1 = Completer<AppUpdateDto>();
    api.appUpdateGate = gate1;
    _useMock(api);
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);

    await c.refreshWorkspace();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(api.appUpdateCalls, greaterThanOrEqualTo(1));
    expect(c.checkingAppUpdate, isFalse);
    expect(c.canChangeAppUpdateChannel, isTrue);

    final obs = <bool>[];
    c.addListener(() => obs.add(c.checkingAppUpdate));
    final userFuture = c.checkAppUpdateNow();
    expect(c.checkingAppUpdate, isTrue);
    expect(obs, contains(true));

    gate1.complete(_noAppUpdate);
    expect(await userFuture, isNotNull);
    expect(c.checkingAppUpdate, isFalse);
    expect(obs.last, isFalse);
    expect(c.appUpdate, isNotNull);

    final gate2 = Completer<AppUpdateDto>();
    api.appUpdateGate = gate2;
    c.appUpdateClock = () => DateTime.now().add(const Duration(days: 2));
    c.onResume();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(c.checkingAppUpdate, isFalse);

    final failFuture = c.checkAppUpdateNow();
    expect(c.checkingAppUpdate, isTrue);
    gate2.completeError(StateError('network down'));
    expect(await failFuture, isNull);
    expect(c.checkingAppUpdate, isFalse);
    expect(c.appUpdateError, contains('network down'));
  });

  testWidgets('phone SchemeCard detail sheet updates live on progressListenable ticks', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.ios)..installingSchemeKey = 'keytao';
    addTearDown(c.dispose);
    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'downloading', percent: 15, message: '下载中 15%'));
    _setView(tester, const Size(390, 844));

    await tester.pumpWidget(_themed(
      BridgePlatform.ios,
      Scaffold(body: Center(child: SizedBox(width: 180, child: SchemeCard(
        controller: c,
        view: (_) => SchemeView(
          schemeKey: 'keytao', name: '键道6',
          job: downloadJob(c.installProgress?.percent ?? 0),
          actions: const [], menu: [[MenuEntry('详情', onPress: () {})]],
        ),
      )))),
    ));
    await tester.pump();
    await tester.tap(find.text('键道6'));
    await tester.pumpAndSettle();
    final progress = find.descendant(of: find.byType(DialogPane), matching: find.byType(AppProgress));
    expect(tester.widget<AppProgress>(progress).value, closeTo(0.15, 0.01));

    c.receiveInstallProgressForTest(const InstallProgressDto(stage: 'downloading', percent: 75, message: '下载中 75%'));
    await tester.pump();
    expect(tester.widget<AppProgress>(progress).value, closeTo(0.75, 0.01));
  });

  test('refreshSchemas notifies on non-active package logo change and activeKeyboardStatus change', () async {
    final tmp = Directory.systemTemp.createTempSync('kt-r2-logo-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final logoFile = File('${tmp.path}/xmjd.png')..writeAsBytesSync([1, 2, 3]);

    final api = _PerfCore(
      localSchema: const LocalSchemaDto(
        installed: true, deployed: true, buildAvailable: true,
        version: '1.0', schemas: ['keytao', 'xmjd'], installedScheme: 'keytao',
      ),
      schemas: const [SchemaDto(id: 'keytao', name: '键道6'), SchemaDto(id: 'xmjd', name: '星空键道')],
      installedPackages: [
        const InstalledPackageDto(schemeKey: 'keytao', version: '1.0', active: true, hasPackageZip: true),
        InstalledPackageDto(schemeKey: 'xmjd', version: '1.0', active: false, hasPackageZip: true, logoPath: logoFile.path),
      ],
    );
    _useMock(api);
    final c = ShotController(BridgePlatform.android);
    addTearDown(c.dispose);
    await c.refreshSchemas();
    final versionBefore = c.schemaLogoVersion(logoFile.path);

    var notifies = 0;
    c.addListener(() => notifies++);
    logoFile.writeAsBytesSync([1, 2, 3, 4, 5, 6, 7, 8]);
    await c.refreshSchemas();
    expect(c.schemaLogoVersion(logoFile.path), isNot(equals(versionBefore)));
    expect(notifies, greaterThan(0));

    notifies = 0;
    api
      ..currentSchema = 'xmjd'
      ..activeKeyboardStatus = const ActiveKeyboardStatusDto(
        id: 'keytao.qwerty26', name: '26 键',
        problem: KeyboardProblemDto(
          code: 'invalid', message: '布局已损坏', requestedId: 'custom.broken',
          canReapply: false, fellBackToDefault: true,
        ),
      );
    await c.refreshLiveSchemaSwitchesForTest();
    expect(c.activeKeyboardFallbackProblem, isNotNull);
    expect(notifies, greaterThan(0));
  });

  testWidgets('AiWorkbenchCard isolates Account A from Account B across switches, hide, and late answers', (tester) async {
    _useMock(ShotCore());
    final c = _TestController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    final alice = _user(1, 'Alice');
    final bob = _user(2, 'Bob');
    c.accountUser = alice;
    _setView(tester, const Size(1200, 800));

    await tester.pumpWidget(KeyTaoApp(controller: c, initialOnboarding: const OnboardingDto(completed: true)));
    await tester.pumpAndSettle();

    // Direct A -> B switch with late in-flight answer.
    c.selectPage(AppPage.ai);
    await tester.pumpAndSettle();
    final gate = Completer<AiTransformOutcome>();
    c.transformGate = gate;
    await tester.enterText(find.byType(EditableText).last, 'Alice secret');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ai-workbench-submit')));
    await tester.pump();

    c.accountUser = bob;
    c.notifyListeners();
    await tester.pumpAndSettle();
    gate.complete(const AiTransformOutcome(result: 'Alice late answer'));
    await tester.pumpAndSettle();
    expect(find.text('Alice secret'), findsNothing);
    expect(find.text('Alice late answer'), findsNothing);

    // Hide + account switch + resume.
    c.transformGate = null;
    await tester.enterText(find.byType(EditableText).last, 'Bob hidden');
    await tester.pump();
    c.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    await _cycleHideResume(tester, whileHidden: () {
      c.accountUser = alice;
      c.notifyListeners();
    });
    c.selectPage(AppPage.ai);
    await tester.pumpAndSettle();
    expect(find.text('Bob hidden'), findsNothing);

    // Sign out -> leave -> sign in B -> return.
    await tester.enterText(find.byType(EditableText).last, 'Alice signout');
    await tester.pump();
    c.accountUser = null;
    c.notifyListeners();
    await tester.pumpAndSettle();
    c.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    c.accountUser = bob;
    c.notifyListeners();
    await tester.pump();
    c.selectPage(AppPage.ai);
    await tester.pumpAndSettle();
    expect(find.text('Alice signout'), findsNothing);
  });

  testWidgets('UserWordsPage prefix-sum sliver matches exact heights of 300 random rows across edits and resize', (tester) async {
    final api = _PerfCore(comparisons: _generateRandomWords(300, 20261231));
    _useMock(api);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(quickAddChannel, (_) async => throw MissingPluginException());
    addTearDown(() => messenger.setMockMethodCallHandler(quickAddChannel, null));
    final c = _TestController(BridgePlatform.linux)..installedPackages = const [_keytaoPkg];
    addTearDown(c.dispose);
    addTearDown(() {
      tester.view.reset();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    RenderSliverFixedExtentBoxAdaptor findSliver() {
      RenderSliverFixedExtentBoxAdaptor? found;
      void visit(RenderObject ro) {
        if (ro is RenderSliverFixedExtentBoxAdaptor) {
          found = ro;
          return;
        }
        ro.visitChildren(visit);
      }
      tester.renderObject(find.byType(UserWordsPage)).visitChildren(visit);
      return found!;
    }

    ScrollPosition findPos() => tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(UserWordsPage),
        matching: find.byWidgetPredicate((w) => w is Scrollable && w.axis == Axis.vertical),
      ).first,
    ).position;

    Future<double> measureRealTotal(double innerWidth, bool columns, double textScale) async {
      tester.view..devicePixelRatio = 1.0..physicalSize = Size(innerWidth + 100, 800);
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      final keys = List.generate(api.comparisons.length, (_) => GlobalKey());
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData(size: Size(innerWidth + 100, 800), textScaler: TextScaler.linear(textScale)),
        child: _themed(BridgePlatform.linux, Scaffold(
          body: SingleChildScrollView(child: SizedBox(width: innerWidth, child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < api.comparisons.length; i++)
                Builder(key: keys[i], builder: (_) {
                  final row = api.comparisons[i], e = row.entry;
                  return UserWordRow(
                    entry: e, columns: columns, ticks: false, selected: null, onSelect: null,
                    badges: [if (e.remove) const StatusBadge('已移除'), if (hasConflict(row)) const StatusBadge('冲突', tone: Tone.warning)],
                    onEdit: e.remove ? null : () {},
                    action: e.remove
                        ? AppButton('恢复', rank: ButtonRank.ghost, onPress: () {})
                        : AppIconButton(AppIcons.trash, label: '删除 ${e.word}', onPress: () {}),
                  );
                }),
            ],
          ))),
        )),
      ));
      await tester.pump();
      return keys.fold<double>(0.0, (s, k) => s + (k.currentContext!.findRenderObject()! as RenderBox).size.height);
    }

    Future<void> pumpPage(Size size, double scale) async {
      tester.view..devicePixelRatio = 1.0..physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await tester.pumpWidget(_themed(BridgePlatform.linux, UserWordsPage(controller: c, schemeKey: 'keytao')));
      await tester.pumpAndSettle();
    }

    for (final (size, scale, columns) in const [
      (Size(1000, 800), 1.0, true), (Size(390, 800), 1.0, false), (Size(390, 800), 1.5, false),
    ]) {
      await pumpPage(size, scale);
      final sliver = findSliver();
      final extent = sliver.geometry!.scrollExtent;
      final width = sliver.constraints.crossAxisExtent;
      expect(extent, closeTo(await measureRealTotal(width, columns, scale), 0.01));
    }

    await pumpPage(const Size(1000, 800), 1.0);
    final pos = findPos();
    const targetOffset = 5000.0;
    pos.jumpTo(targetOffset);
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('添加').first);
    await tester.pumpAndSettle();
    final addFields = find.descendant(of: find.byType(DialogPane), matching: find.byType(EditableText));
    await tester.enterText(addFields.at(0), '新增长词条用于验证插入后滚动位置与精确总高度不变且正确更新这是一段会换行的长词条');
    await tester.enterText(addFields.at(1), 'xzct');
    await tester.pump();
    await tester.tap(find.descendant(of: find.byType(DialogPane), matching: find.text('添加并部署')));
    await tester.pumpAndSettle();
    expect(pos.pixels, closeTo(targetOffset, 0.1));
    final extentAfterInsert = findSliver().geometry!.scrollExtent;

    final rowToEdit = tester.widgetList<UserWordRow>(find.byType(UserWordRow)).firstWhere((r) => r.onEdit != null);
    rowToEdit.onEdit!();
    await tester.pumpAndSettle();
    final editFields = find.descendant(of: find.byType(DialogPane), matching: find.byType(EditableText));
    await tester.enterText(editFields.at(0), '${rowToEdit.entry.word} 经过编辑变得很长很长并且必然产生额外换行高度变化测试文本');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(pos.pixels, closeTo(targetOffset, 0.1));
    expect(findSliver().geometry!.scrollExtent, greaterThan(extentAfterInsert));

    final rowToDelete = tester.widgetList<UserWordRow>(find.byType(UserWordRow)).where((r) => !r.entry.remove).elementAt(1);
    await tester.tap(find.bySemanticsLabel('删除 ${rowToDelete.entry.word}'));
    await tester.pump();
    expect(find.byType(DeletedWordRow), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(pos.pixels, closeTo(targetOffset, 0.1));
    final wideExtent = findSliver().geometry!.scrollExtent;
    final wideWidth = findSliver().constraints.crossAxisExtent;

    tester.view.physicalSize = const Size(390, 800);
    await tester.pumpAndSettle();
    expect(findPos().pixels, closeTo(targetOffset, 0.1));
    final narrowExtent = findSliver().geometry!.scrollExtent;
    final narrowWidth = findSliver().constraints.crossAxisExtent;

    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    await tester.pumpAndSettle();
    expect(findPos().pixels, closeTo(targetOffset, 0.1));
    final scaledExtent = findSliver().geometry!.scrollExtent;
    final scaledWidth = findSliver().constraints.crossAxisExtent;

    expect(wideExtent, closeTo(await measureRealTotal(wideWidth, true, 1.0), 0.01));
    expect(narrowExtent, closeTo(await measureRealTotal(narrowWidth, false, 1.0), 0.01));
    expect(scaledExtent, closeTo(await measureRealTotal(scaledWidth, false, 1.5), 0.01));
  });

  testWidgets('R3-Proofs 1, 2a-2c, 3: UserWordRow pointer, tooltip, and focus rules', (tester) async {
    var edits = 0;
    var deletes = 0;
    const entry = UserWordDto(id: 1, word: '交互测试', code: 'jhcs');

    Future<void> pumpRow(BridgePlatform platform, {bool ticks = true}) async {
      await tester.pumpWidget(_themed(
        platform,
        Scaffold(body: Center(child: SizedBox(
          width: platform == BridgePlatform.ios ? 390 : 600,
          child: UserWordRow(
            entry: entry, columns: platform != BridgePlatform.ios, ticks: ticks,
            selected: ticks ? false : null, onSelect: ticks ? (_) {} : null,
            badges: const [], onEdit: () => edits++,
            action: AppIconButton(AppIcons.trash, label: '删除 交互测试', onPress: () => deletes++),
          ),
        ))),
      ));
      await tester.pumpAndSettle();
    }

    await pumpRow(BridgePlatform.macOs);
    await tester.tapAt(tester.getCenter(find.text('交互测试')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(AppIconButton), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect((edits, deletes), (0, 0));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byType(AppIconButton)));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('删除 交互测试'), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();

    final btnRect = tester.getRect(find.byType(AppIconButton));
    final g = await tester.startGesture(Offset(btnRect.right - 2, btnRect.center.dy), kind: PointerDeviceKind.mouse);
    await g.moveTo(Offset(btnRect.right + 24, btnRect.center.dy));
    await g.up();
    await tester.pumpAndSettle();
    expect(deletes, 0);

    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final rowPressable = find.descendant(of: find.byType(UserWordRow), matching: find.byType(Pressable)).first;
    final rowFocus = Focus.of(tester.element(find.descendant(of: rowPressable, matching: find.byType(ColoredBox)).first));
    expect((rowFocus.hasFocus, rowFocus.hasPrimaryFocus), (false, false));
    expect(find.ancestor(of: find.byType(TickBox), matching: find.byWidget(tester.widget(rowPressable))), findsNothing);

    await pumpRow(BridgePlatform.ios, ticks: false);
    await tester.longPress(find.byType(AppIconButton));
    await tester.pump();
    expect(find.text('删除 交互测试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(deletes, 0);
  });

  testWidgets('R3-Proof 4 & staticPaint parity across fonts, boldText, mnemonics, and 13-theme matrix', (tester) async {
    final skinCore = SkinCore();
    expect(skinCore.themes.length, 13);
    final kbMaps = ((jsonDecode(File('test/fixtures/input_library.json').readAsStringSync()) as Map<String, dynamic>)['keyboards'] as List).cast<Map<String, dynamic>>();
    final qwertyJson = jsonEncode(kbMaps.firstWhere((k) => k['id'] == 'keytao.qwerty26')['layout']);
    final blankLight = jsonDecode(jsonEncode(skinCore.find('keytao.blank').looks['light']!)) as Map<String, dynamic>;
    _setView(tester, const Size(900, 900));

    // R3-Proof 4: CustomPaint with _StaticKeyboardRowsPainter repaints on systemFonts.
    await tester.pumpWidget(_themed(BridgePlatform.macOs, Scaffold(body: Center(child: MobileKeyboardPreview(
      theme: blankLight, schemeName: '键道6', previewWidth: 360, showToolbar: false, fullHeight: true, fontFamily: 'LateLoadedFont', staticPaint: true,
    )))));
    await tester.pumpAndSettle();
    final cpFinder = find.byWidgetPredicate((w) => w is CustomPaint && w.painter?.runtimeType.toString() == '_StaticKeyboardRowsPainter');
    expect(cpFinder, findsOneWidget);
    final cpRo = tester.renderObject(cpFinder);
    expect(cpRo.debugNeedsPaint, isFalse);
    await PaintingBinding.instance.handleSystemMessage({'type': 'fontsChange'});
    expect(cpRo.debugNeedsPaint, isTrue);

    final keyA = GlobalKey(), keyB = GlobalKey();
    final inkLook = Map<String, dynamic>.from(blankLight)..['font'] = {...?(blankLight['font'] as Map<String, dynamic>?), 'effectiveFamily': 'PerfRulesAsyncInkFont'};
    await tester.pumpWidget(_staticVsInteractive(keyA, keyB, look: inkLook, layoutJson: qwertyJson));
    await tester.pump();
    final inkStyle = tester.widget<ThemeInkText>(find.descendant(of: find.byKey(keyA), matching: find.byType(ThemeInkText)).first).style;
    ThemeFontInkCache.instance.register(inkStyle, const ThemeFontInkMetrics(
      refTopEm: -1.4, refBottomEm: 0.4, inkTopEm: -1.5, inkBottomEm: 0.5, paraTopEm: -0.9, paraBotEm: 0.2, measured: true,
    ));
    await tester.pump();
    final inkDiff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect((inkDiff.maxChannelDiff <= 2, inkDiff.diffPixels), (true, 0));

    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(size: Size(390, 600), boldText: true),
      child: _staticVsInteractive(keyA, keyB, look: blankLight, layoutJson: qwertyJson),
    ));
    await tester.pump();
    await tester.pump();
    final boldDiff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect((boldDiff.maxChannelDiff <= 2, boldDiff.diffPixels), (true, 0));

    final mnemJson = jsonEncode({
      'id': 'test.mnemonic_group',
      'groups': {'highlight': {'background': '#FF0000', 'foreground': '#FFFFFF'}},
      'layers': {'letters': [
        [{'label': 'a', 'value': 'a', 'mnemonic': {'group': 'highlight'}}, {'label': 'b', 'value': 'b'}],
        [{'label': '空格', 'weight': 2.0, 'action': {'type': 'space'}}],
      ]},
    });
    await tester.pumpWidget(_staticVsInteractive(keyA, keyB, look: blankLight, layoutJson: mnemJson, mnemonics: true));
    await tester.pump();
    await tester.pump();
    final mnemDiff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect((mnemDiff.maxChannelDiff <= 2, mnemDiff.diffPixels), (true, 0));

    final layouts = <({String id, String json, bool hasMnemonics, AndroidImeInputSettingsDto? settings})>[];
    for (final kb in kbMaps) {
      final variants = (kb['variants'] as List?)?.cast<Map<String, dynamic>>();
      for (final e in (variants != null && variants.isNotEmpty ? variants : [kb])) {
        layouts.add((id: e['id'] as String, json: jsonEncode(e['layout']), hasMnemonics: e['hasMnemonics'] == true, settings: null));
      }
    }
    final editedLayout = (jsonDecode(qwertyJson) as Map<String, dynamic>)..['height'] = 296..['maxKeyHeight'] = 72..['verticalGap'] = 10;
    layouts.add((id: 'keytao.qwerty26#edited_heights', json: jsonEncode(editedLayout), hasMnemonics: false, settings: _editedKbSettings));

    var checked = 0;
    for (final theme in skinCore.themes) {
      for (final mode in const ['light', 'dark']) {
        final look = theme.looks[mode]! as Map<String, dynamic>;
        for (final layout in layouts) {
          for (final mnem in layout.hasMnemonics ? const [false, true] : const [false]) {
            await tester.pumpWidget(_staticVsInteractive(keyA, keyB, look: look, layoutJson: layout.json, mnemonics: mnem, settings: layout.settings));
            await tester.pump();
            final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
            expect(diff.maxChannelDiff, lessThanOrEqualTo(2), reason: '${theme.id}/$mode/${layout.id}/mnem=$mnem');
            checked++;
          }
        }
      }
    }
    expect(checked, greaterThanOrEqualTo(13 * 2 * 12));
  });

  testWidgets('switching activePage does not rebuild ShellFrame and AI showcase waits for settle', (tester) async {
    _useMock(SkinCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    _setView(tester, const Size(1200, 1400));

    await tester.pumpWidget(KeyTaoApp(controller: c, initialOnboarding: const OnboardingDto(completed: true)));
    await tester.pumpAndSettle();

    final shellFrameEl = tester.element(find.byType(ShellFrame));
    final shellFrameBefore = shellFrameEl.widget;
    c.selectPage(AppPage.ai);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(identical(shellFrameEl.widget, shellFrameBefore), isTrue);

    final dynamic showcase = tester.state(find.byType(AiFeatureShowcase));
    expect(showcase.hasActiveTimer, isFalse);
    expect(showcase.hasRunningAnimation, isFalse);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(showcase.hasActiveTimer, isTrue);
    expect(showcase.hasRunningAnimation, isTrue);
  });

  testWidgets('CoverResizeImage covers wide/tall photos and propagates sync obtainKey errors', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('kt-cover-decode-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final wide = (await tester.runAsync(() => _writeSolidPng(tmp, 'w.png', 2400, 600)))!;
    final tall = (await tester.runAsync(() => _writeSolidPng(tmp, 't.png', 600, 2400)))!;
    final cacheW = themeBackgroundCacheWidth(390, 1.0)!, cacheH = themeBackgroundCacheHeight(300, 1.0)!;
    expect((cacheW, cacheH), (480, 320));
    final wideImg = (await tester.runAsync(() => _resolveProviderImage(
      themeBackgroundPreviewProvider(FileImage(wide), cacheWidth: cacheW, cacheHeight: cacheH, fit: BoxFit.cover),
    )))!;
    addTearDown(wideImg.dispose);
    expect((wideImg.width, wideImg.height), (1280, 320));
    final tallImg = (await tester.runAsync(() => _resolveProviderImage(
      themeBackgroundPreviewProvider(FileImage(tall), cacheWidth: cacheW, cacheHeight: cacheH, fit: BoxFit.cover),
    )))!;
    addTearDown(tallImg.dispose);
    expect((tallImg.width, tallImg.height), (480, 1920));
    await expectLater(
      CoverResizeImage(_SyncErrorImageProvider(), minWidth: 320).obtainKey(ImageConfiguration.empty),
      throwsStateError,
    );
  });

  test('ThemePictures never evicts entries with active listeners above cache cap', () async {
    _useMock(_ManyThemesCore(20));
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    final pictures = ThemePictures.of(c);
    final listeners = <({ValueListenable<ThemeLooks?> l, VoidCallback cb})>[];
    for (var i = 0; i < 20; i++) {
      final l = pictures.watch('test.theme.$i');
      void cb() {}
      l.addListener(cb);
      listeners.add((l: l, cb: cb));
    }
    addTearDown(() {
      for (final item in listeners) {
        item.l.removeListener(item.cb);
      }
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(pictures.cachedLookCount, 20);
    expect(listeners.every((item) => item.l.value != null), isTrue);
    pictures.evictUnused();
    expect(pictures.cachedLookCount, 20);
    for (var i = 0; i < 5; i++) {
      listeners[i].l.removeListener(listeners[i].cb);
    }
    pictures.evictUnused();
    expect(pictures.cachedLookCount, 15);
  });

  testWidgets('Small 1: _PageDeck second drag during cancel animation keeps incoming page visible', (tester) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.ios);
    addTearDown(c.dispose);
    _setView(tester, const Size(390, 800));
    await tester.pumpWidget(_themed(BridgePlatform.ios, AppShell(controller: c)));
    await tester.pumpAndSettle();

    final g1 = await tester.startGesture(const Offset(300, 400), kind: PointerDeviceKind.touch);
    await g1.moveBy(const Offset(-80, 0));
    await tester.pump();
    await g1.up();
    await tester.pump(const Duration(milliseconds: 20));

    final g2 = await tester.startGesture(const Offset(300, 400), kind: PointerDeviceKind.touch);
    await g2.moveBy(const Offset(-100, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.widgetList<Visibility>(find.byType(Visibility)).where((v) => v.visible).length, greaterThanOrEqualTo(2));
    await g2.up();
    await tester.pumpAndSettle();
  });
}
