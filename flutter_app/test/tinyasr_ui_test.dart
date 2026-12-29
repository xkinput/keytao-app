import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/ios_host.dart';
import 'package:keytao/src/rust/api/core.dart'
    show
        SpeechModelStatusDto,
        TinyAsrDownloadDto,
        TinyAsrLanguageDto,
        TinyAsrStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/licences.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/settings/speech_model_widgets.dart'
    show SpeechProgressBar;
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore, deployedLocal;
import 'view_fixture.dart' show ViewController, linuxStatus, windowsStatus;

const _senseVoiceBytes = 254208320;

SpeechModelStatusDto _senseVoice(
  String kind, {
  bool installed = false,
  int done = 0,
  int total = 0,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-a' : null,
  size: installed ? BigInt.from(_senseVoiceBytes) : null,
  installedVersion: installed ? '2026-06-21-a' : null,
  installedSize: installed ? BigInt.from(_senseVoiceBytes) : null,
  availableVersion: '2026-06-21-a',
  availableSize: BigInt.from(_senseVoiceBytes),
);

Map<String, dynamic> _androidStatus({
  List<Map<String, String>> engines = const [
    {'label': 'Google 语音服务', 'component': 'com.google.android.tts/.Svc'},
  ],
  String? preferred,
  bool senseVoiceSupported = true,
  bool tinyAsrSupported = true,
  bool senseVoiceInstalled = false,
  bool tinyAsrInstalled = false,
  bool permissionGranted = true,
}) {
  final usesSenseVoice = preferred == senseVoiceEngineId;
  final usesTinyAsr = preferred == tinyAsrEngineId;
  final usesOffline = usesSenseVoice || usesTinyAsr;
  final systemAvailable = engines.isNotEmpty;
  final ready =
      permissionGranted &&
      (usesSenseVoice
          ? senseVoiceSupported && senseVoiceInstalled
          : usesTinyAsr
          ? tinyAsrSupported && tinyAsrInstalled
          : systemAvailable);
  return {
    'enabled': true,
    'ready': ready,
    'recognitionAvailable': ready,
    'engineInstalled':
        systemAvailable ||
        (senseVoiceSupported && senseVoiceInstalled) ||
        (tinyAsrSupported && tinyAsrInstalled),
    'engineSelected': usesOffline ? ready : systemAvailable,
    'usesSystemDefault': preferred == null && systemAvailable,
    'usesSenseVoice': usesSenseVoice,
    'usesTinyAsr': usesTinyAsr,
    'senseVoiceSupported': senseVoiceSupported,
    'tinyAsrSupported': tinyAsrSupported,
    'senseVoiceInstalled': senseVoiceSupported && senseVoiceInstalled,
    'tinyAsrInstalled': tinyAsrSupported && tinyAsrInstalled,
    'selectionInvalid':
        (usesSenseVoice && !senseVoiceSupported) ||
        (usesTinyAsr && !tinyAsrSupported),
    'preferredEngineComponent': preferred,
    'selectedEngineComponent': preferred,
    'selectedEngineName': usesSenseVoice
        ? senseVoiceEngineName
        : usesTinyAsr
        ? tinyAsrEngineName
        : preferred == null
        ? null
        : engines
              .where((e) => e['component'] == preferred)
              .map((e) => e['label'])
              .firstOrNull,
    'hasModelSettings': !usesOffline && systemAvailable,
    'permissionGranted': permissionGranted,
    'permissionPermanentlyDenied': false,
    'engines': engines,
  };
}

class _FakeIosHost extends IosHost {
  _FakeIosHost(this.calls);

  final List<String> calls;
  bool enabled = true;
  String permission = 'granted';

  Map<String, dynamic> get currentVoice => {
    'enabled': enabled,
    'permission': permission,
    'warmUntil': null,
    'recording': false,
  };

  @override
  Future<Map<String, dynamic>> keyboardStatus() async => {
    'enabled': true,
    'fullAccess': true,
  };

  @override
  Future<Map<String, dynamic>> voiceStatus() async => currentVoice;

  @override
  Future<Map<String, dynamic>> endVoiceWarmSession() async {
    calls.add('endVoiceWarmSession');
    return currentVoice;
  }
}

(AppController, FakeCore, FakeAndroid) _createAndroid({
  Map<String, dynamic>? voiceStatus,
  SpeechModelStatusDto? speechModel,
  TinyAsrStatusDto? tinyAsr,
}) {
  final api = FakeCore()
    ..speechModelStatus = speechModel ?? _senseVoice('none')
    ..tinyAsrStatus = tinyAsr ?? FakeCore.defaultTinyAsrStatus();
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });

  final android = FakeAndroid(api.calls);
  var status = Map<String, dynamic>.from(voiceStatus ?? _androidStatus());
  android.voiceStatusOverride = status;
  android.onSetVoiceEngine = (component) {
    final engines = (status['engines'] as List? ?? const [])
        .cast<Map<String, String>>();
    status = _androidStatus(
      engines: engines,
      preferred: component,
      senseVoiceInstalled: api.speechModelStatus.installed,
      tinyAsrInstalled: api.tinyAsrStatus.languages.any((l) => l.enabled),
      permissionGranted: status['permissionGranted'] == true,
    );
    android.voiceStatusOverride = status;
    return status;
  };

  final c = AppController(
    info: const BridgeInfo(
      platform: BridgePlatform.android,
      appVersion: 'test',
      userRoot: '/isolated/keytao',
    ),
    android: android,
  )
    ..voiceInput = status
    ..speechModel = api.speechModelStatus
    ..tinyAsr = api.tinyAsrStatus;
  addTearDown(c.dispose);
  return (c, api, android);
}

