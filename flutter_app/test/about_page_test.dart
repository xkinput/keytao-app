import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' show SelectableText, TextButton;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/about_page.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';

class _AboutCore implements RustLibApi {
  _AboutCore({this.installError = '安装请求已取消'});

  String? installError;
  var update = Completer<AppUpdateDto>();
  final download = Completer<bool>();
  final events = StreamController<BridgeEvent>();
  final downloads = <String>[];
  final installerCalls = <({String version, bool restart})>[];
  final checkedChannels = <bool>[];
  bool _prereleases = false;

  @override
  Future<AppUpdateDto> crateApiCoreCheckAppUpdate() {
    checkedChannels.add(_prereleases);
    return update.future;
  }

  @override
  Future<void> crateApiCoreSetAppUpdatePrereleases({
    required bool enabled,
  }) async {
    _prereleases = enabled;
  }

  @override
  Stream<BridgeEvent> crateApiCoreCoreEvents() async* {
    yield const BridgeEvent(kind: BridgeEventKind.ready);
    yield* events.stream;
  }

  @override
  Future<void> crateApiCoreHandleAppArgs({required List<String> args}) async {}

  @override
  Future<bool> crateApiCoreDownloadAppUpdate({required String version}) {
    downloads.add(version);
    return download.future;
  }

  @override
  Future<String> crateApiCoreOpenAppUpdatePackage({
    required String version,
    required bool restart,
  }) async {
    installerCalls.add((version: version, restart: restart));
    if (restart && installError != null) throw StateError(installError!);
    return r'C:\verified\update.exe';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected bridge call: ${invocation.memberName}');
}

class _AboutController extends AppController {
  _AboutController({required super.info});

  final openedUrls = <String>[];

  @override
  Future<bool> open(String value) async {
    openedUrls.add(value);
    return true;
  }
}

class _PlayHost extends AndroidHost {
  final openedUrls = <String>[];

  @override
  Future<String> appUpdateSource() async => 'play';

