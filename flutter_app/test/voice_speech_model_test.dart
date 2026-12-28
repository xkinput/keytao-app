import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _FakeVoiceController extends ViewController {
  _FakeVoiceController() : super(BridgePlatform.android);

  final selectedEngines = <String?>[];
  int downloadCalls = 0;
  int cancelCalls = 0;
  int deleteCalls = 0;
  Completer<bool>? pendingDownload;
  bool downloadSucceeds = true;
  BigInt manifestSize = BigInt.from(312000000);

  @override
  Future<bool> setVoiceEngine(String? component) async {
    selectedEngines.add(component);
    final installed =
        speechModel?.installed == true || voiceInput?['senseVoiceInstalled'] == true;
    final usesSenseVoice = component == senseVoiceEngineId;
    final current = Map<String, dynamic>.from(voiceInput ?? const {});
    final engines = current['engines'] as List? ?? const [];
    final permissionGranted = current['permissionGranted'] == true;
    final systemAvailable = engines.isNotEmpty;
    voiceInput = {
      ...current,
      'preferredEngineComponent': component,
      'usesSenseVoice': usesSenseVoice,
      'senseVoiceInstalled': installed,
      'usesSystemDefault': component == null && systemAvailable,
      'engineInstalled': systemAvailable || installed,
      'engineSelected': usesSenseVoice ? installed : systemAvailable,
      'selectedEngineName': usesSenseVoice
          ? senseVoiceEngineName
          : component == null
          ? null
          : engines
                .cast<Map>()
                .where((e) => e['component'] == component)
                .map((e) => e['label'] as String?)
                .firstOrNull,
      'hasModelSettings': !usesSenseVoice && systemAvailable,
      'ready': permissionGranted && (usesSenseVoice ? installed : systemAvailable),
    };
    notifyListeners();
    return true;
  }

  @override
  Future<bool> downloadSpeechModel({bool selectWhenDone = false}) async {
    downloadCalls++;
    speechModelBusy = true;
    speechModel = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'downloading',
      installed: speechModel?.installed ?? false,
      done: BigInt.from(120000000),
      total: manifestSize,
      availableSize: manifestSize,
      installedSize: speechModel?.installedSize,
    );
    notifyListeners();

    final ok = pendingDownload != null
        ? await pendingDownload!.future
        : downloadSucceeds;
    speechModelBusy = false;
    if (ok) {
      speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'ready',
        installed: true,
        done: BigInt.zero,
        total: BigInt.zero,
        version: '2026-06-21-test',
        size: manifestSize,
        installedVersion: '2026-06-21-test',
        installedSize: manifestSize,
        availableVersion: '2026-06-21-test',
        availableSize: manifestSize,
      );
      if (selectWhenDone) {
        await setVoiceEngine(senseVoiceEngineId);
      } else {
        voiceInput = {...?voiceInput, 'senseVoiceInstalled': true};
        notifyListeners();
      }
    } else {
      speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'none',
        installed: false,
        done: BigInt.zero,
        total: BigInt.zero,
        availableSize: manifestSize,
      );
      notifyListeners();
    }
    return ok;
  }

  @override
  Future<void> cancelSpeechModelDownload() async {
    cancelCalls++;
    pendingDownload?.complete(false);
    pendingDownload = null;
  }

  @override
  Future<bool> deleteSpeechModel() async {
    deleteCalls++;
    final wasUsingSenseVoice = isSenseVoiceSelected;
    speechModel = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'none',
      installed: false,
      done: BigInt.zero,
      total: BigInt.zero,
      availableSize: manifestSize,
    );
    if (wasUsingSenseVoice) {
      await setVoiceEngine(null);
    } else {
      voiceInput = {...?voiceInput, 'senseVoiceInstalled': false};
      notifyListeners();
    }
    return true;
  }
}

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

