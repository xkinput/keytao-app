import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore;

const _kManifestSizeBytes = 312000000;

Map<String, dynamic> _baseStatus({
  List<Map<String, String>> engines = const [
    {'label': 'Google 语音服务', 'component': 'com.google.android.tts/.Svc'},
  ],
  String? preferred,
  bool? senseVoiceSupported,
  bool senseVoiceInstalled = false,
  bool permissionGranted = true,
}) {
  final effectiveSupported = senseVoiceSupported ?? true;
  final usesSenseVoice = preferred == senseVoiceEngineId;
  final systemAvailable = engines.isNotEmpty;
  return {
    'enabled': true,
    'ready':
        permissionGranted &&
        (usesSenseVoice
            ? effectiveSupported && senseVoiceInstalled
            : systemAvailable),
    'recognitionAvailable': usesSenseVoice
        ? effectiveSupported && senseVoiceInstalled
        : systemAvailable,
    'engineInstalled': systemAvailable || (effectiveSupported && senseVoiceInstalled),
    'engineSelected': usesSenseVoice
        ? effectiveSupported && senseVoiceInstalled
        : systemAvailable,
    'usesSystemDefault': preferred == null && systemAvailable,
    'usesSenseVoice': usesSenseVoice,
    'senseVoiceSupported': ?senseVoiceSupported,
    'senseVoiceInstalled': effectiveSupported && senseVoiceInstalled,
    'selectionInvalid': usesSenseVoice && !effectiveSupported,
    'preferredEngineComponent': preferred,
    'selectedEngineName': usesSenseVoice
        ? senseVoiceEngineName
        : preferred == null
        ? null
        : engines
              .where((e) => e['component'] == preferred)
              .map((e) => e['label'])
              .firstOrNull,
    'hasModelSettings': !usesSenseVoice && systemAvailable,
    'permissionGranted': permissionGranted,
    'permissionPermanentlyDenied': false,
    'engines': engines,
  };
}

SpeechModelStatusDto _model(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
  int availableBytes = _kManifestSizeBytes,
  int installedBytes = _kManifestSizeBytes,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-a' : null,
  size: installed ? BigInt.from(availableBytes) : null,
  installedVersion: installed ? '2026-06-21-a' : null,
  installedSize: installed ? BigInt.from(installedBytes) : null,
  availableVersion: kind == 'update' ? '2026-07-01-b' : '2026-06-21-a',
  availableSize: BigInt.from(availableBytes),
);

(AppController, FakeCore, FakeAndroid) _createAndroidVoice({
  Map<String, dynamic>? voiceStatus,
  SpeechModelStatusDto? speechModel,
}) {
  final api = FakeCore()
    ..speechModelStatus = speechModel ?? _model('none');
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });

  final android = FakeAndroid(api.calls);
  var status = Map<String, dynamic>.from(voiceStatus ?? _baseStatus());
  android.voiceStatusOverride = status;
  android.onSetVoiceEngine = (component) {
    final installed = api.speechModelStatus.installed;
    final engines = (status['engines'] as List? ?? const [])
        .cast<Map<String, String>>();
    status = _baseStatus(
      engines: engines,
      preferred: component,
      senseVoiceInstalled: installed,
      permissionGranted: status['permissionGranted'] == true,
    );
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
    ..speechModel = api.speechModelStatus;
  addTearDown(c.dispose);
  return (c, api, android);
}

