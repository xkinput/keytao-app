import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/components/masonry.dart' show MasonryLayout;
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_view.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'scheme_menu.dart';
import 'screenshots/shots.dart' show loadShotFonts;
import 'view_fixture.dart';

class _LiveController extends ViewController {
  _LiveController([super.platform = BridgePlatform.ios]);

  final List<String> calls = [];

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }

  @override
  Future<bool> activateSchemePackage(String schemeKey) async {
    calls.add('activate:$schemeKey');
    return true;
  }

  @override
  Future<bool> installSchemePackage(String schemeKey) async {
    calls.add('install:$schemeKey');
    return true;
  }

  @override
  Future<bool> updateSchemePackage(String schemeKey) async {
    calls.add('update:$schemeKey');
    return true;
  }

  @override
  Future<void> selectScheme(String schemeKey) async {
    calls.add('select:$schemeKey');
    scheme = schemeKey;
    notifyListeners();
  }
}

Future<void> _pumpShell(
  WidgetTester tester,
  _LiveController c, {
  required Size size,
  double textScale = 1.0,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: AppShell(controller: c),
    ),
  );
  await settle(tester);
}

Future<void> _pumpCard(
  WidgetTester tester,
  _LiveController c,
  SchemeView Function(BuildContext) view, {
  double width = 174,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: FScaffold(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SchemeCard(controller: c, view: view),
            ),
          ),
        ),
      ),
    ),
  );
  await settle(tester);
}

int _columnCount(WidgetTester tester) {
  final shelf = find.byKey(const ValueKey('scheme-shelf'));
  final masonry = find.descendant(
    of: shelf,
    matching: find.byType(MasonryLayout),
  );
  expect(masonry, findsOneWidget);
  return tester.widget<MasonryLayout>(masonry).columns;
}

List<SchemeCard> _orderedCards(WidgetTester tester) => tester
    .widgetList<SchemeCard>(
      find.descendant(
        of: find.byKey(const ValueKey('scheme-shelf')),
        matching: find.byType(SchemeCard),
      ),
    )
    .toList();

