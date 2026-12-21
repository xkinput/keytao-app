import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart'
    show AppPage, keytaoWordPlatformUrl, repositoryUrl;
import 'package:keytao/src/rust/api/types.dart';

import 'view_fixture.dart';

Future<ViewController> mountShell(
  WidgetTester tester,
  BridgePlatform platform, {
  Size? size,
  ViewController? controller,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize =
      size ??
      (platform == BridgePlatform.android
          ? const Size(390, 800)
          : const Size(1000, 800));
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final activeController = controller ?? ViewController(platform);
  addTearDown(activeController.dispose);
  await tester.pumpWidget(
    KeyTaoApp(
      controller: activeController,
      initialOnboarding: const OnboardingDto(completed: true),
    ),
  );
  await tester.pumpAndSettle();
  return activeController;
}

class _GitHubStarController extends ViewController {
  _GitHubStarController(super.platform);

  final opened = <String>[];

  @override
  Future<bool> open(String value) async {
    opened.add(value);
    return true;
  }
}

double offsetOf(WidgetTester tester, String page) => tester
    .widget<SlideTransition>(find.byKey(ValueKey('page-slide-$page')))
    .position
    .value
    .dx;

const _desktopPlatforms = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

BridgePlatform get _desktopPlatform =>
    defaultTargetPlatform == TargetPlatform.windows
    ? BridgePlatform.windows
    : BridgePlatform.macOs;


void main() {
  testWidgets('GitHub Star opens the repository and stays available', (
    tester,
  ) async {
    final controller = _GitHubStarController(BridgePlatform.android);
    controller.ime = {'enabled': false, 'selected': false};
    await mountShell(
      tester,
      BridgePlatform.android,
      size: const Size(320, 730),
      controller: controller,
    );
    final star = find.bySemanticsLabel('在 GitHub 为 KeyTao App 点 Star');
    final close = find.bySemanticsLabel('关闭 GitHub Star 提示');
    expect(find.text('未启用'), findsNothing);
    await tester.tap(star);
    expect(controller.opened, [repositoryUrl]);
    expect(close, findsNothing);
    await tester.tap(find.byKey(const ValueKey('nav-skin')));
    await tester.pumpAndSettle();
    expect(star, findsOneWidget);
    expect(close, findsNothing);
    expect(controller.opened, [repositoryUrl]);
    expect(tester.takeException(), isNull);
  });

  test('page IDs stay stable and legacy debug IDs open about', () {
    expect(AppPage.fromId('debug'), AppPage.about);
    for (final page in AppPage.values) {
      expect(AppPage.fromId(page.id), page);
    }
    expect(AppPage.fromId('unknown'), isNull);
  });

  for (final platform in [BridgePlatform.macOs, BridgePlatform.android]) {
    const nextPage = AppPage.skin;
    testWidgets('tabs are visible in order on ${platform.name}', (
      tester,
    ) async {
      final desktop = platform == BridgePlatform.macOs;
      await mountShell(
        tester,
        platform,
        size: desktop ? null : const Size(320, 730),
      );

      var previousCenter = 0.0;
      for (final (id, label) in [
        ('ime', desktop ? '输入工作台' : '输入'),
        ('skin', desktop ? '皮肤与键盘' : '皮肤'),
        ('library', desktop ? '词库与设置' : '词库'),
        ('ai', desktop ? 'AI 智能服务' : 'AI'),
        ('settings', desktop ? '输入设置' : '设置'),
        if (desktop) ('about', '关于 KeyTao'),
      ]) {
        final tab = find.byKey(ValueKey('nav-$id'));
        expect(tab.hitTestable(), findsOneWidget);
        expect(
          find.descendant(of: tab, matching: find.text(label)),
          findsOneWidget,
        );
        final position = tester.getCenter(tab);
        final center = desktop ? position.dy : position.dx;
        expect(center, greaterThan(previousCenter));
        previousCenter = center;
      }
      expect(find.byKey(const ValueKey('nav-scheme')), findsNothing);
      expect(find.byKey(const ValueKey('nav-debug')), findsNothing);
      expect(find.byKey(const ValueKey('nav-more')), findsNothing);
      expect(find.byKey(const ValueKey('nav-website')), findsNothing);
      if (!desktop) {
        expect(find.byKey(const ValueKey('nav-about')), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('tabs slide in navigation order on ${platform.name}', (
      tester,
    ) async {
      await mountShell(tester, platform);

      await tester.tap(find.byKey(ValueKey('nav-${nextPage.id}')));
      await tester.pump();
      expect(offsetOf(tester, nextPage.id), greaterThan(0));
      await tester.pumpAndSettle();
      expect(offsetOf(tester, nextPage.id), 0);

      await tester.tap(find.byKey(const ValueKey('nav-ime')));
      await tester.pump();
      expect(offsetOf(tester, 'ime'), lessThan(0));
      await tester.pumpAndSettle();
      expect(offsetOf(tester, 'ime'), 0);
    });

    testWidgets('adjacent pages follow a horizontal drag on ${platform.name}', (
      tester,
    ) async {
      final controller = await mountShell(tester, platform);
      final width = tester.view.physicalSize.width;
      final start = Offset(width * .75, 170);
      final swipe = await tester.startGesture(start);
      await swipe.moveBy(Offset(-width * .16, 0));
      await tester.pump();
      final firstOffset = offsetOf(tester, 'ime');
      expect(firstOffset, inExclusiveRange(-.35, 0));
      expect(offsetOf(tester, nextPage.id), closeTo(1 + firstOffset, .001));
      await swipe.moveBy(Offset(-width * .23, 0));
      await tester.pump();
      final lastOffset = offsetOf(tester, 'ime');
      expect(lastOffset, lessThan(firstOffset));
      expect(controller.activePage, AppPage.input);
      await swipe.up();
      await tester.pump();
      expect(offsetOf(tester, nextPage.id), closeTo(1 + lastOffset, .001));
      await tester.pumpAndSettle();
      expect(controller.activePage, nextPage);
      expect(offsetOf(tester, nextPage.id), 0);

      final shortDrag = await tester.startGesture(Offset(width * .25, 170));
      await shortDrag.moveBy(Offset(width * .16, 0));
      await tester.pump();
      expect(offsetOf(tester, nextPage.id), greaterThan(0));
      await shortDrag.up();
      await tester.pumpAndSettle();
      expect(controller.activePage, nextPage);
      expect(offsetOf(tester, nextPage.id), 0);

      final swipeBack = await tester.startGesture(Offset(width * .25, 170));
      await swipeBack.moveBy(Offset(width * .42, 0));
      await tester.pump();
      expect(offsetOf(tester, 'ime'), inExclusiveRange(-1, 0));
      await swipeBack.up();
      await tester.pumpAndSettle();
      expect(controller.activePage, AppPage.input);
      expect(
        find.byKey(const ValueKey('page-slide-scheme'), skipOffstage: false),
        findsNothing,
      );
    });
  }

  for (final width in [400.0, 1000.0]) {
    testWidgets('macOS tabs open matching pages at width $width', (
      tester,
    ) async {
      final controller = await mountShell(
        tester,
        BridgePlatform.macOs,
        size: Size(width, 800),
      );
      expect(controller.visiblePages, const [
        AppPage.input,
        AppPage.skin,
        AppPage.library,
        AppPage.ai,
        AppPage.settings,
        AppPage.about,
      ]);
      expect(find.byKey(const ValueKey('nav-scheme')), findsNothing);

      for (final page in const [
        AppPage.skin,
        AppPage.library,
        AppPage.ai,
        AppPage.settings,
        AppPage.about,
        AppPage.input,
      ]) {
        final tab = find.byKey(ValueKey('nav-${page.id}'));
        expect(tab.hitTestable(), findsOneWidget);
        await tester.tap(tab);
        await tester.pumpAndSettle();
        expect(controller.activePage, page);
        expect(find.byKey(PageStorageKey(page.id)), findsOneWidget);
        expect(offsetOf(tester, page.id), 0);
      }


      expect(AppPage.fromId('scheme'), AppPage.scheme);
      controller.selectPage(AppPage.fromId('scheme')!);
      await tester.pumpAndSettle();
      expect(controller.activePage, AppPage.input);
      expect(find.byKey(const PageStorageKey('ime')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('page-slide-scheme'), skipOffstage: false),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }


  for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
    testWidgets('about opens from settings on ${platform.name}', (tester) async {
      final controller = _GitHubStarController(platform);
      await mountShell(
        tester,
        platform,
        controller: controller,
        size: const Size(390, 800),
      );
      await tester.tap(find.byKey(const ValueKey('nav-settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings-about')));
      await tester.pumpAndSettle();
      expect(find.byKey(const PageStorageKey('about')), findsOneWidget);
      final platformLink = find.byKey(const ValueKey('about-word-platform'));
      await tester.ensureVisible(platformLink);
      await tester.tap(platformLink);
      expect(controller.opened, [keytaoWordPlatformUrl]);
      for (final name in ['KeyTao', 'keytao-app', 'keytao-next', 'keytao-bot']) {
        final link = find.bySemanticsLabel('打开 $name 的 GitHub 首页');
        await tester.ensureVisible(link);
        await tester.tap(link);
        expect(controller.opened.last, 'https://github.com/xkinput/$name');
      }
      await tester.tap(find.byKey(const ValueKey('about-back')));
      await tester.pumpAndSettle();
      expect(controller.activePage, AppPage.settings);
      expect(find.byKey(const ValueKey('settings-about')), findsOneWidget);
    });
  }

  testWidgets('desktop slow mouse drag selects page text', (tester) async {
    final controller = await mountShell(tester, _desktopPlatform);
    await tester.tap(find.byKey(const ValueKey('nav-skin')));
    await tester.pumpAndSettle();
    final editable = find.byWidgetPredicate(
      (widget) =>
          widget is EditableText &&
          widget.controller.text == controller.uiSettings!.themePath,
    );
    await tester.ensureVisible(editable);
    await tester.pumpAndSettle();
    final bounds = tester.getRect(editable);
    final drag = await tester.startGesture(
      Offset(bounds.left + 75, bounds.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-1.5, 0));
    for (var step = 0; step < 8; step++) {
      await tester.pump(const Duration(milliseconds: 30));
      await drag.moveBy(const Offset(-7.5, 0));
    }
    await tester.pump();
    expect(offsetOf(tester, 'skin'), 0);
    await drag.up();
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(editable).controller.selection.isCollapsed,
      isFalse,
    );
    expect(controller.activePage, AppPage.skin);
  }, variant: _desktopPlatforms);

  testWidgets('desktop button fires after five pixels of mouse jitter', (
    tester,
  ) async {
    final controller = await mountShell(tester, _desktopPlatform);
    await tester.tap(find.byKey(const ValueKey('nav-about')));
    await tester.pumpAndSettle();
    final button = find.text('全部开源许可');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    final route = ModalRoute.of(tester.element(button))!;
    final click = await tester.startGesture(
      tester.getCenter(button),
      kind: PointerDeviceKind.mouse,
    );
    await click.moveBy(const Offset(5, 0));
    await click.up();
    await tester.pumpAndSettle();
    expect(route.isCurrent, isFalse);
    expect(controller.activePage, AppPage.about);
  }, variant: _desktopPlatforms);

  testWidgets('desktop trackpad scrolls and mouse drags switch tabs', (
    tester,
  ) async {
    final controller = await mountShell(tester, _desktopPlatform);
    tester.view.physicalSize = const Size(1000, 500);
    await tester.pumpAndSettle();
    final page = find.byKey(const PageStorageKey('ime'));
    final scroll = tester
        .state<ScrollableState>(
          find.descendant(of: page, matching: find.byType(Scrollable)).first,
        )
        .position;
    const start = Offset(200, 250);

    await tester.dragFrom(
      start,
      const Offset(0, -140),
      kind: PointerDeviceKind.trackpad,
    );
    await tester.pumpAndSettle();
    expect(scroll.pixels, greaterThan(0));
    expect(controller.activePage, AppPage.input);

    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    for (final (kind, page) in [
      (PointerDeviceKind.trackpad, AppPage.input),
      (PointerDeviceKind.mouse, AppPage.skin),
    ]) {
      await tester.dragFrom(
        const Offset(900, 76),
        const Offset(-440, 0),
        kind: kind,
      );
      await tester.pumpAndSettle();
      expect(controller.activePage, page, reason: kind.name);
    }
  }, variant: _desktopPlatforms);

  for (final (dragKind, tapKind) in const [
    (PointerDeviceKind.mouse, PointerDeviceKind.touch),
    (PointerDeviceKind.touch, PointerDeviceKind.mouse),
  ]) {
    testWidgets(
      'desktop ${dragKind.name} drag survives a ${tapKind.name} tap',
      (tester) async {
        final controller = await mountShell(tester, _desktopPlatform);
        final drag = await tester.startGesture(
          const Offset(700, 170),
          kind: dragKind,
        );
        await drag.moveBy(const Offset(-160, 0));
        await tester.pump();
        expect(offsetOf(tester, 'ime'), inExclusiveRange(-.35, 0));

        final tap = await tester.startGesture(
          const Offset(950, 200),
          kind: tapKind,
        );
        await tap.up();
        await tap.removePointer();
        await drag.moveBy(const Offset(-240, 0));
        await drag.up();
        await tester.pumpAndSettle();

        const nextPage = AppPage.skin;
        expect(controller.activePage, nextPage);
        expect(offsetOf(tester, nextPage.id), 0);
      },
      variant: _desktopPlatforms,
    );
  }


  testWidgets('mobile chrome uses less space while scrolling', (tester) async {
    await mountShell(tester, BridgePlatform.android);
    final nav = find.byKey(const ValueKey('nav-ime'));
    final page = find.byKey(const PageStorageKey('ime'));
    final inactivePage = find.byKey(
      const PageStorageKey('skin'),
      skipOffstage: false,
    );
    final inactiveHeight = tester.getSize(inactivePage).height;
    final expandedHeight = tester.getSize(page).height;
    expect(nav.hitTestable(), findsOneWidget);

    final swipe = await tester.startGesture(const Offset(12, 310));
    await swipe.moveBy(const Offset(0, -24));
    await swipe.moveBy(const Offset(0, -28));
    await tester.pump();
    final partialHeight = tester.getSize(page).height;
    expect(partialHeight, greaterThan(expandedHeight));
    expect(tester.getSize(inactivePage).height, inactiveHeight);
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.getSize(page).height, partialHeight);
    await swipe.moveBy(const Offset(0, -24));
    await tester.pump();
    expect(tester.getSize(page).height, greaterThan(partialHeight));
    await swipe.moveBy(const Offset(0, -100));
    await tester.pump();
    expect(nav.hitTestable(), findsNothing);
    final collapsedHeight = tester.getSize(page).height;
    expect(tester.getSize(inactivePage).height, inactiveHeight);
    await swipe.up();
    await tester.pumpAndSettle();

    final reverse = await tester.startGesture(const Offset(12, 310));
    await reverse.moveBy(const Offset(0, 24));
    await reverse.moveBy(const Offset(0, 40));
    await tester.pump();
    expect(
      tester.getSize(page).height,
      inExclusiveRange(expandedHeight, collapsedHeight),
    );
    await reverse.moveBy(const Offset(0, 140));
    await reverse.up();
    await tester.pumpAndSettle();
    expect(nav.hitTestable(), findsOneWidget);
    expect(tester.getSize(page).height, expandedHeight);

    tester.view.physicalSize = const Size(390, 860);
    await tester.pumpAndSettle();
    final resizedHeight = tester.getSize(page).height;
    expect(tester.getSize(inactivePage).height, inactiveHeight);
    await tester.tap(find.byKey(const ValueKey('nav-skin')));
    await tester.pumpAndSettle();
    expect(tester.getSize(inactivePage).height, resizedHeight);
  });

  testWidgets('navigation returns when expanded content fits the viewport', (
    tester,
  ) async {
    await mountShell(tester, BridgePlatform.android);
    final page = find.byKey(const PageStorageKey('ime'));
    final scroll = tester
        .state<ScrollableState>(
          find.descendant(of: page, matching: find.byType(Scrollable)).first,
        )
        .position;
    final size = tester.view.physicalSize;
    tester.view.physicalSize = Size(
      size.width,
      size.height + scroll.maxScrollExtent - 35,
    );
    await tester.pumpAndSettle();
    expect(scroll.maxScrollExtent, closeTo(35, 1));

    await tester.dragFrom(const Offset(12, 310), const Offset(0, -80));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('nav-ime')).hitTestable(), findsOneWidget);
  });

  testWidgets('system reduced motion makes tab changes immediate', (
    tester,
  ) async {
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );
    await mountShell(tester, BridgePlatform.android);
    await tester.tap(find.byKey(const ValueKey('nav-skin')));
    await tester.pump();
    final slide = tester.widget<SlideTransition>(
      find.byKey(const ValueKey('page-slide-skin')),
    );
    expect(slide.position.value, Offset.zero);
    expect(find.byKey(const PageStorageKey('ime')), findsNothing);
    await tester.pump(const Duration(milliseconds: 150));
  });

  testWidgets('signed-out account entry shows AI badge and login dialog AI prompt', (
    tester,
  ) async {
    await mountShell(tester, BridgePlatform.macOs);
    expect(find.byKey(const ValueKey('account-ai-badge')), findsOneWidget);
    expect(find.text('AI'), findsOneWidget);

    await tester.tap(find.text('账号'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('login-ai-prompt')), findsOneWidget);
    expect(find.text('注册登录体验 AI 功能'), findsOneWidget);

    Navigator.of(tester.element(find.byKey(const ValueKey('login-ai-prompt')))).pop();
    await tester.pumpAndSettle();

    final signedIn = ViewController(BridgePlatform.macOs)
      ..accountUser = const AccountUserDto(id: 1, name: 'tester');
    await mountShell(tester, BridgePlatform.macOs, controller: signedIn);
    expect(find.byKey(const ValueKey('account-ai-badge')), findsNothing);
    expect(find.text('tester'), findsOneWidget);
  });

  testWidgets('keytao://ime/login deep link opens login dialog with prefilled username', (
    tester,
  ) async {
    final controller = await mountShell(tester, BridgePlatform.macOs);
    expect(
      controller.handleLuaActionUrl('keytao://ime/login?username=alice_new'),
      isTrue,
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('login-ai-prompt')), findsOneWidget);
    expect(find.text('alice_new'), findsOneWidget);
    Navigator.of(
      tester.element(find.byKey(const ValueKey('login-ai-prompt'))),
    ).pop();
    await tester.pumpAndSettle();
  });

  testWidgets('PKCE browser login validates state and exchanges code on callback', (
    tester,
  ) async {
    final controller = _PkceController(BridgePlatform.macOs);
    await mountShell(tester, BridgePlatform.macOs, controller: controller);

    await tester.tap(find.text('账号'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('login-browser-button')));
    await tester.pumpAndSettle();

    expect(controller.opened, hasLength(1));
    final authUri = Uri.parse(controller.opened.single);
    expect(authUri.path, '/auth/app-callback');
    expect(authUri.queryParameters['mode'], 'login');
    final challenge = authUri.queryParameters['challenge']!;
    final state = authUri.queryParameters['state']!;
    expect(challenge.length, 43);
    expect(state.length, greaterThanOrEqualTo(16));
    expect(controller.browserAuthPending, isTrue);

    // Mismatched state must be rejected without invoking exchange
    expect(
      controller.handleLuaActionUrl(
        'keytao://ime/auth-callback?code=fake_code&state=wrong_state',
      ),
      isTrue,
    );
    await tester.pumpAndSettle();
    expect(controller.exchanged, isEmpty);
    expect(controller.accountUser, isNull);

    // Matching state completes login cleanly
    expect(
      controller.handleLuaActionUrl(
        'keytao://ime/auth-callback?code=valid_code&state=$state',
      ),
      isTrue,
    );
    await tester.pumpAndSettle();
    expect(controller.exchanged, hasLength(1));
    expect(controller.exchanged.single.$1, 'valid_code');
    expect(controller.exchanged.single.$2.length, 43);
    expect(controller.accountUser?.name, 'pkce_user');
  });
}

class _PkceController extends ViewController {
  _PkceController(super.platform);

  final opened = <String>[];
  final exchanged = <(String, String)>[];

  @override
  Future<bool> open(String value) async {
    opened.add(value);
    return true;
  }

  @override
  Future<AccountUserDto> exchangePkceCode(
    String code,
    String codeVerifier,
  ) async {
    exchanged.add((code, codeVerifier));
    return const AccountUserDto(id: 99, name: 'pkce_user');
  }

  @override
  Future<void> loadSchemeSyncState() async {}

  @override
  Future<void> checkCloudProfileAfterLogin() async {}
}
