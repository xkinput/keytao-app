import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' as core;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_view.dart';
import 'package:keytao/src/ui/features/library/user_word_row.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart'
    show quickAddChannel;
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_ink_text.dart';
import 'package:material_ui/material_ui.dart';

import '../screenshots/shots.dart' show ShotController, ShotCore;
import '../skin_fixture.dart' show SkinCore;

void _useMock(RustLibApi api) {
  if (RustLib.instance.initialized) RustLib.dispose();
  RustLib.initMock(api: api);
}

class _SchemeUpdatePollCore extends ShotCore {
  Completer<List<SchemeUpdateDto>>? updatesGate;
  Completer<AppUpdateDto>? appUpdateGate;

  static const noUpdate = AppUpdateDto(
    hasUpdate: false,
    latestVersion: '1.0.0',
    currentVersion: '1.0.0',
    releaseUrl: '',
    tagName: 'v1.0.0',
    runtime: 'macos',
    channel: 'stable',
    currentRuntime: 'macos',
    notes: '',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListInstalledPackages => Future.value(
          const <InstalledPackageDto>[],
        ),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreCheckSchemeUpdates =>
          updatesGate?.future ?? Future.value(const <SchemeUpdateDto>[]),
        #crateApiCoreCheckAppUpdate =>
          appUpdateGate?.future ?? Future.value(noUpdate),
        _ => super.noSuchMethod(invocation),
      };
}

class _PackageLogoAndKeyboardCore extends ShotCore {
  _PackageLogoAndKeyboardCore(this.otherLogoPath);
  final String otherLogoPath;
  String currentSchema = 'keytao';
  ActiveKeyboardStatusDto activeKeyboardStatus = const ActiveKeyboardStatusDto(
    id: 'keytao.qwerty26',
    name: '26 键',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreInputEngineEnabled => Future.value(true),
        #crateApiCoreCheckLocalSchema => Future.value(
          const LocalSchemaDto(
            installed: true,
            deployed: true,
            buildAvailable: true,
            version: '1.0',
            schemas: ['keytao', 'xmjd'],
            installedScheme: 'keytao',
          ),
        ),
        #crateApiCoreListInstalledPackages => Future.value([
          const InstalledPackageDto(
            schemeKey: 'keytao',
            version: '1.0',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            version: '1.0',
            active: false,
            hasPackageZip: true,
            logoPath: otherLogoPath,
          ),
        ]),
        #crateApiCoreIsolatedPackages => Future.value(
          const <IsolatedPackageDto>[],
        ),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreGetSchemas => Future.value(
          SchemaListDto(
            current: currentSchema,
            schemas: const [
              SchemaDto(id: 'keytao', name: '键道6'),
              SchemaDto(id: 'xmjd', name: '星空键道'),
            ],
          ),
        ),
        #crateApiCoreGetSchemaSwitches => Future.value(
          const <SchemaSwitchDto>[],
        ),
        #crateApiCoreActiveSchemaLogoPath => Future.value(null),
        #crateApiCoreGetActiveKeyboardStatus => Future.value(
          activeKeyboardStatus,
        ),
        #crateApiCoreGetKeyboardLibrary => Future.value(
          const <KeyboardSummaryDto>[],
        ),
        #crateApiCoreGetRecommendedKeyboardForSchema =>
          Future<KeyboardSummaryDto?>.value(null),
        #crateApiCoreGetDesktopEnglishSwitchKey => Future.value(
          const core.DesktopEnglishSwitchKeyDto(key: 'shift', schemaKeys: []),
        ),
        #crateApiCoreGetDesktopSwitcherHotkey => Future.value(
          const core.DesktopSwitcherHotkeyDto(key: 'schema', schemaKeys: []),
        ),
        #crateApiCoreGetDesktopAiShortcuts => Future.value(
          const core.DesktopAiShortcutsDto(
            assistant: '',
            liveTranslate: '',
            livePolish: '',
          ),
        ),
        _ => super.noSuchMethod(invocation),
      };
}

class _Words20kCore extends ShotCore {
  final List<UserWordDto> words = List.generate(
    20000,
    (i) => UserWordDto(id: i + 1, word: '自造词条$i', code: 'zz$i'),
  );
  late final List<UserWordComparisonDto> comparisons = [
    for (final w in words)
      UserWordComparisonDto(
        entry: w,
        status: 'new',
        words: const [],
        codes: const [],
      ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListUserWords => Future.value(words),
        #crateApiCoreCompareUserWords => Future.value(comparisons),
        #crateApiCoreAccountPendingWords => Future.value('[]'),
        _ => super.noSuchMethod(invocation),
      };
}

class _MutableWordsCore extends ShotCore {
  _MutableWordsCore(this.comparisons);

  List<UserWordComparisonDto> comparisons;

