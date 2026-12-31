import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/about_page.dart';
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/update_notes.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _NotesCore implements RustLibApi {
  _NotesCore(this.update);

  final AppUpdateDto update;
  final download = Completer<bool>();

  @override
  Future<AppUpdateDto> crateApiCoreCheckAppUpdate() async => update;

  @override
  Future<bool> crateApiCoreDownloadAppUpdate({required String version}) =>
      download.future;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected bridge call: ${invocation.memberName}');
}

const _sampleNotes = '''
这是测试版说明，包含 **重点改动**、`code` 和 [项目主页](https://example.invalid)。

**语音输入**
- 新增 **SenseVoice** 离线识别，支持 `tinyasr`。
- 查看 [说明文档](https://example.invalid/docs) 了解更多。

## 主题
- 内置主题重新设计。
''';

void main() {
  testWidgets(
    'UpdateNotes renders headings, hanging bullets, bold, and plain inline tokens',
    (tester) async {
      await tester.pumpWidget(
        const KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: SizedBox(width: 320, child: UpdateNotes(_sampleNotes)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(SelectionArea), findsOneWidget);

      // Headings: **...** line and # line.
      for (final heading in const ['语音输入', '主题']) {
        final text = tester.widget<Text>(find.text(heading));
        expect(
          text.style?.fontWeight,
          AppType.strong.fontWeight,
          reason: heading,
        );
      }

      // Raw markdown syntax is stripped; links and inline code become plain text.
      expect(find.textContaining('https://example.invalid'), findsNothing);
      expect(find.textContaining('`'), findsNothing);
      expect(find.textContaining('##'), findsNothing);
      expect(find.text('这是测试版说明，包含 重点改动、code 和 项目主页。'), findsOneWidget);
      expect(find.text('新增 SenseVoice 离线识别，支持 tinyasr。'), findsOneWidget);
      expect(find.text('查看 说明文档 了解更多。'), findsOneWidget);

      // Inline bold span uses strong weight, while surrounding text stays regular.
      final rich = tester.widget<Text>(
        find.text('新增 SenseVoice 离线识别，支持 tinyasr。'),
      );
      final spans = (rich.textSpan! as TextSpan).children!.cast<TextSpan>();
      expect(
        spans.any(
          (span) =>
              span.text == 'SenseVoice' &&
              span.style?.fontWeight == AppType.strong.fontWeight,
        ),
        isTrue,
      );
      expect(
        spans.any(
          (span) => span.text == 'tinyasr' && span.style?.fontWeight == null,
        ),
        isTrue,
      );

      // Hanging indent: bullet text starts to the right of its marker.
      final bulletMarkers = find.text('•');
      expect(bulletMarkers, findsNWidgets(3));
      final markerRect = tester.getRect(bulletMarkers.first);
      final itemRect = tester.getRect(
        find.text('新增 SenseVoice 离线识别，支持 tinyasr。'),
      );
      expect(itemRect.left, greaterThan(markerRect.left));

      // A line with two bold segments is a paragraph, not a heading.
      await tester.pumpWidget(
        const KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: UpdateNotes('**甲** 和 **乙**'),
        ),
      );
      await tester.pumpAndSettle();
      final twoBold = tester.widget<Text>(find.text('甲 和 乙'));
      expect(twoBold.style?.fontWeight, isNot(AppType.strong.fontWeight));
    },
  );

  testWidgets(
    'AppUpdateBanner shows changelog button only when notes exist, including while downloading',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);

      final controller = ViewController(BridgePlatform.macOs)
        ..appUpdate = const AppUpdateDto(
          hasUpdate: true,
          latestVersion: '4.0.0-alpha.3',
          currentVersion: '3.0.4',
          releaseUrl: 'https://example.invalid/release',
          installMode: 'restart',
        );
      addTearDown(controller.dispose);

      Future<void> mount() async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.macOs,
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => AppUpdateBanner(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // No notes -> no changelog button.
      await mount();
      expect(
        find.widgetWithText(AppButton, AppStrings.changelog),
        findsNothing,
      );

      // With notes -> changelog button sits right after the main action.
      controller.appUpdate = const AppUpdateDto(
        hasUpdate: true,
        latestVersion: '4.0.0-alpha.3',
        currentVersion: '3.0.4',
        releaseUrl: 'https://example.invalid/release',
        installMode: 'restart',
        notes: _sampleNotes,
      );
      await mount();
      final bannerButtons = tester
          .widgetList<AppButton>(
            find.descendant(
              of: find.byType(AppUpdateBanner),
              matching: find.byType(AppButton),
            ),
          )
          .map((button) => button.label)
          .toList();
      expect(bannerButtons, ['下载升级包', AppStrings.changelog]);

      // Tapping opens the shared dialog with title, version, and notes (no runtime badge).
      await tester.tap(find.widgetWithText(AppButton, AppStrings.changelog));
      await tester.pumpAndSettle();
      final dialog = find.byType(DialogPane);
      expect(dialog, findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.text(AppStrings.appUpdate)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('v4.0.0-alpha.3，当前 v3.0.4'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Flutter')),
        findsNothing,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Exact')),
        findsNothing,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('语音输入')),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(
          of: dialog,
          matching: find.widgetWithText(AppButton, AppStrings.close),
        ),
      );
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);

      // While downloading, the changelog button stays available and opens the dialog with progress.
      controller
        ..appUpdateBusy = true
        ..appUpdateProgress = const InstallProgressDto(
          stage: 'app_update_downloading',
          percent: 40,
          message: '正在下载升级包…',
        );
      await mount();
      expect(
        find.descendant(
          of: find.byType(AppUpdateBanner),
          matching: find.widgetWithText(AppButton, AppStrings.changelog),
        ),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(AppButton, AppStrings.changelog));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(dialog, findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.byType(AppProgress)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('语音输入')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '检查更新 opens the shared dialog with notes and scrolls long notes on phone',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      final longNotes = [
        '这是 4.0 的测试版说明。',
        for (var i = 1; i <= 10; i++) ...[
          '',
          '**分组 $i**',
          '- 第 $i 组第一条更新说明，用于验证长文本在手机弹窗中可以滚动。',
          '- 第 $i 组第二条更新说明，标题和底部操作按钮保持可见。',
        ],
      ].join('\n');

      final core = _NotesCore(
        AppUpdateDto(
          hasUpdate: true,
          latestVersion: '4.0.0-alpha.3',
          currentVersion: '3.0.4',
          releaseUrl: 'https://example.invalid/release',
          installMode: 'restart',
          notes: longNotes,
        ),
      );
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: '3.0.4',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          home: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => AboutPage(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('check-app-update')));
      await tester.pumpAndSettle();

      final dialog = find.byType(DialogPane);
      expect(dialog, findsOneWidget);
      // Title is AppStrings.appUpdate and is not repeated in the body.
      expect(
        find.descendant(of: dialog, matching: find.text(AppStrings.appUpdate)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('分组 1')),
        findsOneWidget,
      );

      // Title and action buttons stay visible inside the 844 px viewport while body scrolls.
      final titleRect = tester.getRect(
        find.descendant(of: dialog, matching: find.text(AppStrings.appUpdate)),
      );
      final closeRect = tester.getRect(
        find.descendant(
          of: dialog,
          matching: find.widgetWithText(AppButton, AppStrings.close),
        ),
      );
      expect(titleRect.top, greaterThanOrEqualTo(0));
      expect(closeRect.bottom, lessThanOrEqualTo(844));

      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: dialog, matching: find.byType(Scrollable)).first,
      );
      expect(scrollable.position.maxScrollExtent, greaterThan(0));
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: dialog, matching: find.text('分组 10')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