(AppController, FakeCore, _FakeIosHost) _createIos({
  String engine = 'sensevoice',
  SpeechModelStatusDto? speechModel,
  TinyAsrStatusDto? tinyAsr,
}) {
  final api = FakeCore()
    ..iosVoiceEngine = engine
    ..speechModelStatus = speechModel ?? _senseVoice('none')
    ..tinyAsrStatus = tinyAsr ?? FakeCore.defaultTinyAsrStatus();
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });

  final ios = _FakeIosHost(api.calls);
  final c = AppController(
    info: const BridgeInfo(
      platform: BridgePlatform.ios,
      appVersion: 'test',
      userRoot: '/isolated/keytao',
    ),
    ios: ios,
  )
    ..iosKeyboardEnabled = true
    ..iosKeyboardFullAccess = true
    ..iosVoiceEngine = engine
    ..voiceInput = ios.currentVoice
    ..speechModel = api.speechModelStatus
    ..tinyAsr = api.tinyAsrStatus;
  addTearDown(c.dispose);
  return (c, api, ios);
}

(AppController, FakeCore) _createDesktop(
  BridgePlatform platform, {
  String? engine,
  SpeechModelStatusDto? speechModel,
  TinyAsrStatusDto? tinyAsr,
  bool desktopVoiceSupported = true,
}) {
  final initialEngine =
      engine ?? (platform == BridgePlatform.macOs ? 'system' : 'sensevoice');
  final api = FakeCore()
    ..desktopVoiceEngine = initialEngine
    ..speechModelStatus = speechModel ?? _senseVoice('none')
    ..tinyAsrStatus = tinyAsr ?? FakeCore.defaultTinyAsrStatus();
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });

  final c = AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/isolated/keytao',
      desktopVoiceSupported: desktopVoiceSupported,
    ),
    android: FakeAndroid(api.calls),
  )
    ..local = deployedLocal
    ..macosIme = const MacosImeStatusDto(
      installed: true,
      appPath: '/Library/Input Methods/KeyTao.app',
      message: '',
    )
    ..windowsIme = windowsStatus()
    ..linuxIme = linuxStatus
    ..uiSettings = const ImeUiSettingsDto(
      colorScheme: UiColorSchemeDto.auto,
      effectiveColorScheme: EffectiveColorSchemeDto.light,
      orientation: PanelOrientationDto.horizontal,
      embeddedComposition: false,
      hideCandidatePanel: false,
      showTrayModeIndicator: true,
      effectiveEmbeddedComposition: false,
      accentColor: '#3B73D9',
      cornerRadius: null,
      backgroundColor: '',
      fontSize: 18,
      themeExists: true,
      message: '',
    )
    ..desktopVoiceEngine = initialEngine
    ..speechModel = api.speechModelStatus
    ..tinyAsr = api.tinyAsrStatus;
  addTearDown(c.dispose);
  return (c, api);
}