Future<void> _pumpVoice(
  WidgetTester tester,
  AppController controller,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: BridgePlatform.android,
      home: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => SettingsSubPage(
          title: ToolsPage.title,
          children: [VoiceSection(controller: controller)],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'renders none, downloading, ready, and update states using manifest sizes',
    (tester) async {
      final (c, _, _) = _createAndroidVoice(
        voiceStatus: _baseStatus(),
        speechModel: _model('none'),
      );
      await _pumpVoice(tester, c);

      // 1. None state uses manifest size (312 MB, not hardcoded 254 MB)
      expect(find.text('离线模型'), findsOneWidget);
      expect(find.text('SenseVoice'), findsOneWidget);
      expect(find.text('普通话、粤语、英、日、韩 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-download')), findsOneWidget);

      // 2. Downloading state shows progress and cancel button
      c.speechModel = _model(
        'downloading',
        done: 156000000,
        total: _kManifestSizeBytes,
      );
      c.notifyListeners();
      await tester.pump();
      expect(find.text('正在下载 156 / 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-cancel')), findsOneWidget);

      // 3. Ready state shows installed size and delete button
      c.speechModel = _model('ready', installed: true);
      c.notifyListeners();
      await tester.pump();
      expect(find.text('已下载 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-update')), findsNothing);

      // 4. Update state shows new manifest size with update + delete buttons
      c.speechModel = _model(
        'update',
        installed: true,
        availableBytes: 340000000,
        installedBytes: _kManifestSizeBytes,
      );
      c.notifyListeners();
      await tester.pump();
      expect(find.text('有新版本 · 340 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-update')), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'rule 1: choosing SenseVoice without model asks to download and selects it when done via real AppController',
    (tester) async {
      final (c, api, android) = _createAndroidVoice(
        voiceStatus: _baseStatus(),
        speechModel: _model('none'),
      );
      await _pumpVoice(tester, c);

      // Open chooser -> verify 系统 and 离线 groups + manifest size
      await tester.tap(find.text(AppStrings.voiceEngine));
      await tester.pumpAndSettle();
      expect(find.text('系统'), findsOneWidget);
      expect(find.text('离线'), findsOneWidget);
      expect(find.text('需要下载 312 MB'), findsOneWidget);

      // Tap SenseVoice -> opens download confirmation dialog
      await tester.tap(find.byKey(const ValueKey('voice-engine-option-sensevoice')));
      await tester.pumpAndSettle();
      expect(find.text('下载 SenseVoice 模型？'), findsOneWidget);
      expect(find.text('大小 312 MB，下载后不联网也能用。'), findsOneWidget);

      // Cancel does not start download or switch engine
      await tester.tap(find.text(AppStrings.cancel));
      await tester.pumpAndSettle();
      expect(api.calls.where((call) => call == 'downloadSpeechModel'), isEmpty);
      expect(android.selectedVoiceEngines, isEmpty);

      // Pick SenseVoice again and confirm download
      await tester.tap(find.text(AppStrings.voiceEngine));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-engine-option-sensevoice')));
      await tester.pumpAndSettle();

      final downloadGate = Completer<SpeechModelStatusDto>();
      api.speechModelDownloadGate = downloadGate;
      await tester.tap(find.text(AppStrings.download).last);
      await tester.pump();
      expect(
        api.calls.where((call) => call == 'downloadSpeechModel'),
        hasLength(1),
      );
      expect(c.speechModelBusy, isTrue);
      expect(android.selectedVoiceEngines, isEmpty);

      // Completing download switches engine to SenseVoice via real AppController.
      downloadGate.complete(_model('ready', installed: true));
      await tester.pumpAndSettle();
      expect(android.selectedVoiceEngines, [senseVoiceEngineId]);
      expect(c.voiceInput?['usesSenseVoice'], isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'rule 2 & 3: SenseVoice hides engine settings and deleting active model returns to follow system via real AppController',
    (tester) async {
      final (c, api, android) = _createAndroidVoice(
        voiceStatus: _baseStatus(
          preferred: senseVoiceEngineId,
          senseVoiceInstalled: true,
        ),
        speechModel: _model('ready', installed: true, availableBytes: 254208320, installedBytes: 254208320),
      );
      await _pumpVoice(tester, c);

      // Rule 3: 语音引擎设置 is hidden while SenseVoice is active
      expect(find.text(AppStrings.voiceChooseModel), findsNothing);
      expect(find.text(AppStrings.ready), findsOneWidget);

      // Rule 2: Deleting the model in use goes back to 跟随系统 (null) via real AppController
      await tester.tap(find.byKey(const ValueKey('speech-model-delete')));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((call) => call == 'deleteSpeechModel'),
        hasLength(1),
      );
      expect(android.selectedVoiceEngines, [null]);
      expect(c.voiceInput?['usesSenseVoice'], isFalse);

      // System engine is active again -> 语音引擎设置 reappears
      expect(find.text(AppStrings.voiceChooseModel), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'without any system recognizer the page offers offline SenseVoice instead of dead-end notice',
    (tester) async {
      final (c, _, _) = _createAndroidVoice(
        voiceStatus: _baseStatus(engines: const []),
        speechModel: _model('none', availableBytes: 254208320),
      );
      await _pumpVoice(tester, c);

      expect(find.text(AppStrings.needsSetup), findsOneWidget);
      expect(find.text('下载 SenseVoice'), findsOneWidget);
      // Engine row is still tappable so the user can pick offline SenseVoice
      await tester.tap(find.text(AppStrings.voiceEngine));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-engine-option-sensevoice')), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'when senseVoiceSupported is false SenseVoice is not offered in chooser, banners, or download row',
    (tester) async {
      final (c, _, _) = _createAndroidVoice(
        voiceStatus: _baseStatus(senseVoiceSupported: false),
        speechModel: _model('none', availableBytes: 254208320),
      );
      await _pumpVoice(tester, c);

      // Download row and 离线模型 section are hidden when unsupported and not installed.
      expect(find.text('离线模型'), findsNothing);
      expect(find.byKey(const ValueKey('speech-model-download')), findsNothing);

      // Chooser hides SenseVoice and 离线 group.
      await tester.tap(find.text(AppStrings.voiceEngine));
      await tester.pumpAndSettle();
      expect(find.text('系统'), findsOneWidget);
      expect(find.text('离线'), findsNothing);
      expect(find.byKey(const ValueKey('voice-engine-option-sensevoice')), findsNothing);
      await tester.tap(find.text(AppStrings.cancel));
      await tester.pumpAndSettle();

      // Without system engines and unsupported ABI, banner does not offer SenseVoice.
      c.voiceInput = _baseStatus(engines: const [], senseVoiceSupported: false);
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(AppStrings.voiceEngineNotInstalled), findsOneWidget);
      expect(find.text('下载 SenseVoice'), findsNothing);
      expect(find.text('使用 SenseVoice'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'when senseVoiceSupported is false an already installed model can still be deleted without offering update',
    (tester) async {
      final (c, api, _) = _createAndroidVoice(
        voiceStatus: _baseStatus(senseVoiceSupported: false),
        speechModel: _model(
          'update',
          installed: true,
          availableBytes: 340000000,
          installedBytes: _kManifestSizeBytes,
        ),
      );
      await _pumpVoice(tester, c);

      expect(find.text('离线模型'), findsOneWidget);
      expect(find.text('已下载 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-update')), findsNothing);
      expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('speech-model-delete')));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((call) => call == 'deleteSpeechModel'),
        hasLength(1),
      );
      // Once deleted, the unsupported 离线模型 section disappears.
      expect(find.text('离线模型'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('a silent server delays no refresh and its late answer changes nothing', () async {
    final (c, api, _) = _createAndroidVoice(
      speechModel: _model('ready', installed: true),
    );
    final gate = api.speechModelRemoteGate = Completer<void>();

    expect(
      await c.refreshState().timeout(const Duration(seconds: 5)),
      isTrue,
    );
    expect(api.calls, contains('speechModelStatus:true'));
    expect(
      await c.refreshVoiceInputStatus().timeout(const Duration(seconds: 5)),
      isTrue,
    );

    expect(await c.deleteSpeechModel(), isTrue);
    expect(c.speechModel?.installed, isFalse);
    gate.complete();
    await pumpEventQueue();
    expect(c.speechModel?.installed, isFalse);
  });
}
