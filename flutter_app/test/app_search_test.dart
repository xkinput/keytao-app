import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/search/search_match.dart';
import 'package:keytao/src/ui/features/search/search_reveal.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_editor_page.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_fields.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';

class _SearchTestCore extends SkinCore {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiCoreReleaseUserWordsStockCache:
      case #crateApiCoreLearningCloseSession:
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

Future<void> _settle(WidgetTester tester, [int steps = 8]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<({SkinController app, SkinCore core})> _pumpApp(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size? size,
  bool reducedMotion = false,
  void Function(SkinController app, SkinCore core)? setUp,
}) async {
  final mobile =
      platform == BridgePlatform.android || platform == BridgePlatform.ios;
  final viewSize = size ?? (mobile ? const Size(390, 844) : const Size(1200, 900));
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = viewSize;
  addTearDown(tester.view.reset);
  if (reducedMotion) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  final core = _SearchTestCore()..current = 'keytao.blank';
  core.fork(core.find('keytao.peach'), name: '青瓷 · 夏');
  core.fork(core.find('keytao.keycap'), name: '夜航（副本）');
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);

  final app = SkinController(platform, core)
    ..installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '2026.09.26',
        active: true,
        inUse: true,
        hasPackageZip: true,
        displayName: '键道6',
      ),
      InstalledPackageDto(
        schemeKey: 'rime_ice',
        version: '2026.09.20',
        active: false,
        inUse: false,
        hasPackageZip: true,
        displayName: '雾凇拼音',
      ),
    ];
  addTearDown(app.dispose);
  setUp?.call(app, core);

  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      home: AppShell(controller: app),
    ),
  );
  await _settle(tester);
  return (app: app, core: core);
}