  List<UserWordDto> get words => [for (final c in comparisons) c.entry];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiCoreListUserWords:
        return Future.value(List<UserWordDto>.of(words));
      case #crateApiCoreCompareUserWords:
        return Future.value(List<UserWordComparisonDto>.of(comparisons));
      case #crateApiCoreAccountPendingWords:
        return Future.value('[]');
      case #crateApiCoreContributionEnabled:
        return Future.value(false);
      case #crateApiCorePrepareQuickAddDeploy:
        return Future<void>.value();
      case #crateApiCoreLookupUserWord:
        final word = invocation.namedArguments[#word] as String;
        final code = invocation.namedArguments[#code] as String;
        return Future.value(
          UserWordComparisonDto(
            entry: UserWordDto(id: 0, word: word, code: code),
            status: 'new',
            words: const [],
            codes: const [],
          ),
        );
      case #crateApiCoreDeleteUserWord:
        final id = invocation.namedArguments[#id] as int;
        comparisons = comparisons.where((c) => c.entry.id != id).toList();
        return Future<void>.value();
      case #crateApiCoreAddUserWord:
        final word = invocation.namedArguments[#word] as String;
        final code = invocation.namedArguments[#code] as String;
        final nextId =
            comparisons.fold<int>(0, (m, c) => math.max(m, c.entry.id)) + 1;
        comparisons = [
          UserWordComparisonDto(
            entry: UserWordDto(id: nextId, word: word, code: code),
            status: 'new',
            words: const [],
            codes: const [],
          ),
          ...comparisons,
        ];
        return Future.value(const UserWordMutationDto(alreadyExists: false));
      case #crateApiCoreUpdateUserWord:
        final id = invocation.namedArguments[#id] as int;
        final word = invocation.namedArguments[#word] as String;
        final code = invocation.namedArguments[#code] as String;
        comparisons = [
          for (final c in comparisons)
            if (c.entry.id == id)
              UserWordComparisonDto(
                entry: UserWordDto(
                  id: c.entry.id,
                  word: word,
                  code: code,
                  remove: c.entry.remove,
                ),
                status: c.status,
                words: c.words,
                codes: c.codes,
              )
            else
              c,
        ];
        return Future.value(const UserWordMutationDto(alreadyExists: false));
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

class _MutableWordsController extends ShotController {
  _MutableWordsController(super.platform);

  @override
  Future<bool> deployActivePackage({
    String? schemeKey,
    String? dictionaryPackage,
    String? dictionarySchema,
  }) async => true;
}

class _ManyThemesCore extends SkinCore {
  _ManyThemesCore(int count) {
    final base = themes.first;
    extraThemes = {
      for (var i = 0; i < count; i++)
        'test.theme.$i': ThemeExportDto(
          id: 'test.theme.$i',
          fileName: 'test.theme.$i.json',
          json: jsonEncode(base.source),
          shareString: 'SHARE-$i',
          useFile: false,
        ),
    };
  }

  late final Map<String, ThemeExportDto> extraThemes;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiCoreExportTheme) {
      final id = invocation.namedArguments[#id] as String;
      final extra = extraThemes[id];
      if (extra != null) return Future.value(extra);
    }
    return super.noSuchMethod(invocation);
  }
}

List<UserWordComparisonDto> _generateRandomWords(int count, int seed) {
  final rng = math.Random(seed);
  const wordsPool = [
    '词',
    '自造词',
    '键盘布局优化',
    '输入法皮肤编辑器主题颜色自定义',
    '这是一条很长很长用来测试多行折行高度精确计算的中文词条示例文本',
    'KeyTao PrefixSum Sliver Exact Height Verification MultiLine Entry',
    '中英混排 Mixed Text 1234567890 测试折行与徽章换行高度是否完全一致',
    '极长不间断词条测试折行边界高度精度验证示例一二三四五六七八九十零壹贰叁肆伍陆柒捌玖拾',
  ];
  const statuses = ['new', 'existing', 'code_taken', 'word_has_code'];
  return List.generate(count, (i) {
    final base = wordsPool[rng.nextInt(wordsPool.length)];
    final repeats = rng.nextInt(3) == 0 ? 2 : 1;
    final word = repeats == 1 ? '$base#$i' : '$base $base #$i';
    final remove = rng.nextInt(12) == 0;
    final status = remove ? 'existing' : statuses[rng.nextInt(statuses.length)];
    return UserWordComparisonDto(
      entry: UserWordDto(
        id: i + 1,
        word: word,
        code: 'c${i.toString().padLeft(4, '0')}',
        remove: remove,
      ),
      status: status,
      words: const [],
      codes: const [],
    );
  });
}

Future<({int diffPixels, int maxChannelDiff})> _diffKeys(
  GlobalKey aKey,
  GlobalKey bKey,
) async {
  final aRo = aKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bRo = bKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final imgA = await aRo.toImage(pixelRatio: 1.0);
  final imgB = await bRo.toImage(pixelRatio: 1.0);
  try {
    final bytesA = (await imgA.toByteData(format: ui.ImageByteFormat.rawRgba))!
        .buffer
        .asUint8List();
    final bytesB = (await imgB.toByteData(format: ui.ImageByteFormat.rawRgba))!
        .buffer
        .asUint8List();
    if (bytesA.length != bytesB.length) {
      return (diffPixels: -1, maxChannelDiff: 255);
    }
    var diffPx = 0;
    var maxCh = 0;
    for (var i = 0; i < bytesA.length; i += 4) {
      final m = math.max(
        math.max(
          (bytesA[i] - bytesB[i]).abs(),
          (bytesA[i + 1] - bytesB[i + 1]).abs(),
        ),
        math.max(
          (bytesA[i + 2] - bytesB[i + 2]).abs(),
          (bytesA[i + 3] - bytesB[i + 3]).abs(),
        ),
      );
      if (m > maxCh) maxCh = m;
      if (m > 2) diffPx++;
    }
    return (diffPixels: diffPx, maxChannelDiff: maxCh);
  } finally {
    imgA.dispose();
    imgB.dispose();
  }
}

Future<File> _writeSolidPng(
  Directory dir,
  String name,
  int width,
  int height,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = const Color(0xFF336699),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('${dir.path}/$name');
    file.writeAsBytesSync(data!.buffer.asUint8List());
    return file;
  } finally {
    image.dispose();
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    if (RustLib.instance.initialized) RustLib.dispose();
  });

  test(
    'background scheme update check does not spin schemeLibraryRefreshing while user refreshSchemeLibrary notifies start and end',
    () async {
      final api = _SchemeUpdatePollCore();
      _useMock(api);
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      c.installedPackages = const [];
      c.schemeUpdates = const [];

      final observedBg = <bool>[];
      void bgListener() => observedBg.add(c.schemeLibraryRefreshing);
      c.addListener(bgListener);

      api.updatesGate = Completer<List<SchemeUpdateDto>>();
      final bgPending = c.refreshSchemeUpdates(retryMissingAddonVersions: false);
      expect(
        c.schemeLibraryRefreshing,
        isFalse,
        reason: 'Background page-open check must never spin the refresh button',
      );
      api.updatesGate!.complete(const []);
      await bgPending;
      expect(c.schemeLibraryRefreshing, isFalse);
      expect(observedBg, isNot(contains(true)));
      c.removeListener(bgListener);

      // User-initiated refresh must spin and notify both true and false even
      // when zero updates exist.
      final observedUser = <bool>[];
      c.addListener(() => observedUser.add(c.schemeLibraryRefreshing));

      api.updatesGate = Completer<List<SchemeUpdateDto>>();
      final userPending = c.refreshSchemeLibrary();
      expect(c.schemeLibraryRefreshing, isTrue);
      expect(observedUser, contains(true));

      api.updatesGate!.complete(const []);
      await userPending;
      expect(c.schemeLibraryRefreshing, isFalse);
      expect(observedUser.last, isFalse);
    },
  );

  test(
    'silent app update check does not flip checkingAppUpdate while checkAppUpdateNow notifies start and end',
    () async {
      final api = _SchemeUpdatePollCore();
      _useMock(api);
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);

      // Silent auto-check triggered via onResume must not flip checkingAppUpdate.
      api.appUpdateGate = Completer<AppUpdateDto>();
      c.onResume();
      expect(c.checkingAppUpdate, isFalse);
      expect(c.canChangeAppUpdateChannel, isTrue);
      api.appUpdateGate!.complete(_SchemeUpdatePollCore.noUpdate);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(c.checkingAppUpdate, isFalse);

      // User-initiated checkAppUpdateNow flips checkingAppUpdate with notifies.
      final observed = <bool>[];
      c.addListener(() => observed.add(c.checkingAppUpdate));

      api.appUpdateGate = Completer<AppUpdateDto>();
      final pending = c.checkAppUpdateNow();
      expect(c.checkingAppUpdate, isTrue);
      expect(observed, contains(true));

      api.appUpdateGate!.complete(_SchemeUpdatePollCore.noUpdate);
      await pending;
      expect(c.checkingAppUpdate, isFalse);
      expect(observed.last, isFalse);
    },
  );

  testWidgets(
    'phone SchemeCard detail sheet updates live on progressListenable ticks',
    (tester) async {
      _useMock(ShotCore());
      final c = ShotController(BridgePlatform.ios);
      addTearDown(c.dispose);
      c.installingSchemeKey = 'keytao';
      c.receiveInstallProgressForTest(
        const InstallProgressDto(
          stage: 'downloading',
          percent: 15,
          message: '下载中 15%',
        ),
      );

      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 180,
                child: SchemeCard(
                  controller: c,
                  view: (_) => SchemeView(
                    schemeKey: 'keytao',
                    name: '键道6',
                    job: downloadJob(c.installProgress?.percent ?? 0),
                    actions: const [],
                    menu: [
                      [MenuEntry('详情', onPress: () {})],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('键道6'));
      await tester.pumpAndSettle();
      final progressInSheet = find.descendant(
        of: find.byType(DialogPane),
        matching: find.byType(AppProgress),
      );
      expect(progressInSheet, findsOneWidget);
      expect(
        tester.widget<AppProgress>(progressInSheet).value,
        closeTo(0.15, 0.01),
      );

      c.receiveInstallProgressForTest(
        const InstallProgressDto(
          stage: 'downloading',
          percent: 75,
          message: '下载中 75%',
        ),
      );
      await tester.pump();

      expect(
        tester.widget<AppProgress>(progressInSheet).value,
        closeTo(0.75, 0.01),
      );
    },
  );

  test(
    'refreshSchemas notifies listeners on non-active package logo change and activeKeyboardStatus change',
    () async {
      final tmp = Directory.systemTemp.createTempSync('kt-r2-logo-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logoFile = File('${tmp.path}/xmjd.png')
        ..writeAsBytesSync([1, 2, 3]);

      final api = _PackageLogoAndKeyboardCore(logoFile.path);
      _useMock(api);
      final c = ShotController(BridgePlatform.android);
      addTearDown(c.dispose);
      await c.refreshSchemas();
      final versionBefore = c.schemaLogoVersion(logoFile.path);

      var notifies = 0;
      c.addListener(() => notifies++);

      // 1. Non-active package logo changes on disk.
      logoFile.writeAsBytesSync([1, 2, 3, 4, 5, 6, 7, 8]);
      await c.refreshSchemas();
      expect(c.schemaLogoVersion(logoFile.path), isNot(equals(versionBefore)));
      expect(notifies, greaterThan(0));

      // 2. activeKeyboardStatus changes during live refresh (even when
      // currentSchemaId changes back or only keyboard status differs).
      notifies = 0;
      api.currentSchema = 'xmjd';
      api.activeKeyboardStatus = const ActiveKeyboardStatusDto(
        id: 'keytao.qwerty26',
        name: '26 键',
        problem: KeyboardProblemDto(
          code: 'invalid',
          message: '布局已损坏',
          requestedId: 'custom.broken',
          canReapply: false,
          fellBackToDefault: true,
        ),
      );
      await c.refreshLiveSchemaSwitchesForTest();
      expect(c.activeKeyboardFallbackProblem, isNotNull);
      expect(notifies, greaterThan(0));
    },
  );

  testWidgets(
    'AiWorkbenchCard never leaks Account A draft to Account B across hide and resume',
    (tester) async {
      _useMock(ShotCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      c.accountUser = const AccountUserDto(
        id: 1,
        name: 'Alice',
        email: 'alice@example.com',
        badges: [],
      );

      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      c.selectPage(AppPage.ai);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(EditableText).last,
        'Alice private draft',
      );
      await tester.pump();
      expect(find.text('Alice private draft'), findsOneWidget);

      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      c.accountUser = const AccountUserDto(
        id: 2,
        name: 'Bob',
        email: 'bob@example.com',
        badges: [],
      );
      c.notifyListeners();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      c.selectPage(AppPage.ai);
      await tester.pumpAndSettle();

      expect(find.text('Alice private draft'), findsNothing);
    },
  );

  testWidgets(
    'AiWorkbenchCard never leaks Account A draft to Account B without hiding in any order of sign-out, sign-in, and page changes',
    (tester) async {
      _useMock(ShotCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      const alice = AccountUserDto(
        id: 1,
        name: 'Alice',
        email: 'alice@example.com',
        badges: [],
      );
      const bob = AccountUserDto(
        id: 2,
        name: 'Bob',
        email: 'bob@example.com',
        badges: [],
      );
      c.accountUser = alice;

      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      // Order 1: Direct A -> B switch while staying on AiPage.
      c.selectPage(AppPage.ai);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).last, 'Alice order 1');
      await tester.pump();
      expect(find.text('Alice order 1'), findsOneWidget);

      c.accountUser = bob;
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('Alice order 1'), findsNothing);

      // Order 2: Type as Bob -> leave to InputPage -> sign out -> sign in as Alice -> return to AiPage.
      await tester.enterText(find.byType(EditableText).last, 'Bob order 2');
      await tester.pump();
      expect(find.text('Bob order 2'), findsOneWidget);

      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      c.accountUser = null;
      c.notifyListeners();
      await tester.pump();
      c.accountUser = alice;
      c.notifyListeners();
      await tester.pump();
      c.selectPage(AppPage.ai);
      await tester.pumpAndSettle();
      expect(find.text('Bob order 2'), findsNothing);

      // Order 3: Type as Alice -> sign out on AiPage -> switch away -> sign in as Bob -> return.
      await tester.enterText(find.byType(EditableText).last, 'Alice order 3');
      await tester.pump();
      expect(find.text('Alice order 3'), findsOneWidget);

      c.accountUser = null;
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('Alice order 3'), findsNothing);

      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      c.accountUser = bob;
      c.notifyListeners();
      await tester.pump();
      c.selectPage(AppPage.ai);
      await tester.pumpAndSettle();
      expect(find.text('Alice order 3'), findsNothing);
    },
  );

  testWidgets(
    'UserWordsPage 20k-row list uses prefix-sum sliver instead of O(N) SliverVariedExtentList',
    (tester) async {
      _useMock(_Words20kCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      c.installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          version: '1.0',
          active: true,
          inUse: true,
          hasPackageZip: true,
          supportsUserWords: true,
        ),
      ];

      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: UserWordsPage(controller: c, schemeKey: 'keytao'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(SliverVariedExtentList), findsNothing);
    },
  );

  testWidgets(
    'UserWordsPage prefix-sum sliver matches exact real heights of 300 random rows and preserves scroll position across insert, edit, delete, width, and textScale changes',
    (tester) async {
      final initialRows = _generateRandomWords(300, 20261231);
      final api = _MutableWordsCore(List.of(initialRows));
      _useMock(api);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        quickAddChannel,
        (_) async => throw MissingPluginException(),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(quickAddChannel, null));
      final c = _MutableWordsController(BridgePlatform.linux);
      addTearDown(c.dispose);
      c.installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          version: '1.0',
          active: true,
          inUse: true,
          hasPackageZip: true,
          supportsUserWords: true,
        ),
      ];

      RenderSliverFixedExtentBoxAdaptor findPrefixSliver() {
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

      ScrollPosition findScrollPosition() => tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(UserWordsPage),
              matching: find.byWidgetPredicate(
                (w) => w is Scrollable && w.axis == Axis.vertical,
              ),
            ).first,
          )
          .position;

      Future<({double totalHeight, List<double> rowHeights})> measureRealRows(
        List<UserWordComparisonDto> rows, {
        required double innerWidth,
        required bool columns,
        required double textScale,
        UserWordDto? pendingDeleted,
      }) async {
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = Size(innerWidth + 100, 800);
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        final keys = List.generate(rows.length, (_) => GlobalKey());
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: Size(innerWidth + 100, 800),
              textScaler: TextScaler.linear(textScale),
            ),
            child: KeyTaoTheme(
              platform: BridgePlatform.linux,
              scheme: UiColorSchemeDto.light,
              home: Scaffold(
                body: SingleChildScrollView(
                  child: SizedBox(
                    width: innerWidth,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < rows.length; i++)
                          Builder(
                            key: keys[i],
                            builder: (_) {
                              final row = rows[i];
                              final entry = row.entry;
                              if (pendingDeleted != null &&
                                  pendingDeleted == entry) {
                                return DeletedWordRow(
                                  word: entry.word,
                                  columns: columns,
                                  onUndo: () {},
                                );
                              }
                              final badges = <StatusBadge>[
                                if (entry.remove) const StatusBadge('已移除'),
                                if (hasConflict(row))
                                  const StatusBadge(
                                    '冲突',
                                    tone: Tone.warning,
                                  ),
                              ];
                              return UserWordRow(
                                entry: entry,
                                columns: columns,
                                ticks: false,
                                selected: null,
                                onSelect: null,
                                badges: badges,
                                onEdit: entry.remove ? null : () {},
                                action: entry.remove
                                    ? AppButton(
                                        '恢复',
                                        rank: ButtonRank.ghost,
                                        onPress: () {},
                                      )
                                    : RowActionIconButton(
                                        AppIcons.trash,
                                        label: '删除 ${entry.word}',
                                        onPress: () {},
                                      ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final heights = <double>[];
        var sum = 0.0;
        for (final k in keys) {
          final h = (k.currentContext!.findRenderObject()! as RenderBox)
              .size
              .height;
          heights.add(h);
          sum += h;
        }
        return (totalHeight: sum, rowHeights: heights);
      }

      Future<void> pumpWordsPage({
        required Size windowSize,
        required double textScale,
      }) async {
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = windowSize;
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.linux,
            scheme: UiColorSchemeDto.light,
            home: UserWordsPage(controller: c, schemeKey: 'keytao'),
          ),
        );
        await tester.pumpAndSettle();
      }

      addTearDown(() {
        tester.view.reset();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      // 1. Compare exact total height against 300 real rows at wide desktop (1000, scale 1.0).
      await pumpWordsPage(windowSize: const Size(1000, 800), textScale: 1.0);
      final wideSliver = findPrefixSliver();
      final wideInnerWidth = wideSliver.constraints.crossAxisExtent;
      final wideSliverExtent = wideSliver.geometry!.scrollExtent;

      final realWide = await measureRealRows(
        api.comparisons,
        innerWidth: wideInnerWidth,
        columns: true,
        textScale: 1.0,
      );
      expect(
        wideSliverExtent,
        closeTo(realWide.totalHeight, 0.01),
        reason: 'Wide 300-row prefix-sum total height must equal real rendered height',
      );

      // 2. Compare exact total height at narrow width (390, scale 1.0) and large text (390, scale 1.5).
      await pumpWordsPage(windowSize: const Size(390, 800), textScale: 1.0);
      final narrowSliver = findPrefixSliver();
      final narrowInnerWidth = narrowSliver.constraints.crossAxisExtent;
      final narrowSliverExtent = narrowSliver.geometry!.scrollExtent;
      final realNarrow = await measureRealRows(
        api.comparisons,
        innerWidth: narrowInnerWidth,
        columns: false,
        textScale: 1.0,
      );
      expect(
        narrowSliverExtent,
        closeTo(realNarrow.totalHeight, 0.01),
        reason: 'Narrow 300-row prefix-sum total height must equal real rendered height',
      );

      await pumpWordsPage(windowSize: const Size(390, 800), textScale: 1.5);
      final scaledSliver = findPrefixSliver();
      final scaledInnerWidth = scaledSliver.constraints.crossAxisExtent;
      final scaledSliverExtent = scaledSliver.geometry!.scrollExtent;
      final realScaled = await measureRealRows(
        api.comparisons,
        innerWidth: scaledInnerWidth,
        columns: false,
        textScale: 1.5,
      );
      expect(
        scaledSliverExtent,
        closeTo(realScaled.totalHeight, 0.01),
        reason: '1.5x textScale 300-row prefix-sum total height must equal real rendered height',
      );

      // 3. Scroll to middle on wide window, then verify insert, edit, delete,
      // width change, and text scale change keep scroll position and exact height.
      await pumpWordsPage(windowSize: const Size(1000, 800), textScale: 1.0);
      final pos = findScrollPosition();
      const targetOffset = 5000.0;
      pos.jumpTo(targetOffset);
      await tester.pumpAndSettle();
      expect(pos.pixels, closeTo(targetOffset, 0.1));

      // Insert a long multi-line word via the UI (添加 dialog).
      await tester.tap(find.bySemanticsLabel('添加').first);
      await tester.pumpAndSettle();
      final insertedWord =
          '新增长词条用于验证插入后滚动位置与精确总高度不变且正确更新这是一段会换行的长词条';
      final dialogFields = find.descendant(
        of: find.byType(DialogPane),
        matching: find.byType(EditableText),
      );
      await tester.enterText(dialogFields.at(0), insertedWord);
      await tester.enterText(dialogFields.at(1), 'xzct');
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(DialogPane),
          matching: find.text('添加并部署'),
        ),
      );
      await tester.pumpAndSettle();

      expect(pos.pixels, closeTo(targetOffset, 0.1));
      final extentAfterInsert = findPrefixSliver().geometry!.scrollExtent;

      // Edit a visible row near the current scroll offset to a much longer word.
      final visibleRows = tester
          .widgetList<UserWordRow>(find.byType(UserWordRow))
          .where((r) => r.onEdit != null)
          .toList();
      final rowToEdit = visibleRows.first;
      rowToEdit.onEdit!();
      await tester.pumpAndSettle();
      final editFields = find.descendant(
        of: find.byType(DialogPane),
        matching: find.byType(EditableText),
      );
      await tester.enterText(
        editFields.at(0),
        '${rowToEdit.entry.word} 经过编辑变得很长很长并且必然产生额外换行高度变化测试文本',
      );
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(pos.pixels, closeTo(targetOffset, 0.1));
      final extentAfterEdit = findPrefixSliver().geometry!.scrollExtent;
      expect(extentAfterEdit, greaterThan(extentAfterInsert));

      // Delete another visible row (pending DeletedWordRow -> flush/commit).
      final visibleAfterEdit = tester
          .widgetList<UserWordRow>(find.byType(UserWordRow))
          .where((r) => !r.entry.remove)
          .toList();
      final rowToDelete = visibleAfterEdit[1];
      await tester.tap(find.bySemanticsLabel('删除 ${rowToDelete.entry.word}'));
      await tester.pump();
      expect(find.byType(DeletedWordRow), findsOneWidget);
      expect(pos.pixels, closeTo(targetOffset, 0.1));

      // Wait for undo window to commit the deletion (5s).
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(pos.pixels, closeTo(targetOffset, 0.1));
      final extentAfterDelete = findPrefixSliver().geometry!.scrollExtent;
      final finalWideWidth = findPrefixSliver().constraints.crossAxisExtent;

      // Change width live (1000 -> 390) without recreating the page state.
      tester.view.physicalSize = const Size(390, 800);
      await tester.pumpAndSettle();
      expect(findScrollPosition().pixels, closeTo(targetOffset, 0.1));
      final extentAfterWidthChange = findPrefixSliver().geometry!.scrollExtent;
      final narrowWidthLive = findPrefixSliver().constraints.crossAxisExtent;

      // Change text scale live (1.0 -> 1.5) without recreating the page state.
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      await tester.pumpAndSettle();
      expect(findScrollPosition().pixels, closeTo(targetOffset, 0.1));
      final extentAfterScaleChange = findPrefixSliver().geometry!.scrollExtent;
      final scaledWidthLive = findPrefixSliver().constraints.crossAxisExtent;

      // Cross-check all three final heights against real rendered rows.
      final realFinalWide = await measureRealRows(
        api.comparisons,
        innerWidth: finalWideWidth,
        columns: true,
        textScale: 1.0,
      );
      expect(extentAfterDelete, closeTo(realFinalWide.totalHeight, 0.01));

      final realFinalNarrow = await measureRealRows(
        api.comparisons,
        innerWidth: narrowWidthLive,
        columns: false,
        textScale: 1.0,
      );
      expect(extentAfterWidthChange, closeTo(realFinalNarrow.totalHeight, 0.01));

      final realFinalScaled = await measureRealRows(
        api.comparisons,
        innerWidth: scaledWidthLive,
        columns: false,
        textScale: 1.5,
      );
      expect(extentAfterScaleChange, closeTo(realFinalScaled.totalHeight, 0.01));
    },
  );

  testWidgets(
    'staticPaint repaints when ThemeFontInkCache finishes measuring a font',
    (tester) async {
      final skinCore = SkinCore();
      final library =
          jsonDecode(File('test/fixtures/input_library.json').readAsStringSync())
              as Map<String, dynamic>;
      final qwerty = (library['keyboards'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((k) => k['id'] == 'keytao.qwerty26');
      final qwertyJson = jsonEncode(qwerty['layout']);
      final look =
          jsonDecode(jsonEncode(skinCore.find('keytao.blank').looks['light']!))
              as Map<String, dynamic>;
      look['font'] = {
        ...?(look['font'] as Map<String, dynamic>?),
        'effectiveFamily': 'Review2AsyncInkFont',
      };

      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final keyA = GlobalKey();
      final keyB = GlobalKey();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              RepaintBoundary(
                key: keyA,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: false,
                  ),
                ),
              ),
              RepaintBoundary(
                key: keyB,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      final inkStyle = tester
          .widget<ThemeInkText>(
            find
                .descendant(
                  of: find.byKey(keyA),
                  matching: find.byType(ThemeInkText),
                )
                .first,
          )
          .style;
      ThemeFontInkCache.instance.register(
        inkStyle,
        const ThemeFontInkMetrics(
          refTopEm: -1.4,
          refBottomEm: 0.4,
          inkTopEm: -1.5,
          inkBottomEm: 0.5,
          paraTopEm: -0.9,
          paraBotEm: 0.2,
          measured: true,
        ),
      );
      await tester.pump();

      final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
      expect(diff.maxChannelDiff, lessThanOrEqualTo(2));
      expect(diff.diffPixels, 0);
    },
  );

  testWidgets(
    'staticPaint hints match interactive ThemeInkText when font has non-standard ink metrics',
    (tester) async {
      final skinCore = SkinCore();
      final library =
          jsonDecode(File('test/fixtures/input_library.json').readAsStringSync())
              as Map<String, dynamic>;
      final qwerty = (library['keyboards'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((k) => k['id'] == 'keytao.qwerty26');
      final qwertyJson = jsonEncode(qwerty['layout']);
      final look =
          jsonDecode(jsonEncode(skinCore.find('keytao.blank').looks['light']!))
              as Map<String, dynamic>;
      look['font'] = {
        ...?(look['font'] as Map<String, dynamic>?),
        'effectiveFamily': 'Review2PrewarmedInkFont',
      };

      ThemeFontInkCache.instance.register(
        const TextStyle(
          fontFamily: 'Review2PrewarmedInkFont',
          fontFamilyFallback: ['Noto Color Emoji'],
        ),
        const ThemeFontInkMetrics(
          refTopEm: -1.3,
          refBottomEm: 0.35,
          inkTopEm: -1.4,
          inkBottomEm: 0.45,
          paraTopEm: -0.9,
          paraBotEm: 0.2,
          measured: true,
        ),
      );

      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final keyA = GlobalKey();
      final keyB = GlobalKey();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              RepaintBoundary(
                key: keyA,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: false,
                  ),
                ),
              ),
              RepaintBoundary(
                key: keyB,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
      expect(diff.maxChannelDiff, lessThanOrEqualTo(2));
      expect(diff.diffPixels, 0);
    },
  );

  testWidgets(
    'staticPaint matches interactive preview when MediaQuery.boldText is true',
    (tester) async {
      final skinCore = SkinCore();
      final library =
          jsonDecode(File('test/fixtures/input_library.json').readAsStringSync())
              as Map<String, dynamic>;
      final qwerty = (library['keyboards'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((k) => k['id'] == 'keytao.qwerty26');
      final qwertyJson = jsonEncode(qwerty['layout']);
      final look =
          skinCore.find('keytao.blank').looks['light']! as Map<String, dynamic>;

      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final keyA = GlobalKey();
      final keyB = GlobalKey();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(390, 600), boldText: true),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                RepaintBoundary(
                  key: keyA,
                  child: SizedBox(
                    width: 390,
                    child: MobileKeyboardPreview(
                      theme: look,
                      schemeName: '键道6',
                      layoutJsonOverride: qwertyJson,
                      showToolbar: false,
                      fullHeight: true,
                      staticPaint: false,
                    ),
                  ),
                ),
                RepaintBoundary(
                  key: keyB,
                  child: SizedBox(
                    width: 390,
                    child: MobileKeyboardPreview(
                      theme: look,
                      schemeName: '键道6',
                      layoutJsonOverride: qwertyJson,
                      showToolbar: false,
                      fullHeight: true,
                      staticPaint: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
      expect(diff.maxChannelDiff, lessThanOrEqualTo(2));
      expect(diff.diffPixels, 0);
    },
  );

  testWidgets(
    'staticPaint preserves mnemonic.group styling when mnemonic has no text',
    (tester) async {
      final skinCore = SkinCore();
      final look =
          skinCore.find('keytao.blank').looks['light']! as Map<String, dynamic>;
      final layoutJson = jsonEncode({
        'id': 'test.mnemonic_group',
        'groups': {
          'highlight': {'background': '#FF0000', 'foreground': '#FFFFFF'},
        },
        'layers': {
          'letters': [
            [
              {
                'label': 'a',
                'value': 'a',
                'mnemonic': {'group': 'highlight'},
              },
              {'label': 'b', 'value': 'b'},
            ],
            [
              {
                'label': '空格',
                'weight': 2.0,
                'action': {'type': 'space'},
              },
            ],
          ],
        },
      });

      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final keyA = GlobalKey();
      final keyB = GlobalKey();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              RepaintBoundary(
                key: keyA,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: layoutJson,
                    mnemonicHintsOverride: true,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: false,
                  ),
                ),
              ),
              RepaintBoundary(
                key: keyB,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: layoutJson,
                    mnemonicHintsOverride: true,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
      expect(diff.maxChannelDiff, lessThanOrEqualTo(2));
      expect(diff.diffPixels, 0);
    },
  );

  testWidgets(
    'staticPaint matches interactive MobileKeyboardPreview within 2 per channel across all built-in keyboards, variants, 13 themes, light/dark, mnemonics, and edited heights',
    (tester) async {
      final skinCore = SkinCore();
      expect(skinCore.themes.length, 13);

      final library =
          jsonDecode(File('test/fixtures/input_library.json').readAsStringSync())
              as Map<String, dynamic>;
      final layouts = <({
        String id,
        String json,
        bool hasMnemonics,
        AndroidImeInputSettingsDto? settings,
      })>[];
      for (final kb in (library['keyboards'] as List).cast<Map<String, dynamic>>()) {
        final variants = (kb['variants'] as List?)?.cast<Map<String, dynamic>>();
        if (variants != null && variants.isNotEmpty) {
          for (final v in variants) {
            layouts.add((
              id: v['id'] as String,
              json: jsonEncode(v['layout']),
              hasMnemonics: v['hasMnemonics'] == true,
              settings: null,
            ));
          }
        } else {
          layouts.add((
            id: kb['id'] as String,
            json: jsonEncode(kb['layout']),
            hasMnemonics: kb['hasMnemonics'] == true,
            settings: null,
          ));
        }
      }
      // Add one keyboard with edited layout heights & heightScale.
      final qwertyBase = (library['keyboards'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((k) => k['id'] == 'keytao.qwerty26');
      final editedLayout =
          jsonDecode(jsonEncode(qwertyBase['layout'])) as Map<String, dynamic>;
      editedLayout['height'] = 296;
      editedLayout['maxKeyHeight'] = 72;
      editedLayout['verticalGap'] = 10;
      layouts.add((
        id: 'keytao.qwerty26#edited_heights',
        json: jsonEncode(editedLayout),
        hasMnemonics: false,
        settings: const AndroidImeInputSettingsDto(
          hapticsEnabled: false,
          hapticIntensity: 0,
          enterKeyBehavior: 'default',
          keyPreviewEnabled: true,
          longPressDelayMs: 300,
          keyboardHeightScale: 125,
          deleteSpeed: 'normal',
          englishMode: 'auto',
          backspaceGestureMode: 'off',
          keyboardHeightDp: 296,
          candidateBarHeightDp: 40,
          swipeThresholdDp: 24.0,
          keySoundEnabled: false,
          keySoundVolume: 50,
          keyHintVisible: true,
          mnemonicHintsEnabled: false,
          flickKeysEnabled: true,
          numberRowEnabled: true,
          candidateFontScale: 1.0,
          doubleSpacePeriodEnabled: true,
          embeddedComposition: false,
          symbolAutoReturn: true,
          phrases: [],
          clipboardHistoryEnabled: false,
          clipboardHistoryLimit: 20,
          clipboardSuggestionEnabled: false,
          clipboardSuggestionTimeoutSec: 60,
          clipboardReturnAfterPaste: false,
          clipboardHideSensitive: true,
          floatingPortraitEnabled: false,
          floatingPortraitScale: 100,
          floatingLandscapeEnabled: false,
          floatingLandscapeScale: 100,
          message: '',
        ),
      ));

      await tester.binding.setSurfaceSize(const Size(900, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final keyA = GlobalKey();
      final keyB = GlobalKey();

      Future<void> checkCase({
        required String label,
        required Map<String, dynamic> look,
        required String layoutJson,
        required bool mnemonics,
        required AndroidImeInputSettingsDto? settings,
      }) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                RepaintBoundary(
                  key: keyA,
                  child: SizedBox(
                    width: 390,
                    child: MobileKeyboardPreview(
                      theme: look,
                      schemeName: '键道6',
                      layoutJsonOverride: layoutJson,
                      mnemonicHintsOverride: mnemonics,
                      keyboardSettings: settings,
                      showToolbar: false,
                      fullHeight: true,
                      staticPaint: false,
                    ),
                  ),
                ),
                RepaintBoundary(
                  key: keyB,
                  child: SizedBox(
                    width: 390,
                    child: MobileKeyboardPreview(
                      theme: look,
                      schemeName: '键道6',
                      layoutJsonOverride: layoutJson,
                      mnemonicHintsOverride: mnemonics,
                      keyboardSettings: settings,
                      showToolbar: false,
                      fullHeight: true,
                      staticPaint: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
        expect(
          diff.maxChannelDiff,
          lessThanOrEqualTo(2),
          reason: '$label diverged: diffPx=${diff.diffPixels}, maxCh=${diff.maxChannelDiff}',
        );
      }

      // Full matrix: all 12 built-in layouts/variants (+ edited heights) × all
      // 13 themes × light & dark × (mnemonics off & on for mnemonic keyboards).
      var checked = 0;
      for (final theme in skinCore.themes) {
        for (final mode in const ['light', 'dark']) {
          final look = theme.looks[mode]! as Map<String, dynamic>;
          for (final layout in layouts) {
            final mnemonicModes = layout.hasMnemonics
                ? const [false, true]
                : const [false];
            for (final mnem in mnemonicModes) {
              await checkCase(
                label: '${theme.id}/$mode/${layout.id}/mnem=$mnem',
                look: look,
                layoutJson: layout.json,
                mnemonics: mnem,
                settings: layout.settings,
              );
              checked++;
            }
          }
        }
      }
      expect(checked, greaterThanOrEqualTo(13 * 2 * 12));
    },
  );

  testWidgets(
    'switching activePage does not rebuild ShellFrame and AI showcase starts only after slide settles',
    (tester) async {
      _useMock(SkinCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 1400);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      final shellFrameEl = tester.element(find.byType(ShellFrame));
      final shellFrameBefore = shellFrameEl.widget;

      // Switch to AiPage; mid-slide the AI showcase must NOT be ticking yet.
      c.selectPage(AppPage.ai);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        identical(shellFrameEl.widget, shellFrameBefore),
        isTrue,
        reason: 'Switching activePage must not rebuild ShellFrame',
      );
      final showcaseFinder = find.byType(AiFeatureShowcase);
      expect(showcaseFinder, findsOneWidget);
      final dynamic showcaseState = tester.state(showcaseFinder);
      expect(
        showcaseState.hasActiveTimer,
        isFalse,
        reason: 'AI showcase timer must wait until page slide settles',
      );
      expect(
        showcaseState.hasRunningAnimation,
        isFalse,
        reason: 'AI showcase fill animation must wait until page slide settles',
      );

      // Once the slide finishes, the showcase starts playing.
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(showcaseState.hasActiveTimer, isTrue);
      expect(showcaseState.hasRunningAnimation, isTrue);
    },
  );

  testWidgets(
    'CoverResizeImage decodes wide 2400x600 and tall 600x2400 photos by the covering side',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('kt-cover-decode-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final wideFile = (await tester.runAsync(
        () => _writeSolidPng(tmp, 'wide.png', 2400, 600),
      ))!;
      final tallFile = (await tester.runAsync(
        () => _writeSolidPng(tmp, 'tall.png', 600, 2400),
      ))!;

      // Target BoxFit.cover box: 390×300 at 1x -> steps 480×320.
      final cacheW = themeBackgroundCacheWidth(390, 1.0)!;
      final cacheH = themeBackgroundCacheHeight(300, 1.0)!;
      expect(cacheW, 480);
      expect(cacheH, 320);

      final wideImg = (await tester.runAsync(
        () => _resolveProviderImage(
          themeBackgroundPreviewProvider(
            FileImage(wideFile),
            cacheWidth: cacheW,
            cacheHeight: cacheH,
            fit: BoxFit.cover,
          ),
        ),
      ))!;
      addTearDown(wideImg.dispose);
      // 2400×600 scaled to cover height 320 -> 1280×320 (not downscaled to 480×120!).
      expect(wideImg.width, 1280);
      expect(wideImg.height, 320);

      final tallImg = (await tester.runAsync(
        () => _resolveProviderImage(
          themeBackgroundPreviewProvider(
            FileImage(tallFile),
            cacheWidth: cacheW,
            cacheHeight: cacheH,
            fit: BoxFit.cover,
          ),
        ),
      ))!;
      addTearDown(tallImg.dispose);
      // 600×2400 scaled to cover width 480 -> 480×1920 (not downscaled to 80×320!).
      expect(tallImg.width, 480);
      expect(tallImg.height, 1920);
    },
  );

  test(
    'ThemePictures never evicts entries with active listeners even above cache cap',
    () async {
      _useMock(_ManyThemesCore(20));
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      final pictures = ThemePictures.of(c);

      final listeners = <({ValueListenable<ThemeLooks?> listenable, VoidCallback cb})>[];
      for (var i = 0; i < 20; i++) {
        final listenable = pictures.watch('test.theme.$i');
        void cb() {}
        listenable.addListener(cb);
        listeners.add((listenable: listenable, cb: cb));
      }
      addTearDown(() {
        for (final item in listeners) {
          item.listenable.removeListener(item.cb);
        }
      });

      // Let the async loader finish all 20 entries.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(pictures.cachedLookCount, 20);
      for (final item in listeners) {
        expect(item.listenable.value, isNotNull);
      }

      // evictUnused must keep all listened entries, then drop once detached.
      pictures.evictUnused();
      expect(pictures.cachedLookCount, 20);

      for (var i = 0; i < 5; i++) {
        listeners[i].listenable.removeListener(listeners[i].cb);
      }
      pictures.evictUnused();
      expect(pictures.cachedLookCount, 15);
    },
  );

  testWidgets(
    'hide and resume preserves expanded ThemeGrid state on SkinPage',
    (tester) async {
      _useMock(SkinCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      c.selectPage(AppPage.skin);
      await tester.pumpAndSettle();
      final showAll = find.byWidgetPredicate(
        (w) => w is AppButton && w.label.startsWith('显示全部'),
      );
      expect(showAll, findsOneWidget);
      tester.widget<AppButton>(showAll).onPress!();
      await tester.pumpAndSettle();
      expect(showAll, findsNothing);

      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      c.selectPage(AppPage.skin);
      await tester.pumpAndSettle();
      expect(find.textContaining('显示全部'), findsNothing);
    },
  );

  testWidgets(
    'active SkinPage keeps real ThemeThumbnail previews when hidden',
    (tester) async {
      _useMock(SkinCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      tester.view
        ..devicePixelRatio = 1.0
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      c.selectPage(AppPage.skin);
      await tester.pumpAndSettle();
      final thumbKeyboards = find.descendant(
        of: find.byType(ThemeThumbnail),
        matching: find.byType(MobileKeyboardPreview),
      );
      expect(thumbKeyboards, findsWidgets);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(thumbKeyboards, findsWidgets);
    },
  );
}
