import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/search/app_search.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_view.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart' show Slider;

import '../market_fixture.dart';

class _PerfCounts {
  const _PerfCounts({
    required this.rebuilds,
    required this.layouts,
    required this.paints,
  });

  final int rebuilds;
  final int layouts;
  final int paints;

  String format() => 'rebuilds=$rebuilds layouts=$layouts paints=$paints';
}

const _frameworkTimelinePhases = {
  'BUILD',
  'LAYOUT',
  'PAINT',
  'COMPOSITING BITS',
  'SEMANTICS',
  'FINALIZE TREE',
  'Animate',
  'Frame',
  'Build',
  'Layout',
  'Paint',
};

Future<_PerfCounts> _measure(Future<void> Function() action) async {
  var rebuilds = 0;
  var paints = 0;
  final prevRebuild = debugOnRebuildDirtyWidget;
  final prevPaint = debugOnProfilePaint;
  final prevProfileLayouts = debugProfileLayoutsEnabled;
  final prevCollection = FlutterTimeline.debugCollectionEnabled;

  debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
    rebuilds++;
  };
  debugOnProfilePaint = (RenderObject ro) {
    paints++;
  };
  debugProfileLayoutsEnabled = true;
  FlutterTimeline.debugCollectionEnabled = true;
  FlutterTimeline.debugReset();

  try {
    await action();
    final timings = FlutterTimeline.debugCollect();
    var layouts = 0;
    for (final block in timings.timedBlocks) {
      if (!_frameworkTimelinePhases.contains(block.name)) {
        layouts++;
      }
    }
    return _PerfCounts(rebuilds: rebuilds, layouts: layouts, paints: paints);
  } finally {
    debugOnRebuildDirtyWidget = prevRebuild;
    debugOnProfilePaint = prevPaint;
    debugProfileLayoutsEnabled = prevProfileLayouts;
    FlutterTimeline.debugCollectionEnabled = prevCollection;
  }
}

List<MarketSeedItem> _generate200MarketThemes() {
  final base = prototypeThemeSeeds();
  return [
    for (var i = 0; i < 200; i++)
      () {
        final seed = base[i % base.length];
        return MarketSeedItem(
          backingThemeId: seed.backingThemeId,
          item: makeMarketTheme(
            id: 'perf-t-${i.toString().padLeft(3, '0')}',
            name: '${seed.item.name} #${i + 1}',
            authorId: seed.item.author.id,
            authorName: seed.item.author.name,
            description: seed.item.description,
            downloadCount: 2500 - i * 10,
            likeCount: 500 - i * 2,
          ),
        );
      }(),
  ];
}

class _PerfCore extends MarketCore {
  _PerfCore({int userWordCount = 2000})
    : _userWords = List.generate(
        userWordCount,
        (i) => UserWordDto(
          id: i + 1,
          word: '测试词条$i',
          code: 'cs${(i % 9000 + 1000).toString()}',
        ),
      ),
      super(themeSeeds: _generate200MarketThemes(), pageSize: 40);

  final List<UserWordDto> _userWords;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListUserWords => Future.value(_userWords),
        #crateApiCoreCompareUserWords => Future.value([
          for (final w in _userWords)
            UserWordComparisonDto(
              entry: w,
              status: 'new',
              words: const [],
              codes: const [],
            ),
        ]),
        #crateApiCoreSetSchemaSwitch => Future.value(
          [
            for (final (name, title, off, on) in const [
              ('ascii_mode', '中英文', '中文', '西文'),
              ('full_shape', '全半角', '半角', '全角'),
              ('traditional', '简繁', '简体', '繁體'),
            ])
              SchemaSwitchDto(
                schemaId: 'keytao',
                name: name,
                states: [off, on],
                options: const [],
                value: invocation.namedArguments[#name] == name
                    ? invocation.namedArguments[#value] as int
                    : 0,
                title: title,
                toggle: false,
              ),
          ],
        ),
        #crateApiCoreGetCloudPredictionSettings => Future.value(
          const CloudPredictionSettingsDto(
            enabled: false,
            composing: false,
            trigger: CloudPredictionTriggerDto.auto,
            delayMs: 300,
            digitSelect: false,
            contextChars: 64,
          ),
        ),
        #crateApiCoreSetAndroidInputSettings => Future.value(
          const AndroidImeInputSettingsDto(
            hapticsEnabled: true,
            hapticIntensity: 42,
            enterKeyBehavior: 'system',
            keyPreviewEnabled: true,
            longPressDelayMs: 300,
            keyboardHeightScale: 100,
            deleteSpeed: 'standard',
            englishMode: 'ascii',
            embeddedComposition: false,
            backspaceGestureMode: 'immediate',
            keyboardHeightDp: 266,
            candidateBarHeightDp: 52,
            swipeThresholdDp: 34,
            keySoundEnabled: true,
            keySoundVolume: 100,
            keyHintVisible: false,
            mnemonicHintsEnabled: false,
            flickKeysEnabled: true,
            numberRowEnabled: false,
            candidateFontScale: 1,
            doubleSpacePeriodEnabled: true,
            symbolAutoReturn: false,
            phrases: ['谢谢', '好的'],
            clipboardHistoryEnabled: true,
            clipboardHistoryLimit: 50,
            clipboardSuggestionEnabled: true,
            clipboardSuggestionTimeoutSec: 30,
            clipboardReturnAfterPaste: true,
            clipboardHideSensitive: true,
            floatingPortraitEnabled: false,
            floatingPortraitScale: 88,
            floatingLandscapeEnabled: true,
            floatingLandscapeScale: 72,
            configPath: '/nowhere/keyboard.yaml',
            message: '',
          ),
        ),
        #crateApiCoreCheckAppUpdate => Future.value(
          const AppUpdateDto(
            hasUpdate: false,
            latestVersion: '3.0.4',
            currentVersion: '3.0.4',
            releaseUrl: '',
          ),
        ),
        _ => super.noSuchMethod(invocation),
      };
}

