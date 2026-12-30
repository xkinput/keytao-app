import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/library/user_word_row.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import '../screenshots/shots.dart';
import '../skin_fixture.dart';

void _useMock(RustLibApi api) {
  if (RustLib.instance.initialized) RustLib.dispose();
  RustLib.initMock(api: api);
}

class _UpdateRaceCore extends ShotCore {
  Completer<AppUpdateDto>? appUpdateGate;
  int appUpdateCalls = 0;

  static const noUpdate = AppUpdateDto(
    hasUpdate: false,
    latestVersion: '1.0.0',
    currentVersion: '1.0.0',
    releaseUrl: '',
    tagName: 'v1.0.0',
    runtime: 'macos',
    channel: 'stable',
    currentRuntime: 'macos',
    notes: '',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreCheckAppUpdate => () {
          appUpdateCalls++;
          return appUpdateGate?.future ?? Future.value(noUpdate);
        }(),
        #crateApiCoreListInstalledPackages => Future.value(
          const <InstalledPackageDto>[],
        ),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreCheckSchemeUpdates => Future.value(
          const <SchemeUpdateDto>[],
        ),
        _ => super.noSuchMethod(invocation),
      };
}

void main() {
  tearDown(() {
    if (RustLib.instance.initialized) RustLib.dispose();
  });

  testWidgets(
    'R3-Proof 1 (Q3): right-click on UserWordRow and RowActionIconButton must not edit or delete',
    (tester) async {
      var edits = 0;
      var deletes = 0;
      const entry = UserWordDto(id: 1, word: '右键测试', code: 'yjcs');

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                child: UserWordRow(
                  entry: entry,
                  columns: true,
                  ticks: true,
                  selected: false,
                  onSelect: (_) {},
                  badges: const [],
                  onEdit: () => edits++,
                  action: RowActionIconButton(
                    AppIcons.trash,
                    label: '删除 右键测试',
                    onPress: () => deletes++,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('右键测试'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(
        find.bySemanticsLabel('删除 右键测试'),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();

      expect(
        (edits, deletes),
        (0, 0),
        reason:
            'Right-click on UserWordRow/RowActionIconButton must not edit or delete',
      );
    },
  );

  testWidgets(
    'R3-Proof 2a (Q3): long-pressing RowActionIconButton on touch must not delete the word',
    (tester) async {
      var deletes = 0;
      const entry = UserWordDto(id: 1, word: '长按测试', code: 'cacs');

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 390,
                child: UserWordRow(
                  entry: entry,
                  columns: false,
                  ticks: false,
                  selected: null,
                  onSelect: null,
                  badges: const [],
                  onEdit: () {},
                  action: RowActionIconButton(
                    AppIcons.trash,
                    label: '删除 长按测试',
                    onPress: () => deletes++,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.bySemanticsLabel('删除 长按测试'));
      await tester.pumpAndSettle();

      expect(
        deletes,
        0,
        reason: 'Long-pressing trash icon must not delete the word on finger lift',
      );
    },
  );

  testWidgets(
    'R3-Proof 2b (Q3): hovering RowActionIconButton on desktop must show its tooltip',
    (tester) async {
      const entry = UserWordDto(id: 1, word: '悬停提示', code: 'xtts');

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                child: UserWordRow(
                  entry: entry,
                  columns: true,
                  ticks: false,
                  selected: null,
                  onSelect: null,
                  badges: const [],
                  onEdit: () {},
                  action: RowActionIconButton(
                    AppIcons.trash,
                    label: '删除 悬停提示',
                    onPress: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(RowActionIconButton)));
      await tester.pump(const Duration(seconds: 2));

      expect(
        find.text('删除 悬停提示'),
        findsOneWidget,
        reason: 'Hovering RowActionIconButton on desktop must show tooltip like AppIconButton',
      );
    },
  );

  testWidgets(
    'R3-Proof 2c (Q3): releasing pointer outside RowActionIconButton within touch slop must not delete',
    (tester) async {
      var deletes = 0;
      const entry = UserWordDto(id: 1, word: '移出取消', code: 'ycqx');

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                child: UserWordRow(
                  entry: entry,
                  columns: true,
                  ticks: false,
                  selected: null,
                  onSelect: null,
                  badges: const [],
                  onEdit: () {},
                  action: RowActionIconButton(
                    AppIcons.trash,
                    label: '删除 移出取消',
                    onPress: () => deletes++,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final btnRect = tester.getRect(find.byType(RowActionIconButton));
      final g = await tester.startGesture(
        Offset(btnRect.right - 2, btnRect.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await g.moveTo(Offset(btnRect.right + 10, btnRect.center.dy));
      await g.up();
      await tester.pumpAndSettle();

      expect(
        deletes,
        0,
        reason: 'Releasing pointer outside RowActionIconButton must cancel the tap',
      );
    },
  );

  testWidgets(
    'R3-Proof 3 (Q3): focusing TickBox must not paint focus ring on enclosing UserWordRow',
    (tester) async {
      const entry = UserWordDto(id: 1, word: '焦点测试', code: 'jdcs');
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                child: UserWordRow(
                  entry: entry,
                  columns: true,
                  ticks: true,
                  selected: false,
                  onSelect: (_) {},
                  badges: const [],
                  onEdit: () {},
                  action: RowActionIconButton(
                    AppIcons.trash,
                    label: '删除 焦点测试',
                    onPress: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tab 1 focuses row; Tab 2 focuses child TickBox.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      final rowSurface = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_RowSurfaceRenderWidget',
      );
      expect(rowSurface, findsOneWidget);
      final dynamic surfaceWidget = tester.widget(rowSurface);
      expect(
        surfaceWidget.focusColor,
        isNull,
        reason:
            'Row focus ring must not paint when child TickBox has primary focus',
      );
    },
  );

  testWidgets(
    'R3-Proof 4 (Q4): _RenderStaticKeyboardRows must drop cached ui.Picture on systemFonts change',
    (tester) async {
      final api = SkinCore();
      _useMock(api);
      final blank = api.find('keytao.blank');
      final lightLook = Map<String, dynamic>.from(
        blank.looks['light']! as Map<String, dynamic>,
      );

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: Center(
              child: MobileKeyboardPreview(
                theme: lightLook,
                schemeName: '键道6',
                previewWidth: 360,
                showToolbar: false,
                fullHeight: true,
                fontFamily: 'LateLoadedFont',
                staticPaint: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final roFinder = find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_StaticKeyboardRows',
      );
      expect(roFinder, findsOneWidget);
      final ro = tester.renderObject(roFinder);
      expect(ro.debugNeedsPaint, isFalse);

      await PaintingBinding.instance.handleSystemMessage({'type': 'fontsChange'});
      expect(
        ro.debugNeedsPaint,
        isTrue,
        reason:
            '_RenderStaticKeyboardRows must invalidate its cached ui.Picture when FontLoader/systemFonts notifies',
      );
    },
  );

  test(
    'R3-Proof 5 (Q1): checkAppUpdateNow during in-flight silent check must show checking state and return result',
    () async {
      final api = _UpdateRaceCore();
      final gate = Completer<AppUpdateDto>();
      api.appUpdateGate = gate;
      _useMock(api);
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);

      await c.refreshWorkspace();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(api.appUpdateCalls, greaterThanOrEqualTo(1));
      expect(c.checkingAppUpdate, isFalse);

      final userFuture = c.checkAppUpdateNow();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final checkingDuringUser = c.checkingAppUpdate;

      gate.complete(_UpdateRaceCore.noUpdate);
      final userResult = await userFuture;
      expect(
        checkingDuringUser,
        isTrue,
        reason:
            'User checkAppUpdateNow() while silent auto-check is in flight must flip checkingAppUpdate to true',
      );
      expect(userResult, isNotNull);
    },
  );
}
