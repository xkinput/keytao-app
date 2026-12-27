import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/logs_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import '../view_fixture.dart';

final _directory =
    Platform.environment['SCREENSHOTS_DIR'] ?? '../target/ui-shots';
final _enabled = Platform.environment['SCREENSHOTS'] == '1';
const _capture = ValueKey('shell-screenshot');

Future<void> _load(String family, List<String> paths) async {
  final file = paths.map(File.new).firstWhere((file) => file.existsSync());
  final bytes = await file.readAsBytes();
  await (FontLoader(
    family,
  )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
}

Future<void> _loadFonts() async {
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest) {
    final loader = FontLoader(entry['family'] as String);
    for (final font in entry['fonts'] as List) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
  await _load('PingFang SC', [
    '/System/Library/Fonts/PingFang.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await _load('Menlo', ['/System/Library/Fonts/Menlo.ttc']);
}

/// The list that the App reads at its start. Tests do not.
Stream<LicenseEntry> _licences() async* {
  final bytes = (await rootBundle.load('NOTICES.Z')).buffer.asUint8List();
  for (final part in utf8.decode(gzip.decode(bytes)).split('\n${'-' * 80}\n')) {
    final split = part.indexOf('\n\n');
    if (split < 0) continue;
    yield LicenseEntryWithLineBreaks(
      part.substring(0, split).split('\n'),
      part.substring(split + 2),
    );
  }
}

/// The state that the prototype shows.
class _Controller extends ViewController {
  _Controller(super.platform) : super(appVersion: '3.0.4') {
    appUpdate = null;
    versions = ComponentVersionsDto(
      appVersion: '3.0.4',
      librimeVersion: '1.18.0',
      openccVersion: '1.4.2',
      dataDir: defaultDir,
    );
    libjd = const LibjdStatusDto(available: true, installedVersion: '0.14.0');
    logSettings = RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: '/Users/user/Library/keytao/log',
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
      ..addAll([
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
      ]);
  }

  void findUpdates({bool uninstall = false}) {
    appUpdate = AppUpdateDto(
      hasUpdate: true,
      latestVersion: '3.1.0',
      currentVersion: '3.0.4',
      releaseUrl: 'https://example.invalid/release',
      installMode: uninstall ? 'uninstall_required' : 'restart',
      requiresUninstall: uninstall,
      currentRuntime: uninstall ? 'exact' : 'flutter',
    );
    schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: 'keytao',
        installedVersion: '2026.09.26',
        latestVersion: '2026.12.20',
        hasUpdate: true,
      ),
    ];
  }

  /// The downloaded package could not be opened: the state with most buttons.
  void failUpdate() {
    findUpdates();
    appUpdateActionError = '没有可以打开升级包的应用';
  }

  @override
  AppUpdateAction get appUpdateAction => appUpdateActionError == null
      ? super.appUpdateAction
      : AppUpdateAction.openPackage;

  void useUpTrial() {
    const none = {'dailyPredict': 0, 'dailyTransform': 0};
    const limits = {'dailyPredict': 300, 'dailyTransform': 20};
    accountUser = const AccountUserDto(id: 1, nickname: '键友');
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': 'TRIAL',
        'usage': {
          'remaining': {...none, 'monthlyPredict': 0, 'monthlyTransform': 0},
          'limits': {...limits, 'monthlyPredict': 300, 'monthlyTransform': 20},
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
  }

  @override
  Future<AppUpdateDto?> checkAppUpdateNow() async => appUpdate;
}

void main() {
  setUpAll(() async {
    if (!_enabled) return;
    await _loadFonts();
    LicenseRegistry.addLicense(_licences);
    await Directory(_directory).create(recursive: true);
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
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final phone = platform == BridgePlatform.ios;

        // Progress and skeletons never settle.
        Future<void> settle() async {
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        Future<void> shoot(String page) async {
          await settle();
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_capture),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage();
            final png = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            image.dispose();
            await File('$_directory/$device-$page-${brightness.name}.png')
                .writeAsBytes(png.buffer.asUint8List());
          });
        }

        Future<_Controller> open({
          AppPage page = AppPage.input,
          double? height,
          void Function(_Controller)? change,
        }) async {
          tester.view.physicalSize = Size(size.width, height ?? size.height);
          await tester.pumpWidget(const SizedBox());
          // Its futures belong to the zone of the test before.
          rootBundle.clear();
          final c = _Controller(platform);
          addTearDown(c.dispose);
          change?.call(c);
          c.activePage = page == AppPage.about && phone
              ? AppPage.settings
              : page;
          await tester.pumpWidget(
            RepaintBoundary(
              key: _capture,
              child: KeyTaoTheme(
                platform: platform,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: AppShell(controller: c),
              ),
            ),
          );
          await tester.runAsync(
            () => precacheImage(
              const AssetImage(logoAsset),
              tester.element(find.byType(AppShell)),
            ),
          );
          await settle();
          if (page == AppPage.about && phone) {
            final about = find.byKey(const ValueKey('settings-about'));
            await tester.ensureVisible(about);
            await settle();
            await tester.tap(about);
            await settle();
          }
          return c;
        }

        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder);
          await settle();
          await tester.tap(finder);
        }

        await open(page: AppPage.about);
        await shoot('about');
        final page = find
            .descendant(
              of: find.byType(PageScaffold).hitTestable(),
              matching: find.byType(Scrollable),
            )
            .first;
        final scroll = tester.state<ScrollableState>(page).position;
        final full = scroll.maxScrollExtent + scroll.viewportDimension;
        scroll.jumpTo(40);
        await settle();
        scroll.jumpTo(30);
        await shoot('about-scrolled');
        await tap(find.text('librime').last);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await shoot('about-licence');
        await open(page: AppPage.about, height: full);
        await shoot('about-full');

        final check = find.byKey(const ValueKey('check-app-update'));
        await open(page: AppPage.about, change: (c) => c.findUpdates());
        await tester.tap(check);
        await shoot('about-update-dialog');
        await open(page: AppPage.about, change: (c) => c.failUpdate());
        await tester.tap(check);
        await shoot('about-update-failed-dialog');
        await open(
          page: AppPage.about,
          change: (c) => c.findUpdates(uninstall: true),
        );
        await shoot('about-uninstall-required');
        await tester.tap(check);
        await shoot('about-uninstall-required-dialog');
        if (!phone) {
          await open(page: AppPage.about);
          // Opens the question only. Never confirm it here.
          await tap(find.byKey(const ValueKey('uninstall-keytao')));
          await shoot('about-uninstall');
        }

        for (final (name, height) in [('logs', null), ('logs-full', 966.0)]) {
          final c = await open(height: height);
          openLogs(tester.element(find.byType(PageScaffold).first), c);
          await shoot(name);
        }

        await open(page: AppPage.about);
        await tap(find.text('全部开源许可'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(seconds: 1)),
        );
        await shoot('licences');

        await open(
          change: (c) => c
            ..useUpTrial()
            ..findUpdates(),
        );
        await shoot('shell-banners');
        for (final page in AppPage.values) {
          if (page == AppPage.about || page == AppPage.scheme) continue;
          await open(page: page);
          await shoot('shell-${page == AppPage.input ? 'input' : page.id}');
        }

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        debugDisableShadows = true;
      }, skip: !_enabled);
    }
  }
}