class _PerfController extends MarketController {
  _PerfController(super.platform, _PerfCore super.core) {
    cloudPredictionSettings = const CloudPredictionSettingsDto(
      enabled: false,
      composing: false,
      trigger: CloudPredictionTriggerDto.auto,
      delayMs: 300,
      digitSelect: false,
      contextChars: 64,
    );
  }

  /// Simulates a download progress tick (same notification path as bridge event).
  void simulateDownloadProgressTick(int percent) {
    receiveInstallProgressForTest(
      InstallProgressDto(
        stage: 'downloading',
        percent: percent,
        message: '正在下载 $percent%',
      ),
    );
  }

  /// Simulates a no-op live status poll returning identical values.
  Future<void> simulateNoOpStatusPoll() => refreshLiveSchemaSwitchesForTest();

  /// Simulates a schema switch toggle update.
  void simulateSchemaSwitchToggle() {
    if (schemaSwitches.isEmpty) return;
    final first = schemaSwitches.first;
    schemaSwitches = [
      SchemaSwitchDto(
        schemaId: first.schemaId,
        name: first.name,
        states: first.states,
        options: first.options,
        value: first.value == 0 ? 1 : 0,
        title: first.title,
        toggle: first.toggle,
      ),
      ...schemaSwitches.skip(1),
    ];
    notifyListeners();
  }
}

