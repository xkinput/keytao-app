import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart'
    show
        AppSwitch,
        DialogPane,
        EmptyState,
        GlassSurface,
        NoticeBanner,
        showAppDialog;
import 'package:keytao/src/ui/features/library/chain_editor.dart';
import 'package:keytao/src/ui/features/library/dictionary_page.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, installedLocal;
import 'words_fixture.dart';

class _DictionaryCore extends FakeCore {
  /// 100 words, two on each code.
  final words = {
    for (var code = 0; code < 50; code++)
      'c$code': ['词${code * 2}', '词${code * 2 + 1}'],
  };
  final queries = <({String query, int offset, String? table})>[];
  final saved = <List<String>>[];
  String drafts = '[]';
  Object? editFailure, browseFailure;
  bool noSchemas = false;
  Completer<void>? editGate;

  @override
  Future<void> crateApiCoreReleaseUserWordsStockCache() async {}

  @override
  Future<List<PackageSchemaDto>> crateApiCorePackageSchemas({
    required String schemeKey,
    bool? includeModelTranslators,
  }) async => [
    if (!noSchemas)
      const PackageSchemaDto(id: 'keytao-yjl', name: '键道6语句流', selected: true),
  ];

  String rowTable = 'keytao.phrase';
  String rowWeight = '100';

  @override
  Future<DictionaryPageDto> crateApiCoreBrowseDictionary({
    required String package,
    required String schema,
    required String query,
    required bool exactCode,
    required int offset,
    required int limit,
    String? table,
    required bool modifiedOnly,
    required bool homographsOnly,
  }) async {
    if (browseFailure case final failure?) throw failure;
    if (!exactCode) queries.add((query: query, offset: offset, table: table));
    final rows = [
      for (final MapEntry(key: code, value: words) in words.entries)
        if (exactCode ? code == query : code.contains(query))
          for (final word in words)
            DictionaryRowDto(
              word: word,
              code: code,
              weight: rowWeight,
              table: rowTable,
              overridden: word == '词1',
            ),
    ];
    return DictionaryPageDto(
      rows: rows.skip(offset).take(limit).toList(),
      total: rows.length,
      tables: [rowTable],
    );
  }

  @override
  Future<void> crateApiCoreEditDictionary({
    required String package,
    required String schema,
    int? expectedAccountId,
    required String code,
    required List<String> expected,
    required List<String> ordered,
    String? recodeWord,
    String? newCode,
    String? replacementWord,
    required bool restore,
  }) async {
    await editGate?.future;
    if (editFailure case final failure?) throw failure;
    saved.add(ordered);
    words[code] = ordered;
  }

  bool contributes = false;

  @override
  Future<bool> crateApiCoreContributionEnabled() async => contributes;

  @override
  Future<void> crateApiCoreSetContributionEnabled({
    required int expectedAccountId,
    required bool enabled,
  }) async => contributes = enabled;

  @override
  Future<String> crateApiCoreDictionaryContributionDrafts() async => drafts;
}

