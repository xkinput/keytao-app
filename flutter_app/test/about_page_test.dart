import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/app/uninstaller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/about_page.dart';
import 'package:keytao/src/ui/features/about/uninstall.dart';
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/theme.dart';

import 'view_fixture.dart';

class _AboutCore implements RustLibApi {
  _AboutCore({this.installError = '安装请求已取消'});

  String? installError;
  var update = Completer<AppUpdateDto>();
  var download = Completer<bool>();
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
  // Without it an update link opens in the browser of the test machine.
  _AboutController({required super.info})
    : super(
        runDesktopOpen: (_, arguments) async {
          _opened.add(arguments.last);
          return ProcessResult(0, 0, '', '');
        },
      ) {
    _opened.clear();
  }

  static final _opened = <String>[];
  List<String> get openedUrls => _opened;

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

/// An installation from the release page, whose packages Android refuses.
class _PackageHost extends AndroidHost {
  @override
  Future<String> appUpdateSource() async => 'package';

  @override
  Future<bool> openAppUpdatePackage(String path, String version) async =>
      throw StateError('没有可以打开升级包的应用');
}

Future<void> _mount(WidgetTester tester, AppController controller) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => AboutPage(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _dialog = find.byType(DialogPane);

Finder _row(String label) => find
    .byWidgetPredicate(
      (widget) => widget is SettingTile && widget.label == label,
    )
    .first;

Finder _button(String text, {Finder? of}) {
  final button = find.widgetWithText(AppButton, text);
  return of == null ? button : find.descendant(of: of, matching: button);
}

AppButton _read(WidgetTester tester, Finder button) =>
    tester.widget<AppButton>(button);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('About shows the versions and opens every link', (tester) async {
    final controller =
        _AboutController(
            info: const BridgeInfo(
              platform: BridgePlatform.macOs,
              appVersion: '1',
              userRoot: '/isolated/keytao',
            ),
          )
          ..versions = const ComponentVersionsDto(
            appVersion: '1',
            librimeVersion: '1.14.0',
            openccVersion: '1.1.9',
            dataDir: '/isolated/keytao',
          )
          ..libjd = const LibjdStatusDto(
            available: false,
            installedVersion: 'v0.14.0',
          );
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    expect(find.text('KeyTao 输入法'), findsOneWidget);
    expect(find.text('v1'), findsOneWidget);
    expect(find.text('KeyTao 是支持 librime 与 libjd 的跨平台输入法'), findsOneWidget);
    for (final (name, value) in [
      ('librime', '1.14.0'),
      ('libjd-engine', 'v0.14.0'),
      ('OpenCC', '1.1.9'),
      ('Flutter', controller.aboutValues['Flutter']!),
      ('平台', controller.aboutValues['平台']!),
      ('开发者', 'Rea'),
    ]) {
      expect(
        find.descendant(of: _row(name), matching: find.text(value)),
        findsOneWidget,
        reason: name,
      );
    }

    final webButton = find.bySemanticsLabel('打开 KeyTao 输入法网页');
    final githubButton = find.bySemanticsLabel('打开 KeyTao App 的 GitHub 首页');
    final webWidget = tester.widget<AppIconButton>(
      find.ancestor(of: webButton, matching: find.byType(AppIconButton)).first,
    );
    final githubWidget = tester.widget<AppIconButton>(
      find.ancestor(of: githubButton, matching: find.byType(AppIconButton)).first,
    );
    expect(webWidget.rank, ButtonRank.secondary);
    expect(githubWidget.rank, ButtonRank.secondary);
    expect(tester.getSize(webButton), tester.getSize(githubButton));
    expect(tester.getRect(webButton).left, lessThan(tester.getRect(githubButton).left));

    await _tap(tester, webButton);
    await _tap(tester, githubButton);
    for (final name in [
      'librime',
      'libjd-engine',
      '问题反馈',
      '键道加词平台',
      '开发者',
      'KeyTao',
      'keytao-app',
      'keytao-next',
      'keytao-bot',
    ]) {
      await _tap(tester, _row(name));
    }
    expect(controller.openedUrls, [
      installPageUrl,
      'https://github.com/xkinput/keytao-app',
      'https://github.com/rime/librime',
      'https://github.com/hronro/ime-jd',
      'https://github.com/xkinput/keytao-app/issues',
      'https://keytao.rea.ink',
      'https://github.com/reaink',
      'https://github.com/xkinput/KeyTao',
      'https://github.com/xkinput/keytao-app',
      'https://github.com/xkinput/keytao-next',
      'https://github.com/xkinput/keytao-bot',
    ]);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 844);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _mount(tester, controller);
    expect(tester.takeException(), isNull);
    expect(tester.getSize(webButton), tester.getSize(githubButton));
    final webRect = tester.getRect(webButton);
    final githubRect = tester.getRect(githubButton);
    expect(
      webRect.top < githubRect.top ||
          (webRect.top == githubRect.top && webRect.left < githubRect.left),
      isTrue,
    );
  });