Future<void> _settle(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

ScrollPosition? _activeScrollPosition(WidgetTester tester) {
  final scaffolds = find.byType(PageScaffold).hitTestable();
  if (scaffolds.evaluate().isEmpty) return null;
  final scrollables = find.descendant(
    of: scaffolds.last,
    matching: find.byType(Scrollable),
  );
  if (scrollables.evaluate().isEmpty) return null;
  return tester.state<ScrollableState>(scrollables.first).position;
}

void main() {
  final results = <String, _PerfCounts>{};

  tearDownAll(() {
    if (results.isEmpty) return;
    final buf = StringBuffer('\n=== APP PERF HARNESS SUMMARY ===\n');
    buf.writeln('| Scenario | Rebuilds | Layouts | Paints |');
    buf.writeln('|---|---:|---:|---:|');
    for (final entry in results.entries) {
      buf.writeln(
        '| ${entry.key} | ${entry.value.rebuilds} | ${entry.value.layouts} | ${entry.value.paints} |',
      );
    }
    stdout.writeln(buf.toString());
  });

  for (final (label, size, platform) in const [
    ('390', Size(390, 844), BridgePlatform.ios),
    ('1200', Size(1200, 820), BridgePlatform.macOs),
  ]) {
    final pages = [
      AppPage.input,
      AppPage.skin,
      AppPage.market,
      AppPage.library,
      AppPage.ai,
      AppPage.settings,
      if (platform != BridgePlatform.ios) AppPage.about,
    ];

    testWidgets('perf harness @$label', (tester) async {
      final core = _PerfCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      const windowChannel = MethodChannel('ink.rea.keytao/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        (call) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowChannel,
          null,
        ),
      );

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);

      final c = _PerfController(platform, core);
      addTearDown(c.dispose);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: platform,
          scheme: UiColorSchemeDto.light,
          home: AppShell(controller: c),
        ),
      );
      await _settle(tester, frames: 12);

      // 1. Page changes across all main pages.
      for (final target in [...pages.skip(1), AppPage.input]) {
        final from = c.activePage.id;
        final counts = await _measure(() async {
          c.selectPage(target);
          await _settle(tester, frames: 8);
        });
        results['$label:page:$from->${target.id}'] = counts;
      }

      // 2. Scroll each main page.
      for (final page in pages) {
        c.selectPage(page);
        await _settle(tester, frames: 8);
        final pos = _activeScrollPosition(tester);
        if (pos == null) continue;
        final targetOffset = pos.maxScrollExtent > 0
            ? (pos.maxScrollExtent < 300 ? pos.maxScrollExtent : 300.0)
            : 0.0;
        if (targetOffset > 0) {
          final counts = await _measure(() async {
            for (var step = 1; step <= 5; step++) {
              pos.jumpTo(targetOffset * step / 5);
              await tester.pump(const Duration(milliseconds: 16));
            }
          });
          results['$label:scroll:${page.id}'] = counts;
          pos.jumpTo(0);
          await _settle(tester, frames: 2);
        }
      }

      // 3. Download progress tick while viewing different main pages.
      c.installingSchemeKey = 'keytao';
      c.simulateDownloadProgressTick(1);
      await _settle(tester, frames: 4);
      for (final page in [AppPage.input, AppPage.skin, AppPage.market, AppPage.settings]) {
        c.selectPage(page);
        await _settle(tester, frames: 6);
        final counts = await _measure(() async {
          c.simulateDownloadProgressTick(42);
          await tester.pump(const Duration(milliseconds: 16));
          c.simulateDownloadProgressTick(43);
          await tester.pump(const Duration(milliseconds: 16));
        });
        results['$label:download_tick:${page.id}'] = counts;
      }
      c.installingSchemeKey = null;
      c.installProgress = null;
      c.progress = '';
      c.installFraction = null;

      // 4. Status poll tick returning identical values while viewing each main page.
      for (final page in [AppPage.input, AppPage.skin, AppPage.market, AppPage.settings, AppPage.ai]) {
        c.selectPage(page);
        await _settle(tester, frames: 6);
        final counts = await _measure(() async {
          await c.simulateNoOpStatusPoll();
          await tester.pump(const Duration(milliseconds: 16));
          await c.simulateNoOpStatusPoll();
          await tester.pump(const Duration(milliseconds: 16));
        });
        results['$label:status_poll:${page.id}'] = counts;
      }

      // 5. Switch toggle on InputPage (schema switch) and SettingsPage.
      c.selectPage(AppPage.input);
      await _settle(tester, frames: 6);
      results['$label:switch:input'] = await _measure(() async {
        c.simulateSchemaSwitchToggle();
        await tester.pump(const Duration(milliseconds: 16));
      });

      c.selectPage(AppPage.settings);
      await _settle(tester, frames: 6);
      final settingsSwitch = find.byType(AppSwitch).hitTestable();
      if (settingsSwitch.evaluate().isNotEmpty) {
        results['$label:switch:settings'] = await _measure(() async {
          await tester.tap(settingsSwitch.first);
          await _settle(tester, frames: 4);
        });
      }

      // 6. Typing in Market search field.
      c.selectPage(AppPage.market);
      await _settle(tester, frames: 8);
      final marketSearch = find.byKey(const ValueKey('market-search-field'));
      if (marketSearch.evaluate().isNotEmpty) {
        final editable = find.descendant(
          of: marketSearch,
          matching: find.byType(EditableText),
        );
        if (editable.evaluate().isNotEmpty) {
          results['$label:search:market'] = await _measure(() async {
            await tester.enterText(editable.first, '青');
            await tester.pump(const Duration(milliseconds: 16));
            await tester.enterText(editable.first, '青瓷');
            await tester.pump(const Duration(milliseconds: 350));
          });
          await tester.enterText(editable.first, '');
          await tester.pump(const Duration(milliseconds: 350));
        }
      }

      // 7. Typing in App Search dialog.
      c.selectPage(AppPage.input);
      await _settle(tester, frames: 4);
      final ctx = tester.element(find.byType(AppShell));
      unawaited(showAppSearch(ctx, c));
      await _settle(tester, frames: 6);
      final searchEditable = find.byType(EditableText).last;
      results['$label:search:app'] = await _measure(() async {
        await tester.enterText(searchEditable, '主');
        await tester.pump(const Duration(milliseconds: 16));
        await tester.enterText(searchEditable, '主题');
        await tester.pump(const Duration(milliseconds: 16));
      });
      Navigator.of(ctx).pop();
      await _settle(tester, frames: 4);

      // 8. Moving a slider in the Theme Editor.
      c.selectPage(AppPage.skin);
      await _settle(tester, frames: 8);
      unawaited(showThemeEditorDialog(ctx, controller: c));
      await _settle(tester, frames: 10);
      final sliders = find.byType(Slider).hitTestable();
      if (sliders.evaluate().isNotEmpty) {
        final sliderCenter = tester.getCenter(sliders.first);
        final sliderBox = tester.getRect(sliders.first);
        results['$label:slider:theme_editor'] = await _measure(() async {
          final gesture = await tester.startGesture(sliderCenter);
          for (var step = 1; step <= 4; step++) {
            await gesture.moveTo(
              Offset(
                sliderBox.left + sliderBox.width * (0.2 + step * 0.15),
                sliderCenter.dy,
              ),
            );
            await tester.pump(const Duration(milliseconds: 90));
          }
          await gesture.up();
          await _settle(tester, frames: 4);
        });
      }
      Navigator.of(ctx).pop();
      await _settle(tester, frames: 4);

      // 9. UserWordsPage with 2000 words: no-op live poll while open.
      unawaited(openUserWords(ctx, c, schemeKey: 'keytao'));
      await _settle(tester, frames: 8);
      results['$label:status_poll:user_words'] = await _measure(() async {
        await c.simulateNoOpStatusPoll();
        await tester.pump(const Duration(milliseconds: 16));
        await c.simulateNoOpStatusPoll();
        await tester.pump(const Duration(milliseconds: 16));
      });
      Navigator.of(ctx).pop();
      await _settle(tester, frames: 4);

      // Regression budgets: generous headroom above measured post-optimization
      // counts so tests stay deterministic and non-flaky while catching any
      // return to global notifyListeners() fan-out or full-page drag rebuilds.
      expect(
        results['$label:download_tick:skin']!.rebuilds,
        lessThan(100),
        reason: 'download progress ticks must not rebuild SkinPage',
      );
      expect(
        results['$label:download_tick:market']!.rebuilds,
        lessThan(100),
        reason: 'download progress ticks must not rebuild MarketPage',
      );
      expect(
        results['$label:download_tick:settings']!.rebuilds,
        lessThan(100),
        reason: 'download progress ticks must not rebuild SettingsPage',
      );
      expect(
        results['$label:status_poll:ime']!.rebuilds,
        lessThan(100),
        reason: 'unrelated status polls must not rebuild InputPage',
      );
      expect(
        results['$label:status_poll:skin']!.rebuilds,
        lessThan(100),
        reason: 'unrelated status polls must not rebuild SkinPage',
      );
      expect(
        results['$label:status_poll:market']!.rebuilds,
        lessThan(100),
        reason: 'unrelated status polls must not rebuild MarketPage',
      );
      expect(
        results['$label:status_poll:ai']!.rebuilds,
        lessThan(100),
        reason: 'unrelated status polls must not rebuild AiPage',
      );
      expect(
        results['$label:status_poll:user_words']!.rebuilds,
        lessThan(120),
        reason: 'unrelated status polls must not rebuild UserWordsPage rows',
      );
      expect(
        results['$label:slider:theme_editor']!.rebuilds,
        lessThan(label == '1200' ? 2200 : 4800),
        reason: 'theme editor live drag must only rebuild the preview stage',
      );

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });
  }

  test('ThemeView defers plain resolution until field values are read', () {
    var resolves = 0;
    final source = <String, dynamic>{
      'pc': {
        'font': {'size': 20},
      },
      'mobile': {
        'keyboard': {'backgroundOpacity': 0.8},
      },
    };
    final clone = copyJson(source);
    (clone['pc'] as Map)['font']['size'] = 14;
    expect((source['pc'] as Map)['font']['size'], 20);

    final view = ThemeView(source, 'light', ({
      required Map<String, dynamic> source,
      required bool dark,
    }) {
      resolves++;
      return {
        'font': {'size': (source['pc'] as Map?)?['font']?['size'] ?? 16},
        'ui': {'accentColor': '#3B73D9'},
      };
    });
    expect(view.look['font']['size'], 20);
    expect(resolves, 1, reason: 'live drag only reads look, not _plain');
    expect(view.value('common.accentColor', mobile: false), '#3B73D9');
    expect(resolves, 2, reason: 'reading field value computes _plain lazily');
    expect(view.value('common.accentColor', mobile: false), '#3B73D9');
    expect(resolves, 2, reason: '_plain is cached after first read');
  });
}