void main() {
  setUpAll(loadShotFonts);

  group('columns and row alignment', () {
    const cases = [
      (size: Size(320, 844), scale: 1.0, cols: 1, name: '320 @1.0'),
      (size: Size(360, 844), scale: 1.0, cols: 2, name: '360 @1.0'),
      (size: Size(375, 844), scale: 1.0, cols: 2, name: '375 @1.0'),
      (size: Size(390, 844), scale: 1.0, cols: 2, name: '390 @1.0'),
      (size: Size(390, 844), scale: 1.3, cols: 1, name: '390 @1.3'),
      (size: Size(390, 844), scale: 2.0, cols: 1, name: '390 @2.0'),
      (size: Size(844, 390), scale: 1.0, cols: 2, name: 'landscape 844x390 @1.0'),
      (size: Size(1024, 768), scale: 1.0, cols: 3, name: 'tablet 1024 @1.0'),
      (size: Size(1024, 768), scale: 1.3, cols: 2, name: 'tablet 1024 @1.3'),
      (size: Size(1024, 768), scale: 2.0, cols: 1, name: 'tablet 1024 @2.0'),
    ];

    for (final tc in cases) {
      testWidgets('touch ${tc.name}: ${tc.cols} columns, aligned rows, first row matches order', (
        tester,
      ) async {
        final c = _LiveController(BridgePlatform.ios)
          ..installedPackages = const [
            InstalledPackageDto(
              schemeKey: 'keytao',
              version: '2026.09.26',
              active: true,
              hasPackageZip: true,
            ),
            InstalledPackageDto(
              schemeKey: 'local-git-moran',
              source: 'git',
              displayName: '魔然',
              version: '2026.11.02',
              active: false,
              hasPackageZip: true,
              git: GitSchemeConfigDto(
                repoUrl: 'https://github.com/rimeinn/rime-moran',
                mode: 'release',
              ),
            ),
            InstalledPackageDto(
              schemeKey: 'xmjd',
              version: '2026.11.30',
              active: false,
              hasPackageZip: true,
            ),
            InstalledPackageDto(
              schemeKey: 'txjx',
              version: '2026.12.02',
              active: false,
              hasPackageZip: true,
            ),
          ]
          ..schemeUpdates = const [
            SchemeUpdateDto(
              schemeKey: 'local-git-moran',
              installedVersion: '2026.11.02',
              latestVersion: '2026.12.21',
              hasUpdate: true,
            ),
          ];
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: tc.size, textScale: tc.scale);
        expect(tester.takeException(), isNull);
        expect(_columnCount(tester), tc.cols);

        final cards = _orderedCards(tester);
        expect(cards.length, greaterThanOrEqualTo(tc.cols * 2));
        final rects = [
          for (final card in cards) tester.getRect(find.byWidget(card)),
        ];

        // First row holds the first `cols` schemes in left-to-right order.
        for (var i = 0; i < tc.cols; i++) {
          expect(rects[i].top, closeTo(rects[0].top, 0.5));
          if (i > 0) {
            expect(rects[i].left, greaterThan(rects[i - 1].right));
          }
        }
        // Every card in the same row has the same height.
        final rows = <int, List<Rect>>{};
        for (final r in rects) {
          final rowKey = r.top.round();
          (rows[rowKey] ??= []).add(r);
        }
        for (final row in rows.values) {
          final firstH = row.first.height;
          for (final r in row) {
            expect(r.height, closeTo(firstH, 0.5));
          }
        }
      });
    }

    testWidgets('360, 375 and 390 show longest names and 2026.12.21 without clipping', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.ios)
        ..schemeLibraryTags.addAll(SchemeLibraryTag.values)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            version: '2026.12.21',
            active: false,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'txjx',
            version: '2026.12.21',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..wanxiang = const AddonStatusDto(
          installed: true,
          deployed: true,
          version: '2026.12.21',
          variant: 'base',
          englishAvailable: false,
        );
      addTearDown(c.dispose);
      for (final width in [360.0, 375.0, 390.0]) {
        await _pumpShell(tester, c, size: Size(width, 2400));
        expect(tester.takeException(), isNull, reason: 'width=$width');
        expect(_columnCount(tester), 2, reason: 'width=$width');
        for (final text in ['万象拼音·基础版', '星猫键道·顶功', 'Easy English', '2026.12.21']) {
          final finder = find.descendant(
            of: find.byKey(const ValueKey('scheme-shelf')),
            matching: find.text(text),
          );
          expect(finder, findsWidgets, reason: '$text at $width');
          final rp = tester.renderObject<RenderParagraph>(
            find.descendant(of: finder.first, matching: find.byType(RichText)),
          );
          expect(rp.didExceedMaxLines, isFalse, reason: '$text cut at $width');
        }
      }
    });

    testWidgets('pointer PC columns adapt at 900, 1000, 1200, 1280, 1440 without cutting', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.macOs)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'local-git-moran',
            source: 'git',
            displayName: '魔然',
            version: '2026.11.02',
            active: false,
            hasPackageZip: true,
            git: GitSchemeConfigDto(
              repoUrl: 'https://github.com/rimeinn/rime-moran',
              mode: 'release',
            ),
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            version: '2026.11.30',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..schemeUpdates = const [
          SchemeUpdateDto(
            schemeKey: 'local-git-moran',
            installedVersion: '2026.11.02',
            latestVersion: '2026.12.21',
            hasUpdate: true,
          ),
        ]
        ..wanxiang = const AddonStatusDto(
          installed: true,
          deployed: true,
          version: '2026.12.01',
          variant: 'base',
          englishAvailable: false,
        );
      addTearDown(c.dispose);
      for (final (width, minCols, maxCols) in const [
        (900.0, 2, 2),
        (1000.0, 2, 3),
        (1200.0, 3, 3),
        (1280.0, 3, 4),
        (1440.0, 4, 4),
      ]) {
        await _pumpShell(tester, c, size: Size(width, 1600));
        expect(tester.takeException(), isNull, reason: 'width=$width');
        final cols = _columnCount(tester);
        expect(cols, inInclusiveRange(minCols, maxCols), reason: 'width=$width');
        // Check 魔然 buttons + 可更新 on one line.
        final moran = schemeCard('local-git-moran');
        final upd = tester.getRect(
          find.descendant(of: moran, matching: find.widgetWithText(AppButton, '更新')),
        );
        final use = tester.getRect(
          find.descendant(of: moran, matching: find.widgetWithText(AppButton, '使用')),
        );
        final badge = tester.getRect(
          find.descendant(of: moran, matching: find.byType(StatusBadge)),
        );
        expect((upd.center.dy - badge.center.dy).abs(), lessThan(2), reason: 'width=$width');
        expect((use.center.dy - badge.center.dy).abs(), lessThan(2), reason: 'width=$width');
        for (final name in ['万象拼音·基础版', '星猫键道·顶功']) {
          final rp = tester.renderObject<RenderParagraph>(
            find.descendant(
              of: find.descendant(
                of: find.byKey(const ValueKey('scheme-shelf')),
                matching: find.text(name),
              ),
              matching: find.byType(RichText),
            ),
          );
          expect(rp.didExceedMaxLines, isFalse, reason: '$name cut at $width');
        }
        // At 1200 both versions fit; at 1440 (4 cols) falls back to new version cleanly, never cut.
        final captionFinder = find.descendant(
          of: moran,
          matching: find.textContaining('2026.12.21'),
        );
        expect(captionFinder, findsOneWidget, reason: 'moran caption at $width');
        final captionRp = tester.renderObject<RenderParagraph>(
          find.descendant(of: captionFinder, matching: find.byType(RichText)),
        );
        expect(captionRp.didExceedMaxLines, isFalse, reason: 'moran caption cut at $width');
        if (width == 1440.0) {
          expect(
            find.descendant(of: moran, matching: find.text('2026.12.21')),
            findsOneWidget,
          );
        } else if (width == 1200.0) {
          expect(
            find.descendant(of: moran, matching: find.text('2026.11.02 → 2026.12.21')),
            findsOneWidget,
          );
        }
      }
    });

    testWidgets('single column on large text uses one-line min height (>= 44 + padding)', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.ios)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'txjx',
            version: '2026.12.02',
            active: false,
            hasPackageZip: true,
          ),
        ];
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(390, 844), textScale: 1.3);
      expect(_columnCount(tester), 1);
      final keytaoH = tester.getSize(find.byKey(const ValueKey('shelf-scheme-keytao'))).height;
      // One line of 15/19 + one line of 12/16 at 1.3x + 16 pad = 61.5 (>= 60, < 86.2).
      expect(keytaoH, greaterThanOrEqualTo(60));
      expect(keytaoH, lessThan(70));
    });
  });

  group('compact card rules 5 and 6', () {
    testWidgets('subline precedence table and icon button selection', (tester) async {
      final c = _LiveController(BridgePlatform.ios);
      addTearDown(c.dispose);
      final fired = <String>[];
      SchemeAction act(String label, IconData icon, {bool busy = false}) => (
        label: label,
        icon: icon,
        busy: busy,
        onPress: busy ? null : () => fired.add(label),
      );

      // 1. Running job wins over error, inUse, warning, caption; name on 1 line.
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'txjx',
          name: '万象拼音·基础版',
          version: '2026.12.02',
          inUse: true,
          job: const (label: '下载中', value: 0.42),
          badges: const [
            inUseBadge,
            (label: '部署失败', tone: Tone.error, icon: null),
            updateBadge,
          ],
          errors: const ['部署失败：缺少词典'],
          actions: [act('取消', AppIcons.x)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('下载中'), findsOneWidget);
      expect(find.text('42%'), findsOneWidget);
      expect(tester.getSize(find.byType(SchemeCard)).height, closeTo(70, 0.5));
      expect(find.text('部署失败'), findsNothing);
      expect(find.text('使用中'), findsNothing);
      expect(tester.widget<Text>(find.text('万象拼音·基础版')).maxLines, 1);
      expect(find.byIcon(AppIcons.x), findsOneWidget);

      // 2. Failed job with error badge wins over inUse/warning/caption.
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'flypy',
          name: '小鹤双拼',
          version: '2026.12.02',
          inUse: true,
          badges: const [
            inUseBadge,
            (label: '部署失败', tone: Tone.error, icon: null),
            updateBadge,
          ],
          errors: const ['部署失败：缺少词典'],
          actions: [act('部署', AppIcons.playerPlay)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('部署失败'), findsOneWidget);
      expect(find.text('使用中'), findsNothing);
      expect(find.text('可更新'), findsNothing);

      // 3. Failed job without error badge shows fixed word 失败.
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'mint',
          name: '薄荷拼音',
          version: '2026.12.02',
          badges: const [updateBadge],
          errors: const ['下载校验失败'],
          actions: [act('下载', AppIcons.download)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('可更新'), findsNothing);

      // 4. releaseError alone is NOT a failed job: hides nothing on card, shown in sheet.
      c.scheme = 'keytao';
      c.releaseError = '检查更新失败：超时';
      await _pumpCard(
        tester,
        c,
        (_) => const SchemeView(
          schemeKey: 'keytao',
          name: '键道6',
          version: '2026.09.26',
          inUse: true,
          badges: [inUseBadge],
          errors: ['检查更新失败：超时'],
          menu: [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('使用中'), findsOneWidget);
      expect(find.text('失败'), findsNothing);
      expect(find.text('检查更新失败：超时'), findsNothing);
      await tester.tap(find.text('键道6'));
      await settle(tester);
      expect(find.text('检查更新失败：超时'), findsOneWidget);
      await closeMenu(tester);
      c.releaseError = null;

      // 5. 使用中 wins over warning badge and caption; no action -> no icon button.
      await _pumpCard(
        tester,
        c,
        (_) => const SchemeView(
          schemeKey: 'keytao',
          name: '键道6',
          version: '2026.09.26',
          inUse: true,
          badges: [inUseBadge, updateBadge],
          menu: [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('使用中'), findsOneWidget);
      expect(find.text('可更新'), findsNothing);
      expect(find.byType(Icon), findsNothing);

      // 6. Warning badge wins over other badges and caption; icon button is LAST action (使用).
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'moran',
          name: '魔然',
          version: '2026.11.02',
          nextVersion: '2026.12.21',
          origin: 'Git',
          badges: [conversionBadge(converted: true), updateBadge],
          actions: [
            act('更新', AppIcons.circleArrowUp),
            act('使用', AppIcons.playerPlay),
          ],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('可更新'), findsOneWidget);
      expect(find.text('已转换'), findsNothing);
      expect(find.byIcon(AppIcons.playerPlay), findsOneWidget);
      expect(find.byIcon(AppIcons.circleArrowUp), findsNothing);

      // 7. 更新 is icon button when it is the only action.
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'keytao',
          name: '键道6',
          inUse: true,
          badges: const [inUseBadge, updateBadge],
          actions: [act('更新', AppIcons.circleArrowUp)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.byIcon(AppIcons.circleArrowUp), findsOneWidget);

      // 8. Another badge wins over caption.
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'txjx',
          name: '天行键',
          version: '2026.12.02',
          badges: [conversionBadge(converted: true)],
          actions: [act('使用', AppIcons.playerPlay)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('已转换'), findsOneWidget);
      expect(find.text('2026.12.02'), findsNothing);

      // 9. Caption: version, else origin (never "version · origin").
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'moran',
          name: '魔然',
          version: '2026.11.02',
          origin: 'Git',
          actions: [act('使用', AppIcons.playerPlay)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('2026.11.02'), findsOneWidget);
      expect(find.textContaining('Git'), findsNothing);

      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'local-flypy',
          name: '小鹤双拼',
          origin: '本地',
          actions: [act('使用', AppIcons.playerPlay)],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );
      expect(find.text('本地'), findsOneWidget);
    });
  });

  group('card tap, icon tap, sheet content and semantics', () {
    testWidgets('tap on card opens sheet, tap on icon runs action and opens nothing', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.ios);
      addTearDown(c.dispose);
      final fired = <String>[];
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'moran',
          name: '魔然',
          version: '2026.11.02',
          nextVersion: '2026.12.21',
          origin: 'Git',
          badges: const [updateBadge],
          actions: [
            (
              label: '更新',
              icon: AppIcons.circleArrowUp,
              busy: false,
              onPress: () => fired.add('update'),
            ),
            (
              label: '使用',
              icon: AppIcons.playerPlay,
              busy: false,
              onPress: () => fired.add('use'),
            ),
          ],
          menu: const [[MenuEntry('检查新版本', onPress: null)]],
        ),
      );

      // Tap icon button -> runs 使用, opens NO sheet.
      await tester.tap(find.byIcon(AppIcons.playerPlay));
      await settle(tester);
      expect(fired, ['use']);
      expect(find.byType(DialogPane), findsNothing);

      // Tap card -> opens sheet showing caption full, badges, BOTH 更新 and 使用, menu.
      await tester.tap(find.text('魔然'));
      await settle(tester);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('2026.11.02 → 2026.12.21'), findsOneWidget);
      expect(find.descendant(of: find.byType(DialogPane), matching: find.byType(StatusBadge)), findsOneWidget);
      expect(menuLine('更新'), findsOneWidget);
      expect(menuLine('使用'), findsOneWidget);
      expect(menuLine('检查新版本'), findsOneWidget);

      await tapMenuLine(tester, '更新');
      expect(fired, ['use', 'update']);
      expect(find.byType(DialogPane), findsNothing);
    });

    testWidgets('variants work in sheet and changing xmjd closes without error', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.ios)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            version: '2026.11.30',
            active: false,
            hasPackageZip: true,
          ),
        ];
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(390, 844));
      await tester.ensureVisible(schemeCard('xmjd'));
      await settle(tester);
      await tester.tap(find.descendant(of: schemeCard('xmjd'), matching: find.text('星猫键道·顶功')));
      await settle(tester);
      expect(find.byType(DialogPane), findsOneWidget);
      final variantTrigger = find.byKey(const ValueKey('xmjd-variant-title'));
      expect(variantTrigger, findsOneWidget);
      await tester.tap(variantTrigger);
      await settle(tester);
      await tapMenuLine(tester, '非顶');
      expect(tester.takeException(), isNull);
      expect(c.calls, contains('select:xmjd-feiding'));
    });

    testWidgets('an open sheet survives a change of card order', (tester) async {
      final c = _LiveController(BridgePlatform.ios)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'txjx',
            version: '2026.12.02',
            active: false,
            hasPackageZip: true,
          ),
        ];
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(390, 844));
      expect(_orderedCards(tester).first.key, const ValueKey('shelf-scheme-keytao'));

      await tester.ensureVisible(schemeCard('txjx'));
      await settle(tester);
      await tester.tap(find.descendant(of: schemeCard('txjx'), matching: find.text('天行键')));
      await settle(tester);
      expect(find.byType(DialogPane), findsOneWidget);

      // Reorder: txjx becomes the active in-use scheme at index 0.
      c.update(() {
        c.local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          installedScheme: 'txjx',
          schemas: ['txjx'],
        );
        c.installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: '2026.09.26',
            active: false,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'txjx',
            version: '2026.12.02',
            active: true,
            hasPackageZip: true,
          ),
        ];
      });
      await settle(tester);
      expect(_orderedCards(tester).first.key, const ValueKey('shelf-scheme-txjx'));
      expect(find.byType(DialogPane), findsOneWidget);
      expect(
        find.descendant(of: find.byType(DialogPane), matching: find.text('使用中')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('long error is complete in the sheet and bare package is not a button', (
      tester,
    ) async {
      final c = _LiveController(BridgePlatform.ios);
      addTearDown(c.dispose);
      const longError =
          '部署失败：缺少词典 flypy.extended.dict.yaml，并且包含非常长的路径说明 /Users/test/Rime/packages/flypy/build/error.log';
      await _pumpCard(
        tester,
        c,
        (_) => const SchemeView(
          schemeKey: 'local-flypy',
          name: '小鹤双拼',
          badges: [(label: '部署失败', tone: Tone.error, icon: null)],
          errors: [longError],
        ),
      );
      expect(find.text('部署失败'), findsOneWidget);
      expect(find.text(longError), findsNothing);
      await tester.tap(find.text('小鹤双拼'));
      await settle(tester);
      expect(find.text(longError), findsOneWidget);
      final rp = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.text(longError), matching: find.byType(RichText)),
      );
      expect(rp.didExceedMaxLines, isFalse);
      await closeMenu(tester);

      // Bare package without actions/variants/menu/badges/errors/job is not a button.
      final semantics = tester.ensureSemantics();
      await _pumpCard(
        tester,
        c,
        (_) => const SchemeView(
          schemeKey: 'bare',
          name: '裸方案',
          origin: '本地',
        ),
      );
      expect(find.byType(Pressable), findsNothing);
      semantics.dispose();
    });

    testWidgets('semantics: two sibling buttons with rule 9 labels, 44x44, keyboard focus reaches both', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final c = _LiveController(BridgePlatform.ios);
      addTearDown(c.dispose);
      await _pumpCard(
        tester,
        c,
        (_) => SchemeView(
          schemeKey: 'moran',
          name: '魔然',
          version: '2026.11.02',
          nextVersion: '2026.12.21',
          badges: const [updateBadge],
          actions: [
            (
              label: '使用',
              icon: AppIcons.playerPlay,
              busy: false,
              onPress: () {},
            ),
          ],
          menu: const [[MenuEntry('仓库地址', onPress: null)]],
        ),
      );

      final cardNode = tester.getSemantics(find.bySemanticsLabel('魔然，可更新'));
      final iconNode = tester.getSemantics(find.bySemanticsLabel('使用，魔然'));
      expect(cardNode.flagsCollection.isButton, isTrue);
      expect(iconNode.flagsCollection.isButton, isTrue);
      expect(iconNode.rect.width, greaterThanOrEqualTo(44));
      expect(iconNode.rect.height, greaterThanOrEqualTo(44));
      // Siblings, not nested inside each other.
      expect(cardNode.parent, isNot(equals(iconNode)));
      expect(iconNode.parent, isNot(equals(cardNode)));

      // Keyboard Tab reaches both.
      final pressables = tester.widgetList<Pressable>(find.byType(Pressable)).toList();
      expect(pressables, hasLength(2));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final firstFocused = FocusManager.instance.primaryFocus;
      expect(firstFocused, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump(const Duration(seconds: 1));
      final secondFocused = FocusManager.instance.primaryFocus;
      expect(secondFocused, isNotNull);
      expect(secondFocused, isNot(equals(firstFocused)));

      semantics.dispose();
    });
  });
}