  testWidgets('检查更新 says when there is none, why it failed, and opens a '
      'found one', (tester) async {
    final core = _AboutCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final controller = _AboutController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: '1',
        userRoot: '/isolated/keytao',
      ),
    );
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    final check = find.byKey(const ValueKey('check-app-update'));
    expect(_read(tester, check).label, '检查更新');
    await tester.tap(check);
    await tester.pump();
    expect(controller.checkingAppUpdate, isTrue);
    expect(_read(tester, check).busy, isTrue);
    core.update.complete(
      const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '1',
        hasUpdate: false,
        releaseUrl: 'https://example.com/releases/1',
      ),
    );
    await tester.pumpAndSettle();
    expect(_read(tester, check).busy, isFalse);
    expect(controller.takePendingToast(), '已是最新版本');
    expect(_dialog, findsNothing);

    core.update = Completer<AppUpdateDto>();
    await tester.tap(check);
    await tester.pump();
    core.update.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(controller.takePendingToast(), contains('offline'));
    expect(_dialog, findsNothing);

    // Another channel looks for its own package at once.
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
    core.checkedChannels.clear();
    await _tap(tester, find.bySemanticsLabel('测试版'));
    expect(core.checkedChannels, [true]);
    expect(controller.appUpdatePrereleases, isTrue);
    expect(
      find.descendant(
        of: _dialog,
        matching: find.textContaining('v2.0.0-alpha.1'),
      ),
      findsOneWidget,
    );
    await _tap(tester, _button('关闭', of: _dialog));
    expect(_dialog, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an update goes from the download to the installation', (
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
    await _mount(tester, controller);
    expect(find.byKey(const ValueKey('uninstall-keytao')), findsNothing);
    final deploy = Completer<void>();
    final deployment = controller.run(() => deploy.future);
    await tester.pump();
    final check = find.byKey(const ValueKey('check-app-update'));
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
    await tester.tap(_button('下载升级包', of: _dialog));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(core.downloads, ['2']);

    // The dialog and the banner behind it follow the download.
    Finder progress(Finder place) =>
        find.descendant(of: place, matching: find.byType(AppProgress));
    final banner = find.byType(AppUpdateBanner);
    for (final place in [_dialog, banner]) {
      expect(tester.widget<AppProgress>(progress(place)).value, isNull);
      expect(
        find.descendant(of: place, matching: find.text('正在下载升级包…')),
        findsOneWidget,
      );
      expect(_button('安装并重启', of: place), findsNothing);
    }
    expect(_read(tester, check).onPress, isNull);
    expect(
      tester
          .widget<Segmented<bool>>(
            find.byKey(const ValueKey('app-update-channel')),
          )
          .onChanged,
      isNull,
    );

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
    for (final place in [_dialog, banner]) {
      expect(tester.widget<AppProgress>(progress(place)).value, .4);
      expect(
        find.descendant(of: place, matching: find.text('40%')),
        findsOneWidget,
      );
    }
    expect(controller.installProgress, isNull);
    core.download.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(AppProgress), findsNothing);

    // Nothing replaces the App while it writes data.
    final restart = _button('安装并重启', of: _dialog);
    expect(_read(tester, restart).rank, ButtonRank.primary);
    expect(_read(tester, restart).onPress, isNull);
    expect(_button('打开升级包', of: _dialog), findsOneWidget);
    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(core.installerCalls, isEmpty);
    deploy.complete();
    expect(await deployment, isTrue);
    await tester.pumpAndSettle();

    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _dialog, matching: find.text(installError)),
      findsOneWidget,
    );
    expect(_button('重新下载升级包', of: _dialog), findsOneWidget);
    await tester.tap(_button('复制错误详情', of: _dialog));
    await tester.pumpAndSettle();
    expect(clipboard, {'text': installError});
    expect(_button('打开升级包', of: _dialog), findsNothing);
    await _tap(tester, _button('关闭', of: _dialog));
    expect(_dialog, findsNothing);
    await _tap(tester, _button('打开升级包', of: banner));
    expect(core.installerCalls, [
      (version: '2', restart: true),
      (version: '2', restart: false),
    ]);
    expect(banner, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('on a phone only the failure notice lies above 关于', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = ViewController(BridgePlatform.android)
      ..appUpdate = const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '2',
        hasUpdate: true,
        releaseUrl: 'https://example.invalid/2',
        installMode: 'link',
      )
      ..schemeUpdates = const [
        SchemeUpdateDto(
          schemeKey: 'keytao',
          installedVersion: '1',
          latestVersion: '2',
          hasUpdate: true,
        ),
      ]
      ..error = '无法打开链接';
    addTearDown(controller.dispose);
    for (final (width, pushed) in const [(390.0, true), (1200.0, false)]) {
      tester.view.physicalSize = Size(width, 900);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: AboutPage(
            key: ValueKey(width),
            controller: controller,
            onBack: pushed ? () {} : null,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final banners = pushed ? findsNothing : findsOneWidget;
      expect(find.byType(AppUpdateBanner), banners, reason: '$width');
      expect(find.byType(SchemeUpdateBanner), banners, reason: '$width');
      expect(find.text('无法打开链接'), findsOneWidget, reason: '$width');
    }
  });

  testWidgets('one update waits for the other', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.reset);
    final controller = ViewController(BridgePlatform.macOs)
      ..appUpdate = const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '2',
        hasUpdate: true,
        releaseUrl: 'https://example.invalid/2',
        installMode: 'package',
      )
      ..appUpdateActionError = '连接超时'
      ..schemeUpdates = const [
        SchemeUpdateDto(
          schemeKey: 'keytao',
          installedVersion: '1',
          latestVersion: '2',
          hasUpdate: true,
        ),
      ];
    addTearDown(controller.dispose);
    Future<List<bool>> on(Type banner) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: AboutPage(controller: controller),
        ),
      );
      return tester
          .widgetList<AppButton>(
            find.descendant(
              of: find.byType(banner),
              matching: find.byType(AppButton),
            ),
          )
          .map((button) => button.onPress != null)
          .toList();
    }

    expect(await on(AppUpdateBanner), [true, true]);
    expect(await on(SchemeUpdateBanner), [true]);
    controller.installingSchemeKey = 'keytao';
    expect(await on(AppUpdateBanner), [false, false]);
    controller
      ..installingSchemeKey = null
      ..appUpdateBusy = true;
    expect(await on(SchemeUpdateBanner), [false]);
  });

  testWidgets('a phone shows every button of a failed update in full', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final core = _AboutCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.android,
        appVersion: '1',
        userRoot: '/isolated/keytao',
      ),
      android: _PackageHost(),
    );
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    core.update.complete(
      const AppUpdateDto(
        currentVersion: '1',
        latestVersion: '2',
        hasUpdate: true,
        releaseUrl: 'https://example.com/releases/2',
        installMode: 'package',
      ),
    );
    await _tap(tester, find.byKey(const ValueKey('check-app-update')));

    void readable(List<String> labels) {
      expect(
        tester
            .widgetList<AppButton>(
              find.descendant(of: _dialog, matching: find.byType(AppButton)),
            )
            .map((button) => button.label),
        labels,
      );
      for (final label in labels) {
        final text = tester.renderObject<RenderBox>(
          find.descendant(of: _dialog, matching: find.text(label)),
        );
        expect(
          text.size.width,
          greaterThanOrEqualTo(
            text.getMaxIntrinsicWidth(double.infinity) - .01,
          ),
          reason: label,
        );
      }
    }

    await tester.tap(_button('下载升级包', of: _dialog));
    core.download.completeError(StateError('网络连接已断开'));
    await tester.pumpAndSettle();
    expect(controller.appUpdateActionError, isNotNull);
    readable(['关闭', '复制错误详情', '下载升级包']);

    core.download = Completer<bool>()..complete(true);
    await tester.tap(_button('下载升级包', of: _dialog));
    await tester.pumpAndSettle();
    readable(['关闭', '打开升级包']);
    await tester.tap(_button('打开升级包', of: _dialog));
    await tester.pumpAndSettle();
    expect(controller.appUpdateActionError, contains('没有可以打开升级包的应用'));
    readable(['关闭', '复制错误详情', '重新下载升级包', '打开升级包']);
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
      installPageUrl,
    ]);
    expect(core.downloads, isEmpty);
  });

  testWidgets(
    'major version upgrade downloads in one click and Flutter to Exact opens release link',
    (tester) async {
      final core = _AboutCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final controller = _AboutController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '3.0.4',
          userRoot: '/isolated/keytao',
          appUpdatePrereleases: false,
          appUpdateRuntime: 'flutter',
        ),
      );
      addTearDown(controller.dispose);
      core.update.complete(
        const AppUpdateDto(
          currentVersion: '3.0.4',
          latestVersion: '4.0.0',
          hasUpdate: true,
          releaseUrl:
              'https://github.com/xkinput/keytao-app/releases/tag/v4.0.0',
          installMode: 'restart',
          tagName: 'v4.0.0',
          runtime: 'flutter',
          channel: 'stable',
          currentRuntime: 'flutter',
        ),
      );
      await controller.checkAppUpdateNow();
      expect(controller.appUpdateAction, AppUpdateAction.download);
      expect(controller.canDownloadAppUpdate, isTrue);

      await _mount(tester, controller);
      expect(find.text('下载升级包'), findsOneWidget);
      expect(find.text('请先卸载当前版本后再安装'), findsNothing);
      expect(find.text('前往发布页手动下载'), findsNothing);

      const exactUrl =
          'https://github.com/xkinput/keytao-app/releases/tag/exact-v6.0.0-alpha.1';
      core.update = Completer<AppUpdateDto>()
        ..complete(
          const AppUpdateDto(
            currentVersion: '3.0.4',
            latestVersion: '6.0.0-alpha.1',
            hasUpdate: true,
            releaseUrl: exactUrl,
            installMode: 'link',
            tagName: 'exact-v6.0.0-alpha.1',
            runtime: 'exact',
            channel: 'alpha',
            currentRuntime: 'flutter',
          ),
        );
      await controller.checkAppUpdateNow();
      await tester.pumpAndSettle();
      expect(controller.appUpdateAction, AppUpdateAction.openLink);
      expect(find.text('前往下载'), findsOneWidget);
      expect(find.text('请先卸载当前版本后再安装'), findsNothing);
      expect(find.text('下载升级包'), findsNothing);

      expect(await controller.openAppUpdate(), isTrue);
      expect(controller.openedUrls, [exactUrl]);
      expect(core.downloads, isEmpty);
      expect(core.installerCalls, isEmpty);
    },
  );

  testWidgets('without a package for this system the update is a link', (
    tester,
  ) async {
    final core = _AboutCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final controller = _AboutController(
      info: const BridgeInfo(
        platform: BridgePlatform.windows,
        appVersion: '1',
        userRoot: '/isolated/keytao',
      ),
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
    await _mount(tester, controller);
    final banner = find.byType(AppUpdateBanner);
    expect(banner, findsNothing);
    await controller.checkAppUpdateNow();
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: banner, matching: find.text('v2，当前 v1')),
      findsOneWidget,
    );
    await tester.tap(_button('下载升级包', of: banner));
    core.download.complete(false);
    await tester.pumpAndSettle();
    expect(_button('下载升级包', of: banner), findsNothing);
    await tester.tap(_button('前往下载', of: banner));
    await tester.pumpAndSettle();
    expect(controller.openedUrls, [installPageUrl]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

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
          releaseUrl: 'https://github.com/xkinput/keytao-app/releases/tag/v3.0.4-alpha.13',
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

  group('uninstall', () {
    late AppController controller;
    late List<String> calls;
    Object? failure;

    // The real ones would remove KeyTao from the machine of the test.
    Future<BuildContext> open(WidgetTester tester) async {
      failure = null;
      calls = [];
      controller = _AboutController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '1',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(controller.dispose);
      await _mount(tester, controller);
      return tester.element(find.byType(AboutPage));
    }

    Future<void> ask(BuildContext context) => uninstallKeyTao(
      context,
      controller,
      uninstall: ({required clearUserData}) async {
        calls.add('uninstall clear=$clearUserData');
        if (failure case final failure?) throw failure;
      },
      quit: () => calls.add('quit'),
    );

    final clear = find.byKey(const ValueKey('uninstall-clear-user-data'));
    final sure = find.byKey(const ValueKey('uninstall-confirm-clear-data'));

    testWidgets('the button of the page asks first', (tester) async {
      await open(tester);
      await _tap(tester, find.byKey(const ValueKey('uninstall-keytao')));
      expect(clear, findsOneWidget);
      // Never 继续 here: this button removes the real App.
      await _tap(tester, _button('取消', of: _dialog));
      expect(_dialog, findsNothing);
      expect(controller.busy, isFalse);
    });

    testWidgets('one question keeps the data', (tester) async {
      final done = ask(await open(tester));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      await _tap(tester, _button('继续'));
      expect(sure, findsNothing);
      await done;
      expect(calls, ['uninstall clear=false', 'quit']);
    });

    testWidgets('data goes only after a second question', (tester) async {
      final done = ask(await open(tester));
      await tester.pumpAndSettle();
      await _tap(tester, clear);
      await _tap(tester, _button('继续'));
      expect(sure, findsOneWidget);
      expect(_read(tester, _button('永久删除并卸载')).onPress, isNull);

      // Back to the first question, with nothing chosen.
      await _tap(tester, _button('返回'));
      expect(sure, findsNothing);
      expect(tester.widget<AppCheckbox>(clear).value, isFalse);
      expect(calls, isEmpty);

      await _tap(tester, clear);
      await _tap(tester, _button('继续'));
      await _tap(tester, sure);
      await _tap(tester, _button('永久删除并卸载'));
      await done;
      expect(calls, ['uninstall clear=true', 'quit']);
    });

    testWidgets('a cancelled or failed one leaves the App open', (
      tester,
    ) async {
      final context = await open(tester);
      failure = const KeyTaoUninstallCancelled();
      var done = ask(context);
      await tester.pumpAndSettle();
      await _tap(tester, _button('继续'));
      await done;
      expect(calls, ['uninstall clear=false']);
      expect(controller.takePendingToast(), '已取消卸载');
      expect(controller.unhandledError, isNull);

      failure = StateError('no permission');
      done = ask(context);
      await tester.pumpAndSettle();
      await _tap(tester, _button('继续'));
      await done;
      expect(calls, ['uninstall clear=false', 'uninstall clear=false']);
      expect(controller.unhandledError, contains('no permission'));
      expect(controller.busy, isFalse);
    });

    testWidgets('it waits for work in progress', (tester) async {
      final context = await open(tester);
      final work = Completer<void>();
      final done = ask(context);
      await tester.pumpAndSettle();
      final running = controller.run(() => work.future);
      await _tap(tester, _button('继续'));
      await done;
      expect(calls, isEmpty);
      expect(controller.takePendingToast(), '请等待当前操作完成后再卸载');
      await ask(context);
      await tester.pumpAndSettle();
      expect(_dialog, findsNothing);
      expect(
        _read(tester, find.byKey(const ValueKey('uninstall-keytao'))).onPress,
        isNull,
      );
      work.complete();
      await running;
      await tester.pumpAndSettle();
    });
  });

  testWidgets(
    'librime licence dialog lists shipped components without spdlog or fmt',
    (tester) async {
      final core = _AboutCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final controller = _AboutController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '1',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(controller.dispose);
      await _mount(tester, controller);

      final row = find.byWidgetPredicate(
        (widget) =>
            widget is SettingTile &&
            widget.label == 'librime' &&
            widget.value == 'BSD-3-Clause',
      );
      await _tap(tester, row);

      expect(_dialog, findsOneWidget);
      expect(
        find.descendant(of: _dialog, matching: find.text('读取许可失败')),
        findsNothing,
      );
      final text = tester
          .widgetList<Text>(
            find.descendant(of: _dialog, matching: find.byType(Text)),
          )
          .map((widget) => widget.data ?? '')
          .join('\n');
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