  @override
  Future<void> openUrl(String url) async => openedUrls.add(url);
}

void main() {
  testWidgets('About version rows report updates and open their repositories', (
    tester,
  ) async {
    final core = _AboutCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final controller =
        _AboutController(
            info: const BridgeInfo(
              platform: BridgePlatform.macOs,
              appVersion: '1',
              userRoot: '/isolated/keytao',
            ),
          )
          ..libjd = const LibjdStatusDto(
            available: false,
            installedVersion: 'v0.14.0',
          );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => AboutPage(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('KeyTao 输入法'), findsOneWidget);
    expect(find.text('KeyTao 是支持 librime 与 libjd 的跨平台输入法'), findsOneWidget);
    expect(find.text('KeyTao IM 版本'), findsOneWidget);
    expect(find.text('libjd-engine 版本'), findsOneWidget);
    expect(find.text('v0.14.0'), findsOneWidget);
    expect(find.text('Developer'), findsOneWidget);
    expect(find.text('Rea'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Developer')).dy,
      lessThan(tester.getTopLeft(find.text('平台')).dy),
    );
    expect(find.text('GitHub'), findsNothing);
    expect(find.text('键道目录'), findsNothing);
    final uninstallButton = find.byKey(const ValueKey('uninstall-keytao'));
    await tester.ensureVisible(uninstallButton);
    expect(uninstallButton, findsOneWidget);
    await tester.tap(uninstallButton);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('uninstall-clear-user-data')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('uninstall-clear-user-data')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('uninstall-confirm-clear-data')),
      findsOneWidget,
    );
    expect(find.text('永久删除并卸载'), findsOneWidget);
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();

    for (final name in ['KeyTao App', 'librime', 'libjd-engine', 'Rea']) {
      final link = find.byWidgetPredicate(
        (widget) =>
            widget is Icon && widget.semanticLabel == '打开 $name 的 GitHub 首页',
      );
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pump();
    }
    expect(controller.openedUrls, [
      'https://github.com/xkinput/keytao-app',
      'https://github.com/rime/librime',
      'https://github.com/hronro/ime-jd',
      'https://github.com/reaink',
    ]);
    expect(find.byIcon(AppIcons.brandGithubFilled), findsAtLeastNWidgets(1));

    final updateButton = find.byKey(const ValueKey('check-app-update'));
    await tester.ensureVisible(updateButton);
    expect(
      find.descendant(of: updateButton, matching: find.text('检查更新')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: updateButton,
        matching: find.byIcon(AppIcons.refresh),
      ),
      findsOneWidget,
    );
    await tester.tap(updateButton);
    await tester.pump();
    expect(controller.checkingAppUpdate, isTrue);
    expect(find.byType(FCircularProgress), findsOneWidget);
    core.update.complete(
      const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '1',
        hasUpdate: false,
        releaseUrl: 'https://example.com/releases/1',
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.checkingAppUpdate, isFalse);
    expect(controller.takePendingToast(), '已是最新版本');
    expect(find.byType(FCircularProgress), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));

    core.update = Completer<AppUpdateDto>()
      ..complete(
        const AppUpdateDto(
          currentVersion: '1',
          latestVersion: '2.0.0-alpha.1',
          hasUpdate: true,
          releaseUrl: 'https://example.com/releases/2.0.0-alpha.1',
          installMode: 'package',
        ),
      );
    final channel = find.byWidgetPredicate((widget) => widget is FSelect<bool>);
    await tester.ensureVisible(channel);
    expect(find.text('正式版'), findsOneWidget);
    await tester.tap(channel);
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试版'));
    await tester.pumpAndSettle();
    expect(core.checkedChannels, [false, true]);
    expect(controller.appUpdatePrereleases, isTrue);
    expect(
      find.descendant(
        of: find.byType(AppDialog),
        matching: find.text('v2.0.0-alpha.1'),
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the update dialog closes and the page shows download progress', (
    tester,
  ) async {
    const installError =
        '安装升级包失败：\n'
        'The system package manager could not install the update.\n'
        'Reading package lists...\n'
        'Building dependency tree...\n'
        'Reading state information...\n'
        'Solving dependencies...\n'
        'Unsatisfied dependencies:\n'
        ' key-tao : Depends: libicu74 but it is not installable\n'
        '    [no choices]';
    final core = _AboutCore(installError: installError);
    Object? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') clipboard = call.arguments;
        return null;
      },
    );
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    addTearDown(core.events.close);
    final controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.windows,
        appVersion: '1',
        userRoot: '/isolated/keytao',
      ),
    );
    addTearDown(controller.dispose);
    await controller.connectEvents();
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => AboutPage(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('uninstall-keytao')), findsNothing);
    final deploy = Completer<void>();
    final deployment = controller.run(() => deploy.future);
    await tester.pump();
    final check = find.byKey(const ValueKey('check-app-update'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pump();
    core.update.complete(
      const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '2',
        hasUpdate: true,
        releaseUrl: 'https://example.com/releases/2',
        installMode: 'restart',
      ),
    );
    await tester.pumpAndSettle();
    final dialog = find.byType(AppDialog);
    await tester.tap(find.descendant(of: dialog, matching: find.text('下载升级包')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(core.downloads, ['2']);
    expect(dialog, findsNothing);
    expect(find.text('正在下载升级包…'), findsOneWidget);
    expect(find.text('安装并重启'), findsNothing);

    core.events.add(
      const BridgeEvent(
        kind: BridgeEventKind.installProgress,
        installProgress: InstallProgressDto(
          stage: 'app_update_downloading',
          percent: 40,
          message: '正在下载升级包',
        ),
      ),
    );
    await tester.pump();
    expect(find.text('正在下载升级包 40%'), findsOneWidget);
    expect(
      tester
          .widget<FDeterminateProgress>(find.byType(FDeterminateProgress))
          .value,
      .4,
    );
    expect(controller.installProgress, isNull);
    core.download.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(FDeterminateProgress), findsNothing);
    expect(find.text('安装并重启'), findsOneWidget);

    final restart = find.text('安装并重启');
    expect(
      tester
          .widget<ActionButton>(find.widgetWithText(ActionButton, '安装并重启'))
          .primary,
      isTrue,
    );
    expect(find.widgetWithText(TextButton, '打开升级包'), findsOneWidget);
    await tester.ensureVisible(restart);
    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(core.installerCalls, isEmpty);
    deploy.complete();
    expect(await deployment, isTrue);
    await tester.pumpAndSettle();

    await tester.ensureVisible(restart);
    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(find.text(installError), findsOneWidget);
    final copy = find.text('复制错误详情');
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(clipboard, {'text': installError});
    final open = find.text('打开升级包');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(core.installerCalls, [
      (version: '2', restart: true),
      (version: '2', restart: false),
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('Play builds open the appropriate update link without an APK', () async {
    final core = _AboutCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final android = _PlayHost();
    final controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.android,
        appVersion: '1',
        userRoot: '/isolated/keytao',
      ),
      android: android,
    );
    addTearDown(controller.dispose);
    core.update.complete(
      const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '2',
        hasUpdate: true,
        releaseUrl: 'https://example.com/releases/2',
        installMode: 'package',
      ),
    );
    await controller.checkAppUpdateNow();

    expect(controller.appUpdateAction, AppUpdateAction.openLink);
    expect(await controller.openAppUpdate(), isTrue);

    const prereleaseUrl =
        'https://github.com/xkinput/keytao-app/releases/tag/v2.1.0-alpha.1';
    expect(await controller.setAppUpdatePrereleases(true), isTrue);
    core.update = Completer<AppUpdateDto>()
      ..complete(
        const AppUpdateDto(
          currentVersion: '1',
          latestVersion: '2.1.0-alpha.1',
          hasUpdate: true,
          releaseUrl: prereleaseUrl,
          installMode: 'package',
        ),
      );
    await controller.checkAppUpdateNow();
    expect(controller.appUpdateAction, AppUpdateAction.openLink);
    expect(await controller.openAppUpdate(), isTrue);
    expect(android.openedUrls, [
      'https://play.google.com/store/apps/details?id=ink.rea.keytao_app',
      prereleaseUrl,
    ]);
    expect(core.downloads, isEmpty);
  });

  testWidgets(
    'cross-runtime / cross-major update blocks one-click install and prompts uninstall first',
    (tester) async {
      final core = _AboutCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final android = _PlayHost();
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '2.4.0',
          userRoot: '/tmp/keytao',
          appUpdatePrereleases: false,
          appUpdateRuntime: 'exact',
        ),
        android: android,
      );
      addTearDown(controller.dispose);
      const exactUrl =
          'https://github.com/xkinput/keytao-app/releases/tag/exact-v6.0.0-alpha.1';
      core.update.complete(
        const AppUpdateDto(
          currentVersion: '2.4.0',
          latestVersion: '6.0.0-alpha.1',
          hasUpdate: true,
          releaseUrl: exactUrl,
          installMode: 'uninstall_required',
          tagName: 'exact-v6.0.0-alpha.1',
          runtime: 'exact',
          channel: 'alpha',
          currentRuntime: 'flutter',
          requiresUninstall: true,
        ),
      );
      await controller.checkAppUpdateNow();
      expect(controller.appUpdateAction, AppUpdateAction.uninstallRequired);
      expect(controller.canDownloadAppUpdate, isFalse);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: controller.info.platform,
          home: FScaffold(child: AppUpdateBanner(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('请先卸载当前版本后再安装'), findsOneWidget);
      expect(find.text('前往发布页手动下载'), findsOneWidget);
      expect(find.text('安装并重启'), findsNothing);
      expect(find.text('下载升级包'), findsNothing);

      expect(await controller.openAppUpdate(), isTrue);
      expect(android.openedUrls, [exactUrl]);
      expect(core.downloads, isEmpty);
      expect(core.installerCalls, isEmpty);
    },
  );

  testWidgets(
    'macOS restart install relaunches app while interactive fallback opens dmg',
    (tester) async {
      final core = _AboutCore(installError: '已取消 macOS 安装授权');
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final openedCommands = <(String, List<String>)>[];
      var relaunched = 0;
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '3.0.4-alpha.12',
          userRoot: '/tmp/keytao',
          appUpdatePrereleases: true,
          appUpdateRuntime: 'flutter',
        ),
        runDesktopOpen: (executable, arguments) async {
          openedCommands.add((executable, List<String>.from(arguments)));
          return ProcessResult(0, 0, '', '');
        },
        relaunchMacOsApp: () async => relaunched++,
      );
      addTearDown(controller.dispose);
      core.update.complete(
        const AppUpdateDto(
          currentVersion: '3.0.4-alpha.12',
          latestVersion: '3.0.4-alpha.13',
          hasUpdate: true,
          releaseUrl:
              'https://github.com/xkinput/keytao-app/releases/tag/v3.0.4-alpha.13',
          installMode: 'restart',
          tagName: 'v3.0.4-alpha.13',
          runtime: 'flutter',
          channel: 'alpha',
          currentRuntime: 'flutter',
        ),
      );
      core.download.complete(true);
      await controller.checkAppUpdateNow();
      expect(controller.appUpdateAction, AppUpdateAction.download);

      expect(await controller.openAppUpdate(), isTrue);
      expect(core.downloads, ['3.0.4-alpha.13']);
      expect(controller.appUpdateAction, AppUpdateAction.restart);

      // Cancelled admin prompt preserves downloaded state for immediate retry.
      expect(await controller.openAppUpdate(), isFalse);
      expect(controller.appUpdateActionError, contains('已取消 macOS 安装授权'));
      expect(controller.appUpdateAction, AppUpdateAction.restart);
      expect(relaunched, 0);

      // Secondary fallback opens the downloaded DMG manually without relaunching.
      expect(await controller.openAppUpdate(interactive: true), isTrue);
      expect(relaunched, 0);
      expect(openedCommands, hasLength(1));

      // Primary action installs with admin privileges and relaunches the app.
      core.installError = null;
      expect(await controller.openAppUpdate(), isTrue);
      expect(core.installerCalls, [
        (version: '3.0.4-alpha.13', restart: true),
        (version: '3.0.4-alpha.13', restart: false),
        (version: '3.0.4-alpha.13', restart: true),
      ]);
      expect(relaunched, 1);
      expect(openedCommands, hasLength(1));
    },
  );

  testWidgets(
    'librime licence dialog lists shipped components without spdlog or fmt',
    (tester) async {
      final core = _AboutCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '1',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: controller.info.platform,
          home: FScaffold(child: AboutPage(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      final row = find.text('librime');
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();

      final dialog = find.byType(AppDialog);
      expect(dialog, findsOneWidget);
      final text = tester
          .widget<SelectableText>(
            find.descendant(of: dialog, matching: find.byType(SelectableText)),
          )
          .data!;
      for (final component in const [
        'chinese-ime-lm',
        'librime-lua',
        'Lua',
        'librime-octagram',
        'librime-predict',
        'leveldb',
        'marisa-trie',
        'yaml-cpp',
      ]) {
        expect(text, contains('$component · '));
      }
      expect(text, isNot(contains('spdlog')));
      expect(text, isNot(contains('fmt · ')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
