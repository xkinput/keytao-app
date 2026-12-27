import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/account/login.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _Core implements RustLibApi {
  bool offline = false;

  @override
  Future<AccountStatsDto> crateApiCoreGetAccountStats() async => offline
      ? throw StateError('offline')
      : const AccountStatsDto(
          batchesCount: 1036,
          pullRequestsCount: 204128,
          submittedBatches: 2,
          publishedBatches: 1031,
        );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Controller extends ViewController {
  _Controller(super.platform);
  final logins = <(String, String)>[];
  int logouts = 0;
  Completer<void>? pending;
  String? logoutError;

  void signIn() {
    accountUser = const AccountUserDto(
      id: 1,
      nickname: '一个名字很长的键道老用户',
      level: AccountLevelDto(value: 3, name: '编辑', approvedCount: 125),
      badges: [
        AccountBadgeDto(key: 'sponsor', name: '赞助者'),
        AccountBadgeDto(key: 'admin', name: '管理员'),
      ],
    );
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': 'ACTIVE',
        'planName': 'Pro',
        'plans': const [],
        'channels': const {},
        'usage': {
          'remaining': {
            for (final period in ['daily', 'monthly'])
              for (final kind in ['Predict', 'Transform']) '$period$kind': 10,
          },
          'limits': const {},
          'bonus': const {},
        },
      }),
    );
  }

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}
  @override
  Future<void> refreshAccountProfile() async {}
  @override
  Future<void> refreshAiEntitlement() async {}

  @override
  Future<bool> login(String name, String password) async {
    logins.add((name, password));
    loggingIn = true;
    accountError = null;
    notifyListeners();
    await pending?.future;
    loggingIn = false;
    final right = password == 'right';
    if (right) {
      signIn();
    } else {
      accountError = '用户名或密码错误。';
    }
    notifyListeners();
    return right;
  }

  @override
  Future<void> logout() async {
    logouts++;
    accountError = logoutError;
    if (logoutError == null) accountUser = null;
    notifyListeners();
  }
}

Future<void> _pump(
  WidgetTester tester,
  AppController c,
  Size size,
  Widget child, {
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(c.dispose);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: ListenableBuilder(listenable: c, builder: (_, _) => child),
    ),
  );
}

Future<void> _open(
  WidgetTester tester,
  AppController c, {
  Size size = const Size(1000, 860),
  double scale = 1,
  String? name,
}) async {
  await _pump(tester, c, size, const SizedBox.expand(), scale: scale);
  unawaited(
    showAccountDialog(
      tester.element(find.byType(SizedBox).first),
      c,
      initialUsername: name,
    ),
  );
  await tester.pumpAndSettle();
  expect(find.byType(DialogPane), findsOneWidget);
}

/// Only one account dialog opens at a time, so each one has to be closed.
Future<void> _close(WidgetTester tester) async {
  Navigator.pop(tester.element(find.byType(DialogPane)));
  await tester.pumpAndSettle();
  expect(find.byType(DialogPane), findsNothing);
}

