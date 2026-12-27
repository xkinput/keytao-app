import 'dart:async';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
import 'view_fixture.dart';
import 'words_fixture.dart';

class _WordsCore extends FakeCore {
  final words = <String, List<UserWordDto>>{
    'keytao': [
      for (var i = 0; i < 11; i++) UserWordDto(id: i, word: '词$i', code: 'c$i'),
      const UserWordDto(id: 11, word: '隐藏', code: 'yc', remove: true),
    ],
    'xmjd': const [UserWordDto(id: 0, word: '星猫', code: 'xm')],
  };
  bool fails = false;
  final read = <String>[];
  Completer<void>? gate;

  @override
  Future<void> crateApiCoreReleaseUserWordsStockCache() async {}

  @override
  Future<void> crateApiCoreLearningCloseSession() async {}

  @override
  Future<List<UserWordDto>> crateApiCoreListUserWords({
    required String schemeKey,
  }) async {
    read.add(schemeKey);
    await gate?.future;
    if (fails) throw StateError('Cannot read the words');
    return words[schemeKey] ?? const [];
  }

  @override
  Future<UserWordComparisonDto> crateApiCoreLookupUserWord({
    required String schemeKey,
    required String word,
    required String code,
  }) async => UserWordComparisonDto(
    entry: UserWordDto(id: 0, word: word, code: code),
    status: 'new',
    words: const [],
    codes: const [],
  );
}

class _Controller extends ViewController {
  _Controller(super.platform) {
    activate('keytao');
    appUpdate = null;
  }

  void activate(String scheme) => installedPackages = [
    for (final key in const ['keytao', 'xmjd'])
      InstalledPackageDto(
        schemeKey: key,
        active: key == scheme,
        hasPackageZip: true,
        source: 'official',
      ),
  ];

  void signIn() {
    accountUser = const AccountUserDto(
      id: 7,
      nickname: '一位名字很长很长的键道用户',
      level: AccountLevelDto(value: 3, name: '编辑', approvedCount: 40),
      badges: [AccountBadgeDto(key: 'admin', name: '管理员')],
    );
    lastSchemeSyncAt = '2026-12-26T12:00:00Z';
    cloudPackages = [
      {
        'id': 'cloud-1',
        'schemeKey': 'keytao',
        'name': '一个名字很长很长的云端方案',
        'version': '2026.12.20',
        'size': 19293798,
        'createAt': '2026-12-20T01:12:36Z',
      },
    ];
  }

  final savedPhrases = <List<String>>[];
  Completer<bool>? saving;

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) {
    savedPhrases.add([...patch['phrases']! as List<String>]);
    return saving!.future;
  }

  final deleted = <String>[];

  @override
  Future<bool> deleteCloudPackage(String id) async {
    deleted.add(id);
    return true;
  }

  void rebuild() => notifyListeners();
}