void main() {
  late _DictionaryCore core;
  late AppController c;

  void start({BridgePlatform platform = BridgePlatform.linux}) {
    core = _DictionaryCore();
    RustLib.initMock(api: core);
    c =
        AppController(
            info: BridgeInfo(
              platform: platform,
              appVersion: 'test',
              userRoot: '/isolated/dictionary',
            ),
          )
          ..local = installedLocal
          ..installedPackages = const [
            InstalledPackageDto(
              schemeKey: 'keytao',
              active: true,
              hasPackageZip: true,
              source: 'official',
            ),
          ];
  }

  tearDown(() async {
    c.dispose();
    await core.events.close();
    RustLib.dispose();
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: c.info.platform,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => openDictionaryEditor(context, c),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('Rime 词库'), findsOneWidget);
  }

  /// Opens the code of [word] and puts its other word first.
  Future<void> change(WidgetTester tester, String word, String other) async {
    await tester.tap(find.bySemanticsLabel(RegExp('^$word，')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('编辑 $other'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶'));
    await tester.pumpAndSettle();
  }

  for (final (size, scale, platform) in [
    for (final size in const [
      Size(320, 700),
      Size(390, 844),
      Size(700, 800),
      Size(1000, 800),
      Size(1440, 900),
    ])
      for (final scale in [1.0, 1.5])
        for (final platform in [BridgePlatform.android, BridgePlatform.linux])
          (size, scale, platform),
  ]) {
    testWidgets('${size.width.toInt()} wide at text size $scale on '
        '${platform.name}: search, filters, the next page and the form', (
      tester,
    ) async {
      start(platform: platform);
      useWideWindow(tester, size);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await open(tester);
      expect(find.text('共 100 条'), findsOneWidget);
      expect(find.text('1–40 / 100').hitTestable(), findsOneWidget);
      expect(cutTexts(tester), isEmpty);

      await tester.tap(find.bySemanticsLabel('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('41–80 / 100'), findsOneWidget);
      expect(find.text('词40'), findsOneWidget);

      await tester.enterText(find.byType(EditableText), 'c4');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(core.queries.last, (query: 'c4', offset: 0, table: null));
      expect(find.text('共 22 条'), findsOneWidget);
      expect(find.bySemanticsLabel('下一页'), findsNothing);

      final row = find.bySemanticsLabel(RegExp('^词8，'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('编辑 词9'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改编码'));
      await tester.pumpAndSettle();
      expect(find.text('新编码'), findsOneWidget);
      expectCodeField(tester, find.byType(DialogPane).last);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Enter searches at once', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    final before = core.queries.length;
    await tester.enterText(find.byType(EditableText), 'c4');
    await tester.pump();
    expect(core.queries, hasLength(before));
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(core.queries.skip(before), [(query: 'c4', offset: 0, table: null)]);
    await tester.pump(const Duration(milliseconds: 300));
    expect(core.queries, hasLength(before + 1));
    await tester.pumpAndSettle();
  });

  testWidgets('a moved caret keeps the page of the list', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    Future<void> settled(int queries, String place) async {
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(core.queries, hasLength(queries));
      expect(find.text(place), findsOneWidget);
    }

    await tester.tap(find.bySemanticsLabel('下一页'));
    await settled(2, '41–80 / 100');
    await tester.tap(find.byType(EditableText));
    await settled(2, '41–80 / 100');
    await tester.enterText(find.byType(EditableText), 'c');
    await settled(3, '1–40 / 100');
    await tester.tap(find.bySemanticsLabel('下一页'));
    await settled(4, '41–80 / 100');
    await tester.tap(find.byType(EditableText));
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await settled(4, '41–80 / 100');
    // Typed and taken back before the list was read: it is read once more.
    await tester.enterText(find.byType(EditableText), 'c1');
    await tester.pump();
    await tester.enterText(find.byType(EditableText), 'c');
    await settled(5, '1–40 / 100');
  });

  testWidgets('Enter that ends a composition does not search', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    final before = core.queries.length;
    await tester.showKeyboard(find.byType(EditableText));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'c4',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(core.queries, hasLength(before));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
  });

  testWidgets('a changed order outlives its page and is still written', (
    tester,
  ) async {
    start();
    useWideWindow(tester);
    await open(tester);
    await change(tester, '词0', '词1');

    goToPage(c, AppPage.input);
    await tester.pumpAndSettle();
    expect(find.text('Rime 词库'), findsNothing);
    expect(find.text('同码词条 · c0'), findsOneWidget);

    core.editGate = Completer<void>();
    await tester.tap(find.text('保存并部署'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.binding.handlePopRoute();
    await pumpAWhile(tester);
    expect(find.text('同码词条 · c0'), findsOneWidget);

    core.editGate!.complete();
    await tester.pumpAndSettle();
    expect(core.saved, [
      ['词1', '词0'],
    ]);
    expect(core.calls, contains('deployActivePackage'));
    expect(find.text('同码词条 · c0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed save keeps the form and its changes', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    await change(tester, '词0', '词1');
    core.editFailure = StateError('词典已变化');
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(find.textContaining('词典已变化'), findsOneWidget);
    expect(core.calls, isNot(contains('deployActivePackage')));

    core.editFailure = null;
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(core.saved, [
      ['词1', '词0'],
    ]);
  });

  testWidgets('leaving a changed code asks first', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    await change(tester, '词0', '词1');
    for (final leave in [
      () => tester.tap(find.text('关闭')),
      () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
      () => tester.binding.handlePopRoute(),
    ]) {
      await leave();
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('同码词条 · c0'), findsOneWidget);
    }
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃'));
    await tester.pumpAndSettle();
    expect(find.text('同码词条 · c0'), findsNothing);
    expect(core.saved, isEmpty);
  });

  testWidgets('phone chain editor uses back arrow without 关闭 and asks on dirty leave', (
    tester,
  ) async {
    start(platform: BridgePlatform.android);
    useWideWindow(tester, const Size(390, 844));
    await open(tester);
    await change(tester, '词0', '词1');
    expect(find.text('关闭'), findsNothing);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('同码词条 · c0'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃'));
    await tester.pumpAndSettle();
    expect(find.text('同码词条 · c0'), findsNothing);
    expect(core.saved, isEmpty);
  });

  testWidgets('a failed deployment can be repeated from the page', (
    tester,
  ) async {
    start();
    useWideWindow(tester);
    await open(tester);
    await change(tester, '词0', '词1');
    core.deployFailure = 'offline deploy';
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(find.textContaining('部署未完成'), findsOneWidget);
    core
      ..deployFailure = null
      ..deployGate = Completer();
    bool searching() =>
        !tester.widget<EditableText>(find.byType(EditableText)).readOnly;
    expect(searching(), isTrue);
    await tester.tap(find.text('重试部署'));
    await pumpAWhile(tester);
    expect(searching(), isFalse);
    core.deployGate!.complete();
    await tester.pumpAndSettle();
    expect(searching(), isTrue);
    expect(core.saved, hasLength(1));
    expect(find.textContaining('部署未完成'), findsNothing);
    expect(find.text('重新部署词库'), findsOneWidget);
  });

  testWidgets('the page is left when its deployment is done', (tester) async {
    start();
    useWideWindow(tester);
    await open(tester);
    // One that fails stays, and can be repeated here.
    for (final (button, failure) in [
      ('重新部署词库', 'offline deploy'),
      ('重试部署', null),
    ]) {
      core
        ..deployFailure = failure
        ..deployGate = Completer();
      await tester.tap(find.text(button));
      await pumpAWhile(tester);
      final left = goToPage(c, AppPage.about);
      await pumpAWhile(tester);
      expect(find.text('Rime 词库'), findsOneWidget);
      expect(c.activePage, AppPage.input);
      core.deployGate!.complete();
      await tester.pumpAndSettle();
      expect(await left, failure == null);
      expect(
        find.text('Rime 词库'),
        failure == null ? findsNothing : findsOneWidget,
      );
    }
    expect(c.activePage, AppPage.about);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a word list that cannot be read is reported and read again', (
    tester,
  ) async {
    start();
    useWideWindow(tester);
    core.browseFailure = StateError('词典损坏');
    await open(tester);
    expect(find.textContaining('词典损坏'), findsOneWidget);
    core.browseFailure = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('词典损坏'), findsNothing);
    expect(find.text('共 100 条'), findsOneWidget);
  });

  testWidgets('a scheme without a dictionary is empty, not an error', (
    tester,
  ) async {
    start();
    useWideWindow(tester);
    core.noSchemas = true;
    await open(tester);
    expect(find.widgetWithText(EmptyState, '该方案没有可浏览的词典'), findsOneWidget);
    expect(find.byType(NoticeBanner), findsNothing);
  });

  testWidgets('sync and drafts work after the page below them closed', (
    tester,
  ) async {
    start();
    c.accountUser = const AccountUserDto(id: 7);
    core.drafts = jsonEncode([
      {
        'items': [
          for (final word in ['甲', '乙']) {'word': word},
        ],
      },
    ]);
    useWideWindow(tester);
    await open(tester);
    await tester.tap(find.text('同步与草稿 (1)'));
    await tester.pumpAndSettle();
    expect(find.text('审核草稿 · 2 条'), findsOneWidget);
    expect(find.text('甲、乙'), findsOneWidget);

    goToPage(c, AppPage.input);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(AppSwitch));
    await tester.pumpAndSettle();
    expect(core.contributes, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('auto-draft toggle is reachable on phones via 同步与草稿', (
    tester,
  ) async {
    start(platform: BridgePlatform.android);
    c.accountUser = const AccountUserDto(id: 7);
    useWideWindow(tester, const Size(390, 844));
    await open(tester);
    await tester.tap(find.bySemanticsLabel('同步与草稿'));
    await tester.pumpAndSettle();
    expect(find.text('自动创建公共词库草稿'), findsOneWidget);
    await tester.tap(find.byType(AppSwitch));
    await tester.pumpAndSettle();
    expect(core.contributes, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('deletions that wait for an answer are reached from the drafts', (
    tester,
  ) async {
    start();
    c
      ..accountUser = const AccountUserDto(id: 7)
      ..pendingDictionarySync = UserDictionarySyncDto(
        fileName: 'words',
        count: BigInt.one,
        message: '',
        pending: true,
        localDeletions: const [
          UserDictionaryDeletionDto(word: '词1', code: 'c1'),
        ],
        serverDeletions: const [],
      );
    useWideWindow(tester);
    await open(tester);
    await tester.tap(find.text('同步与草稿'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看待确认的删除'));
    await tester.pumpAndSettle();
    expect(find.text('确认同步删除'), findsOneWidget);
  });

  for (final (platform, inset) in [
    (BridgePlatform.android, 48.0),
    (BridgePlatform.ios, 34.0),
  ]) {
    testWidgets(
      'finding 5: phone pager stays above ${platform.name} $inset bottom bar',
      (tester) async {
        start(platform: platform);
        useWideWindow(tester, const Size(390, 844));
        tester.view.viewPadding = FakeViewPadding(bottom: inset);
        tester.view.padding = FakeViewPadding(bottom: inset);
        addTearDown(tester.view.resetViewPadding);
        addTearDown(tester.view.resetPadding);
        await open(tester);

        final prev = tester.getRect(find.bySemanticsLabel('上一页'));
        final next = tester.getRect(find.bySemanticsLabel('下一页'));
        expect(prev.bottom, lessThanOrEqualTo(844 - inset));
        expect(next.bottom, lessThanOrEqualTo(844 - inset));
        final glass = find.ancestor(
          of: find.text('1–40 / 100'),
          matching: find.byType(GlassSurface),
        );
        expect(glass, findsOneWidget);
        final filter = tester.widget<BackdropFilter>(
          find.descendant(of: glass, matching: find.byType(BackdropFilter)),
        );
        expect(filter.enabled, isTrue);
      },
    );
  }

  testWidgets(
    'finding 7: phone chain editor keeps disabled back arrow and stable title while saving',
    (tester) async {
      start(platform: BridgePlatform.android);
      core.editFailure = StateError('暂时无法写入');
      useWideWindow(tester, const Size(390, 844));
      await open(tester);

      await tester.tap(find.text('词0'));
      await tester.pumpAndSettle();
      final titleFinder = find.text('同码词条 · c0');
      final backFinder = find.bySemanticsLabel('返回').last;
      final beforeTitle = tester.getRect(titleFinder);

      await tester.tap(find.bySemanticsLabel('编辑 词1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('置顶'));
      await tester.pumpAndSettle();

      core.editGate = Completer<void>();
      await tester.tap(find.text('保存并部署'));
      await tester.pump();

      expect(backFinder, findsOneWidget);
      final afterTitle = tester.getRect(titleFinder);
      expect(afterTitle.left, closeTo(beforeTitle.left, 0.5));
      expect(afterTitle.top, closeTo(beforeTitle.top, 0.5));

      // Back arrow is disabled while saving.
      await tester.tap(backFinder);
      await tester.pump();
      expect(titleFinder, findsOneWidget);

      core.editGate!.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('暂时无法写入'), findsOneWidget);
      expect(backFinder, findsOneWidget);
    },
  );

  for (final (width, source, weight, scale) in [
    (320.0, 'keytao.phrase.extended.user', '9999999', 1.0),
    (320.0, 'keytao.phrase.extended.user', '99999999', 1.0),
    (360.0, 'keytao.phrase.extended.custom.super.long.dict', '1234567890', 1.0),
    (390.0, 'keytao.phrase.extended.custom.super.long.dict', '1234567890', 1.0),
    (320.0, 'keytao.phrase.extended.custom.super.long.dict', '1234567890', 1.5),
    (320.0, 'keytao.phrase.extended.custom.super.long.dict', '1234567890', 2.0),
  ]) {
    testWidgets(
      'finding 8: phone row at $width scale $scale keeps word and code visible without overflow',
      (tester) async {
        start(platform: BridgePlatform.android);
        core
          ..rowTable = source
          ..rowWeight = weight;
        useWideWindow(tester, Size(width, 844));
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await open(tester);

        expect(tester.takeException(), isNull);
        final wordBox = tester.getRect(find.text('词0'));
        final codeBox = tester.getRect(find.text('c0').first);
        expect(wordBox.width, greaterThan(16));
        expect(codeBox.width, greaterThanOrEqualTo(14));
      },
    );
  }

  testWidgets(
    'insert mode keeps two-digit candidate ranks on one line',
    (tester) async {
      start();
      useWideWindow(tester, const Size(420, 844));
      final words = [for (var i = 1; i <= 10; i++) '词$i'];
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.linux,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppDialog<void>(
                context,
                builder: (_) => ChainEditor(
                  code: 'abc',
                  words: words,
                  offerDraft: false,
                  focusWord: '词10',
                  insertAtCandidate: true,
                  loadWords: (_) async => const [],
                  onSave: (_) async {},
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final singleLine = tester.getRect(find.text('1'));
      final ten = tester.getRect(find.text('10'));
      expect(ten.height, closeTo(singleLine.height, 0.5));
    },
  );
}
