import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show openSubPage;

import 'shots.dart';

const _manifestBytes = 254208320;
const _googleEngine = {
  'label': 'Google 语音服务',
  'component': 'com.google.android.tts/.RecognitionService',
};

Map<String, dynamic> _voiceStatus({
  bool usesSenseVoice = false,
  bool senseVoiceInstalled = false,
  bool hasSystemEngine = true,
}) => {
  'enabled': true,
  'ready': usesSenseVoice ? senseVoiceInstalled : hasSystemEngine,
  'recognitionAvailable': usesSenseVoice ? senseVoiceInstalled : hasSystemEngine,
  'engineInstalled': hasSystemEngine || senseVoiceInstalled,
  'engineSelected': usesSenseVoice ? senseVoiceInstalled : hasSystemEngine,
  'usesSystemDefault': !usesSenseVoice && hasSystemEngine,
  'usesSenseVoice': usesSenseVoice,
  'senseVoiceInstalled': senseVoiceInstalled,
  'selectionInvalid': false,
  'preferredEngineComponent': usesSenseVoice ? senseVoiceEngineId : null,
  'selectedEngineName': usesSenseVoice ? senseVoiceEngineName : null,
  'hasModelSettings': !usesSenseVoice && hasSystemEngine,
  'permissionGranted': true,
  'permissionPermanentlyDenied': false,
  'engines': hasSystemEngine ? const [_googleEngine] : const <Object>[],
};

SpeechModelStatusDto _modelDto(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-4ae45c94' : null,
  size: installed ? BigInt.from(_manifestBytes) : null,
  installedVersion: installed ? '2026-06-21-4ae45c94' : null,
  installedSize: installed ? BigInt.from(_manifestBytes) : null,
  availableVersion: kind == 'update' ? '2026-07-15-9b1e2a3f' : '2026-06-21-4ae45c94',
  availableSize: BigInt.from(_manifestBytes),
);

void main() {
  shots((s) async {
    if (!s.phone) return;

    Future<ShotController> openState({
      required Map<String, dynamic> voice,
      required SpeechModelStatusDto model,
    }) async {
      final c = ShotController(BridgePlatform.android)
        ..voiceInput = voice
        ..speechModel = model;
      await s.open(
        ShotController(BridgePlatform.android),
        page: AppPage.settings,
        height: 700,
      );
      addTearDown(c.dispose);
      openSubPage(
        s.tester.element(find.byType(AppShell)),
        c,
        (_) => ListenableBuilder(
          listenable: c,
          builder: (_, _) => SettingsSubPage(
            title: ToolsPage.title,
            children: [VoiceSection(controller: c)],
          ),
        ),
      );
      await s.settle();
      return c;
    }

    // 1. 没下载
    await openState(
      voice: _voiceStatus(),
      model: _modelDto('none'),
    );
    await s.shoot('voice-none');

    // 2. 选择语音引擎（系统 + 离线）
    await s.tap(find.text(AppStrings.voiceEngine));
    await s.shoot('voice-chooser');

    // 3. 下载确认弹窗（点 SenseVoice 触发）
    await s.tap(find.byKey(const ValueKey('voice-engine-option-sensevoice')));
    await s.shoot('voice-confirm');

    // 4. 下载中（42% = 107 / 254 MB）
    await openState(
      voice: _voiceStatus(),
      model: _modelDto('downloading', done: 106767494, total: _manifestBytes),
    );
    await s.shoot('voice-downloading');

    // 5. 已下载并在用
    await openState(
      voice: _voiceStatus(usesSenseVoice: true, senseVoiceInstalled: true),
      model: _modelDto('ready', installed: true),
    );
    await s.shoot('voice-ready');

    // 6. 有新版本
    await openState(
      voice: _voiceStatus(usesSenseVoice: true, senseVoiceInstalled: true),
      model: _modelDto('update', installed: true),
    );
    await s.shoot('voice-update');

    // 7. 无系统语音引擎
    await openState(
      voice: _voiceStatus(hasSystemEngine: false),
      model: _modelDto('none'),
    );
    await s.shoot('voice-no-system');
  });
}
