import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart'
    show
        SpeechModelStatusDto,
        TinyAsrDownloadDto,
        TinyAsrLanguageDto,
        TinyAsrStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/tinyasr_page.dart';
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show openSubPage;
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _captureKey = ValueKey('tinyasr-screenshot');
const _senseVoiceBytes = 254208320;

SpeechModelStatusDto _senseVoiceNone() => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: 'none',
  installed: false,
  done: BigInt.zero,
  total: BigInt.zero,
  availableVersion: '2026-06-21-a',
  availableSize: BigInt.from(_senseVoiceBytes),
);

TinyAsrStatusDto _tinyAsr({
  Set<String> enabled = const {},
  Set<String> installedPacks = const {},
  bool traditional = false,
  TinyAsrDownloadDto? downloading,
}) {
  const specs = [
    ('zh', '中文', 'zh', 37248428, 49852403),
    ('yue', '粤语', 'yue', 39728127, 44359429),
    ('en', '英语', 'en-es-it-pt', 32201841, 36923569),
    ('ja', '日语', 'ja', 38764152, 43302166),
    ('ko', '韩语', 'ko', 37771646, 42241406),
  ];
  final packs = {...installedPacks};
  for (final (id, _, pack, _, _) in specs) {
    if (enabled.contains(id)) packs.add(pack);
  }
  var unpackedTotal = 0;
  for (final (_, _, pack, _, unpacked) in specs) {
    if (packs.contains(pack)) unpackedTotal += unpacked;
  }
  if (packs.isNotEmpty) {
    unpackedTotal += 4443098 + 2204103;
  }
  return TinyAsrStatusDto(
    languages: [
      for (final (id, name, pack, packed, _) in specs)
        TinyAsrLanguageDto(
          id: id,
          name: name,
          pack: pack,
          enabled: enabled.contains(id),
          installed: packs.contains(pack),
          size: BigInt.from(packed),
        ),
    ],
    traditional: traditional,
    installedSize: BigInt.from(unpackedTotal),
    downloading: downloading,
    modelPath: enabled.isNotEmpty ? '/models/tinyasr/v1/tinyasr.json' : null,
    version: enabled.isNotEmpty ? 'v1' : null,
  );
}