Future<void> _pumpVoice(
  WidgetTester tester,
  _FakeVoiceController controller,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(controller.dispose);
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
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus()
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'none',
          installed: false,
          done: BigInt.zero,
          total: BigInt.zero,
          availableSize: BigInt.from(312000000),
        );
      await _pumpVoice(tester, c);

      // 1. None state uses manifest size (312 MB, not hardcoded 254 MB)
      expect(find.text('离线模型'), findsOneWidget);
      expect(find.text('SenseVoice'), findsOneWidget);
      expect(find.text('普通话、粤语、英、日、韩 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-download')), findsOneWidget);

      // 2. Downloading state shows progress and cancel button
      c.speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'downloading',
        installed: false,
        done: BigInt.from(156000000),
        total: BigInt.from(312000000),
        availableSize: BigInt.from(312000000),
      );
      c.notifyListeners();
      await tester.pump();
      expect(find.text('正在下载 156 / 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-cancel')), findsOneWidget);

      // 3. Ready state shows installed size and delete button
      c.speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'ready',
        installed: true,
        done: BigInt.zero,
        total: BigInt.zero,
        version: '2026-06-21-a',
        size: BigInt.from(312000000),
        installedVersion: '2026-06-21-a',
        installedSize: BigInt.from(312000000),
        availableVersion: '2026-06-21-a',
        availableSize: BigInt.from(312000000),
      );
      c.notifyListeners();
      await tester.pump();
      expect(find.text('已下载 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-update')), findsNothing);

      // 4. Update state shows new manifest size with update + delete buttons
      c.speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'update',
        installed: true,
        done: BigInt.zero,
        total: BigInt.zero,
        version: '2026-07-01-b',
        size: BigInt.from(340000000),
        installedVersion: '2026-06-21-a',
        installedSize: BigInt.from(312000000),
        availableVersion: '2026-07-01-b',
        availableSize: BigInt.from(340000000),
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
    'rule 1: choosing SenseVoice without model asks to download and selects it when done',
    (tester) async {
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus()
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'none',
          installed: false,
          done: BigInt.zero,
          total: BigInt.zero,
          availableSize: BigInt.from(312000000),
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
      expect(c.downloadCalls, 0);
      expect(c.selectedEngines, isEmpty);

      // Pick SenseVoice again and confirm download
      await tester.tap(find.text(AppStrings.voiceEngine));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-engine-option-sensevoice')));
      await tester.pumpAndSettle();

      c.pendingDownload = Completer<bool>();
      await tester.tap(find.text(AppStrings.download).last);
      await tester.pump();
      expect(c.downloadCalls, 1);
      expect(c.selectedEngines, isEmpty);

      // Completing download switches engine to SenseVoice
      c.pendingDownload!.complete(true);
      await tester.pumpAndSettle();
      expect(c.selectedEngines, [senseVoiceEngineId]);
      expect(c.voiceInput?['usesSenseVoice'], isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'rule 2 & 3: SenseVoice hides engine settings and deleting active model returns to follow system',
    (tester) async {
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus(
          preferred: senseVoiceEngineId,
          senseVoiceInstalled: true,
        )
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'ready',
          installed: true,
          done: BigInt.zero,
          total: BigInt.zero,
          version: '2026-06-21-a',
          size: BigInt.from(254208320),
          installedVersion: '2026-06-21-a',
          installedSize: BigInt.from(254208320),
          availableVersion: '2026-06-21-a',
          availableSize: BigInt.from(254208320),
        );
      await _pumpVoice(tester, c);

      // Rule 3: 语音引擎设置 is hidden while SenseVoice is active
      expect(find.text(AppStrings.voiceChooseModel), findsNothing);
      expect(find.text(AppStrings.ready), findsOneWidget);

      // Rule 2: Deleting the model in use goes back to 跟随系统 (null)
      await tester.tap(find.byKey(const ValueKey('speech-model-delete')));
      await tester.pumpAndSettle();
      expect(c.deleteCalls, 1);
      expect(c.selectedEngines, [null]);
      expect(c.voiceInput?['usesSenseVoice'], isFalse);

      // System engine is active again -> 语音引擎设置 reappears
      expect(find.text(AppStrings.voiceChooseModel), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'without any system recognizer the page offers offline SenseVoice instead of dead-end notice',
    (tester) async {
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus(engines: const [])
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'none',
          installed: false,
          done: BigInt.zero,
          total: BigInt.zero,
          availableSize: BigInt.from(254208320),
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
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus(senseVoiceSupported: false)
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'none',
          installed: false,
          done: BigInt.zero,
          total: BigInt.zero,
          availableSize: BigInt.from(254208320),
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
      final c = _FakeVoiceController()
        ..voiceInput = _baseStatus(senseVoiceSupported: false)
        ..speechModel = SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'update',
          installed: true,
          done: BigInt.zero,
          total: BigInt.zero,
          version: '2026-07-01-b',
          size: BigInt.from(340000000),
          installedVersion: '2026-06-21-a',
          installedSize: BigInt.from(312000000),
          availableVersion: '2026-07-01-b',
          availableSize: BigInt.from(340000000),
        );
      await _pumpVoice(tester, c);

      expect(find.text('离线模型'), findsOneWidget);
      expect(find.text('已下载 · 312 MB'), findsOneWidget);
      expect(find.byKey(const ValueKey('speech-model-update')), findsNothing);
      expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('speech-model-delete')));
      await tester.pumpAndSettle();
      expect(c.deleteCalls, 1);
      // Once deleted, the unsupported 离线模型 section disappears.
      expect(find.text('离线模型'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
