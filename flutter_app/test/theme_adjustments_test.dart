import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart'
    show
        DesktopAiShortcutsDto,
        DesktopEnglishSwitchKeyDto,
        DesktopSwitcherHotkeyDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'profile_sync_fake.dart';
import 'screenshots/shots.dart' show ShotController, loadShotFonts;
import 'skin_fixture.dart';

Future<SkinController> _openSkin(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1280, 1400),
  void Function(SkinController app)? setUp,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  final core = SkinCore();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  final app = SkinController(platform, core)..activePage = AppPage.skin;
  addTearDown(app.dispose);
  setUp?.call(app);
  app.themeAdjustments = app.core.activeAdjustment;
  app.uiSettings = app.core.currentUiSettings();
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      home: AppShell(controller: app),
    ),
  );
  await tester.pumpAndSettle();
  return app;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  if (finder.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(finder.last);
    await tester.pumpAndSettle();
  }
  await tester.tap(finder.hitTestable().last);
  await tester.pumpAndSettle();
}

bool _resetEnabled(WidgetTester tester, String label) =>
    tester.widget<Pressable>(byLabel(label)).onPress != null;

void main() {
  testWidgets(
    'quick adjustments use setThemeAdjustment, keep built-in id/name without fork, and drive reset arrows for default, built-in, own, and market themes',
    (tester) async {
      final app = await _openSkin(
        tester,
        // High enough for the controls and every theme card at once.
        size: const Size(1280, 2600),
        setUp: (app) {
          app.core.unchosen = true;
          app.core.themes.add(
            SkinTheme(
              'my.own-one',
              '我的主题',
              jsonDecode(jsonEncode(app.core.find('keytao.blank').source))
                  as Map<String, dynamic>
                ..['meta']['id'] = 'my.own-one'
                ..['meta']['name'] = '我的主题',
              app.core.find('keytao.blank').looks,
              builtIn: false,
            ),
          );
          app.core.themes.add(
            SkinTheme(
              'market.sun',
              '暖阳',
              jsonDecode(jsonEncode(app.core.find('keytao.peach').source))
                  as Map<String, dynamic>
                ..['meta']['id'] = 'market.sun'
                ..['meta']['name'] = '暖阳',
              app.core.find('keytao.peach').looks,
              builtIn: false,
            ),
          );
        },
      );

      final initialThemeCount = app.core.themes.length;

      // 1. Default (unchosen) theme: reset arrows start off, turn on immediately, no fork.
      expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
      expect(_resetEnabled(tester, '背景色：恢复默认'), isFalse);
      expect(_resetEnabled(tester, '圆角：恢复默认'), isFalse);
      expect(_resetEnabled(tester, '字重：恢复默认'), isFalse);

      await _tap(tester, byLabel('草绿 #16A34A'));
      expect(app.core.calls, contains('adjust accentColor "#16A34A"'));
      expect(app.core.adjustments['default']?.accentColor, '#16A34A');
      expect(app.core.themes.length, initialThemeCount);
      expect(find.textContaining('（副本）'), findsNothing);
      expect(_resetEnabled(tester, '主题色：恢复默认'), isTrue);
      expect(_resetEnabled(tester, '背景色：恢复默认'), isFalse);

      await _tap(tester, byLabel('主题色：恢复默认'));
      expect(app.core.calls, contains('adjust accentColor null'));
      expect(app.core.adjustments['default'], isNull);
      expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);

      // 2. Chosen built-in theme, own theme, and market theme.
      if (find.textContaining('显示全部').evaluate().isNotEmpty) {
        await _tap(tester, find.textContaining('显示全部'));
      }
      for (final (id, name) in const [
        ('keytao.blank', '留白'),
        ('my.own-one', '我的主题'),
        ('market.sun', '暖阳'),
      ]) {
        if (app.core.current != id || app.core.unchosen) {
          if (app.core.current == id) {
            // Switch away first so tapping applies it explicitly.
            await _tap(tester, byLabel('应用主题 蜜桃'));
          }
          await _tap(tester, byLabel('应用主题 $name'));
        }
        expect(app.core.current, id);
        expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
        await _tap(tester, byLabel('草绿 #16A34A'));
        expect(app.core.adjustments[id]?.accentColor, '#16A34A');
        expect(app.core.current, id);
        expect(app.core.themes.length, initialThemeCount);
        expect(_resetEnabled(tester, '主题色：恢复默认'), isTrue);
        await _tap(tester, byLabel('主题色：恢复默认'));
        expect(app.core.adjustments[id], isNull);
        expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
      }
    },
  );

  testWidgets('A -> B -> A keeps A adjustment record and reset arrows', (
    tester,
  ) async {
    final app = await _openSkin(tester);
    await _tap(tester, byLabel('草绿 #16A34A'));
    await _tap(tester, byLabel('字重：常规'));
    await _tap(tester, find.text('粗').last);
    expect(app.core.adjustments['keytao.blank']?.accentColor, '#16A34A');
    expect(app.core.adjustments['keytao.blank']?.fontWeight, 'bold');

    // Switch to B (蜜桃): B has empty record.
    await _tap(tester, byLabel('应用主题 蜜桃'));
    expect(app.core.current, 'keytao.peach');
    expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
    expect(_resetEnabled(tester, '字重：恢复默认'), isFalse);

    // Switch back to A (留白): A's record and reset arrows return intact.
    await _tap(tester, byLabel('应用主题 留白'));
    expect(app.core.current, 'keytao.blank');
    expect(_resetEnabled(tester, '主题色：恢复默认'), isTrue);
    expect(_resetEnabled(tester, '字重：恢复默认'), isTrue);
  });

  testWidgets(
    'font change writes only fontFamily, keeps weight in record, shows nearest supported weight, and 默认 removes fontFamily',
    (tester) async {
      final app = await _openSkin(tester);
      await _tap(tester, byLabel('字重：常规'));
      await _tap(tester, find.text('半粗').last);
      expect(app.core.adjustments['keytao.blank']?.fontWeight, 'semibold');

      app.core.calls.clear();
      await _tap(tester, find.text('字体'));
      await _tap(tester, find.text('Kaiti SC'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(app.core.calls, ['adjust fontFamily "Kaiti SC"']);
      // Record keeps user's chosen semibold weight untouched.
      expect(app.core.adjustments['keytao.blank']?.fontFamily, 'Kaiti SC');
      expect(app.core.adjustments['keytao.blank']?.fontWeight, 'semibold');
      // UI shows nearest weight supported by Kaiti SC (bold), without adding semibold.
      final select = tester.widget<AppSelect<String>>(
        find.byWidgetPredicate(
          (w) => w is AppSelect<String> && w.label == '字重',
        ),
      );
      expect(select.options.keys, ['regular', 'bold']);
      expect(select.value, 'bold');

      // Choosing 默认 removes fontFamily only, and semibold returns in UI.
      app.core.calls.clear();
      await _tap(tester, find.text('字体'));
      await _tap(tester, find.text('默认').last);
      expect(app.core.calls, ['adjust fontFamily null']);
      expect(app.core.adjustments['keytao.blank']?.fontFamily, isNull);
      expect(app.core.adjustments['keytao.blank']?.fontWeight, 'semibold');
      final afterReset = tester.widget<AppSelect<String>>(
        find.byWidgetPredicate(
          (w) => w is AppSelect<String> && w.label == '字重',
        ),
      );
      expect(afterReset.value, 'semibold');
    },
  );

  testWidgets(
    'deleting an imported font removes fontFamily from record without editing theme files',
    (tester) async {
      final app = await _openSkin(
        tester,
        setUp: (app) {
          app.systemFonts = [
            const SystemFontFamilyDto(
              family: 'MyCustomFont',
              displayName: '自装字体',
              weights: ['regular', 'bold'],
              imported: true,
            ),
            const SystemFontFamilyDto(
              family: 'PingFang SC',
              displayName: '苹方-简',
              weights: ['regular'],
            ),
          ];
          app.core.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
            fontFamily: 'MyCustomFont',
            fontWeight: 'bold',
          );
        },
      );
      final beforeSource = jsonEncode(app.core.find('keytao.blank').source);
      app.core.calls.clear();

      await _tap(tester, find.text('字体'));
      await _tap(tester, find.bySemanticsLabel('删除自装字体'));
      await _tap(tester, find.text('删除'));
      await tester.pumpAndSettle();

      expect(app.core.calls, contains('adjust fontFamily null'));
      expect(app.core.calls.where((c) => c.startsWith('update ')), isEmpty);
      expect(app.core.adjustments['keytao.blank']?.fontFamily, isNull);
      expect(app.core.adjustments['keytao.blank']?.fontWeight, 'bold');
      expect(jsonEncode(app.core.find('keytao.blank').source), beforeSource);
    },
  );

  testWidgets(
    'quick repeated color clicks serialize without overtaking or jumping back, and last value wins',
    (tester) async {
      final app = await _openSkin(tester);
      final firstGate = Completer<void>();
      app.core.hold = firstGate;

      // First click starts saving and pauses at firstGate.
      await tester.tap(byLabel('草绿 #16A34A').hitTestable().last);
      await tester.pump();
      // Second and third clicks arrive while first write is still in flight.
      await tester.tap(byLabel('橙 #D87A32').hitTestable().last);
      await tester.pump();
      await tester.tap(byLabel('绿 #0F9F8F').hitTestable().last);
      await tester.pump();

      // UI shows last clicked colour (#0F9F8F), never jumps back.
      expect(
        tester.widget<Pressable>(byLabel('绿 #0F9F8F')).checked,
        isTrue,
      );

      // Release gate and settle all queued writes.
      app.core.hold = null;
      firstGate.complete();
      await tester.pumpAndSettle();

      expect(app.core.adjustments['keytao.blank']?.accentColor, '#0F9F8F');
      expect(
        tester.widget<Pressable>(byLabel('绿 #0F9F8F')).checked,
        isTrue,
      );
      expect(app.core.calls.last, 'adjust accentColor "#0F9F8F"');
      // Let FTooltip hide timer finish.
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'adjustment error leaves page and record intact and shows toast message',
    (tester) async {
      final app = await _openSkin(tester);
      app.core.failing = 'adjust';

      await _tap(tester, byLabel('草绿 #16A34A'));
      expect(app.core.adjustments['keytao.blank'], isNull);
      expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
      expect(
        tester.widget<Pressable>(byLabel('草绿 #16A34A')).checked,
        isFalse,
      );
      expect(app.takePendingToast(), '写入失败');
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'editor, duplicate, and share bake adjusted look and editor clears built-in record',
    (tester) async {
      final app = await _openSkin(tester);
      await _tap(tester, byLabel('草绿 #16A34A'));
      expect(app.core.adjustments['keytao.blank']?.accentColor, '#16A34A');

      // Export / share of adjusted 留白 carries #16A34A.
      final exported = await app.core.crateApiCoreExportTheme(
        id: 'keytao.blank',
      );
      expect(
        (jsonDecode(exported.json) as Map)['common']['accentColor'],
        '#16A34A',
      );
      await _tap(tester, byLabel('留白 主题操作'));
      await _tap(tester, find.text('导出'));
      expect(app.shared, hasLength(1));

      // Duplicate of adjusted 留白 bakes #16A34A into the copy with no record.
      await _tap(tester, byLabel('留白 主题操作'));
      await _tap(tester, find.text('复制'));
      final copy = app.core.themes.last;
      expect(copy.builtIn, isFalse);
      expect(copy.source['common']['accentColor'], '#16A34A');
      expect(app.core.adjustments[copy.id], isNull);

      // 编辑主题 on adjusted 留白 opens with adjusted look; saving forks and clears 留白's record.
      await _tap(tester, find.widgetWithText(AppButton, '编辑主题'));
      await _tap(tester, byLabel('保存'));
      // Editor only writes when dirty; verify opening showed adjusted look and a real edit clears record.
      await tester.pumpAndSettle();
      // Close editor and verify via updateThemeEditor directly.
      await app.updateThemeEditor(
        target: 'light',
        path: 'pc.panel.borderWidth',
        value: 2,
      );
      await tester.pumpAndSettle();
      expect(app.core.adjustments['keytao.blank'], isNull);
      expect(app.core.current, isNot('keytao.blank'));
      expect(app.core.theme.source['common']['accentColor'], '#16A34A');
    },
  );

  testWidgets(
    'sync exports theme_id only when chosen, theme_adjustments always, never legacy keys, and receives via applySyncedTheme',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-adj-sync-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');

      final api = _AdjustmentSyncApi(themePath: themeFile.path);
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '4.0.0',
          userRoot: '/local/rime',
        ),
      );
      addTearDown(c.dispose);
      c.activeThemeId = 'keytao.blank';
      c.uiSettings = api.ui;

      // Unchosen theme: omits theme_id, includes theme_adjustments: {}, never old 6 keys.
      expect(await c.saveUi(colorScheme: UiColorSchemeDto.dark), isTrue);
      final unchosenUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(unchosenUi.containsKey('theme_id'), isFalse);
      expect(unchosenUi['theme_adjustments'], <String, dynamic>{});
      for (final old in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        expect(unchosenUi.containsKey(old), isFalse, reason: 'must omit $old');
      }

      // Chosen theme with adjustments: sends theme_id + theme_adjustments, never old 6 keys.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: dark\n',
      );
      api.unchosen = false;
      api.activeTheme = 'keytao.blank';
      api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
        accentColor: '#D87A32',
        cornerRadius: 20,
      );
      c.activeThemeId = 'keytao.blank';
      expect(await c.saveUi(colorScheme: UiColorSchemeDto.light), isTrue);
      final chosenUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(chosenUi['theme_id'], 'keytao.blank');
      expect(chosenUi['theme_adjustments'], {
        'accentColor': '#D87A32',
        'cornerRadius': 20.0,
      });
      for (final old in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        expect(chosenUi.containsKey(old), isFalse, reason: 'must omit $old');
      }

      // Receiving applies via applySyncedTheme first, then color_scheme, ignoring old keys.
      api.calls.clear();
      c.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': {'accentColor': '#16A34A'},
            'accent_color': '#FF0000',
            'corner_radius': 28,
            'background_color': '#000000',
            'orientation': 'vertical',
            'font_size': 30,
          },
        },
      };
      expect(await c.applyCloudProfile(), isTrue);
      final syncIdx = api.calls.indexWhere(
        (call) => call.contains('ApplySyncedTheme'),
      );
      final uiIdx = api.calls.indexWhere(
        (call) => call.contains('SetImeUiSettings'),
      );
      expect(syncIdx, greaterThanOrEqualTo(0));
      expect(uiIdx, greaterThan(syncIdx));
      expect(api.activeTheme, 'keytao.peach');
      expect(api.adjustments['keytao.peach']?.accentColor, '#16A34A');
      expect(api.adjustments['keytao.peach']?.cornerRadius, isNull);
    },
  );

  testWidgets(
    'comparison treats missing theme_adjustments vs {} and unknown theme_id as no difference',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-adj-diff-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync(
          'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: auto\n',
        );

      final api = _AdjustmentSyncApi(themePath: themeFile.path)
        ..unchosen = false
        ..activeTheme = 'keytao.blank'
        ..followSync = true;
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      Future<AppController> startWithCloud(Map<String, dynamic> cloudUi) async {
        api.cloudProfile = {
          ...api.profile,
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': cloudUi,
          },
        };
        api.cloudUpdateAt = '2026-12-29T04:00:00Z';
        final c = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.macOs,
            appVersion: '4.0.0',
            userRoot: '/local/rime',
          ),
        );
        addTearDown(c.dispose);
        c.activeThemeId = api.activeTheme;
        c.uiSettings = api.ui;
        c.themeAdjustments = api.activeAdjustment;
        c.desktopEnglishSwitchKey = 'shift';
        c.desktopSwitcherHotkey = 'F4';
        await c.readStateForTest();
        await c.loadSchemeSyncState();
        await c.reloadAccountSession();
        return c;
      }

      // 1. Cloud missing theme_adjustments vs local {}.
      final c1 = await startWithCloud({
        'theme_id': 'keytao.blank',
        'color_scheme': 'auto',
        'embedded_composition': false,
        'hide_candidate_panel': false,
      });
      expect(c1.pendingCloudProfile, isNull);

      // 2. Cloud has {} vs local missing theme_adjustments (in exported profile).
      api.omitExportAdjustments = true;
      final c2 = await startWithCloud({
        'theme_id': 'keytao.blank',
        'color_scheme': 'auto',
        'theme_adjustments': <String, dynamic>{},
        'embedded_composition': false,
        'hide_candidate_panel': false,
      });
      expect(c2.pendingCloudProfile, isNull);
      api.omitExportAdjustments = false;

      // 3. Cloud has unknown theme_id with adjustments -> no difference, no prompt, no upload.
      final uploadsBefore = api.uploads;
      final c3 = await startWithCloud({
        'theme_id': 'my.other-device-only',
        'color_scheme': 'auto',
        'theme_adjustments': {'accentColor': '#D87A32'},
        'embedded_composition': false,
        'hide_candidate_panel': false,
      });
      expect(c3.pendingCloudProfile, isNull);
      await tester.pump(const Duration(seconds: 2));
      expect(api.uploads, uploadsBefore);
    },
  );

  testWidgets(
    'mixed-version 3-device sync (new, new, old v3.0.4/v4.0.0-alpha.2) comes to rest in <= 2 transfers without losing looks',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-mixed-sync-');
      addTearDown(() => dir.deleteSync(recursive: true));

      Future<void> runScenario({
        required String label,
        required bool sharedTheme,
        required Future<void> Function(
          _SharedCloud cloud,
          _NewDevice new1,
          _NewDevice new2,
          _OldDevice old,
        )
        body,
      }) async {
        final cloud = _SharedCloud();
        final new1 = _NewDevice(
          name: 'new1',
          dir: dir,
          cloud: cloud,
          initialTheme: sharedTheme ? 'keytao.liquid-glass' : 'keytao.blank',
        );
        final new2 = _NewDevice(
          name: 'new2',
          dir: dir,
          cloud: cloud,
          initialTheme: sharedTheme ? 'keytao.liquid-glass' : 'keytao.blank',
        );
        final old = _OldDevice(
          cloud: cloud,
          themeId: sharedTheme ? 'keytao.liquid-glass' : 'keytao.standard',
        );
        await body(cloud, new1, new2, old);

        // Verify quiescence: 3 additional full start rounds cause 0 uploads & 0 prompts.
        final uploadsAtRest = cloud.uploads;
        for (var round = 0; round < 3; round++) {
          expect(
            await new1.start(tester),
            isFalse,
            reason: '$label: new1 must stay at rest (round $round)',
          );
          expect(
            await new2.start(tester),
            isFalse,
            reason: '$label: new2 must stay at rest (round $round)',
          );
          expect(
            old.start(),
            isFalse,
            reason: '$label: old must stay at rest (round $round)',
          );
        }
        expect(
          cloud.uploads,
          uploadsAtRest,
          reason: '$label: no endless sending after rest',
        );
      }

      // Order 1: New1 adjusts accent -> New2 starts -> Old starts twice -> rest.
      await runScenario(
        label: 'new1->new2->old',
        sharedTheme: false,
        body: (cloud, new1, new2, old) async {
          await new1.setAdjustment(tester, 'accentColor', '#D87A32');
          expect(cloud.uploads, 1);

          expect(await new2.start(tester), isTrue); // prompts & accepts
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          expect(cloud.uploads, 1);

          // Old startup #1: accepts (keeps old theme & look).
          expect(old.start(), isTrue);
          expect(old.themeId, 'keytao.standard');
          expect(old.fontSize, 17.0);
          expect(cloud.uploads, 1);

          // Old startup #2: old v3.0.4/v4.0.0-alpha.2 uploads because legacy keys are absent.
          old.start();
          expect(cloud.uploads, lessThanOrEqualTo(2));

          // New1 and New2 keep #D87A32 and do NOT upload again.
          expect(await new1.start(tester), isFalse);
          expect(await new2.start(tester), isFalse);
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          expect(cloud.uploads, lessThanOrEqualTo(2));
        },
      );

      // Order 2: New1 adjusts -> Old starts twice BEFORE New2 -> all come to rest in <= 2.
      await runScenario(
        label: 'new1->old->new2',
        sharedTheme: false,
        body: (cloud, new1, new2, old) async {
          await new1.setAdjustment(tester, 'accentColor', '#16A34A');
          old.start();
          old.start();
          expect(cloud.uploads, lessThanOrEqualTo(2));

          expect(await new2.start(tester), isFalse);
          expect(await new1.start(tester), isFalse);
          expect(new1.api.activeAdjustment.accentColor, '#16A34A');
          expect(old.themeId, 'keytao.standard');
          expect(cloud.uploads, lessThanOrEqualTo(2));
        },
      );

      // Order 3: Old changes color_scheme -> New1 & New2 adopt dark, keep theme & adjustments.
      await runScenario(
        label: 'old->new1->new2',
        sharedTheme: false,
        body: (cloud, new1, new2, old) async {
          new1.api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
            accentColor: '#D87A32',
          );
          new2.api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
            accentColor: '#0F9F8F',
          );
          old.changeColorScheme('dark');
          expect(cloud.uploads, 1);

          expect(await new1.start(tester), isTrue);
          expect(new1.api.colorScheme, UiColorSchemeDto.dark);
          expect(new1.api.activeTheme, 'keytao.blank');
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');

          expect(await new2.start(tester), isTrue);
          expect(new2.api.colorScheme, UiColorSchemeDto.dark);
          expect(new2.api.activeTheme, 'keytao.blank');
          expect(new2.api.activeAdjustment.accentColor, '#0F9F8F');
          expect(cloud.uploads, 1);
        },
      );

      // Order 4: Shared theme (keytao.liquid-glass) + New1 adjustment -> all 3 come to rest.
      await runScenario(
        label: 'shared-theme-new1->new2->old',
        sharedTheme: true,
        body: (cloud, new1, new2, old) async {
          await new1.setAdjustment(tester, 'accentColor', '#D87A32');
          expect(await new2.start(tester), isTrue);
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          old.start();
          old.start();
          expect(cloud.uploads, lessThanOrEqualTo(2));
          expect(await new1.start(tester), isFalse);
          expect(await new2.start(tester), isFalse);
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          expect(old.themeId, 'keytao.liquid-glass');
        },
      );

      // Order 5: New1 chooses custom theme unknown to New2 & Old -> all 3 come to rest.
      await runScenario(
        label: 'unknown-custom-theme',
        sharedTheme: false,
        body: (cloud, new1, new2, old) async {
          new1.api.knownThemes.add('my.only-new1');
          new1.setLocalTheme('my.only-new1');
          await new1.setAdjustment(tester, 'accentColor', '#D87A32');
          expect(cloud.uploads, 1);

          // New2 does not have my.only-new1 -> no prompt, no upload, keeps keytao.blank.
          expect(await new2.start(tester), isFalse);
          expect(new2.api.activeTheme, 'keytao.blank');

          old.start();
          old.start();
          expect(cloud.uploads, lessThanOrEqualTo(2));
          expect(await new1.start(tester), isFalse);
          expect(await new2.start(tester), isFalse);
          expect(new1.api.activeTheme, 'my.only-new1');
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
        },
      );

      // Order 6: New1 resets all adjustments ({}) -> New2 clears its record -> rest.
      await runScenario(
        label: 'reset-clears-record',
        sharedTheme: false,
        body: (cloud, new1, new2, old) async {
          new1.api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
            accentColor: '#D87A32',
          );
          new2.api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
            accentColor: '#D87A32',
          );
          await new1.setAdjustment(tester, 'accentColor', null);
          expect(cloud.uploads, 1);

          expect(await new2.start(tester), isTrue);
          expect(new2.api.activeAdjustment.accentColor, isNull);

          old.start();
          old.start();
          expect(cloud.uploads, lessThanOrEqualTo(2));
        },
      );
    },
  );

  testWidgets(
    'Finding 2 (A/B/C) & Finding 3 (1/2): dirty changes are never dropped and old-writer profiles never disturb new devices across 2 and 3 devices and 4 rounds',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-repair1-');
      addTearDown(() => dir.deleteSync(recursive: true));

      Future<void> changeBeforeDebounce(
        _NewDevice dev, {
        String? switchTheme,
        String? adjKey,
        Object? adjValue,
      }) async {
        final c = await dev._boot();
        try {
          if (switchTheme != null) {
            await c.themeLibraryAction(
              () async {
                dev.setLocalTheme(switchTheme);
              },
              refresh: true,
              appliedThemeId: switchTheme,
            );
          }
          if (adjKey != null) {
            expect(await c.setThemeAdjustment(adjKey, adjValue), isTrue);
          }
          // Persisted dirty flag MUST be true immediately, BEFORE the 800 ms debounce fires.
          expect(
            dev.api.profileDirty,
            isTrue,
            reason: 'persisted dirty flag must be set before 800 ms wait',
          );
          // Exit before the 800 ms timer fires (simulate offline/quick quit).
        } finally {
          c.dispose();
          RustLib.dispose();
        }
      }

      // ---- Finding 2, Scenarios A, B, C (2 devices and 3 devices, 4 rounds each) ----
      for (final deviceCount in const [2, 3]) {
        for (final scenario in const ['A-unchosen', 'B-old-writer', 'C-unknown-theme']) {
          final cloud = _SharedCloud();
          final new1 = _NewDevice(
            name: 'f2-$scenario-$deviceCount-new1',
            dir: dir,
            cloud: cloud,
            initialTheme: scenario == 'B-old-writer' ? 'keytao.macos' : 'keytao.blank',
          );
          final new2 = _NewDevice(
            name: 'f2-$scenario-$deviceCount-new2',
            dir: dir,
            cloud: cloud,
            initialTheme: 'keytao.macos',
          );
          final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');

          if (scenario == 'A-unchosen') {
            final t1 = cloud.put({
              'version': 1,
              'active_scheme': 'keytao',
              'packages': <dynamic>[],
              'settings': {
                'selected_scheme': 'keytao',
                'desktop_english_switch_key': 'shift',
                'desktop_switcher_hotkey': 'F4',
                'ime_ui': {
                  'color_scheme': 'auto',
                  'theme_adjustments': <String, dynamic>{},
                  'embedded_composition': false,
                  'hide_candidate_panel': false,
                },
              },
            });
            new1.api.lastSyncAt = t1;
          } else if (scenario == 'B-old-writer') {
            final t1 = cloud.put(old._exportLocal());
            new1.api.lastSyncAt = t1;
          } else {
            final t1 = cloud.put({
              'version': 1,
              'active_scheme': 'keytao',
              'packages': <dynamic>[],
              'settings': {
                'selected_scheme': 'keytao',
                'desktop_english_switch_key': 'shift',
                'desktop_switcher_hotkey': 'F4',
                'ime_ui': {
                  'theme_id': 'my.other-device',
                  'color_scheme': 'auto',
                  'theme_adjustments': <String, dynamic>{},
                  'embedded_composition': false,
                  'hide_candidate_panel': false,
                },
              },
            });
            new1.api.lastSyncAt = t1;
          }

          // Local user changes theme/record and exits BEFORE the 800 ms wait.
          await changeBeforeDebounce(
            new1,
            switchTheme: scenario == 'B-old-writer' ? null : 'keytao.peach',
            adjKey: 'accentColor',
            adjValue: '#D87A32',
          );
          expect(new1.api.uploads, 0);

          // Round 1: New1 restarts -> MUST upload its dirty look once!
          expect(
            await new1.start(tester),
            isFalse,
            reason: '$scenario ($deviceCount dev): dirty local change uploads without nagging',
          );
          expect(new1.api.uploads, 1, reason: '$scenario ($deviceCount dev): New1 uploads once');
          expect(new1.api.profileDirty, isFalse);
          final expectedTheme =
              scenario == 'B-old-writer' ? 'keytao.macos' : 'keytao.peach';
          expect(
            (cloud.profile!['settings']['ime_ui'] as Map)['theme_id'],
            expectedTheme,
          );
          expect(
            ((cloud.profile!['settings']['ime_ui'] as Map)['theme_adjustments']
                as Map)['accentColor'],
            '#D87A32',
          );

          // Peer starts.
          if (scenario == 'B-old-writer' && deviceCount == 2) {
            old.start();
          } else {
            await new2.start(tester);
            expect(new2.api.activeTheme, expectedTheme);
            expect(new2.api.activeAdjustment.accentColor, '#D87A32');
            if (deviceCount == 3) old.start();
          }

          // 4 rounds of starting: every new device keeps its look; new devices do 0 extra uploads.
          for (var round = 0; round < 4; round++) {
            expect(await new1.start(tester), isFalse);
            if (!(scenario == 'B-old-writer' && deviceCount == 2)) {
              expect(await new2.start(tester), isFalse);
            }
            if (scenario == 'B-old-writer' || deviceCount == 3) {
              old.start();
            }
          }
          expect(new1.api.activeTheme, expectedTheme);
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
          expect(new1.api.uploads, 1, reason: '$scenario ($deviceCount dev): New1 <= 1 upload');
          expect(new2.api.uploads, 0, reason: '$scenario ($deviceCount dev): New2 0 uploads');
          if (!(scenario == 'B-old-writer' && deviceCount == 2)) {
            expect(new2.api.activeTheme, expectedTheme);
            expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          }
        }
      }

      // ---- Finding 3, Scenarios 1 & 2 (2 devices and 3 devices, 4 rounds each) ----
      for (final deviceCount in const [2, 3]) {
        // Scenario 3-1: New1 on keytao.blank + #D87A32, Old on shared keytao.macos (+ New2).
        {
          final cloud = _SharedCloud();
          final new1 = _NewDevice(
            name: 'f3-1-$deviceCount-new1',
            dir: dir,
            cloud: cloud,
            initialTheme: 'keytao.blank',
          );
          final new2 = _NewDevice(
            name: 'f3-1-$deviceCount-new2',
            dir: dir,
            cloud: cloud,
            initialTheme: 'keytao.blank',
          );
          final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');

          await new1.setAdjustment(tester, 'accentColor', '#D87A32');
          expect(new1.api.uploads, 1);
          if (deviceCount == 3) {
            expect(await new2.start(tester), isTrue);
            expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          }

          var oldUploads = 0;
          for (var round = 0; round < 4; round++) {
            final beforeOld = cloud.uploads;
            old.start();
            oldUploads += cloud.uploads - beforeOld;
            expect(
              await new1.start(tester),
              isFalse,
              reason: 'F3-1 ($deviceCount dev) round $round: New1 must ignore Old upload',
            );
            if (deviceCount == 3) {
              expect(
                await new2.start(tester),
                isFalse,
                reason: 'F3-1 ($deviceCount dev) round $round: New2 must ignore Old upload',
              );
            }
          }
          expect(new1.api.activeTheme, 'keytao.blank');
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
          expect(new1.api.uploads, 1);
          expect(new2.api.uploads, 0);
          expect(oldUploads, 1, reason: 'Old uploads exactly once after accepting T1');
          if (deviceCount == 3) {
            expect(new2.api.activeTheme, 'keytao.blank');
            expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          }

          // Next own change on New1 returns the look to cloud (1 upload for 1 change).
          await new1.setAdjustment(tester, 'cornerRadius', 20.0);
          expect(new1.api.uploads, 2);
          expect((cloud.profile!['settings']['ime_ui'] as Map)['theme_id'], 'keytao.blank');
          expect(
            ((cloud.profile!['settings']['ime_ui'] as Map)['theme_adjustments']
                as Map)['cornerRadius'],
            20.0,
          );
        }

        // Scenario 3-2: Shared keytao.macos; Old starts twice before New2 starts.
        {
          final cloud = _SharedCloud();
          final new1 = _NewDevice(
            name: 'f3-2-$deviceCount-new1',
            dir: dir,
            cloud: cloud,
            initialTheme: 'keytao.macos',
          );
          final new2 = _NewDevice(
            name: 'f3-2-$deviceCount-new2',
            dir: dir,
            cloud: cloud,
            initialTheme: 'keytao.macos',
          );
          final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');

          await new1.setAdjustment(tester, 'accentColor', '#D87A32');
          expect(new1.api.uploads, 1);

          // Old starts twice BEFORE New2 starts: start #1 accepts T1, start #2 uploads T2
          // (without theme_adjustments).
          var oldUploads = 0;
          final beforeOldInitial = cloud.uploads;
          old.start();
          old.start();
          oldUploads += cloud.uploads - beforeOldInitial;
          expect(oldUploads, 1);

          for (var round = 0; round < 4; round++) {
            final beforeOld = cloud.uploads;
            old.start();
            oldUploads += cloud.uploads - beforeOld;
            expect(await new1.start(tester), isFalse);
            if (deviceCount == 3) {
              expect(await new2.start(tester), isFalse);
            }
          }
          expect(new1.api.activeTheme, 'keytao.macos');
          expect(new1.api.activeAdjustment.accentColor, '#D87A32');
          expect(new1.api.uploads, 1);
          expect(new2.api.uploads, 0);
          expect(oldUploads, 1);

          // Next change on New1 restores look to cloud and New2 receives it cleanly.
          await new1.setAdjustment(tester, 'cornerRadius', 12.0);
          expect(new1.api.uploads, 2);
          if (deviceCount == 3) {
            expect(await new2.start(tester), isTrue);
            expect(new2.api.activeTheme, 'keytao.macos');
            expect(new2.api.activeAdjustment.accentColor, '#D87A32');
            expect(new2.api.activeAdjustment.cornerRadius, 12.0);
            expect(new2.api.uploads, 0);
          }
        }
      }

      // Fresh-install exception: unchosen New device takes known theme_id from Old profile,
      // while a chosen New device ignores Old's theme_id even when accepting color_scheme.
      {
        final cloud = _SharedCloud();
        final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');
        old.changeColorScheme('dark');

        final fresh = _NewDevice(
          name: 'fresh-install',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        fresh.api.unchosen = true;
        fresh.themeFile.writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
        expect(await fresh.start(tester), isTrue);
        expect(fresh.api.unchosen, isFalse);
        expect(fresh.api.activeTheme, 'keytao.macos');
        expect(fresh.api.colorScheme, UiColorSchemeDto.dark);
        for (var r = 0; r < 4; r++) {
          expect(await fresh.start(tester), isFalse);
        }
        expect(fresh.api.uploads, 0);

        // Chosen device keeps its own theme & record when accepting Old's color_scheme change.
        final chosen = _NewDevice(
          name: 'chosen-vs-old',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        chosen.api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
          accentColor: '#D87A32',
        );
        expect(await chosen.start(tester), isTrue);
        expect(chosen.api.colorScheme, UiColorSchemeDto.dark);
        expect(chosen.api.activeTheme, 'keytao.blank');
        expect(chosen.api.activeAdjustment.accentColor, '#D87A32');
        expect(chosen.api.uploads, 0);
      }
    },
  );

  testWidgets(
    'Repair 2 Item 2: change during fetch/export/upload/meta-write is never lost across old-writer, unchosen, unknown-theme and equal cloud profiles',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-gates-');
      addTearDown(() => dir.deleteSync(recursive: true));

      Map<String, dynamic> buildCloudProfile(String kind) => switch (kind) {
        'old-writer' => {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.macos',
              'color_scheme': 'auto',
              'embedded_composition': false,
              'hide_candidate_panel': false,
            },
          },
        },
        'unchosen' => {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'color_scheme': 'auto',
              'theme_adjustments': <String, dynamic>{},
              'embedded_composition': false,
              'hide_candidate_panel': false,
            },
          },
        },
        'unknown-theme' => {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'my.other-device',
              'color_scheme': 'auto',
              'theme_adjustments': <String, dynamic>{},
              'embedded_composition': false,
              'hide_candidate_panel': false,
            },
          },
        },
        'equal' => {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'color_scheme': 'auto',
              'theme_adjustments': <String, dynamic>{},
              'embedded_composition': false,
              'hide_candidate_panel': false,
            },
          },
        },
        _ => throw ArgumentError(kind),
      };

      for (final kind in const ['old-writer', 'unchosen', 'unknown-theme', 'equal']) {
        for (final gate in const ['fetch', 'export', 'upload', 'meta']) {
          for (final closeBeforeDebounce in const [false, true]) {
            final label = '$kind / $gate / closeEarly=$closeBeforeDebounce';
            final cloud = _SharedCloud();
            final t1 = cloud.put(buildCloudProfile(kind));
            final themeFile = File(
              '${dir.path}/$kind-$gate-$closeBeforeDebounce-theme.yaml',
            )..writeAsStringSync(
                'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: auto\n',
              );
            final api = _AdjustmentSyncApi(themePath: themeFile.path)
              ..unchosen = false
              ..activeTheme = 'keytao.blank'
              ..followSync = true
              ..lastSyncAt = t1
              ..cloud = cloud;

            final started = Completer<void>();
            final release = Completer<void>();
            switch (gate) {
              case 'fetch':
                api.fetchStarted = started;
                api.fetchRelease = release;
              case 'export':
                api.exportStarted = started;
                api.exportRelease = release;
              case 'upload':
                api.uploadStarted = started;
                api.uploadRelease = release;
              case 'meta':
                api.metaStarted = started;
                api.metaRelease = release;
            }

            RustLib.initMock(api: api);
            final c = AppController(
              info: const BridgeInfo(
                platform: BridgePlatform.macOs,
                appVersion: '4.0.0',
                userRoot: '/local/rime',
              ),
            );
            try {
              c.activeThemeId = api.activeTheme;
              c.uiSettings = api.ui;
              c.themeAdjustments = api.activeAdjustment;
              c.desktopEnglishSwitchKey = 'shift';
              c.desktopSwitcherHotkey = 'F4';
              await c.readStateForTest();
              await c.loadSchemeSyncState();

              if (gate == 'upload') {
                // First finish login check at rest, make change #1 (#D87A32) so upload #1 starts,
                // then make change #2 (#16A34A) while upload #1 is in flight.
                await c.reloadAccountSession();
                expect(c.pendingCloudProfile, isNull, reason: label);
                expect(api.uploads, 0, reason: label);

                expect(await c.setThemeAdjustment('accentColor', '#D87A32'), isTrue);
                await tester.pump(const Duration(milliseconds: 850));
                await started.future;
                expect(api.uploads, 1, reason: '$label: first upload in flight');

                // User makes change #2 while upload #1 is paused in flight.
                expect(await c.setThemeAdjustment('accentColor', '#16A34A'), isTrue);
                release.complete();
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 100));

                if (closeBeforeDebounce) {
                  expect(
                    api.profileDirty,
                    isTrue,
                    reason: '$label: closing before 800 ms must leave profile_dirty: true on disk',
                  );
                } else {
                  await tester.pump(const Duration(seconds: 2));
                  await tester.pump();
                  expect(
                    api.uploads,
                    2,
                    reason: '$label: one follow-up upload must carry the in-flight change',
                  );
                  expect(api.profileDirty, isFalse, reason: label);
                  final cloudAdj =
                      ((cloud.profile!['settings'] as Map)['ime_ui']
                          as Map)['theme_adjustments'] as Map;
                  expect(cloudAdj['accentColor'], '#16A34A', reason: label);
                }
              } else {
                // Start login check; it will pause at fetch / export / meta gate.
                final loginFuture = c.reloadAccountSession();
                await started.future;

                // User changes accentColor while the cloud check step is in flight.
                final editFuture = c.setThemeAdjustment('accentColor', '#D87A32');
                if (gate == 'meta') {
                  await tester.pump();
                  release.complete();
                  expect(await editFuture, isTrue);
                } else {
                  expect(await editFuture, isTrue);
                  release.complete();
                }
                await loginFuture;
                expect(c.pendingCloudProfile, isNull, reason: label);

                if (closeBeforeDebounce) {
                  await tester.pump(const Duration(milliseconds: 100));
                  expect(
                    api.profileDirty,
                    isTrue,
                    reason: '$label: closing before 800 ms must leave profile_dirty: true on disk',
                  );
                  expect(api.uploads, 0, reason: label);
                } else {
                  await tester.pump(const Duration(seconds: 2));
                  await tester.pump();
                  expect(
                    api.uploads,
                    1,
                    reason: '$label: must end with exactly one upload holding the change',
                  );
                  expect(api.profileDirty, isFalse, reason: label);
                  final cloudAdj =
                      ((cloud.profile!['settings'] as Map)['ime_ui']
                          as Map)['theme_adjustments'] as Map;
                  expect(cloudAdj['accentColor'], '#D87A32', reason: label);
                }
              }
            } finally {
              c.dispose();
              RustLib.dispose();
            }
          }
        }
      }
    },
  );

  testWidgets(
    'Repair 2 Item 3: PROBE_3C and fresh-install rule across 2 and 3 devices over 4 rounds with real 3.0.4/4.0.0-alpha.2 logic',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-probe3c-');
      addTearDown(() => dir.deleteSync(recursive: true));

      // PROBE_3C: unchosen New1 with default adjustment (#D87A32) vs Old (keytao.macos) [+ New2],
      // 4 rounds, 2 and 3 devices -> 0 look prompts, <= 1 upload per own change, #D87A32 stays.
      for (final deviceCount in const [2, 3]) {
        final cloud = _SharedCloud();
        final new1 = _NewDevice(
          name: 'p3c-$deviceCount-new1',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        new1.api.unchosen = true;
        new1.themeFile.writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');

        final new2 = _NewDevice(
          name: 'p3c-$deviceCount-new2',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        new2.api.unchosen = true;
        new2.themeFile.writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');

        final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');

        // New1 sets default accentColor #D87A32 and uploads T1.
        await new1.setAdjustment(tester, 'accentColor', '#D87A32');
        expect(new1.api.uploads, 1);
        expect(new1.api.unchosen, isTrue);

        if (deviceCount == 3) {
          expect(await new2.start(tester), isTrue);
          expect(new2.api.unchosen, isTrue);
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          expect(new2.api.uploads, 0);
        }

        // Old starts twice: accepts T1, then uploads T2 (keytao.macos, no theme_adjustments).
        var oldUploads = 0;
        for (var round = 0; round < 4; round++) {
          final beforeOld = cloud.uploads;
          old.start();
          oldUploads += cloud.uploads - beforeOld;
          expect(
            await new1.start(tester),
            isFalse,
            reason: 'PROBE_3C ($deviceCount dev) round $round: New1 must not prompt',
          );
          if (deviceCount == 3) {
            expect(
              await new2.start(tester),
              isFalse,
              reason: 'PROBE_3C ($deviceCount dev) round $round: New2 must not prompt',
            );
          }
        }
        expect(new1.api.unchosen, isTrue);
        expect(new1.api.activeAdjustment.accentColor, '#D87A32');
        expect(new1.api.uploads, 1);
        if (deviceCount == 3) {
          expect(new2.api.unchosen, isTrue);
          expect(new2.api.activeAdjustment.accentColor, '#D87A32');
          expect(new2.api.uploads, 0);
        }
        expect(oldUploads, 1);
      }

      // Check all 3 legs of the fresh-install condition in both _cloudProfileDiffers and _applyCloudSettings:
      // (1) Already synced once (lastSchemeSyncAt non-empty) + unchosen + empty default -> ignores Old theme_id.
      {
        final cloud = _SharedCloud();
        final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');
        old.changeColorScheme('auto');
        final syncedUnchosen = _NewDevice(
          name: 'synced-unchosen-empty',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        syncedUnchosen.api.unchosen = true;
        syncedUnchosen.api.lastSyncAt = '2026-12-28T00:00:00Z';
        syncedUnchosen.themeFile.writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
        expect(await syncedUnchosen.start(tester), isFalse);
        expect(syncedUnchosen.api.unchosen, isTrue);
        expect(syncedUnchosen.api.uploads, 0);
      }

      // (2) Never synced (lastSchemeSyncAt empty) + unchosen + non-empty default (#D87A32),
      //     AND Old also changed color_scheme to dark -> prompts only for dark, accepting applies dark
      //     WITHOUT adopting keytao.macos or losing #D87A32 (proves _applyCloudSettings uses same getter).
      {
        final cloud = _SharedCloud();
        final old = _OldDevice(cloud: cloud, themeId: 'keytao.macos');
        old.changeColorScheme('dark');
        final adjustedUnchosen = _NewDevice(
          name: 'never-synced-unchosen-adjusted',
          dir: dir,
          cloud: cloud,
          initialTheme: 'keytao.blank',
        );
        adjustedUnchosen.api.unchosen = true;
        adjustedUnchosen.api.adjustments['default'] = const ThemeAdjustmentsDto(
          accentColor: '#D87A32',
        );
        adjustedUnchosen.themeFile.writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
        expect(await adjustedUnchosen.start(tester), isTrue);
        expect(adjustedUnchosen.api.colorScheme, UiColorSchemeDto.dark);
        expect(adjustedUnchosen.api.unchosen, isTrue);
        expect(adjustedUnchosen.api.activeAdjustment.accentColor, '#D87A32');
        expect(adjustedUnchosen.api.uploads, 0);
      }
    },
  );

  testWidgets(
    'Finding 4 & D6: applyCloudProfile and themeLibraryAction wait for draining adjustments and never leak queued entries across themes',
    (tester) async {
      // 1. Finding 4: applyCloudProfile awaits _drainingThemeAdjustments, rejects new queues meanwhile,
      //    and queued entries remember their target theme.
      final core = _CloudRaceSkinCore()..current = 'keytao.blank';
      final hold = Completer<void>();
      core.hold = hold;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final app = SkinController(BridgePlatform.macOs, core)
        ..followAccountSync = true;
      addTearDown(app.dispose);
      app.pendingCloudProfile = {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      };

      final firstWrite = app.setThemeAdjustment('accentColor', '#D87A32');
      final secondWrite = app.setThemeAdjustment('cornerRadius', 20.0);
      await tester.pump();
      expect(core.calls, ['adjust accentColor "#D87A32"']);

      final cloudApply = app.applyCloudProfile();
      await tester.pump();
      // Nothing new can be queued while cloud profile is applying.
      expect(await app.setThemeAdjustment('fontWeight', 'bold'), isFalse);
      // syncTheme must NOT have started while firstWrite is still draining!
      expect(core.calls.any((c) => c.startsWith('syncTheme')), isFalse);

      // Release hold: blank's queued adjustments finish on blank, THEN syncTheme switches to peach.
      core.hold = null;
      hold.complete();
      expect(await firstWrite, isTrue);
      expect(await secondWrite, isTrue);
      expect(await cloudApply, isTrue);

      final syncIdx = core.calls.indexWhere((c) => c.startsWith('syncTheme'));
      final radiusIdx = core.calls.indexWhere(
        (c) => c.startsWith('adjust cornerRadius'),
      );
      expect(radiusIdx, greaterThanOrEqualTo(0));
      expect(syncIdx, greaterThan(radiusIdx));
      expect(core.current, 'keytao.peach');
      expect(core.adjustments['keytao.peach'], isNull);
      expect(core.adjustments['keytao.blank']?.accentColor, '#D87A32');
      expect(core.adjustments['keytao.blank']?.cornerRadius, 20.0);

      // 2. Per-entry themeId guard: if activeThemeId changes before queued entry pops, entry is dropped.
      final hold2 = Completer<void>();
      core.hold = hold2;
      final a = app.setThemeAdjustment('accentColor', '#16A34A');
      final b = app.setThemeAdjustment('cornerRadius', 8.0);
      await tester.pump();
      app.activeThemeId = 'keytao.blank'; // active theme changed mid-drain
      core.hold = null;
      hold2.complete();
      expect(await a, isTrue);
      expect(await b, isFalse, reason: 'stale queued entry for peach must be dropped');
      expect(core.adjustments['keytao.peach']?.cornerRadius, isNull);

      // 3. D6: themeLibraryAction must await _drainingThemeAdjustments before running action.
      core.calls.clear();
      core.adjustments.clear();
      app.activeThemeId = 'keytao.blank';
      core.current = 'keytao.blank';
      final hold3 = Completer<void>();
      core.hold = hold3;
      final adj3 = app.setThemeAdjustment('accentColor', '#0F9F8F');
      await tester.pump();
      expect(core.calls, ['adjust accentColor "#0F9F8F"']);

      var actionStarted = false;
      final switchAction = app.themeLibraryAction(
        () async {
          actionStarted = true;
          core.current = 'keytao.peach';
        },
        refresh: true,
        appliedThemeId: 'keytao.peach',
      );
      await tester.pump();
      expect(
        actionStarted,
        isFalse,
        reason: 'themeLibraryAction must wait for _drainingThemeAdjustments before running',
      );
      core.hold = null;
      hold3.complete();
      expect(await adj3, isTrue);
      await switchAction;
      expect(actionStarted, isTrue);
      expect(core.adjustments['keytao.peach'], isNull);
    },
  );

  testWidgets(
    'hiding a built-in theme clears its adjustment record so restoring starts clean',
    (tester) async {
      final tmpRoot = Directory.systemTemp.createTempSync('keytao-hide-adj-');
      addTearDown(() => tmpRoot.deleteSync(recursive: true));
      final core = SkinCore()..current = 'keytao.peach';
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final app = SkinController(
        BridgePlatform.macOs,
        core,
        userRoot: tmpRoot.path,
      )..activePage = AppPage.skin;
      addTearDown(app.dispose);
      final baseUi = core.currentUiSettings();
      app.uiSettings = core.settings = ImeUiSettingsDto(
        colorScheme: baseUi.colorScheme,
        effectiveColorScheme: baseUi.effectiveColorScheme,
        orientation: baseUi.orientation,
        embeddedComposition: baseUi.embeddedComposition,
        hideCandidatePanel: baseUi.hideCandidatePanel,
        showTrayModeIndicator: baseUi.showTrayModeIndicator,
        effectiveEmbeddedComposition: baseUi.effectiveEmbeddedComposition,
        accentColor: baseUi.accentColor,
        accentColorOverride: baseUi.accentColorOverride,
        fontSize: baseUi.fontSize,
        cornerRadius: baseUi.cornerRadius,
        backgroundColor: baseUi.backgroundColor,
        candidatePanelMaxWidth: baseUi.candidatePanelMaxWidth,
        themeExists: true,
        themePath: '${tmpRoot.path}/theme.yaml',
        message: baseUi.message,
      );
      expect(await app.setThemeAdjustment('accentColor', '#D87A32'), isTrue);
      expect(core.adjustments['keytao.peach']?.accentColor, '#D87A32');

      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1280, 1000);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: AppShell(controller: app),
        ),
      );
      await tester.pumpAndSettle();

      // Open the theme menu for 蜜桃 (keytao.peach) and click 移出主题库.
      await tester.tap(find.bySemanticsLabel('蜜桃 主题操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移出主题库').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(AppButton, '移出主题库'));
      await tester.pumpAndSettle();

      expect(core.calls, contains('clearAdjust keytao.peach'));
      expect(core.adjustments['keytao.peach'], isNull);
      expect(app.hiddenThemePresets(), contains('keytao.peach'));
    },
  );

  final shotsOut = Platform.environment['ADJUST_SHOTS_DIR'];
  Map<String, Map<String, dynamic>>? realCoreShots;
  setUpAll(() async {
    if (shotsOut != null && shotsOut.isNotEmpty) {
      await loadShotFonts();
      Directory(shotsOut).createSync(recursive: true);
      final jsonPath =
          Platform.environment['REAL_CORE_ADJUST_JSON'] ??
          '$shotsOut/adjust-shots.json';
      final file = File(jsonPath);
      if (!file.existsSync()) {
        throw StateError(
          'Missing real-core fixture JSON at $jsonPath. Run: '
          'REAL_CORE_ADJUST_OUT=$shotsOut cargo test -p keytao-theme -- --ignored export_real_core_adjustment_fixtures',
        );
      }
      final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      realCoreShots = {
        for (final entry in raw.entries)
          entry.key: Map<String, dynamic>.from(entry.value as Map),
      };
    }
  });
  for (final (tag, platform, size) in const [
    ('desktop-1280', BridgePlatform.macOs, Size(1280, 1060)),
    ('phone-390', BridgePlatform.ios, Size(390, 2080)),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'untouched, adjusted, and reset 留白 pixel-match on $tag ${brightness.name}',
        (tester) async {
          if (shotsOut != null && shotsOut.isNotEmpty) {
            debugDisableShadows = false;
            addTearDown(() => debugDisableShadows = true);
            debugDefaultTargetPlatformOverride = platform == BridgePlatform.ios
                ? TargetPlatform.iOS
                : TargetPlatform.macOS;
            addTearDown(() => debugDefaultTargetPlatformOverride = null);
          }

          final tmpRoot = Directory.systemTemp.createTempSync(
            'keytao-adj-shot-',
          );
          addTearDown(() => tmpRoot.deleteSync(recursive: true));
          final bgLink = Link('${tmpRoot.path}/theme-backgrounds');
          final bgSource = Directory('../crates/keytao-theme/backgrounds');
          if (bgSource.existsSync()) {
            bgLink.createSync(bgSource.absolute.path);
          }

          tester.view
            ..devicePixelRatio = 1
            ..physicalSize = size;
          addTearDown(tester.view.reset);
          tester.platformDispatcher.platformBrightnessTestValue = brightness;
          addTearDown(
            tester.platformDispatcher.clearPlatformBrightnessTestValue,
          );

          final core = SkinCore()
            ..current = 'keytao.blank'
            ..realCoreFixtures = realCoreShots;
          RustLib.initMock(api: core);
          addTearDown(RustLib.dispose);
          final app = SkinController(platform, core, userRoot: tmpRoot.path)
            ..activePage = AppPage.skin;
          addTearDown(app.dispose);
          final scheme = brightness == Brightness.dark
              ? UiColorSchemeDto.dark
              : UiColorSchemeDto.light;
          final baseUi = core.currentUiSettings();
          app.uiSettings = core.settings = ImeUiSettingsDto(
            colorScheme: scheme,
            effectiveColorScheme: brightness == Brightness.dark
                ? EffectiveColorSchemeDto.dark
                : EffectiveColorSchemeDto.light,
            orientation: baseUi.orientation,
            embeddedComposition: baseUi.embeddedComposition,
            hideCandidatePanel: baseUi.hideCandidatePanel,
            showTrayModeIndicator: baseUi.showTrayModeIndicator,
            effectiveEmbeddedComposition: baseUi.effectiveEmbeddedComposition,
            accentColor: baseUi.accentColor,
            accentColorOverride: null,
            fontSize: baseUi.fontSize,
            cornerRadius: null,
            backgroundColor: '',
            candidatePanelMaxWidth: baseUi.candidatePanelMaxWidth,
            themeExists: baseUi.themeExists,
            themePath: baseUi.themePath,
            message: baseUi.message,
          );
          final boundaryKey = GlobalKey();
          await tester.pumpWidget(
            KeyTaoTheme(
              platform: platform,
              scheme: scheme,
              home: RepaintBoundary(
                key: boundaryKey,
                child: AppShell(controller: app),
              ),
            ),
          );
          if (shotsOut != null &&
              shotsOut.isNotEmpty &&
              bgSource.existsSync()) {
            await tester.runAsync(() async {
              final context = tester.element(find.byKey(boundaryKey));
              for (final id in themeBackgroundPresets.keys) {
                final image = themeBackgroundImage(tmpRoot.path, id)!;
                await precacheImage(image, context);
                if (context.mounted) {
                  await precacheImage(ResizeImage(image, width: 320), context);
                }
              }
            });
          }
          await tester.pumpAndSettle();

          Future<({Uint8List rgba, Uint8List png})> capture(String stage) async {
            FocusManager.instance.primaryFocus?.unfocus();
            await tester.pump(const Duration(seconds: 2));
            await tester.pumpAndSettle();
            late Uint8List rgba;
            late Uint8List png;
            await tester.runAsync(() async {
              final boundary =
                  boundaryKey.currentContext!.findRenderObject()!
                      as RenderRepaintBoundary;
              final image = await boundary.toImage();
              rgba = (await image.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              ))!.buffer.asUint8List();
              png = (await image.toByteData(
                format: ui.ImageByteFormat.png,
              ))!.buffer.asUint8List();
              image.dispose();
              if (shotsOut != null && shotsOut.isNotEmpty) {
                await File(
                  '$shotsOut/$tag-${brightness.name}-$stage.png',
                ).writeAsBytes(png);
              }
            });
            return (rgba: rgba, png: png);
          }

          int diffPixels(Uint8List a, Uint8List b) {
            expect(a.length, b.length);
            var diff = 0;
            for (var i = 0; i < a.length; i += 4) {
              if (a[i] != b[i] ||
                  a[i + 1] != b[i + 1] ||
                  a[i + 2] != b[i + 2] ||
                  a[i + 3] != b[i + 3]) {
                diff++;
              }
            }
            return diff;
          }

          // 1. Untouched 留白.
          expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '背景色：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '圆角：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '字重：恢复默认'), isFalse);
          final untouched = await capture('1-untouched');

          // 2. Adjusted 留白: accent, ground, radius, font, weight changed.
          final ground = brightness == Brightness.dark ? '#1D2230' : '#EDF1F6';
          expect(await app.setThemeAdjustment('accentColor', '#D87A32'), isTrue);
          expect(await app.setThemeAdjustment('backgroundColor', ground), isTrue);
          expect(await app.setThemeAdjustment('cornerRadius', 24.0), isTrue);
          expect(await app.setThemeAdjustment('fontFamily', 'Kaiti SC'), isTrue);
          expect(await app.setThemeAdjustment('fontWeight', 'bold'), isTrue);
          await tester.pumpAndSettle();

          expect(core.current, 'keytao.blank');
          expect(find.textContaining('（副本）'), findsNothing);
          expect(_resetEnabled(tester, '主题色：恢复默认'), isTrue);
          expect(_resetEnabled(tester, '背景色：恢复默认'), isTrue);
          expect(_resetEnabled(tester, '圆角：恢复默认'), isTrue);
          expect(_resetEnabled(tester, '字重：恢复默认'), isTrue);
          final adjusted = await capture('2-adjusted');
          expect(
            diffPixels(untouched.rgba, adjusted.rgba),
            greaterThan(500),
            reason: 'adjusted state must visibly change card, arrows, and previews',
          );

          // 3. Reset all five adjustments -> pixel-identical to untouched.
          expect(await app.setThemeAdjustment('accentColor', null), isTrue);
          expect(await app.setThemeAdjustment('backgroundColor', null), isTrue);
          expect(await app.setThemeAdjustment('cornerRadius', null), isTrue);
          expect(await app.setThemeAdjustment('fontFamily', null), isTrue);
          expect(await app.setThemeAdjustment('fontWeight', null), isTrue);
          await tester.pumpAndSettle();

          expect(core.adjustments['keytao.blank'], isNull);
          expect(_resetEnabled(tester, '主题色：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '背景色：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '圆角：恢复默认'), isFalse);
          expect(_resetEnabled(tester, '字重：恢复默认'), isFalse);
          final reset = await capture('3-reset');
          expect(
            diffPixels(untouched.rgba, reset.rgba),
            0,
            reason: 'after all resets must be pixel-identical to untouched',
          );
        },
      );
    }
  }

  if (shotsOut != null && shotsOut.isNotEmpty) {
    testWidgets(
      'render real-core-sheet.png across all 13 built-in themes with Chinese fonts',
      (tester) async {
        final sheetPath =
            Platform.environment['REAL_CORE_SHEET_JSON'] ??
            '$shotsOut/real-core-sheet.json';
        final sheetFile = File(sheetPath);
        expect(
          sheetFile.existsSync(),
          isTrue,
          reason: 'Missing $sheetPath from export_real_core_adjustment_fixtures',
        );
        final rows = (jsonDecode(sheetFile.readAsStringSync()) as List)
            .cast<Map<String, dynamic>>();
        expect(rows.length, 13);

        final tmpRoot = Directory.systemTemp.createTempSync('keytao-sheet-');
        addTearDown(() => tmpRoot.deleteSync(recursive: true));
        final bgSource = Directory('../crates/keytao-theme/backgrounds');
        if (bgSource.existsSync()) {
          Link('${tmpRoot.path}/theme-backgrounds')
              .createSync(bgSource.absolute.path);
        }

        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(1800, 4160);
        addTearDown(tester.view.reset);

        final liquidGlassRow = rows.firstWhere(
          (row) => row['id'] == 'keytao.liquid-glass',
        );
        final liquidGlassDarkLightBg = Map<String, dynamic>.from(
          ((liquidGlassRow['cells'] as Map)['#EAF0F6'] as Map)['dark'] as Map,
        );

        const sampleCandidates = [
          (text: '之', comment: 'zh'),
          (text: '只', comment: 'zhi'),
          (text: '知', comment: 'zhi'),
          (text: '直', comment: 'zhi'),
        ];
        final shotSettings = ShotController(BridgePlatform.ios);
        addTearDown(shotSettings.dispose);
        const columns = [
          ('Light + bg #EAF0F6', '#EAF0F6', 'light'),
          ('Dark + bg #EAF0F6', '#EAF0F6', 'dark'),
          ('Light + bg #1E2433', '#1E2433', 'light'),
          ('Dark + bg #1E2433', '#1E2433', 'dark'),
        ];

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: DefaultTextStyle(
              style: const TextStyle(
                fontFamily: 'PingFang SC',
                fontSize: 13,
                color: Color(0xFF14161A),
              ),
              child: RepaintBoundary(
                key: boundaryKey,
                child: ColoredBox(
                  color: const Color(0xFFF6F7F9),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: 36,
                          child: Row(
                            children: [
                              const SizedBox(
                                width: 156,
                                child: Text(
                                  'Real Rust Core (13 themes)',
                                  style: TextStyle(
                                    fontFamily: 'PingFang SC',
                                    fontWeight: FontWeight.w700,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              for (final (title, _, _) in columns)
                                Expanded(
                                  child: Center(
                                    child: Text(
                                      title,
                                      style: const TextStyle(
                                        fontFamily: 'PingFang SC',
                                        fontWeight: FontWeight.w700,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        for (final row in rows)
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 156,
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          row['name'] as String,
                                          style: const TextStyle(
                                            fontFamily: 'PingFang SC',
                                            fontWeight: FontWeight.w700,
                                            fontSize: 14,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          row['id'] as String,
                                          style: const TextStyle(
                                            fontFamily: 'PingFang SC',
                                            fontSize: 11,
                                            color: Color(0xFF606875),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  for (final (_, bgHex, scheme) in columns)
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                        ),
                                        child: Builder(
                                          builder: (_) {
                                            final theme =
                                                Map<String, dynamic>.from(
                                              ((row['cells'] as Map)[bgHex]
                                                  as Map)[scheme] as Map,
                                            );
                                            final dark = scheme == 'dark';
                                            return DecoratedBox(
                                              decoration: BoxDecoration(
                                                color: dark
                                                    ? const Color(0xFF14161A)
                                                    : const Color(0xFFE7EBF0),
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                              ),
                                              child: ClipRRect(
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.all(6),
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .stretch,
                                                    children: [
                                                      SizedBox(
                                                        height: 54,
                                                        child: FittedBox(
                                                          fit: BoxFit.scaleDown,
                                                          alignment: Alignment
                                                              .centerLeft,
                                                          child:
                                                              CandidatePanelPreview(
                                                            theme: theme,
                                                            userRoot:
                                                                tmpRoot.path,
                                                            orientation:
                                                                PanelOrientationDto
                                                                    .horizontal,
                                                            showPreedit: true,
                                                            preedit: 'zhe',
                                                            candidateCount: 4,
                                                            candidates:
                                                                sampleCandidates,
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(height: 4),
                                                      Expanded(
                                                        child:
                                                            CandidatePanelPreview(
                                                          theme: theme,
                                                          userRoot:
                                                              tmpRoot.path,
                                                          showPreedit: false,
                                                          keyboard: true,
                                                          showKeyboardCandidates:
                                                              true,
                                                          keyboardSchemeName:
                                                              '键道6',
                                                          keyboardLayoutJsonOverride:
                                                              shotSettings
                                                                  .androidSettings
                                                                  ?.keyboardLayoutJson,
                                                          keyboardSettings:
                                                              shotSettings
                                                                  .androidSettings,
                                                          candidateCount: 4,
                                                          candidates:
                                                              sampleCandidates,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        SizedBox(
                          height: 280,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Row(
                              children: [
                                const SizedBox(
                                  width: 156,
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '液态玻璃 暗色+#EAF0F6',
                                        style: TextStyle(
                                          fontFamily: 'PingFang SC',
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13,
                                        ),
                                      ),
                                      SizedBox(height: 2),
                                      Text(
                                        '浅色窗口 vs 深色窗口',
                                        style: TextStyle(
                                          fontFamily: 'PingFang SC',
                                          fontSize: 11,
                                          color: Color(0xFF606875),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                for (final (windowLabel, windowColor, labelColor)
                                    in const [
                                  (
                                    '浅色窗口 (#FFFFFF)',
                                    Color(0xFFFFFFFF),
                                    Color(0xFF14161A),
                                  ),
                                  (
                                    '深色窗口 (#14161A)',
                                    Color(0xFF14161A),
                                    Color(0xFFF2F6FF),
                                  ),
                                ])
                                  Expanded(
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                      ),
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: windowColor,
                                          border: Border.all(
                                            color: const Color(0xFFCBD5E1),
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.all(8),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                Text(
                                                  windowLabel,
                                                  style: TextStyle(
                                                    fontFamily: 'PingFang SC',
                                                    fontWeight: FontWeight.w600,
                                                    fontSize: 12,
                                                    color: labelColor,
                                                  ),
                                                ),
                                                const SizedBox(height: 6),
                                                SizedBox(
                                                  height: 54,
                                                  child: FittedBox(
                                                    fit: BoxFit.scaleDown,
                                                    alignment:
                                                        Alignment.centerLeft,
                                                    child:
                                                        CandidatePanelPreview(
                                                      theme:
                                                          liquidGlassDarkLightBg,
                                                      userRoot: tmpRoot.path,
                                                      orientation:
                                                          PanelOrientationDto
                                                              .horizontal,
                                                      showPreedit: true,
                                                      preedit: 'zhe',
                                                      candidateCount: 4,
                                                      candidates:
                                                          sampleCandidates,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(height: 6),
                                                Expanded(
                                                  child: CandidatePanelPreview(
                                                    theme:
                                                        liquidGlassDarkLightBg,
                                                    userRoot: tmpRoot.path,
                                                    showPreedit: false,
                                                    keyboard: true,
                                                    showKeyboardCandidates:
                                                        true,
                                                    keyboardSchemeName: '键道6',
                                                    keyboardLayoutJsonOverride:
                                                        shotSettings
                                                            .androidSettings
                                                            ?.keyboardLayoutJson,
                                                    keyboardSettings:
                                                        shotSettings
                                                            .androidSettings,
                                                    candidateCount: 4,
                                                    candidates:
                                                        sampleCandidates,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        if (bgSource.existsSync()) {
          await tester.runAsync(() async {
            final context = tester.element(find.byKey(boundaryKey));
            for (final id in themeBackgroundPresets.keys) {
              final image = themeBackgroundImage(tmpRoot.path, id)!;
              await precacheImage(image, context);
            }
          });
        }
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          final boundary =
              boundaryKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await boundary.toImage();
          final png = (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List();
          image.dispose();
          await File('$shotsOut/real-core-sheet.png').writeAsBytes(png);
        });
      },
    );
  }
}

class _CloudRaceSkinCore extends SkinCore {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiCoreGetSchemeSyncState:
        return Future.value(
          jsonEncode({
            'settings': <String, dynamic>{},
            'follow_account_sync': true,
            'synced_schemes': const ['keytao'],
            'last_sync_at': null,
            'profile_dirty': false,
            'revision': 0,
          }),
        );
      case #crateApiCoreApplySchemeProfile:
        return Future.value(
          jsonEncode({
            'active_scheme': 'keytao',
            'settings': <String, dynamic>{},
          }),
        );
      case #crateApiCoreListInstalledPackages:
        return Future.value(const <InstalledPackageDto>[]);
      case #crateApiCoreAccountSession:
        return Future.value(const AccountUserDto(id: 1, name: 'User'));
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

class _SharedCloud {
  Map<String, dynamic>? profile;
  String? updateAt;
  int uploads = 0;
  int _seq = 0;

  String put(Map<String, dynamic> next) {
    profile = jsonDecode(jsonEncode(next)) as Map<String, dynamic>;
    uploads++;
    _seq++;
    updateAt = '2026-12-29T04:00:${_seq.toString().padLeft(2, '0')}Z';
    return updateAt!;
  }
}

/// Simulates a new-version device backed by real AppController sync logic +
/// Rust `sanitize_profile_settings` semantics.
class _NewDevice {
  _NewDevice({
    required this.name,
    required Directory dir,
    required this.cloud,
    required String initialTheme,
  }) : themeFile = File('${dir.path}/$name-theme.yaml') {
    themeFile.writeAsStringSync(
      'version: 2\nthemeId: $initialTheme\nui:\n  colorScheme: auto\n',
    );
    api = _AdjustmentSyncApi(themePath: themeFile.path)
      ..unchosen = false
      ..activeTheme = initialTheme
      ..followSync = true
      ..knownThemes.add('keytao.liquid-glass')
      ..cloud = cloud;
  }

  final String name;
  final File themeFile;
  final _SharedCloud cloud;
  late final _AdjustmentSyncApi api;

  void setLocalTheme(String id) {
    api.activeTheme = id;
    themeFile.writeAsStringSync(
      'version: 2\nthemeId: $id\nui:\n  colorScheme: ${api.colorScheme.name}\n',
    );
  }

  Future<AppController> _boot() async {
    RustLib.initMock(api: api);
    final c = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: '4.0.0',
        userRoot: '/local/rime',
      ),
    );
    c.activeThemeId = api.activeTheme;
    c.uiSettings = api.ui;
    c.themeAdjustments = api.activeAdjustment;
    c.desktopEnglishSwitchKey = 'shift';
    c.desktopSwitcherHotkey = 'F4';
    await c.readStateForTest();
    await c.loadSchemeSyncState();
    await c.reloadAccountSession();
    return c;
  }

  Future<void> setAdjustment(
    WidgetTester tester,
    String key,
    Object? value,
  ) async {
    final c = await _boot();
    try {
      if (c.pendingCloudProfile != null) {
        await c.applyCloudProfile();
      }
      expect(await c.setThemeAdjustment(key, value), isTrue);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
    } finally {
      c.dispose();
      RustLib.dispose();
    }
  }

  /// Starts the device, accepts any offered cloud profile, flushes debounce,
  /// and returns whether a cloud profile prompt was shown.
  Future<bool> start(WidgetTester tester) async {
    final c = await _boot();
    try {
      final prompted = c.pendingCloudProfile != null;
      if (prompted) {
        expect(await c.applyCloudProfile(), isTrue);
      }
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      return prompted;
    } finally {
      c.dispose();
      RustLib.dispose();
    }
  }
}

/// Exact simulator of v3.0.4 and v4.0.0-alpha.2 desktop sync behavior
/// (`controller.dart:5521-5538,5629-5677,5718-5760,5945-6000` in v3.0.4;
/// `controller.dart:5780-5797,5888-5936,5978-6020,6203-6258` in v4.0.0-alpha.2;
/// `crates/keytao-app-core/src/scheme_sync.rs:236-302`).
class _OldDevice {
  _OldDevice({required this.cloud, required this.themeId});

  final _SharedCloud cloud;
  String themeId;
  String colorScheme = 'auto';
  double? cornerRadius;
  String backgroundColor = '';
  String orientation = 'horizontal';
  double fontSize = 17.0;
  String? lastSyncAt;
  final Set<String> knownThemes = {
    'keytao.standard',
    'keytao.macos',
    'keytao.liquid-glass',
  };

  Map<String, dynamic> _sanitizeOld(Map<String, dynamic> raw) {
    final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
    final ui = (copy['settings'] as Map?)?['ime_ui'];
    if (ui is Map<String, dynamic>) {
      // v3.0.4 / v4.0.0-alpha.2 `sanitize_settings` whitelist drops unknown keys like `theme_adjustments`.
      const allowed = {
        'theme_id',
        'color_scheme',
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'embedded_composition',
        'hide_candidate_panel',
        'show_tray_mode_indicator',
        'candidate_panel_max_width',
      };
      ui.removeWhere((k, _) => !allowed.contains(k));
    }
    return copy;
  }

  Map<String, dynamic> _exportLocal() => {
    'version': 1,
    'active_scheme': 'keytao',
    'packages': <dynamic>[],
    'settings': {
      'selected_scheme': 'keytao',
      'desktop_english_switch_key': 'shift',
      'desktop_switcher_hotkey': 'F4',
      'ime_ui': {
        'theme_id': themeId,
        'color_scheme': colorScheme,
        'corner_radius': cornerRadius,
        'background_color': backgroundColor,
        'orientation': orientation,
        'font_size': fontSize,
        'embedded_composition': false,
        'hide_candidate_panel': false,
      },
    },
  };

  static String _canonical(Object? item) {
    Object? sort(Object? v) {
      if (v is num) return v.toDouble();
      if (v is Map) {
        final keys = v.keys.cast<String>().toList()..sort();
        return {for (final k in keys) k: sort(v[k])};
      }
      if (v is List) return v.map(sort).toList();
      return v;
    }

    return jsonEncode(sort(item));
  }

  bool _differs(Map<String, dynamic> cloudP, Map<String, dynamic> localP) {
    // v3.0.4 / v4.0.0-alpha.2 desktop `_cloudProfileDiffers` does NOT strip
    // corner_radius, background_color, orientation, or font_size.
    return _canonical(cloudP) != _canonical(localP);
  }

  bool _cloudIsNewer(String? cloudAt, String? syncedAt) {
    if (syncedAt == null || syncedAt.isEmpty) return true;
    if (cloudAt == null || cloudAt.isEmpty) return true;
    if (cloudAt == syncedAt) return false;
    final c = DateTime.tryParse(cloudAt);
    final s = DateTime.tryParse(syncedAt);
    if (c != null && s != null) return c.isAfter(s);
    return true;
  }

  void changeColorScheme(String scheme) {
    colorScheme = scheme;
    lastSyncAt = cloud.put(_exportLocal());
  }

  /// Simulates `checkCloudProfileAfterLogin()` on v3.0.4 / v4.0.0-alpha.2,
  /// auto-accepting any cloud prompt. Returns whether a prompt was shown.
  bool start() {
    if (cloud.profile == null) return false;
    final fetched = _sanitizeOld(cloud.profile!);
    final cloudAt = cloud.updateAt;
    final local = _exportLocal();
    final differs = _differs(fetched, local);
    if (!differs) {
      if (cloudAt != null) lastSyncAt = cloudAt;
      return false;
    }
    if (!_cloudIsNewer(cloudAt, lastSyncAt)) {
      // v3.0.4:5736-5742 / v4.0.0-alpha.2:5995-6001: silent upload!
      lastSyncAt = cloud.put(_exportLocal());
      return false;
    }
    // User accepts cloud profile: missing keys keep current values; unknown theme_id caught.
    final ui = (fetched['settings'] as Map?)?['ime_ui'] as Map? ?? const {};
    final incomingTheme = ui['theme_id'] as String?;
    if (incomingTheme != null && knownThemes.contains(incomingTheme)) {
      themeId = incomingTheme;
    }
    if (ui['color_scheme'] case final String s) colorScheme = s;
    if (ui.containsKey('corner_radius')) {
      cornerRadius = (ui['corner_radius'] as num?)?.toDouble();
    }
    if (ui['background_color'] case final String bg) backgroundColor = bg;
    if (ui['orientation'] case final String o) orientation = o;
    if (ui['font_size'] case final num fs) fontSize = fs.toDouble();
    lastSyncAt = cloudAt;
    return true;
  }
}

class _AdjustmentSyncApi implements RustLibApi {
  _AdjustmentSyncApi({required this.themePath});
  final String themePath;
  final sync = FakeProfileSyncState();
  final calls = <String>[];
  bool unchosen = true;
  bool get followSync => sync.followAccountSync;
  set followSync(bool value) => sync.followAccountSync = value;
  bool omitExportAdjustments = false;
  String activeTheme = 'keytao.blank';
  UiColorSchemeDto colorScheme = UiColorSchemeDto.auto;
  final adjustments = <String, ThemeAdjustmentsDto>{};
  Map<String, dynamic>? get savedSettings =>
      sync.settings.isEmpty ? null : sync.settings;
  set savedSettings(Map<String, dynamic>? value) =>
      sync.settings = value ?? <String, dynamic>{};
  Map<String, dynamic>? cloudProfile;
  String? cloudUpdateAt;
  String? get lastSyncAt => sync.lastSyncAt;
  set lastSyncAt(String? value) => sync.lastSyncAt = value;
  bool get profileDirty => sync.profileDirty;
  set profileDirty(bool value) => sync.profileDirty = value;
  int uploads = 0;
  _SharedCloud? cloud;
  Completer<void>? fetchStarted;
  Completer<void>? fetchRelease;
  Completer<void>? exportStarted;
  Completer<void>? exportRelease;
  Completer<void>? uploadStarted;
  Completer<void>? uploadRelease;
  Completer<void>? metaStarted;
  Completer<void>? metaRelease;
  final Set<String> knownThemes = {'keytao.blank', 'keytao.peach', 'keytao.macos'};

  static const _retiredBuiltIns = {'keytao.standard'};

  Map<String, dynamic> _sanitizeNewProfile(Map<String, dynamic> raw) {
    final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
    final settings = copy['settings'];
    if (settings is Map<String, dynamic>) {
      settings.remove('scheme_library');
      settings.remove('custom_git_schemes');
    }
    final ui = (copy['settings'] as Map?)?['ime_ui'];
    if (ui is Map<String, dynamic>) {
      for (final old in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        ui.remove(old);
      }
      if (_retiredBuiltIns.contains(ui['theme_id'])) {
        ui.remove('theme_id');
        ui.remove('theme_adjustments');
      }
    }
    return copy;
  }

  ThemeAdjustmentsDto get activeAdjustment =>
      adjustments[unchosen ? 'default' : activeTheme] ??
      const ThemeAdjustmentsDto();

  ImeUiSettingsDto get ui => ImeUiSettingsDto(
    colorScheme: colorScheme,
    effectiveColorScheme: EffectiveColorSchemeDto.light,
    orientation: PanelOrientationDto.horizontal,
    embeddedComposition: false,
    hideCandidatePanel: false,
    showTrayModeIndicator: true,
    effectiveEmbeddedComposition: false,
    accentColor: activeAdjustment.accentColor ?? '#3B73D9',
    accentColorOverride: activeAdjustment.accentColor,
    fontSize: activeAdjustment.fontSize ?? 17,
    cornerRadius: activeAdjustment.cornerRadius,
    backgroundColor: activeAdjustment.backgroundColor ?? '',
    themeExists: true,
    themePath: themePath,
    message: '',
  );

  final profile = <String, dynamic>{
    'version': 1,
    'active_scheme': 'keytao',
    'packages': <dynamic>[],
    'settings': <String, dynamic>{},
  };

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final method = invocation.memberName.toString();
    calls.add(method);
    if (method.contains('GetImeUiSettings')) return Future.value(ui);
    if (method.contains('GetThemeAdjustments')) {
      return Future.value(activeAdjustment);
    }
    if (method.contains('ClearThemeAdjustments')) {
      final id = invocation.namedArguments[#id] as String;
      adjustments.remove(id);
      return Future<void>.value();
    }
    if (method.contains('GetThemeLibrary')) {
      const p = ThemePreviewColorsDto(
        background: '#FFFFFF',
        foreground: '#111111',
        accent: '#3B73D9',
      );
      return Future.value([
        for (final id in knownThemes)
          ThemeSummaryDto(
            id: id,
            name: id,
            builtIn: id.startsWith('keytao.'),
            category: 'solid',
            current: id == activeTheme,
            light: p,
            dark: p,
          ),
      ]);
    }
    if (method.contains('GetThemeEditor')) {
      return Future.value(jsonEncode({'changedControls': <String, bool>{}}));
    }
    if (method.contains('ApplySyncedTheme')) {
      final id = invocation.namedArguments[#themeId] as String?;
      final raw = invocation.namedArguments[#adjustmentsJson] as String?;
      final parsed = raw == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(raw) as Map);
      if (id != null && id.isNotEmpty) {
        if (!knownThemes.contains(id)) return Future.value(false);
        unchosen = false;
        activeTheme = id;
        File(themePath).writeAsStringSync(
          'version: 2\nthemeId: $id\nui:\n  colorScheme: ${colorScheme.name}\n',
        );
        if (parsed != null) {
          adjustments[id] = ThemeAdjustmentsDto(
            accentColor: parsed['accentColor'] as String?,
            backgroundColor: parsed['backgroundColor'] as String?,
            cornerRadius: (parsed['cornerRadius'] as num?)?.toDouble(),
            fontFamily: parsed['fontFamily'] as String?,
            fontWeight: parsed['fontWeight'] as String?,
            fontSize: (parsed['fontSize'] as num?)?.toDouble(),
            orientation: parsed['orientation'] as String?,
          );
        }
        return Future.value(true);
      }
      if (!unchosen) return Future.value(false);
      if (parsed != null) {
        adjustments['default'] = ThemeAdjustmentsDto(
          accentColor: parsed['accentColor'] as String?,
          backgroundColor: parsed['backgroundColor'] as String?,
          cornerRadius: (parsed['cornerRadius'] as num?)?.toDouble(),
          fontFamily: parsed['fontFamily'] as String?,
          fontWeight: parsed['fontWeight'] as String?,
          fontSize: (parsed['fontSize'] as num?)?.toDouble(),
          orientation: parsed['orientation'] as String?,
        );
      }
      return Future.value(true);
    }
    if (method.contains('SetThemeAdjustment')) {
      final key = invocation.namedArguments[#key] as String;
      final valueJson = invocation.namedArguments[#valueJson] as String?;
      final decoded = valueJson == null ? null : jsonDecode(valueJson);
      final cur = activeAdjustment;
      final next = ThemeAdjustmentsDto(
        accentColor: key == 'accentColor' ? decoded as String? : cur.accentColor,
        backgroundColor: key == 'backgroundColor'
            ? decoded as String?
            : cur.backgroundColor,
        cornerRadius: key == 'cornerRadius'
            ? (decoded as num?)?.toDouble()
            : cur.cornerRadius,
        fontFamily: key == 'fontFamily' ? decoded as String? : cur.fontFamily,
        fontWeight: key == 'fontWeight' ? decoded as String? : cur.fontWeight,
        fontSize: key == 'fontSize'
            ? (decoded as num?)?.toDouble()
            : cur.fontSize,
        orientation: key == 'orientation' ? decoded as String? : cur.orientation,
      );
      final targetKey = unchosen ? 'default' : activeTheme;
      adjustments[targetKey] = next;
      return Future.value(next);
    }
    if (method.contains('SetImeUiSettings')) {
      colorScheme =
          invocation.namedArguments[#colorScheme] as UiColorSchemeDto;
      return Future.value(ui);
    }
    if (method.contains('GetSchemeSyncState')) {
      return Future.value(jsonEncode(sync.syncStateJson()));
    }
    if (method.contains('SetSchemeSyncPreferences')) {
      final rawJson = invocation.namedArguments[#settingsJson] as String?;
      final decoded = rawJson == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(rawJson) as Map);
      final metaOnly = decoded?['_meta_only'] == true;
      final ackRev = decoded?['_ack_revision'];
      if (metaOnly && ackRev != null && metaRelease != null) {
        final started = metaStarted;
        final release = metaRelease!;
        metaStarted = null;
        metaRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return jsonEncode(sync.setPreferences(settingsPayload: decoded));
        }();
      }
      return Future.value(
        jsonEncode(
          sync.setPreferences(
            follow: invocation.namedArguments[#followAccountSync] as bool?,
            schemeKey: invocation.namedArguments[#schemeKey] as String?,
            sync: invocation.namedArguments[#sync_] as bool?,
            settingsPayload: decoded,
          ),
        ),
      );
    }
    if (method.contains('FetchSchemeProfile')) {
      final raw = cloud?.profile ?? cloudProfile;
      final ts = cloud?.updateAt ?? cloudUpdateAt;
      final response = jsonEncode({
        'profile': raw == null ? null : _sanitizeNewProfile(raw),
        'updateAt': ?ts,
      });
      if (fetchRelease != null) {
        final started = fetchStarted;
        final release = fetchRelease!;
        fetchStarted = null;
        fetchRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return response;
        }();
      }
      return Future.value(response);
    }
    if (method.contains('ExportSchemeProfile')) {
      final settings = savedSettings == null
          ? <String, dynamic>{}
          : jsonDecode(jsonEncode(savedSettings)) as Map<String, dynamic>;
      if (omitExportAdjustments && settings['ime_ui'] is Map) {
        (settings['ime_ui'] as Map).remove('theme_adjustments');
      }
      final response = jsonEncode(
        _sanitizeNewProfile({...profile, 'settings': settings}),
      );
      if (exportRelease != null) {
        final started = exportStarted;
        final release = exportRelease!;
        exportStarted = null;
        exportRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return response;
        }();
      }
      return Future.value(response);
    }
    if (method.contains('UploadSchemeProfile')) {
      uploads++;
      final snap = sync.snapshot();
      final exported = _sanitizeNewProfile({
        ...profile,
        'settings': savedSettings == null
            ? <String, dynamic>{}
            : jsonDecode(jsonEncode(savedSettings)) as Map<String, dynamic>,
      });
      if (uploadRelease != null) {
        final started = uploadStarted;
        final release = uploadRelease!;
        uploadStarted = null;
        uploadRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          final ts = cloud?.put(exported) ?? '2026-12-29T04:10:00Z';
          return jsonEncode(
            sync.finishUpload(
              expectedRevision: snap.revision,
              expectedAccount: snap.account,
              exported: exported,
              updateAt: ts,
            ),
          );
        }();
      }
      final ts = cloud?.put(exported) ?? '2026-12-29T04:10:00Z';
      return Future.value(
        jsonEncode(
          sync.finishUpload(
            expectedRevision: snap.revision,
            expectedAccount: snap.account,
            exported: exported,
            updateAt: ts,
          ),
        ),
      );
    }
    if (method.contains('ApplySchemeProfile')) {
      final raw =
          jsonDecode(invocation.namedArguments[#profileJson] as String)
              as Map<String, dynamic>;
      final begun = sync.beginApply(raw);
      return Future.value(
        jsonEncode(
          sync.finishApply(
            expectedRevision: begun.expectedRevision,
            expectedAccount: begun.account,
            profile: _sanitizeNewProfile(begun.profile),
            cloudUpdateAt: begun.cloudUpdateAt,
            wasDirty: begun.wasDirty,
            packagesOnly: begun.packagesOnly,
          ),
        ),
      );
    }
    if (method.contains('GetDesktopEnglishSwitchKey')) {
      return Future.value(
        const DesktopEnglishSwitchKeyDto(key: 'shift', schemaKeys: []),
      );
    }
    if (method.contains('GetDesktopSwitcherHotkey')) {
      return Future.value(
        const DesktopSwitcherHotkeyDto(key: 'F4', schemaKeys: []),
      );
    }
    if (method.contains('ListInstalledPackages')) {
      return Future.value(const <InstalledPackageDto>[]);
    }
    if (method.contains('ListCloudPackages')) {
      return Future.value('[]');
    }
    if (method.contains('AccountSession')) {
      return Future.value(const AccountUserDto(id: 1, name: 'User'));
    }
    if (method.contains('SetImeEmbeddedComposition') ||
        method.contains('SetImeHideCandidatePanel') ||
        method.contains('SetImeShowTrayModeIndicator') ||
        method.contains('SetImeCandidatePanelMaxWidth')) {
      return Future.value(ui);
    }
    if (method.contains('IsolatedPackages')) {
      return Future.value(const <IsolatedPackageDto>[]);
    }
    if (method.contains('SetDesktopEnglishSwitchKey')) {
      final key = invocation.namedArguments[#key] as String;
      return Future.value(
        DesktopEnglishSwitchKeyDto(key: key, schemaKeys: const []),
      );
    }
    if (method.contains('SetDesktopSwitcherHotkey')) {
      final key = invocation.namedArguments[#key] as String;
      return Future.value(
        DesktopSwitcherHotkeyDto(key: key, schemaKeys: const []),
      );
    }
    if (method.contains('GetDesktopAiShortcuts')) {
      return Future.value(
        const DesktopAiShortcutsDto(
          assistant: '',
          liveTranslate: '',
          livePolish: '',
        ),
      );
    }
    if (method.contains('ApplyTheme')) return Future.value();
    throw StateError('Unexpected bridge call: $method');
  }
}
