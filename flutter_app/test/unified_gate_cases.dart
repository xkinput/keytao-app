import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

void unifiedGateCases(BridgePlatform platform) {
  final target = switch (platform) {
    BridgePlatform.macOs => TargetPlatform.macOS,
    BridgePlatform.android => TargetPlatform.android,
    BridgePlatform.windows => TargetPlatform.windows,
    BridgePlatform.linux => TargetPlatform.linux,
    BridgePlatform.ios => TargetPlatform.iOS,
  };
  final desktopUngated =
      platform == BridgePlatform.windows || platform == BridgePlatform.linux;
  final mobile =
      platform == BridgePlatform.android || platform == BridgePlatform.ios;
  final expectedPages = [
    AppPage.input,
    AppPage.skin,
    AppPage.library,
    AppPage.ai,
    AppPage.settings,
    if (!mobile) AppPage.about,
  ];
  testWidgets(
    '${platform.name} onboarding opens on the first incomplete step',
    (tester) async {
      final c = ViewController(platform)
        ..local = const LocalSchemaDto(
          installed: false,
          deployed: false,
          version: '',
          schemas: [],
        );
      if (c.isAndroid) c.storage = {'granted': false, 'writable': false};
      addTearDown(c.dispose);
      const channel = MethodChannel('ink.rea.keytao/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pumpAndSettle();
      if (desktopUngated) {
        expect(find.byType(OnboardingPage), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
      } else {
        expect(
          find.byKey(
            ValueKey(switch (platform) {
              BridgePlatform.ios => 'setup-enable',
              BridgePlatform.android => 'setup-storage',
              _ => 'setup-install',
            }),
          ),
          findsOneWidget,
        );
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(target),
  );
  for (final width in [400.0, 1000.0]) {
    for (final completed in [false, true]) {
      testWidgets(
        '${platform.name} $width completed=$completed gates unified navigation',
        (tester) async {
          final showShell = completed || desktopUngated;
          final c = ViewController(platform);
          if (c.isAndroid && !completed) {
            c.storage = {'granted': false, 'writable': false};
          }
          addTearDown(c.dispose);
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = Size(width, 860);
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(
            tester.platformDispatcher.clearPlatformBrightnessTestValue,
          );
          final titleCalls = <String>[];
          const channel = MethodChannel('ink.rea.keytao/window');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (call) async {
              expect(call.method, 'setTitle');
              titleCalls.add(call.arguments as String);
              return null;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(channel, null),
          );
          await tester.pumpWidget(
            KeyTaoApp(
              controller: c,
              initialOnboarding: OnboardingDto(completed: completed),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byType(OnboardingPage),
            showShell ? findsNothing : findsOneWidget,
          );
          expect(
            find.byType(AppShell),
            showShell ? findsOneWidget : findsNothing,
          );
          // The width decides, on every platform: a sidebar or a bottom bar.
          final sidebar = width >= 840;
          expect(
            find.byKey(const ValueKey('desktop-navigation')),
            showShell && sidebar ? findsOneWidget : findsNothing,
          );
          if (showShell) {
            final navigation = tester.getRect(
              find.byKey(const ValueKey('nav-ime')),
            );
            if (sidebar) {
              expect(navigation.right, lessThanOrEqualTo(200));
            } else {
              expect(navigation.bottom, greaterThan(700));
            }
          }
          expect(
            find.byType(PlatformMenuBar),
            platform == BridgePlatform.macOs ? findsOneWidget : findsNothing,
          );
          if (showShell) {
            expect(AppPage.values.map((page) => page.id), [
              'ime',
              'scheme',
              'skin',
              'library',
              'ai',
              'about',
              'settings',
            ]);
            expect(c.visiblePages, expectedPages);
            expect(
              find.byKey(const ValueKey('nav-scheme'), skipOffstage: false),
              findsNothing,
            );
            expect(
              find.byKey(
                const ValueKey('page-slide-scheme'),
                skipOffstage: false,
              ),
              findsNothing,
            );
            expect(find.byKey(const ValueKey('nav-extension')), findsNothing);
            expect(find.byKey(const ValueKey('nav-website')), findsNothing);
            expect(find.byKey(const ValueKey('nav-more')), findsNothing);
            expect(
              find.byKey(const ValueKey('workbench-trial-input')),
              findsOneWidget,
            );
            await tester.tap(find.byKey(const ValueKey('nav-settings')));
            await tester.pumpAndSettle();
            if (platform == BridgePlatform.windows) {
              expect(find.text(AppStrings.windowsIme), findsOneWidget);
              expect(
                find.bySemanticsLabel(AppStrings.windowsPackage(true)),
                findsOneWidget,
              );
              expect(find.text('候选设置'), findsOneWidget);
            }
            if (platform == BridgePlatform.linux) {
              expect(find.text(AppStrings.linuxIme), findsOneWidget);
              expect(
                find.bySemanticsLabel(AppStrings.kdeProcesses(1)),
                findsOneWidget,
              );
              expect(find.text('候选设置'), findsOneWidget);
            }
            if (platform == BridgePlatform.ios) {
              expect(find.text(AppStrings.iosOnboarding), findsOneWidget);
              expect(find.text('输入与候选'), findsOneWidget);
              expect(find.text(AppStrings.candidateFontSize), findsNothing);
              expect(find.text(AppStrings.openStoragePermission), findsNothing);
              expect(find.text(AppStrings.chooseKeytao), findsNothing);
            }
            await tester.tap(find.byKey(const ValueKey('nav-ime')));
            await tester.pumpAndSettle();
            final input = find.byKey(const PageStorageKey('ime'));
            await tester.drag(input, const Offset(0, -300));
            await tester.pumpAndSettle();
            final scroll = tester.state<ScrollableState>(
              find
                  .descendant(of: input, matching: find.byType(Scrollable))
                  .first,
            );
            if (platform == BridgePlatform.android) {
              expect(scroll.position.pixels, greaterThan(0));
            }
            final nextTab = find.byKey(ValueKey('nav-${expectedPages[1].id}'));
            // The bar left with the scrolling.
            if (nextTab.hitTestable().evaluate().isEmpty) {
              await tester.drag(input, const Offset(0, 80));
              await tester.pumpAndSettle();
            }
            final offset = scroll.position.pixels;
            for (final page in [
              AppPage.skin,
              AppPage.library,
              AppPage.ai,
              AppPage.settings,
              if (!mobile) AppPage.about,
              AppPage.input,
            ]) {
              await tester.tap(find.byKey(ValueKey('nav-${page.id}')));
              await tester.pumpAndSettle();
              expect(c.activePage, page);
              expect(find.byKey(PageStorageKey(page.id)), findsOneWidget);
              if (!c.isMobile) {
                expect(
                  titleCalls.last,
                  formatWindowTitle(
                    page.title,
                    PlatformDispatcher.instance.locale,
                  ),
                );
              }
              // Every page has the notice. The input page was scrolled above.
              expect(
                find.descendant(
                  of: find.byKey(PageStorageKey(page.id)),
                  matching: find.text(
                    AppStrings.appUpdate,
                    skipOffstage: page != AppPage.input,
                  ),
                  skipOffstage: page != AppPage.input,
                ),
                findsOneWidget,
              );
              expect(tester.takeException(), isNull);
            }
            expect(scroll.position.pixels, offset);
            expect(c.logRefreshes, mobile ? 0 : 1);
            if (platform == BridgePlatform.macOs) {
              final viewMenu = tester
                  .widget<PlatformMenuBar>(find.byType(PlatformMenuBar))
                  .menus
                  .whereType<PlatformMenu>()
                  .singleWhere((menu) => menu.label == '显示');
              expect(viewMenu.menus.length, expectedPages.length);
              expect(
                viewMenu.menus.map((item) => item.label),
                expectedPages.map((page) => page.title),
              );
              for (final (index, page) in expectedPages.indexed) {
                final item = viewMenu.menus[index];
                expect(
                  (item.shortcut as CharacterActivator).character,
                  '${index + 1}',
                );
                expect((item.shortcut as CharacterActivator).meta, isTrue);
                item.onSelected!();
                await tester.pumpAndSettle();
                expect(c.activePage, page);
                expect(
                  titleCalls.last,
                  formatWindowTitle(
                    page.title,
                    PlatformDispatcher.instance.locale,
                  ),
                );
              }
            }
            if (platform != BridgePlatform.macOs) {
              Focus.of(tester.element(find.byType(AppShell))).requestFocus();
              await tester.pump();
              final modifier = platform == BridgePlatform.ios
                  ? LogicalKeyboardKey.metaLeft
                  : LogicalKeyboardKey.controlLeft;
              await tester.sendKeyDownEvent(modifier);
              try {
                for (final (key, character, page) in [
                  (LogicalKeyboardKey.digit2, '2', AppPage.skin),
                  (LogicalKeyboardKey.digit3, '3', AppPage.library),
                  (LogicalKeyboardKey.digit4, '4', AppPage.ai),
                  (LogicalKeyboardKey.digit5, '5', AppPage.settings),
                  if (!mobile) (LogicalKeyboardKey.digit6, '6', AppPage.about),
                  (LogicalKeyboardKey.digit1, '1', AppPage.input),
                ]) {
                  await tester.sendKeyEvent(key, character: character);
                  await tester.pumpAndSettle();
                  expect(c.activePage, page);
                  expect(find.byKey(PageStorageKey(page.id)), findsOneWidget);
                  expect(tester.takeException(), isNull);
                }
              } finally {
                await tester.sendKeyUpEvent(modifier);
              }
            }
            c.selectPage(AppPage.skin);
            await tester.pumpAndSettle();
            c.selectPage(AppPage.scheme);
            await tester.pumpAndSettle();
            const legacyTarget = AppPage.input;
            expect(c.activePage, legacyTarget);
            expect(find.byKey(PageStorageKey(legacyTarget.id)), findsOneWidget);
            expect(
              find.byKey(
                const ValueKey('page-slide-scheme'),
                skipOffstage: false,
              ),
              findsNothing,
            );
          }
          tester.platformDispatcher.platformBrightnessTestValue =
              Brightness.dark;
          await tester.pumpAndSettle();
          final colors = FTheme.of(
            tester.element(
              find.byType(showShell ? AppShell : OnboardingPage),
            ),
          ).colors;
          expect(colors.brightness, Brightness.dark);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        },
        variant: TargetPlatformVariant.only(target),
      );
    }
    if (mobile) continue;
    testWidgets(
      '${platform.name} $width onboarding install error stays inline',
      (tester) async {
        final c = ViewController(platform)
          ..installError = AppStrings.installFailed;
        addTearDown(c.dispose);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 860);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const channel = MethodChannel('ink.rea.keytao/window');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (_) async => null,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        await tester.pumpWidget(
          KeyTaoApp(
            controller: c,
            initialOnboarding: const OnboardingDto(completed: false),
          ),
        );
        await tester.pumpAndSettle();
        if (!desktopUngated) {
          await tester.tap(find.byKey(const ValueKey('setup-nav-install')));
        }
        await tester.pumpAndSettle();
        if (!desktopUngated) {
          expect(find.byKey(const ValueKey('setup-install')), findsOneWidget);
        }
        expect(find.text(AppStrings.installFailed), findsOneWidget);
        expect(find.byType(FDialog), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
      variant: TargetPlatformVariant.only(target),
    );
  }
}
