import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'shots.dart';

final _sampleSizes = <String, BigInt>{
  'keytao': BigInt.from(1688577),
  'xmjd': BigInt.from(12856979),
  'xmjd-feiding': BigInt.from(12856980),
  'txjx': BigInt.from(27820653),
  'keydo': BigInt.from(986044),
  'snow_jiandao': BigInt.from(26099505),
  'rime_ice': BigInt.from(16050491),
  'wanxiang': BigInt.from(26349394),
  'rime_mint': BigInt.from(24880717),
  'rime_frost': BigInt.from(44261129),
  'local-rime-flypy': BigInt.from(23475),
};

class _SetupShotCore extends ShotCore {
  _SetupShotCore(this.keytaoLogoPath);
  final String keytaoLogoPath;

  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #crateApiCoreSchemeDownloadSizes => Future.value(_sampleSizes),
    #crateApiCoreRemoteSchemeLogo => Future.value(
      invocation.namedArguments[#schemeKey] == 'keytao' ? keytaoLogoPath : null,
    ),
    _ => super.noSuchMethod(invocation),
  };
}

class _SetupShotController extends ShotController {
  _SetupShotController(super.platform, {required this.keytaoLogoPath}) {
    operationLogs.clear();
    deploySteps.clear();
    local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
    installedPackages = const [];
    isolatedPackages = const [];
    addon = const AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      englishAvailable: false,
    );
    wanxiang = const AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      englishAvailable: false,
    );
    schemeDownloadSizes = Map.of(_sampleSizes);
  }

  final String keytaoLogoPath;

  @override
  String? effectiveSchemeLogoPath(String key) =>
      key == 'keytao' ? keytaoLogoPath : super.effectiveSchemeLogoPath(key);
}

Future<void> _mount(Shots s, _SetupShotController c) async {
  s.tester.view.physicalSize = s.size;
  await s.tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      glass: false,
      home: RepaintBoundary(
        key: const ValueKey('screenshot'),
        child: ListenableBuilder(
          listenable: c,
          builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
        ),
      ),
    ),
  );
  await s.settle();
}

void main() {
  final logoPath = File('assets/logo.png').absolute.path;

  shots(
    (s) async {
      Future<void> capture(
        BridgePlatform platform,
        String name, [
        void Function(_SetupShotController c)? configure,
      ]) async {
        final c = _SetupShotController(platform, keytaoLogoPath: logoPath);
        addTearDown(c.dispose);
        configure?.call(c);
        await _mount(s, c);
        await s.shoot(name);
      }

      if (s.phone) {
        void androidReady(_SetupShotController c) {
          c
            ..ime = {'enabled': true, 'selected': true, 'canShowPicker': true}
            ..storage = {
              'granted': true,
              'writable': true,
              'canOpenSettings': true,
              'path': '/storage/emulated/0/rime',
            };
        }

        void iosReady(_SetupShotController c) {
          c
            ..iosKeyboardEnabled = true
            ..iosKeyboardFullAccess = true;
        }

        await capture(BridgePlatform.android, 'android-jiandao', androidReady);
        await capture(BridgePlatform.android, 'android-pinyin', (c) {
          androidReady(c);
          c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
        });
        await capture(BridgePlatform.android, 'android-installing', (c) {
          androidReady(c);
          c
            ..selectSetupSchemeTab(SetupSchemeTab.pinyin)
            ..setupInstalling = true
            ..operation = OperationKind.rimeIce
            ..installProgress = const InstallProgressDto(
              stage: 'downloading',
              percent: 62,
              message: '正在下载雾凇拼音',
            );
        });
        await capture(BridgePlatform.android, 'android-error', (c) {
          androidReady(c);
          c
            ..selectSetupSchemeTab(SetupSchemeTab.pinyin)
            ..setupInstallError = '无法连接下载服务器，请检查网络后重试';
        });
        await capture(BridgePlatform.android, 'android-done', (c) {
          androidReady(c);
          c
            ..selectSetupSchemeTab(SetupSchemeTab.pinyin)
            ..local = const LocalSchemaDto(
              installed: true,
              deployed: true,
              buildAvailable: true,
              version: '2026.01',
              schemas: ['rime_ice'],
              installedScheme: 'rime_ice',
            );
        });
        await capture(BridgePlatform.ios, 'ios-jiandao', iosReady);
        await capture(BridgePlatform.ios, 'ios-pinyin', (c) {
          iosReady(c);
          c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
        });
        return;
      }

      void macReady(_SetupShotController c) {
        c.macosIme = const MacosImeStatusDto(
          installed: true,
          appPath: '/Library/Input Methods/KeyTao.app',
          message: '',
        );
      }

      await capture(BridgePlatform.macOs, 'desktop-jiandao', macReady);
      await capture(BridgePlatform.macOs, 'desktop-pinyin', (c) {
        macReady(c);
        c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      });
      await capture(BridgePlatform.macOs, 'desktop-xmjd', (c) {
        macReady(c);
        c.selectSetupScheme('xmjd');
      });
      await capture(BridgePlatform.macOs, 'desktop-installing', (c) {
        macReady(c);
        c
          ..setupInstalling = true
          ..operation = OperationKind.install
          ..installProgress = const InstallProgressDto(
            stage: 'downloading',
            percent: 62,
            message: '正在下载键道6',
          );
      });
      await capture(BridgePlatform.macOs, 'desktop-error', (c) {
        macReady(c);
        c.setupInstallError = '无法连接下载服务器，请检查网络后重试';
      });
      await capture(BridgePlatform.macOs, 'desktop-done', (c) {
        macReady(c);
        c.local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          buildAvailable: true,
          version: '2026.12.20',
          schemas: ['keytao'],
          installedScheme: 'keytao',
        );
      });
      await capture(BridgePlatform.windows, 'desktop-win-skip');
    },
    core: () => _SetupShotCore(logoPath),
  );
}