void main() {
  group('search matching and ranking', () {
    test('matches synonyms, compound synonyms, choice names, and latin case', () {
      expect(matchesSearch('底色', const ['背景色']), isTrue);
      expect(matchesSearch('弧度', const ['按键圆角']), isTrue);
      expect(matchesSearch('按键弧度', const ['按键圆角']), isTrue);
      expect(matchesSearch('大小', const ['候选字号']), isTrue);
      expect(matchesSearch('缝隙', const ['按键间距']), isTrue);
      expect(matchesSearch('垂直间距', const ['行间距']), isTrue);
      expect(matchesSearch('水平间距', const ['列间距']), isTrue);
      expect(matchesSearch('ASCII', const ['英文模式', 'ascii 英文方案']), isTrue);
      expect(matchesSearch('easy english', const ['Easy English']), isTrue);

      final motionCat = themeCategories(
        mobile: true,
      ).firstWhere((cat) => cat.label == '动效与特效');
      final effectField = motionCat.fields.firstWhere(
        (field) => field.path == 'mobile.keyboard.key.pressEffect',
      );
      expect(
        matchesSearch('果冻', themeFieldSearchTexts(motionCat, effectField)),
        isTrue,
      );
      expect(matchedThemeFieldChoices(motionCat, effectField, '果冻'), '果冻');
      expect(matchedThemeFieldChoices(motionCat, effectField, '动效'), isNull);
    });

    test('orders groups, exact matches first, and current device half first', () {
      SearchEntry entry(
        String id,
        SearchGroup group,
        String name, {
        bool? mobile,
        List<String>? keywords,
      }) => SearchEntry(
        id: id,
        group: group,
        icon: AppIcons.palette,
        name: name,
        keywords: keywords ?? [name],
        themeFieldMobile: mobile,
        open: (_, _) async {},
      );

      final all = [
        entry('p1', SearchGroup.page, '皮肤与键盘'),
        entry('s1', SearchGroup.setting, '圆角'),
        entry('t1', SearchGroup.theme, '圆角极简'),
        entry('t2', SearchGroup.theme, '圆角'),
        entry('sc1', SearchGroup.scheme, '圆角方案'),
        entry('f-m-partial', SearchGroup.themeStyle, '按键圆角', mobile: true),
        entry('f-m-exact', SearchGroup.themeStyle, '圆角', mobile: true),
        entry('f-p-partial', SearchGroup.themeStyle, '面板圆角', mobile: false),
        entry('f-p-exact', SearchGroup.themeStyle, '圆角', mobile: false),
      ];

      // Empty query returns only pages.
      final empty = filterSearchEntries(
        all,
        '',
        isPhone: false,
        fromSkin: false,
      );
      expect(empty.length, 1);
      expect(empty.first.group, isNull);
      expect(empty.first.entries.map((e) => e.id), ['p1']);

      // PC default order: setting, theme, scheme, themeStyle; PC half before mobile, exact first.
      final pc = filterSearchEntries(
        all,
        '圆角',
        isPhone: false,
        fromSkin: false,
      );
      expect(pc.map((g) => g.group), [
        SearchGroup.setting,
        SearchGroup.theme,
        SearchGroup.scheme,
        SearchGroup.themeStyle,
      ]);
      expect(pc[1].entries.map((e) => e.id), ['t2', 't1']);
      expect(pc[3].entries.map((e) => e.id), [
        'f-p-exact',
        'f-p-partial',
        'f-m-exact',
        'f-m-partial',
      ]);

      // Phone layout puts mobile half before PC half, exact still first inside each half.
      final phone = filterSearchEntries(
        all,
        '圆角',
        isPhone: true,
        fromSkin: false,
      );
      expect(phone[3].entries.map((e) => e.id), [
        'f-m-exact',
        'f-m-partial',
        'f-p-exact',
        'f-p-partial',
      ]);

      // Opened from 皮肤与键盘: 主题 and 主题样式 come first.
      final fromSkin = filterSearchEntries(
        all,
        '圆角',
        isPhone: false,
        fromSkin: true,
      );
      expect(fromSkin.map((g) => g.group), [
        SearchGroup.theme,
        SearchGroup.themeStyle,
        SearchGroup.setting,
        SearchGroup.scheme,
      ]);

      // No match returns empty.
      expect(
        filterSearchEntries(all, '完全不存在XYZ', isPhone: false, fromSkin: false),
        isEmpty,
      );
    });
  });

  group('App search UI, keyboard, shortcuts, and side effects', () {
    testWidgets('entries, keyboard navigation, Esc, empty state, and shortcuts', (
      tester,
    ) async {
      final (:app, :core) = await _pumpApp(
        tester,
        platform: BridgePlatform.macOs,
        size: const Size(1200, 900),
      );

      // PC sidebar entry shows 搜索 + ⌘K.
      expect(find.byKey(const ValueKey('sidebar-search-button')), findsOneWidget);
      expect(find.text('⌘K'), findsOneWidget);

      // Cmd+K opens the dialog.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-dialog')), findsOneWidget);

      // Typing non-matching text shows 没有匹配的结果.
      await tester.enterText(
        find.byKey(const ValueKey('app-search-input')),
        '不存在的设置项xyz',
      );
      await _settle(tester);
      expect(find.text('没有匹配的结果'), findsOneWidget);

      // Typing a query, ArrowDown + ArrowUp + Enter navigates cleanly.
      await tester.enterText(
        find.byKey(const ValueKey('app-search-input')),
        '候选个数',
      );
      await _settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _settle(tester);

      expect(find.byKey(const ValueKey('app-search-dialog')), findsNothing);
      expect(app.activePage, AppPage.skin);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);

      // Esc closes the dialog without navigating.
      await tester.tap(find.byKey(const ValueKey('sidebar-search-button')));
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-dialog')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-dialog')), findsNothing);

      // Shortcut is ignored while another dialog is open.
      unawaited(
        showAppDialog<void>(
          SearchReveal.of(app).rootContext!,
          builder: (context) => DialogPane(
            title: '测试弹窗',
            actions: [
              AppButton('关闭', onPress: () => Navigator.pop(context)),
            ],
            child: const Text('内容'),
          ),
        ),
      );
      await _settle(tester);
      expect(find.text('测试弹窗'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-dialog')), findsNothing);
      await tester.tap(find.text('关闭'));
      await _settle(tester);

      // Shortcut is ignored while an input method is composing.
      final composingController = TextEditingController.fromValue(
        const TextEditingValue(
          text: 'nihao',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      addTearDown(composingController.dispose);
      app.selectPage(AppPage.skin);
      await _settle(tester);
      unawaited(
        showThemeEditorDialog(
          tester.element(find.byType(SkinPage)),
          controller: app,
        ),
      );
      await _settle(tester);
      final editorField = tester.widget<EditableText>(
        find.byType(EditableText).first,
      );
      editorField.focusNode.requestFocus();
      editorField.controller.value = const TextEditingValue(
        text: 'yuanjiao',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 0, end: 8),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-dialog')), findsNothing);
      // Clear composing and close editor so teardown is clean.
      editorField.controller.clear();
      await closeSubPages(app);
      await _settle(tester);
      expect(core.calls, isEmpty);
    });

    testWidgets('Windows/Linux Ctrl+K shortcut and rail icon button at 720', (
      tester,
    ) async {
      for (final platform in const [
        BridgePlatform.windows,
        BridgePlatform.linux,
      ]) {
        await _pumpApp(
          tester,
          platform: platform,
          size: const Size(720, 900),
        );
        // Rail shows icon button (no ⌘K / Ctrl K text).
        expect(find.byKey(const ValueKey('rail-search-button')), findsOneWidget);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _settle(tester);
        expect(find.byKey(const ValueKey('app-search-dialog')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settle(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        RustLib.dispose();
      }
    });

    testWidgets('phone header icon opens full-screen search page and jumps', (
      tester,
    ) async {
      final (:app, :core) = await _pumpApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
      );
      expect(find.byKey(const ValueKey('phone-search-button')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('phone-search-button')));
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-page')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('app-search-input')),
        '减少动画',
      );
      await _settle(tester);
      await tester.tap(
        find.byKey(const ValueKey('search-row-setting:settings-system:减少动画')),
      );
      await _settle(tester);
      expect(find.byKey(const ValueKey('app-search-page')), findsNothing);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
      expect(core.calls, isEmpty);
    });

    for (final reduced in const [false, true]) {
      testWidgets(
        'mark lasts ~1.5 s (${reduced ? 'reduced' : 'normal'} motion)',
        (tester) async {
          final (:app, :core) = await _pumpApp(
            tester,
            platform: BridgePlatform.macOs,
            reducedMotion: reduced,
          );
          final all = buildSearchIndex(app);
          final entry = all.firstWhere((e) => e.name == '减少动画');
          await entry.open(SearchReveal.of(app).rootContext!, app);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            find.byKey(const ValueKey('search-mark-active')),
            findsOneWidget,
          );
          await tester.pump(const Duration(milliseconds: 800));
          expect(
            find.byKey(const ValueKey('search-mark-active')),
            findsOneWidget,
          );
          await tester.pump(const Duration(milliseconds: 700));
          await tester.pump();
          expect(find.byKey(const ValueKey('search-mark-active')), findsNothing);
          expect(core.calls, isEmpty);
        },
      );
    }

    testWidgets(
      'jumping never mutates values, exposes chip-hidden scheme transiently, '
      'and honors LeaveGuard when leaving 编辑主题',
      (tester) async {
        final (:app, :core) = await _pumpApp(
          tester,
          platform: BridgePlatform.macOs,
          setUp: (app, _) {
            // Hide 拼音 schemes from filter chips; rime_ice is 拼音.
            app.schemeLibraryTags
              ..clear()
              ..add(SchemeLibraryTag.jiandao);
          },
        );
        final initialTags = Set<SchemeLibraryTag>.of(app.schemeLibraryTags);
        final initialScheme = app.activeSchemeKey;
        final initialReduceMotion = app.reduceMotion;

        final data = await loadSearchCatalogData(app);
        final index = buildSearchIndex(app, data: data);

        // Jump to chip-hidden scheme 雾凇拼音 -> card is shown and marked, tags untouched.
        final wusong = index.firstWhere((e) => e.id == 'scheme:rime_ice');
        await wusong.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.byKey(const ValueKey('shelf-scheme-rime_ice')), findsOneWidget);
        expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
        expect(app.schemeLibraryTags, initialTags);
        expect(app.activeSchemeKey, initialScheme);

        // Jump to a non-current theme at the end -> marked, never applied.
        final customTheme = index.firstWhere((e) => e.name == '夜航（副本）');
        await customTheme.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.text('夜航（副本）'), findsOneWidget);
        expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
        expect(core.calls.where((c) => c.startsWith('apply')), isEmpty);

        // Jump to 减少动画 -> marked, value untouched.
        final motion = index.firstWhere((e) => e.name == '减少动画');
        await motion.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(app.reduceMotion, initialReduceMotion);

        // Open 编辑主题, make an unsaved edit, then jump to another theme field:
        // stays in editor without LeaveGuard prompt.
        final fontField = index.firstWhere(
          (e) => e.id == 'theme-field:p:pc.font.size',
        );
        await fontField.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.byType(ThemeEditorPage), findsOneWidget);
        expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);

        // Toggle a switch in the editor to make draft dirty.
        final switches = find.byType(AppSwitch);
        // Open a category with a switch if needed, or jump to 阴影 toggle.
        final shadowField = index.firstWhere(
          (e) => e.id == 'theme-field:p:pc.panel.shadow',
        );
        await shadowField.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.byType(ThemeEditorPage), findsOneWidget);
        expect(switches, findsWidgets);
        await tester.tap(switches.first);
        await _settle(tester);
        expect(
          tester
              .widget<AppButton>(find.widgetWithText(AppButton, '保存'))
              .onPress,
          isNotNull,
        );

        // Jumping to another theme field keeps edits and does NOT prompt.
        await fontField.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.text('保存对主题的修改？'), findsNothing);
        expect(find.byType(ThemeEditorPage), findsOneWidget);

        // Leaving 编辑主题 via App search triggers LeaveGuard.
        final leaveFuture = motion.open(SearchReveal.of(app).rootContext!, app);
        await _settle(tester);
        expect(find.text('保存对主题的修改？'), findsOneWidget);

        // Cancel keeps the editor open.
        await tester.tap(find.widgetWithText(AppButton, '取消'));
        await _settle(tester);
        await leaveFuture;
        expect(find.byType(ThemeEditorPage), findsOneWidget);

        // Second attempt: 放弃修改 leaves and completes the jump.
        final discardFuture = motion.open(
          SearchReveal.of(app).rootContext!,
          app,
        );
        await _settle(tester);
        expect(find.text('保存对主题的修改？'), findsOneWidget);
        await tester.tap(find.widgetWithText(AppButton, '放弃修改'));
        await _settle(tester);
        await discardFuture;
        expect(find.byType(ThemeEditorPage), findsNothing);
        expect(app.activePage, AppPage.settings);
      },
    );
  });

  group('编辑主题 search', () {
    testWidgets(
      'finds by synonym, category, choice name, highlights, and switches half keeping text',
      (tester) async {
        final (:app, :core) = await _pumpApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 900),
        );
        app.selectPage(AppPage.skin);
        await _settle(tester);
        unawaited(
          showThemeEditorDialog(
            tester.element(find.byType(SkinPage)),
            controller: app,
          ),
        );
        await _settle(tester);

        final searchField = find.byType(EditableText).first;

        // Synonym 弧度 finds 圆角 on PC AND shows 移动端还有 N 项 below.
        await tester.enterText(searchField, '弧度');
        await _settle(tester);
        final otherRow = find.byKey(const ValueKey('theme-search-other-half'));
        expect(otherRow, findsOneWidget);
        expect(find.textContaining('移动端还有'), findsOneWidget);

        // Tapping switches to mobile half and keeps the text 弧度!
        await tester.ensureVisible(otherRow);
        await _settle(tester);
        await tester.tap(otherRow);
        await _settle(tester);
        expect(find.textContaining('电脑端还有'), findsOneWidget);
        expect(
          find.descendant(
            of: otherRow,
            matching: find.byIcon(AppIcons.devices),
          ),
          findsOneWidget,
        );
        final editable = tester.widget<EditableText>(searchField);
        expect(editable.controller.text, '弧度');

        // Choice name 果冻 finds 按键特效 in mobile half and shows 果冻 caption.
        await tester.enterText(searchField, '果冻');
        await _settle(tester);
        expect(find.textContaining('果冻', findRichText: true), findsWidgets);

        // Category name 翻页按钮 finds PC paging fields via other-half row.
        await tester.enterText(searchField, '翻页按钮');
        await _settle(tester);
        expect(find.textContaining('电脑端还有'), findsOneWidget);

        await closeSubPages(app);
        await _settle(tester);
        expect(core.calls, isEmpty);
      },
    );
  });

  group('desktop AI shortcut search entries', () {
    testWidgets(
      'indexed on desktop with uiSettings, match synonyms, jump to row, and omitted without uiSettings or on mobile',
      (tester) async {
        for (final platform in const [
          BridgePlatform.macOs,
          BridgePlatform.windows,
          BridgePlatform.linux,
        ]) {
          final (:app, :core) = await _pumpApp(
            tester,
            platform: platform,
            size: const Size(1200, 900),
          );
          final index = buildSearchIndex(app);
          for (final label in const ['AI 润色与翻译', '边输边译', '边输边润色']) {
            final matching = index.where(
              (e) =>
                  e.group == SearchGroup.setting &&
                  e.name == label &&
                  e.path == '输入设置 › 输入与快捷键',
            );
            expect(
              matching.length,
              1,
              reason: '$platform missing setting search entry $label',
            );
          }

          // Synonyms match expected rows.
          List<String> settingNames(String query) => filterSearchEntries(
            index,
            query,
            isPhone: false,
            fromSkin: false,
          )
              .where((g) => g.group == SearchGroup.setting)
              .expand((g) => g.entries)
              .map((e) => e.name)
              .toList();

          expect(settingNames('边输边译'), contains('边输边译'));
          expect(settingNames('边输边润色'), contains('边输边润色'));
          expect(
            settingNames('快捷键'),
            containsAll(['AI 润色与翻译', '边输边译', '边输边润色']),
          );
          expect(
            settingNames('AI'),
            containsAll(['AI 润色与翻译', '边输边译', '边输边润色']),
          );
          expect(settingNames('翻译'), containsAll(['AI 润色与翻译', '边输边译']));
          expect(settingNames('润色'), containsAll(['AI 润色与翻译', '边输边润色']));

          // Omitted when uiSettings == null (same condition as desktop_settings.dart).
          app.uiSettings = null;
          final withoutUi = buildSearchIndex(app);
          expect(
            withoutUi.where(
              (e) =>
                  e.group == SearchGroup.setting &&
                  const {'AI 润色与翻译', '边输边译', '边输边润色'}.contains(e.name),
            ),
            isEmpty,
            reason: '$platform must omit AI shortcut entries when uiSettings is null',
          );

          await tester.pumpWidget(const SizedBox.shrink());
          RustLib.dispose();
        }

        // Omitted on mobile platforms.
        for (final platform in const [
          BridgePlatform.android,
          BridgePlatform.ios,
        ]) {
          final (:app, :core) = await _pumpApp(tester, platform: platform);
          final index = buildSearchIndex(app);
          expect(
            index.where(
              (e) =>
                  e.group == SearchGroup.setting &&
                  const {'AI 润色与翻译', '边输边译', '边输边润色'}.contains(e.name),
            ),
            isEmpty,
            reason: '$platform must omit desktop AI shortcut entries',
          );
          final embeddedHits = filterSearchEntries(
            index,
            '内嵌',
            isPhone: true,
            fromSkin: false,
          ).expand((g) => g.entries).where((e) => e.name == AppStrings.embedded);
          expect(
            embeddedHits.map((e) => e.path),
            ['输入设置 › 输入与候选'],
            reason: '$platform must index 嵌入模式 under 输入与候选',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          RustLib.dispose();
        }
      },
    );
  });

  group('exhaustive index jump on every platform', () {
    for (final platform in BridgePlatform.values) {
      testWidgets('every index entry reaches and marks its target on $platform', (
        tester,
      ) async {
        final (:app, :core) = await _pumpApp(
          tester,
          platform: platform,
          setUp: (app, _) {
            // Hide 拼音 chip to prove hidden schemes are still revealed.
            app.schemeLibraryTags
              ..clear()
              ..addAll(const {
                SchemeLibraryTag.jiandao,
                SchemeLibraryTag.builtin,
                SchemeLibraryTag.mine,
              });
          },
        );

        final data = await loadSearchCatalogData(app);
        final entries = buildSearchIndex(app, data: data);
        expect(entries, isNotEmpty);

        // Verify all 5 groups are represented on every platform.
        for (final group in SearchGroup.values) {
          expect(
            entries.any((e) => e.group == group),
            isTrue,
            reason: '$platform missing group ${group.label}',
          );
        }

        final screen = Offset.zero & tester.view.physicalSize;
        final initialScheme = app.activeSchemeKey;
        final initialTags = Set<SchemeLibraryTag>.of(app.schemeLibraryTags);

        for (final entry in entries) {
          final openContext = SearchReveal.of(app).rootContext!;
          await entry.open(openContext, app);
          await _settle(tester, 6);

          if (entry.group == SearchGroup.page) {
            expect(
              find.text(entry.name),
              findsWidgets,
              reason: '$platform page entry ${entry.id} (${entry.name}) not shown',
            );
          } else {
            final mark = find.byKey(const ValueKey('search-mark-active'));
            expect(
              mark,
              findsOneWidget,
              reason:
                  '$platform entry ${entry.id} (${entry.name}) did not mark its target',
            );
            final rect = tester.getRect(mark);
            expect(
              rect.overlaps(screen),
              isTrue,
              reason:
                  '$platform entry ${entry.id} (${entry.name}) marked off-screen: $rect vs $screen',
            );
          }
          // Let the 1.5 s mark expire cleanly before the next entry.
          await tester.pump(const Duration(milliseconds: 1600));
        }

        await closeSubPages(app);
        await _settle(tester);
        expect(core.calls.where((c) => c.startsWith('apply')), isEmpty);
        expect(app.activeSchemeKey, initialScheme);
        expect(app.schemeLibraryTags, initialTags);
      });
    }
  });

  testWidgets('searching 字重 finds and leads to the 字重 row in 调整输入主题', (
    tester,
  ) async {
    final (:app, :core) = await _pumpApp(
      tester,
      platform: BridgePlatform.windows,
    );
    app.selectPage(AppPage.input);
    await _settle(tester);

    final data = await loadSearchCatalogData(app);
    final entries = buildSearchIndex(app, data: data);
    final sections = filterSearchEntries(
      entries,
      '字重',
      isPhone: false,
      fromSkin: false,
    );
    expect(sections, isNotEmpty);
    expect(sections.first.group, SearchGroup.setting);
    final entry = sections.first.entries.first;
    expect(entry.id, 'setting:skin:theme:字重');
    expect(entry.path, '皮肤与键盘 › 调整输入主题');

    final openContext = SearchReveal.of(app).rootContext!;
    await entry.open(openContext, app);
    await _settle(tester, 6);

    expect(app.activePage, AppPage.skin);
    final mark = find.byKey(const ValueKey('search-mark-active'));
    expect(mark, findsOneWidget);
    final host = find.ancestor(of: mark, matching: find.byType(SearchMark));
    expect(tester.widget<SearchMark>(host).label, '字重');
    expect(find.descendant(of: host, matching: find.text('字重')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1600));
  });

  for (final platform in const [BridgePlatform.macOs, BridgePlatform.ios]) {
    testWidgets(
      'search index includes 更新频道 and excludes removed 客户端版本线 / Exact on $platform',
      (tester) async {
        final (:app, :core) = await _pumpApp(tester, platform: platform);
        final data = await loadSearchCatalogData(app);
        final entries = buildSearchIndex(app, data: data);
        expect(
          entries.any((e) => e.name == '更新频道'),
          isTrue,
          reason: '$platform should index 更新频道',
        );
        expect(
          entries.any(
            (e) =>
                e.name.contains('版本线') ||
                e.keywords.any((k) => k.toLowerCase().contains('exact')),
          ),
          isFalse,
          reason: '$platform must not index 客户端版本线 or Exact',
        );
      },
    );
  }
}