void main() {
  late _WordsCore core;
  late _Controller c;

  tearDown(() async {
    c.dispose();
    await core.events.close();
    RustLib.dispose();
  });

  /// The whole App on the 词库 page.
  Future<void> open(
    WidgetTester tester, {
    BridgePlatform platform = BridgePlatform.linux,
    Size size = const Size(1200, 900),
    void Function()? before,
  }) async {
    core = _WordsCore();
    RustLib.initMock(api: core);
    c = _Controller(platform)..activePage = AppPage.library;
    before?.call();
    useWideWindow(tester, size);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The whole App goes away before its controller.
  Future<void> close(WidgetTester tester) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }

  Future<void> back(WidgetTester tester) async {
    await tester.tap(find.bySemanticsLabel('返回').hitTestable());
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  for (final (size, scale) in const [
    (Size(320, 700), 1.0),
    (Size(320, 700), 1.5),
    (Size(390, 844), 1.0),
    (Size(390, 844), 1.5),
    (Size(700, 800), 1.0),
    (Size(700, 800), 1.5),
    (Size(1000, 800), 1.0),
    (Size(1000, 800), 1.5),
    (Size(1440, 900), 1.0),
    (Size(1440, 900), 1.5),
  ]) {
    for (final platform in [BridgePlatform.android, BridgePlatform.windows]) {
      testWidgets('${size.width.toInt()} wide at text size $scale on '
          '${platform.name}: every entry opens', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await open(
          tester,
          platform: platform,
          size: size,
          before: () {
            c.signIn();
            c
              ..userWordsReport = const UserWordsReportDto(
                removed: [UserWordDto(id: 1, word: '词1', code: 'c1')],
                conflicts: [],
              )
              ..schemeSyncError = '云端同步失败：无法连接服务器，请检查网络后重试'
              ..accountMessage = '已登录';
          },
        );
        // Hidden words are no words of the user.
        expect(find.text('11 条'), findsOneWidget);
        expect(find.textContaining('已移除重复 1 条'), findsOneWidget);
        final words = size.width < 600 ? findsNothing : findsOneWidget;
        expect(find.bySemanticsLabel('编辑 词0，c0'), words);
        expect(find.bySemanticsLabel('编辑 词8，c8'), words);
        expect(find.text('词9'), findsNothing);
        // Only a name may be too long for its line.
        expect(cutTexts(tester), everyElement(c.accountName));

        await press(tester, find.bySemanticsLabel(RegExp('^Rime 词库，')));
        expect(find.text('方案包'), findsOneWidget);
        await back(tester);
        await press(
          tester,
          size.width >= 840 && platform == BridgePlatform.windows
              ? find.text('开始练习')
              : find.text('键位编码学习'),
        );
        await back(tester);
        await press(tester, find.bySemanticsLabel('删除云端方案 一个名字很长很长的云端方案'));
        expect(find.text('本机方案不受影响。'), findsOneWidget);
        await press(tester, find.text('取消'));
        expect(c.deleted, isEmpty);
        expect(cutTexts(tester), everyElement(c.accountName));

        final phrases = find.text('常用短语');
        final sync = find.byKey(const ValueKey('rime-sync-button'));
        if (platform == BridgePlatform.android) {
          expect(sync, findsNothing);
          await press(tester, phrases);
          expect(find.bySemanticsLabel('移除短语，我在路上'), findsOneWidget);
        } else {
          expect(phrases, findsNothing);
          await press(tester, sync);
          expect(find.text('同步文件夹名称'), findsOneWidget);
        }
        await close(tester);
      });
    }
  }

  testWidgets('words of another scheme open from its line', (tester) async {
    await open(tester);
    await press(tester, find.text(c.packageDisplayName('xmjd')));
    expect(c.userWordsPageScheme, 'xmjd');
    await close(tester);
  });

  testWidgets('all installed schemes are read once the page is looked at', (
    tester,
  ) async {
    await open(tester, before: () => c.activePage = AppPage.input);
    expect(core.read, isEmpty);
    c.selectPage(AppPage.library);
    await tester.pumpAndSettle();
    expect(core.read, ['keytao', 'xmjd']);
    expect(find.text('11 条'), findsOneWidget);
    expect(find.text('1 条'), findsOneWidget);

    await press(tester, find.text('查看自造词'));
    core.read.clear();
    c.markUserWordsChanged('keytao', autoDeploy: false);
    await tester.pumpAndSettle();
    core.words['keytao'] = const [];
    core.words['xmjd'] = const [];
    c.markUserWordsChanged('keytao', autoDeploy: false);
    await tester.pumpAndSettle();
    final byWordsPage = core.read.length;
    await back(tester);
    expect(core.read, hasLength(byWordsPage + 2));
    expect(core.read.sublist(byWordsPage), ['keytao', 'xmjd']);
    expect(find.text('0 条'), findsNWidgets(2));
    await close(tester);
  });

  testWidgets('a new scheme in use never shows the words of the last one', (
    tester,
  ) async {
    await open(tester);
    expect(find.bySemanticsLabel('编辑 词0，c0'), findsOneWidget);
    core.gate = Completer();
    c
      ..activate('xmjd')
      ..rebuild();
    await tester.pumpAndSettle();
    expect(find.textContaining(' 条'), findsNothing);
    expect(find.bySemanticsLabel('编辑 词0，c0'), findsNothing);
    core.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('编辑 星猫，xm'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a word on the page opens its form', (tester) async {
    await open(tester);
    await press(tester, find.bySemanticsLabel('编辑 词3，c3'));
    expect(find.widgetWithText(DialogPane, '编辑自造词'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(DialogPane), matching: find.text('词3')),
      findsOneWidget,
    );
    await close(tester);
  });

  testWidgets('counts follow the words, and unknown words have none', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('11 条'), findsOneWidget);

    core.words['keytao'] = core.words['keytao']!.take(2).toList();
    c.markUserWordsChanged('keytao', autoDeploy: false);
    await tester.pumpAndSettle();
    expect(find.text('2 条'), findsOneWidget);

    core.fails = true;
    c.markUserWordsChanged('keytao', autoDeploy: false);
    await tester.pumpAndSettle();
    expect(find.textContaining(' 条'), findsNothing);
    expect(find.text('查看自造词').hitTestable(), findsOneWidget);
    await close(tester);
  });

  testWidgets('running work locks what changes words and cloud schemes', (
    tester,
  ) async {
    await open(
      tester,
      before: () {
        c.signIn();
        c.busy = true;
      },
    );
    bool enabled(String label) => find.semantics
        .byLabel(label)
        .evaluate()
        .single
        .getSemanticsData()
        .hasAction(SemanticsAction.tap);
    for (final label in [
      '查看自造词',
      'Rime 词库，浏览与编辑',
      '上传配置',
      '从云端下载',
      '刷新云端方案',
      '下载云端方案 一个名字很长很长的云端方案',
      '删除云端方案 一个名字很长很长的云端方案',
    ]) {
      expect(enabled(label), isFalse, reason: label);
    }
    c
      ..busy = false
      ..rebuild();
    await tester.pumpAndSettle();
    // The words were not read while the work was running.
    expect(find.text('11 条'), findsOneWidget);
    expect(enabled('查看自造词'), isTrue);
    await close(tester);
  });

  testWidgets('a cloud scheme is deleted after a question', (tester) async {
    await open(tester, before: () => c.signIn());
    await press(tester, find.bySemanticsLabel('删除云端方案 一个名字很长很长的云端方案'));
    expect(c.deleted, isEmpty);
    await press(tester, find.text('删除'));
    expect(c.deleted, ['cloud-1']);
    await close(tester);
  });

  group('phrases', () {
    Finder pane() => find.widgetWithText(DialogPane, '常用短语');

    Future<void> show(WidgetTester tester) async {
      await open(
        tester,
        platform: BridgePlatform.android,
        size: const Size(390, 844),
      );
      await press(tester, find.text('常用短语'));
      expect(pane(), findsOneWidget);
    }

    testWidgets('changes and the text in the field are saved together', (
      tester,
    ) async {
      await show(tester);
      c.saving = Completer();
      await press(tester, find.bySemanticsLabel('移除短语，好的'));
      await tester.enterText(find.byType(EditableText), ' 马上到 ');
      await press(tester, find.text('添加'));
      await tester.enterText(find.byType(EditableText), '明天见');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pump();
      const phrases = ['谢谢', '收到', '稍等', '我在路上', '马上到', '明天见'];
      expect(c.savedPhrases, [phrases]);

      // Nothing closes the form while it is written.
      await tester.binding.handlePopRoute();
      await tester.tapAt(const Offset(5, 5));
      await pumpAWhile(tester);
      expect(pane(), findsOneWidget);

      c
        ..error = '没有存储权限'
        ..saving!.complete(false);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(NoticeBanner, '没有存储权限'), findsWidgets);
      expect(
        find.descendant(of: pane(), matching: find.text('明天见')),
        findsOneWidget,
      );

      c.saving = Completer()..complete(true);
      await press(tester, find.text('保存'));
      expect(c.savedPhrases.last, phrases);
      expect(pane(), findsNothing);
      await close(tester);
    });

    testWidgets('leaving with changes asks first, also for typed text', (
      tester,
    ) async {
      await show(tester);
      await tester.enterText(find.byType(EditableText), '明天见');
      await tester.pumpAndSettle();
      for (final leave in <Future<void> Function()>[
        () => tester.tap(find.text('取消')),
        () => tester.binding.handlePopRoute(),
        () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
      ]) {
        await leave();
        await tester.pumpAndSettle();
        expect(find.text('放弃未保存的修改？'), findsOneWidget);
        await tester.tap(find.text('取消').last);
        await tester.pumpAndSettle();
        expect(find.text('明天见'), findsOneWidget);
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(pane(), findsNothing);
      expect(c.savedPhrases, isEmpty);

      await press(tester, find.text('常用短语'));
      await press(tester, find.text('取消'));
      expect(pane(), findsNothing);
      await close(tester);
    });

    testWidgets('the arrow keys on a grip sort the list', (tester) async {
      await show(tester);
      c.saving = Completer()..complete(true);
      await tester.tap(find.bySemanticsLabel('拖动排序，谢谢'));
      await tester.pump();
      Focus.of(
        tester.element(
          find.descendant(
            of: find.bySemanticsLabel('拖动排序，谢谢'),
            matching: find.byType(Icon),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await press(tester, find.text('保存'));
      expect(c.savedPhrases.single.take(3), ['好的', '收到', '谢谢']);
      await close(tester);
    });

    testWidgets('a page change elsewhere leaves the form open', (tester) async {
      await show(tester);
      await tester.enterText(find.byType(EditableText), '明天见');
      goToPage(c, AppPage.input);
      await tester.pumpAndSettle();
      expect(pane(), findsOneWidget);
      expect(find.text('明天见'), findsOneWidget);
      await close(tester);
    });
  });
}