void main() {
  late _Core core;
  setUp(() => RustLib.initMock(api: core = _Core()));
  tearDown(RustLib.dispose);

  testWidgets('a password login shows its error and turns into 我的', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.macOs);
    await _open(tester, c);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('或使用账号密码直接登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'alice');
    await tester.enterText(find.byType(TextField).last, 'wrong');
    await tester.tap(find.bySemanticsLabel('显示密码'));
    await tester.pumpAndSettle();
    expect(find.text('wrong'), findsOneWidget);

    c.pending = Completer();
    final login = find.byWidgetPredicate(
      (widget) => widget is AppButton && widget.rank == ButtonRank.primary,
    );
    await tester.tap(login);
    await tester.pump();
    // Nothing closes the dialog or starts a second login now.
    expect(tester.widget<AppButton>(login).onPress, isNull);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(DialogPane), findsOneWidget);
    c.pending!.complete();
    c.pending = null;
    await tester.pumpAndSettle();
    expect(
      find.ancestor(
        of: find.text('用户名或密码错误。'),
        matching: find.byType(SelectionArea),
      ),
      findsOneWidget,
    );

    await tester.enterText(find.byType(TextField).last, 'right');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(c.logins, [('alice', 'wrong'), ('alice', 'right')]);
    expect(find.text('我的'), findsOneWidget);
    expect(find.text('204128'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _close(tester);
  });

  testWidgets('logging out asks first and shows why it failed', (tester) async {
    final c = _Controller(BridgePlatform.macOs)
      ..signIn()
      ..logoutError = '无法删除凭据';
    await _open(tester, c);
    Future<void> logout(String answer) async {
      await tester.tap(find.text('退出登录').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text(answer).last);
      await tester.pumpAndSettle();
    }

    await logout('取消');
    expect(c.logouts, 0);
    await logout('退出登录');
    expect(c.logouts, 1);
    expect(find.text('无法删除凭据'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
    c.logoutError = null;
    await logout('退出登录');
    expect(c.logouts, 2);
    expect(find.byType(DialogPane), findsNothing);
  });

  testWidgets('the statistics load again after a failure', (tester) async {
    core.offline = true;
    await _open(tester, _Controller(BridgePlatform.macOs)..signIn());
    expect(find.text('统计加载失败'), findsOneWidget);
    core.offline = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('统计加载失败'), findsNothing);
    expect(find.text('1036'), findsOneWidget);
    await _close(tester);
  });

  for (final width in [320.0, 390.0, 700.0, 1000.0, 1440.0]) {
    for (final scale in [1.0, 1.5]) {
      testWidgets('account and guide fit $width at $scale', (tester) async {
        for (final platform in [BridgePlatform.android, BridgePlatform.macOs]) {
          for (final signedIn in [false, true]) {
            final c = _Controller(platform)..accountError = '网络连接失败';
            if (signedIn) c.signIn();
            await _open(
              tester,
              c,
              size: Size(width, 700),
              scale: scale,
              name: 'alice',
            );
            expect(tester.takeException(), isNull);
            await _close(tester);
            await tester.pumpWidget(const SizedBox.shrink());
          }
          final c = _Controller(platform);
          await _pump(
            tester,
            c,
            Size(width, 700),
            SingleChildScrollView(
              child: AiSetupGuide(
                controller: c,
                enablePrediction: () {},
                onOpenPlan: () {},
                accessibilityBuilder: c.isMobile
                    ? null
                    : (_) => const SizedBox(height: 40),
              ),
            ),
            scale: scale,
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      });

      testWidgets('every setup step fits $width at $scale', (tester) async {
        for (final platform in [
          BridgePlatform.ios,
          BridgePlatform.android,
          BridgePlatform.macOs,
        ]) {
          final c = _Controller(platform)
            ..scheme = 'xmjd'
            ..iosKeyboardEnabled = true
            ..installError = '下载失败：连接超时'
            ..macosImeError = '未找到 KeyTao.app';
          if (c.isAndroid) c.ime = {'enabled': false, 'message': '尚未启用'};
          if (!c.isMobile) c.macosIme = null;
          await _pump(
            tester,
            c,
            Size(width, 700),
            OnboardingPage(controller: c, onFinished: () {}),
            scale: scale,
          );
          await tester.pumpAndSettle();
          for (final step in c.setupSteps) {
            final row = find.byKey(ValueKey('setup-nav-${step.name}'));
            await tester.ensureVisible(row);
            await tester.pumpAndSettle();
            await tester.tap(row);
            await tester.pumpAndSettle();
            expect(find.byKey(ValueKey('setup-${step.name}')), findsOneWidget);
            expect(tester.takeException(), isNull, reason: '$platform $step');
          }
          await tester.pumpWidget(const SizedBox.shrink());
        }
      });
    }
  }
}