Future<void> _pumpPage(
  WidgetTester tester,
  AppController c,
  WidgetBuilder builder, {
  Size size = const Size(390, 844),
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final dispatcher = tester.platformDispatcher
    ..platformBrightnessTestValue = brightness
    ..textScaleFactorTestValue = textScale;
  addTearDown(dispatcher.clearPlatformBrightnessTestValue);
  addTearDown(dispatcher.clearTextScaleFactorTestValue);

  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      scheme: brightness == Brightness.dark
          ? UiColorSchemeDto.dark
          : UiColorSchemeDto.light,
      home: ListenableBuilder(listenable: c, builder: (ctx, _) => builder(ctx)),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  group('Phone voice section (Android & iOS)', () {
    testWidgets(
      'Android engine chooser shows TinyASR beside SenseVoice, 识别语言 states, and 离线模型 TinyASR row',
      (tester) async {
        final (c, api, android) = _createAndroid(
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );

        // 离线模型 shows SenseVoice and TinyASR below it.
        expect(find.byKey(const ValueKey('tinyasr-model-row')), findsOneWidget);
        expect(find.text('中文、粤语、英、日、韩'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('voice-recognition-language')),
          findsNothing,
        );

        // Engine chooser shows TinyASR beside SenseVoice under 离线.
        await tester.tap(find.text(AppStrings.voiceEngine));
        await tester.pumpAndSettle();
        expect(find.text('系统'), findsOneWidget);
        expect(find.text('离线'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('voice-engine-option-sensevoice')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
          findsOneWidget,
        );

        // Choosing TinyASR when no language is on opens TinyAsrPage and selects TinyASR once first language is ready.
        await tester.tap(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(TinyAsrPage), findsOneWidget);
        expect(android.selectedVoiceEngines, isEmpty);

        // Enable Chinese -> downloads and selects keytao:tinyasr automatically.
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-zh')));
        await tester.pumpAndSettle();
        expect(api.calls, contains('setTinyAsrLanguage:zh:true'));
        expect(android.selectedVoiceEngines, [tinyAsrEngineId]);

        // Go back to VoiceSection -> check 识别语言 single language = 简体中文 & 离线模型 size.
        await tester.tap(find.bySemanticsLabel('返回'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('voice-recognition-language')),
          findsOneWidget,
        );
        expect(find.text('简体中文'), findsOneWidget);
        expect(find.text('已下载 · 56 MB'), findsOneWidget);

        // Switch Chinese to traditional -> shows 繁体中文.
        c.tinyAsr = FakeCore.defaultTinyAsrStatus(
          enabled: {'zh'},
          traditional: true,
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('繁体中文'), findsOneWidget);

        // Several languages on -> value 自动 + second line names with 繁体中文.
        c.tinyAsr = FakeCore.defaultTinyAsrStatus(
          enabled: {'zh', 'en', 'ja'},
          traditional: true,
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('自动'), findsOneWidget);
        expect(find.text('繁体中文、英语、日语'), findsOneWidget);

        // None on while TinyASR is chosen -> 未选择 + TinyASR notice.
        c.tinyAsr = FakeCore.defaultTinyAsrStatus(installedPacks: {'zh'});
        c.notifyListeners();
        await tester.pump();
        expect(find.text('未选择'), findsOneWidget);
        expect(find.text('TinyASR 离线模型尚未下载。'), findsOneWidget);
        expect(find.text(AppStrings.needsSetup), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'iPhone gets 当前语音引擎 with SenseVoice and TinyASR via getVoiceEngine/setVoiceEngine',
      (tester) async {
        final (c, api, _) = _createIos(
          engine: 'sensevoice',
          speechModel: _senseVoice('ready', installed: true),
          tinyAsr: FakeCore.defaultTinyAsrStatus(enabled: {'zh', 'en'}),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );

        expect(find.text(AppStrings.voiceEngine), findsOneWidget);
        expect(find.text(senseVoiceEngineName), findsNWidgets(2));
        expect(
          find.byKey(const ValueKey('voice-recognition-language')),
          findsNothing,
        );

        // Open chooser -> no 系统 heading, has SenseVoice and TinyASR.
        await tester.tap(find.text(AppStrings.voiceEngine));
        await tester.pumpAndSettle();
        expect(find.text('系统'), findsNothing);
        expect(
          find.byKey(const ValueKey('voice-engine-option-sensevoice')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
          findsOneWidget,
        );

        // Select TinyASR (already ready) -> calls setVoiceEngine('tinyasr').
        await tester.tap(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
        );
        await tester.pumpAndSettle();
        expect(api.calls, contains('setVoiceEngine:tinyasr'));
        expect(c.iosVoiceEngine, 'tinyasr');
        expect(c.iosVoiceReady, isTrue);
        expect(c.previewSpaceVoiceAvailable, isTrue);
        expect(find.text('自动'), findsOneWidget);
        expect(find.text('简体中文、英语'), findsOneWidget);

        // Turning off all TinyASR languages makes iOS voice unready with TinyASR notice.
        c.tinyAsr = FakeCore.defaultTinyAsrStatus();
        c.notifyListeners();
        await tester.pump();
        expect(c.iosVoiceReady, isFalse);
        expect(c.previewSpaceVoiceAvailable, isFalse);
        expect(find.text('TinyASR 离线模型尚未下载。'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'iPhone choosing TinyASR when no language is on opens TinyAsrPage and selects tinyasr once first language is ready',
      (tester) async {
        final (c, api, _) = _createIos(
          engine: 'sensevoice',
          speechModel: _senseVoice('ready', installed: true),
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );

        await tester.tap(find.text(AppStrings.voiceEngine));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(TinyAsrPage), findsOneWidget);
        expect(c.iosVoiceEngine, 'sensevoice');

        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-zh')));
        await tester.pumpAndSettle();
        expect(api.calls, contains('setVoiceEngine:tinyasr'));
        expect(c.iosVoiceEngine, 'tinyasr');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'Android without system engine offers 使用 TinyASR when TinyASR is ready and SenseVoice is not installed',
      (tester) async {
        final (c, _, android) = _createAndroid(
          voiceStatus: _androidStatus(engines: const [], tinyAsrInstalled: true),
          speechModel: _senseVoice('none'),
          tinyAsr: FakeCore.defaultTinyAsrStatus(enabled: {'zh'}),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );

        expect(
          find.text('未检测到系统语音引擎，可切换为离线模型 TinyASR。'),
          findsOneWidget,
        );
        await tester.tap(find.text('使用 TinyASR'));
        await tester.pumpAndSettle();
        expect(android.selectedVoiceEngines, [tinyAsrEngineId]);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Android hides TinyASR from chooser, 离线模型 row, and search when tinyAsrSupported is false',
      (tester) async {
        final (c, _, _) = _createAndroid(
          voiceStatus: _androidStatus(
            senseVoiceSupported: true,
            tinyAsrSupported: false,
          ),
          speechModel: _senseVoice('none'),
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );

        expect(find.byKey(const ValueKey('tinyasr-model-row')), findsNothing);
        expect(find.byKey(const ValueKey('speech-model-download')), findsOneWidget);

        await tester.tap(find.text(AppStrings.voiceEngine));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('voice-engine-option-sensevoice')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-engine-option-tinyasr')),
          findsNothing,
        );
        await tester.tap(find.text(AppStrings.cancel));
        await tester.pumpAndSettle();

        final index = buildSearchIndex(c);
        expect(
          filterSearchEntries(index, 'TinyASR', isPhone: true, fromSkin: false)
              .expand((g) => g.entries)
              .where((e) => e.id == 'page:tinyasr'),
          isEmpty,
        );

        // Selected keytao:tinyasr on unsupported ABI shows 已失效 and hides 识别语言.
        c.voiceInput = _androidStatus(
          preferred: tinyAsrEngineId,
          tinyAsrSupported: false,
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('已失效'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('voice-recognition-language')),
          findsNothing,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'single speech download lock disables missing TinyASR switches during SenseVoice download and SenseVoice button during TinyASR download',
      (tester) async {
        final (c, _, _) = _createAndroid(
          speechModel: _senseVoice('downloading', done: 50000000, total: _senseVoiceBytes),
          tinyAsr: FakeCore.defaultTinyAsrStatus(installedPacks: {'yue'}),
        );
        await _pumpPage(tester, c, (_) => TinyAsrPage(controller: c));

        // SenseVoice downloading -> missing zh switch disabled, installed yue switch stays enabled.
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-zh')))
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-yue')))
              .onChanged,
          isNotNull,
        );

        // Now SenseVoice idle and TinyASR downloading -> SenseVoice download button disabled.
        c.speechModel = _senseVoice('none');
        c.tinyAsr = FakeCore.defaultTinyAsrStatus(
          downloading: TinyAsrDownloadDto(
            language: 'zh',
            done: BigInt.from(10000000),
            total: BigInt.from(37000000),
          ),
        );
        await _pumpPage(
          tester,
          c,
          (_) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        );
        expect(
          tester
              .widget<AppButton>(find.byKey(const ValueKey('speech-model-download')))
              .onPress,
          isNull,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    test(
      'iOS refreshVoiceInputStatus reads engine via getVoiceEngine',
      () async {
        final (c, api, _) = _createIos(engine: 'sensevoice');
        api.iosVoiceEngine = 'tinyasr';
        await c.refreshVoiceInputStatus();
        expect(api.calls, contains('getVoiceEngine'));
        expect(c.iosVoiceEngine, 'tinyasr');
      },
    );
  });

  group('TinyASR page behaviour', () {
    testWidgets(
      'plain list without search or headings, download progress, disable other missing switches, cancel, error, installed instant toggle, 简体/繁体, trash',
      (tester) async {
        final (c, api, _) = _createAndroid(
          tinyAsr: FakeCore.defaultTinyAsrStatus(
            enabled: {'zh'},
            installedPacks: {'zh', 'yue'},
          ),
        );
        await _pumpPage(tester, c, (_) => TinyAsrPage(controller: c));

        // Plain list: 5 languages, no search field, no 常用/更多语言 headings.
        expect(find.byType(AppSearchField), findsNothing);
        expect(find.text('常用'), findsNothing);
        expect(find.text('更多语言'), findsNothing);
        for (final name in ['中文', '粤语', '英语', '日语', '韩语']) {
          expect(find.text(name), findsOneWidget);
        }

        // 中文 is on -> shows 简体 / 繁体, no size, no trash.
        expect(find.byKey(const ValueKey('tinyasr-zh-variant')), findsOneWidget);
        expect(find.text('简体'), findsWidgets);
        expect(find.text('繁体'), findsWidgets);
        expect(find.byKey(const ValueKey('tinyasr-delete-zh')), findsNothing);

        // 粤语 is installed & off -> no size line, shows trash button labelled 删除.
        expect(find.byKey(const ValueKey('tinyasr-delete-yue')), findsOneWidget);
        expect(find.bySemanticsLabel('删除'), findsOneWidget);
        expect(find.text('40 MB'), findsNothing);

        // 英语, 日语, 韩语 are missing -> show packed sizes.
        expect(find.text('32 MB'), findsOneWidget);
        expect(find.text('39 MB'), findsOneWidget);
        expect(find.text('38 MB'), findsOneWidget);

        // Toggle 繁体 -> calls setTinyAsrTraditional(true).
        await tester.tap(find.bySemanticsLabel('繁体'));
        await tester.pumpAndSettle();
        expect(api.calls, contains('setTinyAsrTraditional:true'));
        expect(c.tinyAsr?.traditional, isTrue);

        // Start downloading 英语 -> switch is ON, shows progress bar, 日语/韩语 switches disabled, 粤语 (installed) stays enabled!
        final downloadGate = Completer<TinyAsrStatusDto>();
        api.tinyAsrLanguageGate = downloadGate;
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-en')));
        await tester.pump();
        expect(c.tinyAsrDownloadingLanguage, 'en');
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-en')))
              .value,
          isTrue,
        );
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-ja')))
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-ko')))
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<AppSwitch>(
                find.byKey(const ValueKey('tinyasr-switch-yue')),
              )
              .onChanged,
          isNotNull,
        );

        // Emit progress event -> shows 正在下载 16 / 32 MB.
        c.speechModelProgress = const InstallProgressDto(
          stage: 'speech-model-download',
          percent: 50,
          message: '正在下载 16 / 32 MB',
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('正在下载 16 / 32 MB'), findsOneWidget);
        expect(find.byType(SpeechProgressBar), findsOneWidget);

        // Tap 英语 switch again -> cancels download and switch goes back off.
        var cancelled = false;
        api.onCancelSpeechModelDownload = () {
          cancelled = true;
          if (!downloadGate.isCompleted) {
            downloadGate.completeError(StateError('下载已取消'));
          }
        };
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-en')));
        await tester.pumpAndSettle();
        expect(cancelled, isTrue);
        expect(api.calls, contains('cancelSpeechModelDownload'));
        expect(c.tinyAsrError, isNull);
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-en')))
              .value,
          isFalse,
        );

        // Download error -> error banner appears and switch goes back off.
        final errorGate = Completer<TinyAsrStatusDto>();
        api.tinyAsrLanguageGate = errorGate;
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-ja')));
        await tester.pump();
        errorGate.completeError(StateError('网络连接超时'));
        await tester.pumpAndSettle();
        expect(find.text('网络连接超时'), findsOneWidget);
        expect(
          tester
              .widget<AppSwitch>(find.byKey(const ValueKey('tinyasr-switch-ja')))
              .value,
          isFalse,
        );

        // Installed pack (粤语) toggles on immediately without downloading, hiding its trash button.
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-yue')));
        await tester.pumpAndSettle();
        expect(api.calls, contains('setTinyAsrLanguage:yue:true'));
        expect(find.byKey(const ValueKey('tinyasr-delete-yue')), findsNothing);

        // Toggle 粤语 off -> trash button reappears, tapping deletes pack and restores size line.
        await tester.tap(find.byKey(const ValueKey('tinyasr-switch-yue')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('tinyasr-delete-yue')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('tinyasr-delete-yue')));
        await tester.pumpAndSettle();
        expect(api.calls, contains('deleteTinyAsrPack:yue'));
        expect(find.byKey(const ValueKey('tinyasr-delete-yue')), findsNothing);
        expect(find.text('40 MB'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'trash button stays hidden while any sibling language of the same pack is enabled',
      (tester) async {
        final sharedPackStatus = TinyAsrStatusDto(
          languages: [
            TinyAsrLanguageDto(
              id: 'en',
              name: '英语',
              pack: 'en-es-it-pt',
              enabled: true,
              installed: true,
              size: BigInt.from(32201841),
            ),
            TinyAsrLanguageDto(
              id: 'es',
              name: '西班牙语',
              pack: 'en-es-it-pt',
              enabled: false,
              installed: true,
              size: BigInt.from(32201841),
            ),
          ],
          traditional: false,
          installedSize: BigInt.from(43000000),
        );
        final (c, _, _) = _createAndroid(tinyAsr: sharedPackStatus);
        await _pumpPage(tester, c, (_) => TinyAsrPage(controller: c));

        // 英语 is on -> neither 英语 nor 西班牙语 shows trash.
        expect(find.byKey(const ValueKey('tinyasr-delete-en')), findsNothing);
        expect(find.byKey(const ValueKey('tinyasr-delete-es')), findsNothing);

        // Both off -> trash appears on languages of the downloaded pack.
        c.tinyAsr = TinyAsrStatusDto(
          languages: [
            TinyAsrLanguageDto(
              id: 'en',
              name: '英语',
              pack: 'en-es-it-pt',
              enabled: false,
              installed: true,
              size: BigInt.from(32201841),
            ),
            TinyAsrLanguageDto(
              id: 'es',
              name: '西班牙语',
              pack: 'en-es-it-pt',
              enabled: false,
              installed: true,
              size: BigInt.from(32201841),
            ),
          ],
          traditional: false,
          installedSize: BigInt.from(43000000),
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.byKey(const ValueKey('tinyasr-delete-en')), findsOneWidget);
        expect(find.byKey(const ValueKey('tinyasr-delete-es')), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'offline without sizes renders cleanly and still allows toggling',
      (tester) async {
        final (c, _, _) = _createAndroid(
          tinyAsr: FakeCore.defaultTinyAsrStatus(withSizes: false),
        );
        await _pumpPage(tester, c, (_) => TinyAsrPage(controller: c));

        expect(find.text('中文'), findsOneWidget);
        expect(find.textContaining('MB'), findsNothing);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    test(
      'finished first download auto-selects TinyASR when no engine works on Android',
      () async {
        final (androidC, _, android) = _createAndroid(
          voiceStatus: _androidStatus(engines: const []),
          speechModel: _senseVoice('none'),
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        expect(await androidC.setTinyAsrLanguage('zh', true), isTrue);
        expect(android.selectedVoiceEngines, [tinyAsrEngineId]);
      },
    );

    test(
      'finished first download auto-selects TinyASR when no engine works on Windows',
      () async {
        final (winC, winApi) = _createDesktop(
          BridgePlatform.windows,
          engine: 'sensevoice',
          speechModel: _senseVoice('none'),
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        expect(await winC.setTinyAsrLanguage('en', true), isTrue);
        expect(winApi.calls, contains('setDesktopVoiceEngine:tinyasr'));
        expect(winC.desktopVoiceEngine, 'tinyasr');
      },
    );

    test(
      'finished first download auto-selects TinyASR when no engine works on iOS',
      () async {
        final (iosC, iosApi, _) = _createIos(
          engine: 'sensevoice',
          speechModel: _senseVoice('none'),
          tinyAsr: FakeCore.defaultTinyAsrStatus(),
        );
        expect(await iosC.setTinyAsrLanguage('zh', true), isTrue);
        expect(iosApi.calls, contains('setVoiceEngine:tinyasr'));
        expect(iosC.iosVoiceEngine, 'tinyasr');
      },
    );

    testWidgets(
      'layout stays clean on narrow phone (320), wide PC (1280), large text (1.3), and dark mode',
      (tester) async {
        final busyStatus = FakeCore.defaultTinyAsrStatus(
          enabled: {'zh'},
          installedPacks: {'zh', 'yue'},
          downloading: TinyAsrDownloadDto(
            language: 'en',
            done: BigInt.from(16000000),
            total: BigInt.from(32000000),
          ),
        );
        for (final (platform, size, brightness, scale) in const [
          (BridgePlatform.android, Size(320, 640), Brightness.light, 1.3),
          (BridgePlatform.android, Size(320, 640), Brightness.dark, 1.3),
          (BridgePlatform.macOs, Size(1280, 900), Brightness.light, 1.3),
          (BridgePlatform.macOs, Size(1280, 900), Brightness.dark, 1.3),
        ]) {
          final c = ViewController(platform)
            ..tinyAsr = busyStatus
            ..desktopVoiceEngine = 'tinyasr';
          addTearDown(c.dispose);
          await _pumpPage(
            tester,
            c,
            (_) => TinyAsrPage(controller: c),
            size: size,
            brightness: brightness,
            textScale: scale,
          );
          expect(find.text('中文'), findsOneWidget);
          expect(find.text('简体'), findsWidgets);
          expect(find.text('繁体'), findsWidgets);
          expect(find.text('正在下载 16 / 32 MB'), findsOneWidget);
          expect(find.bySemanticsLabel('删除'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );
  });

  group('Desktop settings (Mac, Windows, Linux)', () {
    for (final platform in [
      BridgePlatform.macOs,
      BridgePlatform.windows,
      BridgePlatform.linux,
    ]) {
      testWidgets(
        '${platform.name} offers TinyASR in engine select, opens TinyAsrPage when empty, and shows 识别语言 row',
        (tester) async {
          final (c, api) = _createDesktop(
            platform,
            speechModel: _senseVoice('ready', installed: true),
            tinyAsr: FakeCore.defaultTinyAsrStatus(),
          );
          await _pumpPage(
            tester,
            c,
            (_) => InputSettingsPage(controller: c),
            size: const Size(1280, 960),
          );

          final engineSelect = find.byKey(
            const ValueKey('desktop-voice-engine-select'),
          );
          expect(engineSelect, findsOneWidget);
          expect(find.byKey(const ValueKey('tinyasr-model-row')), findsOneWidget);
          expect(find.text('中文、粤语、英、日、韩'), findsOneWidget);

          // Open engine select -> Mac has macOS 语音识别 + SenseVoice + TinyASR; Win/Linux have SenseVoice + TinyASR.
          await _tapVisible(tester, engineSelect);
          if (platform == BridgePlatform.macOs) {
            expect(find.text(AppStrings.macosVoiceRecognition), findsWidgets);
          } else {
            expect(find.text(AppStrings.macosVoiceRecognition), findsNothing);
          }
          final tinyAsrMenuItem = find.bySemanticsLabel(tinyAsrEngineName);
          expect(tinyAsrMenuItem, findsOneWidget);
          await tester.tap(tinyAsrMenuItem);
          await tester.pumpAndSettle();

          // Opens TinyAsrPage because no language is enabled yet.
          expect(find.byType(TinyAsrPage), findsOneWidget);
          expect(c.desktopVoiceEngine, isNot('tinyasr'));

          // Enable Japanese -> switches desktop engine to tinyasr.
          await tester.tap(find.byKey(const ValueKey('tinyasr-switch-ja')));
          await tester.pumpAndSettle();
          expect(api.calls, contains('setDesktopVoiceEngine:tinyasr'));
          expect(c.desktopVoiceEngine, 'tinyasr');

          // Back to DesktopSettings -> shows 识别语言 = 日语 and 已下载 · N MB.
          await tester.tap(find.bySemanticsLabel('返回'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('voice-recognition-language')),
            findsOneWidget,
          );
          expect(find.text('日语'), findsOneWidget);
          expect(find.text('已下载 · 50 MB'), findsOneWidget);
        },
      );
    }
  });

  group('App search and licences', () {
    for (final (platform, size) in const [
      (BridgePlatform.android, Size(390, 844)),
      (BridgePlatform.macOs, Size(1200, 900)),
    ]) {
      testWidgets(
        'App search finds TinyASR and 识别语言 on ${platform.name} and opens TinyAsrPage',
        (tester) async {
          final (c, _) = platform == BridgePlatform.android
              ? (() {
                  final (ac, api, _) = _createAndroid();
                  return (ac, api);
                })()
              : _createDesktop(platform);
          c.activePage = AppPage.input;
          await _pumpPage(
            tester,
            c,
            (_) => AppShell(controller: c),
            size: size,
          );

          final index = buildSearchIndex(c);
          final tinyHits = filterSearchEntries(
            index,
            'TinyASR',
            isPhone: c.isMobile,
            fromSkin: false,
          ).expand((g) => g.entries).toList();
          expect(tinyHits.map((e) => e.name), contains(tinyAsrEngineName));

          final langHits = filterSearchEntries(
            index,
            '识别语言',
            isPhone: c.isMobile,
            fromSkin: false,
          ).expand((g) => g.entries).toList();
          expect(
            langHits.map((e) => e.name),
            contains(AppStrings.voiceRecognitionLanguage),
          );

          // Open TinyASR from search entry.
          await langHits
              .firstWhere((e) => e.name == AppStrings.voiceRecognitionLanguage)
              .open(tester.element(find.byType(AppShell)), c);
          await tester.pumpAndSettle();
          expect(find.byType(TinyAsrPage), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    test('Windows 7 hides TinyASR and 识别语言 from search index', () {
      final (c, _) = _createDesktop(
        BridgePlatform.windows,
        desktopVoiceSupported: false,
      );
      final index = buildSearchIndex(c);
      expect(
        filterSearchEntries(index, 'TinyASR', isPhone: false, fromSkin: false),
        isEmpty,
      );
      expect(
        filterSearchEntries(index, '识别语言', isPhone: false, fromSkin: false),
        isEmpty,
      );
    });

    testWidgets(
      'Licence page ships TinyASR with GPL-3.0 text and store exception',
      (tester) async {
        final entry = bundledLicences.firstWhere((item) => item.$1 == 'TinyASR');
        expect(entry.$2, 'GPL-3.0-or-later');
        final parts = await tester.runAsync(entry.$3);
        expect(parts, hasLength(2));
        final combined = parts!.map((part) => part.text).join('\n\n');
        expect(combined, contains('GNU GENERAL PUBLIC LICENSE'));
        expect(
          combined,
          contains('Additional permission under GNU GPL version 3 section 7'),
        );
        expect(combined, contains('app store'));
      },
    );
  });
}