Map<String, dynamic> _androidTinyAsrVoice({required bool ready}) => {
  'enabled': true,
  'ready': ready,
  'recognitionAvailable': ready,
  'engineInstalled': true,
  'engineSelected': ready,
  'usesSystemDefault': false,
  'usesSenseVoice': false,
  'usesTinyAsr': true,
  'senseVoiceSupported': true,
  'senseVoiceInstalled': false,
  'tinyAsrInstalled': ready,
  'selectionInvalid': false,
  'preferredEngineComponent': tinyAsrEngineId,
  'selectedEngineName': tinyAsrEngineName,
  'hasModelSettings': false,
  'permissionGranted': true,
  'permissionPermanentlyDenied': false,
  'engines': const [
    {'label': 'Google 语音服务', 'component': 'com.google.android.tts/.Svc'},
  ],
};

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  for (final (device, platform, size) in const [
    ('phone', BridgePlatform.android, Size(390, 700)),
    ('pc', BridgePlatform.macOs, Size(1280, 900)),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'tinyasr $device ${brightness.name}',
        (tester) async {
          debugDisableShadows = false;
          addTearDown(() => debugDisableShadows = true);
          RustLib.initMock(api: ShotCore());
          addTearDown(RustLib.dispose);
          const window = MethodChannel('ink.rea.keytao/window');
          final messenger = tester.binding.defaultBinaryMessenger
            ..setMockMethodCallHandler(window, (_) async => null);
          addTearDown(() => messenger.setMockMethodCallHandler(window, null));
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.reset);
          final dispatcher = tester.platformDispatcher
            ..platformBrightnessTestValue = brightness;
          addTearDown(dispatcher.clearPlatformBrightnessTestValue);

          Future<void> settle() async {
            for (var i = 0; i < 10; i++) {
              await tester.pump(const Duration(milliseconds: 60));
            }
          }

          Future<void> writePng(String name) async {
            await settle();
            expect(tester.takeException(), isNull, reason: name);
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(_captureKey),
            );
            await tester.runAsync(() async {
              final image = await boundary.toImage();
              final png = (await image.toByteData(
                format: ui.ImageByteFormat.png,
              ))!;
              image.dispose();
              await File(
                '$shotsDirectory/$name.png',
              ).writeAsBytes(png.buffer.asUint8List());
            });
          }

          Future<ShotController> mountHost({
            required TinyAsrStatusDto tinyAsr,
            bool openTinyAsr = false,
            double? height,
          }) async {
            tester.view.physicalSize = Size(size.width, height ?? size.height);
            await tester.pumpWidget(const SizedBox());
            rootBundle.clear();
            final c = ShotController(platform)
              ..activePage = AppPage.settings
              ..desktopVoiceEngine = 'tinyasr'
              ..speechModel = _senseVoiceNone()
              ..tinyAsr = tinyAsr
              ..voiceInput = _androidTinyAsrVoice(
                ready: tinyAsr.languages.any((l) => l.enabled),
              );
            addTearDown(c.dispose);
            await tester.pumpWidget(
              RepaintBoundary(
                key: _captureKey,
                child: KeyTaoTheme(
                  platform: platform,
                  scheme: brightness == Brightness.dark
                      ? UiColorSchemeDto.dark
                      : UiColorSchemeDto.light,
                  home: AppShell(controller: c),
                ),
              ),
            );
            await settle();
            if (platform == BridgePlatform.android) {
              openSubPage(
                tester.element(find.byType(AppShell)),
                c,
                (_) => openTinyAsr
                    ? TinyAsrPage(controller: c)
                    : SettingsSubPage(
                        title: ToolsPage.title,
                        children: [VoiceSection(controller: c)],
                      ),
              );
              await settle();
            } else if (openTinyAsr) {
              openSubPage(
                tester.element(find.byType(AppShell)),
                c,
                (_) => TinyAsrPage(controller: c),
              );
              await settle();
            }
            return c;
          }

          // Voice settings page (matching mockup-2 left pane: zh, en, ja on)
          await mountHost(
            tinyAsr: _tinyAsr(enabled: {'zh', 'en', 'ja'}),
            openTinyAsr: false,
            height: platform == BridgePlatform.macOs ? 1080 : size.height,
          );
          await writePng('$device-voice-settings-${brightness.name}');

          // State 1 of TinyASR page: nothing downloaded
          await mountHost(tinyAsr: _tinyAsr(), openTinyAsr: true);
          await writePng('$device-tinyasr-empty-${brightness.name}');

          // State 2 of TinyASR page: zh on (简体/繁体), yue downloaded & off (trash), en downloading
          await mountHost(
            tinyAsr: _tinyAsr(
              enabled: {'zh'},
              installedPacks: {'zh', 'yue'},
              downloading: TinyAsrDownloadDto(
                language: 'en',
                done: BigInt.from(18000000),
                total: BigInt.from(32201841),
              ),
            ),
            openTinyAsr: true,
          );
          await writePng('$device-tinyasr-downloading-${brightness.name}');

          // State 3 of TinyASR page: zh (繁体), en, ja on; yue downloaded & off (trash); ko missing
          await mountHost(
            tinyAsr: _tinyAsr(
              enabled: {'zh', 'en', 'ja'},
              installedPacks: {'zh', 'yue', 'en-es-it-pt', 'ja'},
              traditional: true,
            ),
            openTinyAsr: true,
          );
          await writePng('$device-tinyasr-active-${brightness.name}');

          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 5));
        },
        skip: !shotsEnabled,
      );
    }
  }
}
