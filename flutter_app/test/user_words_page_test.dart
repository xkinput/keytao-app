import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart'
    show AppCard, DialogPane, showAppDialog;
import 'package:keytao/src/ui/features/library/quick_add.dart';
import 'package:keytao/src/ui/features/library/user_word_row.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:material_ui/material_ui.dart';

import 'words_fixture.dart';

class _WordsCore implements RustLibApi {
  _WordsCore(this.words);
  List<UserWordDto> words;
  final Map<String, List<UserWordDto>>? byScheme = null;
  final Map<String, List<UserWordDto>> schemeWords = {};
  final deleted = <String>[];
  final deleteCalls = <String>[];
  final deletedEntries = <UserWordDto>[];
  final deletedSchemes = <String>[];
  final updated = <String>[];
  final updatedEntries = <UserWordDto>[];
  final confirmed = <Object?>[];
  final submitted = <String>[];
  Completer<void>? saveGate, deleteGate, nextDeleteGate;
  Object? deleteFailure, syncDeleteFailure, listFailure, compareFailure;
  bool failListOnce = false;
  bool failDeleteOnce = false;

  /// Whether public drafts are allowed. Null: nobody asks for it.
  bool? contributes;
  final drafted = <String>[];

  /// The platform wants another look at the first submission.
  bool asksAgain = false;

  /// The words that were checked before a submission.
  final prepared = <List<String>>[];
  List<UserWordDto> stock = const [];
  int stockSearches = 0;

  List<UserWordDto> _store(String scheme) =>
      schemeWords.isEmpty ? words : schemeWords.putIfAbsent(scheme, () => []);

  void _setStore(String scheme, List<UserWordDto> next) {
    if (schemeWords.isEmpty) {
      words = next;
    } else {
      schemeWords[scheme] = next;
    }
  }

  /// As in the Rust core: new objects on every call, and the id of a word is
  /// its line.
  List<UserWordDto> _read([String scheme = 'keytao']) => [
    for (final (line, word) in _store(scheme).indexed)
      UserWordDto(
        id: line,
        word: word.word,
        code: word.code,
        weight: word.weight,
        remove: word.remove,
      ),
  ];

  /// Null for a word that is not in its line any more.
  int? _line(Map<Symbol, dynamic> named) {
    final scheme = (named[#schemeKey] as String?) ?? 'keytao';
    final hasFull = named.containsKey(#expectedWeight);
    final entries = _read(scheme);
    bool fits(UserWordDto row) =>
        row.word == named[#expectedWord] &&
        row.code == named[#expectedCode] &&
        (!hasFull ||
            (row.weight == named[#expectedWeight] &&
                row.remove == named[#expectedRemove]));
    final id = named[#id] as int;
    if (id >= 0 && id < entries.length && fits(entries[id])) return id;
    if (!hasFull) return null;
    int? best;
    for (final (line, row) in entries.indexed) {
      if (!fits(row)) continue;
      if (best == null || (line - id).abs() < (best - id).abs()) best = line;
    }
    return best;
  }

  static final _stale = StateError('Stale user word; reload the list');

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final named = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreListUserWords:
        if (failListOnce) {
          failListOnce = false;
          return Future<List<UserWordDto>>.error(StateError('list failed once'));
        }
        if (listFailure case final failure?) {
          return Future<List<UserWordDto>>.error(failure);
        }
        return Future.value(_read(named[#schemeKey] as String));
      case #crateApiCoreCompareUserWords:
        if (compareFailure case final failure?) {
          return Future<List<UserWordComparisonDto>>.error(failure);
        }
        return Future.value([
          for (final word in _read(named[#schemeKey] as String))
            UserWordComparisonDto(
              entry: word,
              status: 'none',
              words: const [],
              codes: const [],
            ),
        ]);
      case #crateApiCoreLookupUserWord:
        final store = _store(named[#schemeKey] as String);
        return Future.value(
          UserWordComparisonDto(
            entry: store.isNotEmpty
                ? store.first
                : UserWordDto(
                    id: 0,
                    word: named[#word] as String,
                    code: named[#code] as String,
                  ),
            status: 'none',
            words: const [],
            codes: const [],
          ),
        );
      case #crateApiCoreDeleteUserWord:
        if (syncDeleteFailure case final failure?) {
          syncDeleteFailure = null;
          throw failure;
        }
        if (failDeleteOnce) {
          failDeleteOnce = false;
          return Future<void>.error(StateError('delete failed once'));
        }
        if (deleteFailure case final failure?) {
          return Future<void>.error(failure);
        }
        final scheme = named[#schemeKey] as String;
        deleteCalls.add(named[#expectedWord] as String);
        final gate = nextDeleteGate ?? deleteGate;
        nextDeleteGate = null;
        Future<void> run() async {
          if (gate != null) await gate.future;
          final line = _line(named);
          if (line == null) throw _stale;
          final list = _store(scheme);
          deleted.add(named[#expectedWord] as String);
          deletedEntries.add(list[line]);
          deletedSchemes.add(scheme);
          _setStore(scheme, [...list]..removeAt(line));
        }
        return run();
      case #crateApiCoreSearchStockWords:
        stockSearches++;
        return Future.value(stock);
      case #crateApiCoreUpdateUserWord:
        final scheme = named[#schemeKey] as String;
        final line = _line(named);
        if (line == null) {
          return Future<UserWordMutationDto>.error(_stale);
        }
        final list = [..._store(scheme)];
        updated.add(named[#word] as String);
        updatedEntries.add(list[line]);
        list[line] = UserWordDto(
          id: line,
          word: named[#word] as String,
          code: named[#code] as String,
          weight: named[#weight] as String?,
          remove: list[line].remove,
        );
        _setStore(scheme, list);
        return (saveGate?.future ?? Future<void>.value()).then(
          (_) => const UserWordMutationDto(alreadyExists: false),
        );
      case #crateApiCoreReleaseUserWordsStockCache:
        return Future<void>.value();
      case #crateApiCoreAccountPendingWords:
        return Future.value('[]');
      case #crateApiCoreAccountPrepareSubmission:
        final request =
            jsonDecode(named[#entriesJson] as String) as Map<String, dynamic>;
        prepared.add([
          for (final entry in request['entries'] as List)
            (entry as Map)['word'] as String,
        ]);
        return Future.value(
          jsonEncode({
            'account_id': 1,
            'items': request['entries'],
            'already_pending': [],
            'already_published': [],
            'conflicts': [],
            'warnings': [
              {'message': '请核对编码'},
            ],
          }),
        );
      case #crateApiCoreContributionEnabled when contributes != null:
        return Future<bool>.value(contributes);
      case #crateApiCoreDraftDictionaryContribution:
        final request =
            jsonDecode(named[#entriesJson] as String) as Map<String, dynamic>;
        drafted.addAll([
          for (final entry in request['entries'] as List)
            (entry as Map)['word'] as String,
        ]);
        return Future.value(jsonEncode({'message': '已加入公共词库草稿'}));
      case #crateApiCoreAccountSubmitWords:
        final preview =
            jsonDecode(named[#previewJson] as String) as Map<String, dynamic>;
        submitted.add(jsonEncode(preview['items']));
        if (submitted.length == 1 && asksAgain) {
          return Future.value(jsonEncode({'confirmation': preview}));
        }
        return Future.value(
          jsonEncode({'status': 'Submitted', 'items': preview['items']}),
        );
      default:
        throw StateError('Unexpected bridge call: ${invocation.memberName}');
    }
  }
}

class _Controller extends AppController {
  _Controller(this.core, BridgePlatform platform)
    : super(
        info: BridgeInfo(
          platform: platform,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      );
  final _WordsCore core;

  @override
  void scheduleUserDictionaryPull() {}

  @override
  void scheduleUserDictionarySync() {}

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}

  @override
  Future<bool> syncUserDictionary({
    UserDictionarySyncDto? confirmedDeletions,
    bool automatic = false,
    bool blockUi = true,
  }) async {
    core.confirmed.add(confirmedDeletions);
    if (confirmedDeletions != null) pendingDictionarySync = null;
    return true;
  }
}

List<UserWordDto> _words(int count) => [
  for (var i = 0; i < count; i++) UserWordDto(id: i, word: '词$i', code: 'c$i'),
];

void main() {
  late _WordsCore core;
  late _Controller controller;

  void start(List<UserWordDto> words, {BridgePlatform? platform}) {
    core = _WordsCore(words);
    RustLib.initMock(api: core);
    controller = _Controller(core, platform ?? BridgePlatform.linux)
      ..accountUser = const AccountUserDto(id: 1)
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'official',
        ),
      ];
  }

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  /// The page above the main ones, as the App opens it.
  Future<void> openInShell(WidgetTester tester) async {
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => openUserWords(context, controller),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('自造词'), findsOneWidget);
  }

  for (final size in const [
    Size(320, 700),
    Size(390, 844),
    Size(700, 800),
    Size(1000, 800),
    Size(1440, 900),
  ]) {
    testWidgets('20000 words are built lazily at ${size.width.toInt()}', (
      tester,
    ) async {
      start(_words(20000));
      useWideWindow(tester, size);
      await openInShell(tester);
      final rows = find.byType(UserWordRow, skipOffstage: false);
      expect(rows.evaluate().length, inInclusiveRange(5, 60));

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -9000));
      await tester.pumpAndSettle();
      expect(find.text('词0'), findsNothing);
      expect(rows.evaluate().length, inInclusiveRange(5, 60));
      // Beside the list or in a bar below it: submitting stays in reach.
      expect(find.text('检测并提交（500）').hitTestable(), findsOneWidget);
    });
  }

  for (final width in [320.0, 390.0, 700.0, 1000.0, 1440.0]) {
    for (final scale in [1.0, 1.5]) {
      for (final platform in [BridgePlatform.android, BridgePlatform.linux]) {
        testWidgets('page and forms have room at ${width.toInt()}, text size '
            '$scale on ${platform.name}', (tester) async {
          start(_words(8), platform: platform);
          useWideWindow(tester, Size(width, 800));
          // No small window of its own: the form opens inside the App.
          final messenger = tester.binding.defaultBinaryMessenger
            ..setMockMethodCallHandler(
              quickAddChannel,
              (_) async => throw MissingPluginException(),
            );
          addTearDown(
            () => messenger.setMockMethodCallHandler(quickAddChannel, null),
          );
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          Future<void> tap(Finder finder) async {
            await tester.ensureVisible(finder);
            await tester.pumpAndSettle();
            await tester.tap(finder);
            await tester.pumpAndSettle();
          }

          await openInShell(tester);
          await tap(find.bySemanticsLabel('选择 词0'));
          expect(find.text('检测并提交（1）').hitTestable(), findsOneWidget);
          expect(cutTexts(tester), isEmpty);
          await tap(find.text('检测并提交（1）'));
          expect(find.text('警告 1'), findsOneWidget);
          expect(cutTexts(tester), isEmpty);
          await tap(find.text('取消'));
          expect(core.submitted, isEmpty);

          await tap(find.bySemanticsLabel(RegExp('^词2，')));
          expect(find.text('编辑自造词'), findsOneWidget);
          await tap(find.text('取消'));
          // The header scrolls away on a small screen.
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, 2000),
          );
          await tester.pumpAndSettle();
          expect(cutTexts(tester), isEmpty);
          await tap(find.bySemanticsLabel('添加').first);
          expect(cutTexts(tester), isEmpty);
          expectCodeField(tester, find.byKey(const ValueKey('code')));
          await tap(find.textContaining('批量').last);
          expect(find.text('Rime 词库文本'), findsOneWidget);
          await tap(find.text('取消'));

          await tester.tap(find.bySemanticsLabel('删除 词1'));
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('撤销').hitTestable(), findsOneWidget);
          await tester.tap(find.text('撤销'));
          await tester.pumpAndSettle();
          expect(core.deleted, isEmpty);
          expect(tester.takeException(), isNull);
        });
      }
    }
  }

  testWidgets('a deleted word never gets into a public draft', (tester) async {
    start(_words(3));
    core.contributes = true;
    useWideWindow(tester);
    await openInShell(tester);
    for (final word in ['词0', '词1']) {
      await tester.tap(find.bySemanticsLabel('选择 $word'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.bySemanticsLabel('删除 词0'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('生成公共草稿'));
    await tester.pumpAndSettle();
    expect(core.drafted, ['词1']);
    expect(core.deleted, ['词0']);
    expect(tester.takeException(), isNull);
  });

  group('after another deletion', () {
    /// Deletes [first] and, before its undo is over, [second].
    Future<void> deleteTwo(
      WidgetTester tester,
      String first,
      String second,
    ) async {
      start(_words(5));
      useWideWindow(tester);
      await openInShell(tester);
      for (final word in [first, second]) {
        await tester.tap(find.bySemanticsLabel('删除 $word'));
        await pumpAWhile(tester);
      }
      expect(core.deleted, [first]);
      expect(find.text('已删除 $second'), findsOneWidget);
    }

    testWidgets('a word can come back too', (tester) async {
      await deleteTwo(tester, '词3', '词1');
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      expect(core.deleted, ['词3']);
      expect(find.text('词1'), findsOneWidget);
      expect(find.text('撤销'), findsNothing);
      expect(controller.busy, isFalse);
    });

    testWidgets('a deleted word is not submitted', (tester) async {
      await deleteTwo(tester, '词3', '词1');
      await tester.tap(find.text('检测并提交（3）'));
      await tester.pumpAndSettle();
      expect(core.prepared, [
        ['词0', '词2', '词4'],
      ]);
      expect(core.deleted, ['词3', '词1']);
    });

    testWidgets('a word further down is deleted in its new line', (
      tester,
    ) async {
      await deleteTwo(tester, '词1', '词3');
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(core.deleted, ['词1', '词3']);
      expect(find.text('词条已变更，已刷新'), findsNothing);
      expect(find.text('词3'), findsNothing);
    });

    testWidgets('a word further down is changed in its new line', (
      tester,
    ) async {
      start(_words(5));
      useWideWindow(tester);
      await openInShell(tester);
      await tester.tap(find.bySemanticsLabel('删除 词1'));
      await pumpAWhile(tester);
      await tester.tap(find.bySemanticsLabel(RegExp('^词3，')));
      await tester.pumpAndSettle();
      expect(core.deleted, ['词1']);
      await tester.enterText(find.byType(EditableText).at(1), '改过的词');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(core.updated, ['改过的词']);
      expect(find.text('词条已变更，已刷新'), findsNothing);
    });

    testWidgets(
      'deleting the second of two equal words with different weights keeps the first',
      (tester) async {
        start(const [
          UserWordDto(id: 0, word: '词0', code: 'c0'),
          UserWordDto(id: 1, word: '重词', code: 'cc', weight: '100'),
          UserWordDto(id: 2, word: '重词', code: 'cc', weight: '200'),
        ]);
        useWideWindow(tester);
        await openInShell(tester);
        await tester.tap(find.bySemanticsLabel('删除 词0'));
        await pumpAWhile(tester);
        await tester.tap(find.bySemanticsLabel('删除 重词').last);
        await pumpAWhile(tester);

        expect(find.text('已删除 重词'), findsOneWidget);
        expect(find.text('重词'), findsOneWidget);

        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();

        expect(core.deletedEntries.map((e) => (e.word, e.weight)).toList(), [
          ('词0', null),
          ('重词', '200'),
        ]);
        expect(core.words.map((e) => (e.word, e.weight)).toList(), [
          ('重词', '100'),
        ]);
      },
    );

    testWidgets(
      'closing the window during an undo waits for the pending deletion',
      (tester) async {
        start(_words(3));
        core.deleteGate = Completer<void>();
        useWideWindow(tester);
        await openInShell(tester);
        await tester.tap(find.bySemanticsLabel('删除 词1'));
        await tester.pump();
        expect(core.deleted, isEmpty);

        var closed = false;
        final closing = mayCloseWindow(controller).then((ok) {
          closed = true;
          return ok;
        });
        await tester.pump();

        expect(core.deleteCalls, ['词1']);
        expect(closed, isFalse);

        core.deleteGate!.complete();
        await tester.pumpAndSettle();

        expect(await closing, isTrue);
        expect(core.deleted, ['词1']);
        expect(controller.busy, isFalse);
        expect(find.text('自造词'), findsNothing);
      },
    );

    testWidgets(
      'closing the window after undoing does not delete the word',
      (tester) async {
        start(_words(3));
        useWideWindow(tester);
        await openInShell(tester);
        await tester.tap(find.bySemanticsLabel('删除 词1'));
        await tester.pump();
        await tester.tap(find.text('撤销'));
        await tester.pumpAndSettle();

        expect(await mayCloseWindow(controller), isTrue);
        await tester.pump(const Duration(seconds: 5));
        expect(core.deleted, isEmpty);
      },
    );
  });

  testWidgets('a word of the scheme does not count as deleted', (tester) async {
    start(_words(3));
    core.stock = const [UserWordDto(id: 7, word: '词1', code: 'c1')];
    useWideWindow(tester);
    await openInShell(tester);
    await tester.enterText(find.byType(EditableText), 'c1');
    await pumpAWhile(tester);
    expect(find.text('词1'), findsNWidgets(2));
    await tester.tap(find.bySemanticsLabel('删除 词1'));
    await pumpAWhile(tester);
    expect(find.text('撤销'), findsOneWidget);
    expect(find.text('词1'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
  });

  testWidgets('a moved caret does not search again', (tester) async {
    start(_words(3));
    core.stock = const [UserWordDto(id: 7, word: '词库词', code: 'c1x')];
    useWideWindow(tester);
    await openInShell(tester);
    await tester.enterText(find.byType(EditableText), 'c1');
    await pumpAWhile(tester);
    expect(find.text('词库词'), findsOneWidget);
    expect(core.stockSearches, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(find.text('词库词'), findsOneWidget);
    await pumpAWhile(tester);
    expect(core.stockSearches, 1);
    // The list is read again after a deletion, and the scheme searched again.
    await tester.tap(find.bySemanticsLabel('删除 词1'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(core.stockSearches, 2);
    expect(find.text('词库词'), findsOneWidget);
  });

  for (final step in ['list', 'compare']) {
    testWidgets('a failed reload ($step) can be repeated beside old rows', (
      tester,
    ) async {
      start(_words(3));
      useWideWindow(tester);
      await openInShell(tester);
      final failure = StateError('词库文件正被占用');
      step == 'list'
          ? core.listFailure = failure
          : core.compareFailure = failure;
      controller.markUserWordsChanged('keytao');
      await tester.pumpAndSettle();
      expect(find.textContaining('正被占用'), findsOneWidget);
      expect(find.text('词2'), findsOneWidget);

      core
        ..listFailure = null
        ..compareFailure = null
        ..words = _words(5);
      // A deletion that waits for its undo is written first.
      await tester.tap(find.bySemanticsLabel('删除 词1'));
      await tester.pump();
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(core.deleted, ['词1']);
      expect(find.textContaining('正被占用'), findsNothing);
      expect(find.text('重试'), findsNothing);
      expect(find.text('检测并提交（4）'), findsOneWidget);
    });
  }

  testWidgets('a failure that no reload cures offers none', (tester) async {
    start(_words(3));
    core.deleteFailure = StateError('磁盘已满');
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.bySemanticsLabel('删除 词1'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.textContaining('磁盘已满'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  for (final scale in [1.0, 1.5]) {
    testWidgets('加词平台 stays whole below the header at text size $scale', (
      tester,
    ) async {
      start(_words(60));
      useWideWindow(tester, const Size(1200, 820));
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await openInShell(tester);
      final card = find.ancestor(
        of: find.text('加词平台'),
        matching: find.byType(AppCard),
      );
      final place = tester.getRect(card);
      // The header is 72 high.
      expect(place.top, 80);
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(CustomScrollView),
                  matching: find.byWidgetPredicate(
                    (widget) =>
                        widget is Scrollable && widget.axis == Axis.vertical,
                  ),
                )
                .first,
          )
          .position;
      expect(position.maxScrollExtent, greaterThan(1000));
      for (final offset in [
        4.0,
        40.0,
        100.0,
        700.0,
        position.maxScrollExtent,
      ]) {
        position.jumpTo(offset);
        await tester.pump();
        expect(tester.getRect(card), place, reason: 'scrolled by $offset');
        expect(find.bySemanticsLabel('打开加词平台').hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('检测并提交（60）'));
      await tester.pumpAndSettle();
      expect(core.prepared.single, hasLength(60));
    });
  }

  for (final width in [390.0, 1000.0]) {
    testWidgets('all of a row can be touched and has a name at '
        '${width.toInt()}', (tester) async {
      final semantics = tester.ensureSemantics();
      start(_words(5), platform: BridgePlatform.android);
      useWideWindow(tester, Size(width, 844));
      await openInShell(tester);
      for (final target in [
        find.bySemanticsLabel('选择 词0'),
        find.bySemanticsLabel(RegExp('^词0，')).first,
        find.bySemanticsLabel('删除 词0'),
      ]) {
        final size = tester.getSize(target);
        expect(size.shortestSide, greaterThanOrEqualTo(44), reason: '$target');
        expect(
          tester.getSemantics(target).rect.shortestSide,
          greaterThanOrEqualTo(44),
          reason: '$target semantics',
        );
      }
      // The long press for the tooltip has no node of its own without a name.
      expect(
        tester.getSemantics(find.bySemanticsLabel('删除 词0')),
        isSemantics(
          label: '删除 词0',
          isButton: true,
          hasTapAction: true,
          hasLongPressAction: true,
        ),
      );
      semantics.dispose();
    });
  }

  testWidgets('leaving through the navigation writes a pending deletion', (
    tester,
  ) async {
    start(_words(3));
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.bySemanticsLabel('删除 词1'));
    await tester.pump();
    expect(core.deleted, isEmpty);

    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    expect(find.text('自造词'), findsNothing);
    expect(core.deleted, ['词1']);
    expect(controller.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a deletion that fails after leaving is reported', (
    tester,
  ) async {
    start(_words(3));
    core.deleteFailure = StateError('磁盘已满');
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.bySemanticsLabel('删除 词1'));
    await tester.pump();
    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    expect(controller.error, contains('磁盘已满'));
    expect(controller.operationLogs.join('\n'), contains('磁盘已满'));
  });

  testWidgets('a changed form outlives its page and can still be saved', (
    tester,
  ) async {
    start(_words(3));
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.bySemanticsLabel(RegExp('^词1，')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).at(1), '改过的词');
    core.saveGate = Completer<void>();

    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    expect(find.text('编辑自造词'), findsOneWidget);
    expect(find.text('改过的词'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pump();
    // While it is written neither Escape nor the back button closes it.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.binding.handlePopRoute();
    await pumpAWhile(tester);
    expect(find.text('编辑自造词'), findsOneWidget);
    expect(find.text('放弃未保存的修改？'), findsNothing);

    core.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(core.updated, ['改过的词']);
    expect(find.text('编辑自造词'), findsNothing);
    controller.onPause();
  });

  testWidgets('Enter that ends a composition in a code does not save', (
    tester,
  ) async {
    start(_words(3));
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.bySemanticsLabel(RegExp('^词1，')));
    await tester.pumpAndSettle();
    await tester.showKeyboard(
      find.descendant(
        of: find.byKey(const ValueKey('code')),
        matching: find.byType(EditableText),
      ),
    );
    for (final (composing, saved) in [
      (const TextRange(start: 0, end: 3), <String>[]),
      (TextRange.empty, ['词1']),
    ]) {
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: 'teh',
          selection: const TextSelection.collapsed(offset: 3),
          composing: composing,
        ),
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(core.updated, saved);
    }
    expect(find.text('编辑自造词'), findsNothing);
  });

  for (final (name, leave) in [
    ('取消', (WidgetTester tester) => tester.tap(find.text('取消'))),
    (
      'Escape',
      (WidgetTester tester) async =>
          tester.sendKeyEvent(LogicalKeyboardKey.escape),
    ),
    (
      'the back button',
      (WidgetTester tester) => tester.binding.handlePopRoute(),
    ),
  ]) {
    testWidgets('$name asks before it drops a changed form', (tester) async {
      start(_words(3), platform: BridgePlatform.android);
      useWideWindow(tester, const Size(390, 844));
      await openInShell(tester);
      await tester.tap(find.bySemanticsLabel(RegExp('^词1，')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).at(1), '改过的词');
      await tester.pump();

      await leave(tester);
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(find.text('改过的词'), findsOneWidget);

      await leave(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(find.text('编辑自造词'), findsNothing);
      expect(core.updated, isEmpty);
    });
  }

  testWidgets('deletions confirmed after the page closed are still synced', (
    tester,
  ) async {
    start(_words(3));
    useWideWindow(tester);
    await openInShell(tester);
    final pending = controller.pendingDictionarySync = UserDictionarySyncDto(
      fileName: 'words',
      count: BigInt.one,
      message: '',
      pending: true,
      localDeletions: const [UserDictionaryDeletionDto(word: '词1', code: 'c1')],
      serverDeletions: const [],
    );
    controller.showToast('sync');
    await tester.pumpAndSettle();
    expect(find.text('确认同步删除'), findsOneWidget);
    core.confirmed.clear();

    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除并同步'));
    await tester.pumpAndSettle();
    expect(core.confirmed, [pending]);
  });

  testWidgets('a submission confirmed after the page closed is still sent', (
    tester,
  ) async {
    start(_words(1));
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.text('检测并提交（1）'));
    await tester.pumpAndSettle();
    expect(find.text('警告 1'), findsOneWidget);
    expect(core.submitted, isEmpty);

    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认提交'));
    await tester.pumpAndSettle();
    expect(core.submitted, hasLength(1));
    expect(controller.takePendingToast(), '已提交审核 1 条');
  });

  testWidgets('a submission with another question is shown again', (
    tester,
  ) async {
    start(_words(1));
    core.asksAgain = true;
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.text('检测并提交（1）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认提交'));
    await tester.pumpAndSettle();
    expect(core.submitted, hasLength(1));
    expect(find.text('警告 1'), findsOneWidget);
    await tester.tap(find.text('确认提交'));
    await tester.pumpAndSettle();
    expect(core.submitted, hasLength(2));
    expect(controller.takePendingToast(), '已提交审核 1 条');
  });

  testWidgets('another question after the page closed is reported', (
    tester,
  ) async {
    start(_words(1));
    core.asksAgain = true;
    useWideWindow(tester);
    await openInShell(tester);
    await tester.tap(find.text('检测并提交（1）'));
    await tester.pumpAndSettle();
    goToPage(controller, AppPage.input);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认提交'));
    await tester.pumpAndSettle();
    expect(core.submitted, hasLength(1));
    expect(controller.takePendingToast(), '提交内容已变化，请重新提交');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'finding 1: sync removing an earlier line while undo waits deletes the chosen weight',
    (tester) async {
      start(const [
        UserWordDto(id: 0, word: '词0', code: 'c0'),
        UserWordDto(id: 1, word: '重词', code: 'cc', weight: '100'),
        UserWordDto(id: 2, word: '重词', code: 'cc', weight: '200'),
      ]);
      useWideWindow(tester);
      await openInShell(tester);

      // Delete 重词/100; while undo waits, sync removes 词0 so line ids shift.
      await tester.tap(find.bySemanticsLabel('删除 重词').first);
      await tester.pump();
      core.words = [...core.words]..removeAt(0);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(core.words.map((w) => (w.word, w.weight)), [('重词', '200')]);
      expect(core.deletedEntries.map((w) => w.weight), ['100']);
      expect(controller.busy, isFalse);
    },
  );

  testWidgets(
    'finding 2: failed reload after delete still deletes or edits the chosen weight',
    (tester) async {
      start(const [
        UserWordDto(id: 0, word: '词0', code: 'c0'),
        UserWordDto(id: 1, word: '重词', code: 'cc', weight: '100'),
        UserWordDto(id: 2, word: '重词', code: 'cc', weight: '200'),
      ]);
      useWideWindow(tester);
      await openInShell(tester);

      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      core.failListOnce = true;

      // Within 4 s, edit 重词/100 even though reload after 词0 fails once.
      await tester.tap(find.bySemanticsLabel(RegExp('^重词，')).first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).at(1), '改后');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(core.words.map((w) => (w.word, w.weight)), [
        ('改后', '100'),
        ('重词', '200'),
      ]);
      expect(controller.busy, isFalse);
    },
  );

  testWidgets(
    'finding 3: deleting during a slow write then switching schemes writes to the original scheme',
    (tester) async {
      start(const []);
      core.schemeWords['keytao'] = const [
        UserWordDto(id: 0, word: '词0', code: 'c0'),
        UserWordDto(id: 1, word: '共词', code: 'gc'),
      ];
      core.schemeWords['xmjd'] = const [
        UserWordDto(id: 0, word: '占位', code: 'zw'),
        UserWordDto(id: 1, word: '共词', code: 'gc'),
      ];
      controller.installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'official',
        ),
        InstalledPackageDto(
          schemeKey: 'xmjd',
          active: false,
          hasPackageZip: true,
        ),
      ];
      useWideWindow(tester);
      await openInShell(tester);

      // Start deletion 1 and hold its write open.
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      core.deleteGate = Completer<void>();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();

      // While deletion 1 is writing, delete 共词 and switch to xmjd.
      await tester.tap(find.bySemanticsLabel('删除 共词'));
      await tester.pump();
      await pick(tester, '方案', '星猫键道·顶功');
      await tester.pump();

      core.deleteGate!.complete();
      await tester.pumpAndSettle();

      expect(core.schemeWords['keytao'], isEmpty);
      expect(core.schemeWords['xmjd']!.map((w) => w.word), ['占位', '共词']);
      expect(controller.busy, isFalse);
    },
  );

  testWidgets(
    'finding 4: deleting two more words during a slow write commits all three in order',
    (tester) async {
      start(_words(4));
      useWideWindow(tester);
      await openInShell(tester);

      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      core.deleteGate = Completer<void>();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();

      // While 词0 is writing, delete 词1 then 词2.
      await tester.tap(find.bySemanticsLabel('删除 词1'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('删除 词2'));
      await tester.pump();

      core.deleteGate!.complete();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(core.deleted, ['词0', '词1', '词2']);
      expect(core.words.map((w) => w.word), ['词3']);
      expect(controller.busy, isFalse);
    },
  );

  testWidgets(
    'random walk with fixed seeds deletes only chosen words in their chosen scheme',
    (tester) async {
      List<(String, String, String?, bool)> bag(List<UserWordDto> list) =>
          [for (final w in list) (w.word, w.code, w.weight, w.remove)]
            ..sort((a, b) => '$a'.compareTo('$b'));

      for (final seed in const [1, 7, 42, 99, 1337, 2026]) {
        final rng = math.Random(seed);
        start(const []);
        core.schemeWords['keytao'] = const [
          UserWordDto(id: 0, word: '甲', code: 'aa'),
          UserWordDto(id: 1, word: '重词', code: 'cc', weight: '100'),
          UserWordDto(id: 2, word: '重词', code: 'cc', weight: '200'),
          UserWordDto(id: 3, word: '双等', code: 'dd', weight: '5'),
          UserWordDto(id: 4, word: '双等', code: 'dd', weight: '5'),
          UserWordDto(id: 5, word: '乙', code: 'bb'),
        ];
        core.schemeWords['xmjd'] = const [
          UserWordDto(id: 0, word: '甲', code: 'aa'),
          UserWordDto(id: 1, word: '重词', code: 'cc', weight: '100'),
          UserWordDto(id: 2, word: '星词', code: 'xc'),
        ];
        controller.installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: true,
            hasPackageZip: true,
            source: 'official',
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            active: false,
            hasPackageZip: true,
          ),
        ];
        final expected = <String, List<UserWordDto>>{
          'keytao': [...core.schemeWords['keytao']!],
          'xmjd': [...core.schemeWords['xmjd']!],
        };
        final queued = <({String scheme, UserWordDto entry})>[];
        ({String scheme, UserWordDto entry})? undoable;
        var currentScheme = 'keytao';
        var syncSeq = 0;
        var editSeq = 0;
        final openGates = <Completer<void>>[];

        void removeOne(String scheme, UserWordDto target) {
          final list = expected[scheme]!;
          final index = list.indexWhere(
            (w) =>
                w.word == target.word &&
                w.code == target.code &&
                w.weight == target.weight &&
                w.remove == target.remove,
          );
          if (index >= 0) list.removeAt(index);
        }

        void applyQueued() {
          for (final item in queued) {
            removeOne(item.scheme, item.entry);
          }
          queued.clear();
        }

        void releaseGates() {
          for (final gate in openGates) {
            if (!gate.isCompleted) gate.complete();
          }
          openGates.clear();
        }

        useWideWindow(tester);
        await openInShell(tester);

        for (var step = 0; step < 14; step++) {
          final action = rng.nextInt(8);
          if (action == 0 || action == 1) {
            // Delete a visible word (optionally with slow write or failed read).
            final rows = tester
                .widgetList<UserWordRow>(find.byType(UserWordRow))
                .where((r) => !r.entry.remove)
                .toList();
            if (rows.isEmpty) continue;
            final picked = rows[rng.nextInt(rows.length)].entry;
            if (rng.nextBool()) {
              final gate = Completer<void>();
              openGates.add(gate);
              core.nextDeleteGate = gate;
            }
            if (rng.nextInt(4) == 0) core.failListOnce = true;
            final bins = find.bySemanticsLabel('删除 ${picked.word}');
            if (bins.evaluate().isEmpty) continue;
            final sameVisible = rows
                .where((r) => r.entry.word == picked.word)
                .toList();
            final idx = sameVisible.indexWhere((r) => r.entry == picked);
            if (idx < 0 || idx >= bins.evaluate().length) continue;
            if (undoable != null) {
              queued.add(undoable);
              undoable = null;
            }
            undoable = (scheme: currentScheme, entry: picked);
            await tester.tap(bins.at(idx));
            await tester.pump();
          } else if (action == 2) {
            // Undo last deletion (only the undoable row has an enabled 撤销).
            final activeUndo = find.descendant(
              of: find.byWidgetPredicate(
                (w) => w is DeletedWordRow && w.onUndo != null,
              ),
              matching: find.text('撤销'),
            );
            if (activeUndo.evaluate().isNotEmpty) {
              await tester.tap(activeUndo.first);
              await tester.pump();
              undoable = null;
            }
          } else if (action == 3) {
            // Sync inserts or removes an unrelated line in current scheme.
            final list = [...core.schemeWords[currentScheme]!];
            if (rng.nextBool() || list.length < 2) {
              final fresh = UserWordDto(
                id: 0,
                word: '同步${syncSeq++}',
                code: 'tb$syncSeq',
              );
              list.insert(0, fresh);
              expected[currentScheme]!.insert(0, fresh);
            } else {
              // Remove a line not currently pending delete/undo.
              final safeIdx = list.indexWhere(
                (w) =>
                    (undoable == null ||
                        undoable.scheme != currentScheme ||
                        undoable.entry.word != w.word) &&
                    !queued.any(
                      (q) =>
                          q.scheme == currentScheme &&
                          q.entry.word == w.word,
                    ),
              );
              if (safeIdx >= 0) {
                final gone = list.removeAt(safeIdx);
                removeOne(currentScheme, gone);
              }
            }
            core.schemeWords[currentScheme] = list;
          } else if (action == 4) {
            // Failed delete write on next commit: word must be restored.
            if (undoable != null && openGates.isEmpty) {
              core.failDeleteOnce = true;
              await tester.pump(const Duration(seconds: 4));
              await tester.pumpAndSettle();
              // Failed write did not remove undoable; earlier queued already wrote.
              applyQueued();
              undoable = null;
            }
          } else if (action == 5) {
            // Release slow writes and advance time to let queue settle.
            releaseGates();
            if (undoable != null && rng.nextBool()) {
              queued.add(undoable);
              undoable = null;
              await tester.pump(const Duration(seconds: 4));
            }
            await tester.pumpAndSettle();
            applyQueued();
          } else if (action == 6) {
            // Switch scheme while undo/write may be pending.
            final next = currentScheme == 'keytao' ? 'xmjd' : 'keytao';
            final nextLabel = next == 'keytao' ? '键道6' : '星猫键道·顶功';
            if (undoable != null) {
              queued.add(undoable);
              undoable = null;
            }
            await pick(tester, '方案', nextLabel);
            releaseGates();
            await tester.pumpAndSettle();
            applyQueued();
            currentScheme = next;
          } else if (action == 7) {
            // Edit a visible word after flushing pending deletes.
            releaseGates();
            await tester.pumpAndSettle();
            final rows = tester
                .widgetList<UserWordRow>(find.byType(UserWordRow))
                .where((r) => !r.entry.remove)
                .toList();
            if (rows.isEmpty) continue;
            final picked = rows[rng.nextInt(rows.length)].entry;
            final label = find.bySemanticsLabel(RegExp('^${picked.word}，'));
            final sameVisible = rows
                .where((r) => r.entry.word == picked.word)
                .toList();
            final idx = sameVisible.indexWhere((r) => r.entry == picked);
            if (idx < 0 || idx >= label.evaluate().length) continue;
            if (undoable != null) {
              queued.add(undoable);
              undoable = null;
            }
            await tester.tap(label.at(idx));
            await tester.pumpAndSettle();
            applyQueued();
            if (find.text('编辑自造词').evaluate().isNotEmpty) {
              final renamed = '改${editSeq++}';
              await tester.enterText(find.byType(EditableText).at(1), renamed);
              await tester.tap(find.text('保存'));
              await tester.pumpAndSettle();
              final expList = expected[currentScheme]!;
              final expIdx = expList.indexWhere(
                (w) =>
                    w.word == picked.word &&
                    w.code == picked.code &&
                    w.weight == picked.weight &&
                    w.remove == picked.remove,
              );
              if (expIdx >= 0) {
                expList[expIdx] = UserWordDto(
                  id: expList[expIdx].id,
                  word: renamed,
                  code: picked.code,
                  weight: picked.weight,
                  remove: picked.remove,
                );
              }
            }
          }
        }

        // Leave page (flush everything pending) and verify exact contents.
        if (undoable != null) {
          queued.add(undoable);
          undoable = null;
        }
        final closing = mayCloseWindow(controller);
        await tester.pump();
        releaseGates();
        await tester.pumpAndSettle();
        expect(await closing, isTrue);
        applyQueued();

        expect(controller.busy, isFalse, reason: 'seed $seed left busy');
        expect(
          bag(core.schemeWords['keytao']!),
          bag(expected['keytao']!),
          reason: 'seed $seed keytao mismatch',
        );
        expect(
          bag(core.schemeWords['xmjd']!),
          bag(expected['xmjd']!),
          reason: 'seed $seed xmjd mismatch',
        );
        expect(tester.takeException(), isNull);

        // Tear down cleanly before next seed.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller.dispose();
        RustLib.dispose();
      }
      // Leave a live controller for tearDown.
      start(const []);
    },
  );

  testWidgets(
    'a synchronous delete bridge error does not deadlock flush or later deletes',
    (tester) async {
      start(_words(3));
      useWideWindow(tester);
      await openInShell(tester);

      core.syncDeleteFailure = StateError('bridge not initialized');
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      // Trigger _flushPendingDeletes() via editing another entry; with the old
      // _drainFuture = _drainLoop() race, a synchronous throw left _drainFuture
      // non-null forever and hung _flushPendingDeletes().
      await tester.tap(find.bySemanticsLabel('删除 词1'));
      await tester.pumpAndSettle();
      expect(find.textContaining('bridge not initialized'), findsOneWidget);
      expect(find.text('词0'), findsOneWidget);

      // The second deletion still drains cleanly once its undo expires.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(core.deleted, ['词1']);
      expect(controller.busy, isFalse);

      // Disposing the page after RustLib.dispose() with a pending deletion also
      // completes without wedging the test runner or leaving pending deletes.
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      RustLib.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(controller.busy, isFalse);
      // Re-init mock so tearDown's RustLib.dispose() is balanced.
      RustLib.initMock(api: core);
    },
  );

  testWidgets(
    'auto-draft toggle stays in the more menu at 320, 390, 599 and 800 px',
    (tester) async {
      for (final width in [320.0, 390.0, 599.0, 800.0]) {
        start(_words(3), platform: BridgePlatform.android);
        core.contributes = true;
        useWideWindow(tester, Size(width, 844));
        await openInShell(tester);
        await tester.tap(find.bySemanticsLabel('更多'));
        await tester.pumpAndSettle();
        expect(
          find.text('自动创建公共词库草稿'),
          findsOneWidget,
          reason: 'width $width should expose auto-draft toggle',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller.dispose();
        RustLib.dispose();
      }
      start(const []);
    },
  );

  testWidgets(
    'failed reload after stale delete or edit shows read error and 重试, not 已刷新',
    (tester) async {
      start(_words(3));
      useWideWindow(tester);
      await openInShell(tester);

      // Stale delete followed by a failed reload: must show read error + 重试.
      core.words = const [];
      core.listFailure = StateError('词库文件无法读取');
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.textContaining('词库文件无法读取'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('词条已变更，已刷新'), findsNothing);

      // Recover list, then stale edit followed by a failed reload.
      core
        ..listFailure = null
        ..words = _words(3);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('词0'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel(RegExp('^词0，')).first);
      await tester.pumpAndSettle();
      core
        ..words = const []
        ..listFailure = StateError('磁盘读取失败');
      await tester.enterText(
        find.descendant(
          of: find.byType(DialogPane),
          matching: find.byType(EditableText),
        ).first,
        '词0改',
      );
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.textContaining('磁盘读取失败'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('词条已变更，已刷新'), findsNothing);
    },
  );

  testWidgets(
    '添加并部署 while busy does not display an unrelated stale controller error',
    (tester) async {
      start(_words(2), platform: BridgePlatform.android);
      useWideWindow(tester);
      controller
        ..busy = true
        ..error = '旧的无关错误';
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: controller.info.platform,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppDialog<void>(
                context,
                builder: (_) => quickAddForm(
                  controller,
                  package: 'keytao',
                  schema: 'keytao',
                ),
              ),
              child: const Text('打开加词'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开加词'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).at(0), '新词');
      await tester.enterText(find.byType(EditableText).at(1), 'xc');
      await tester.pump();
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();
      expect(find.textContaining('词条尚未添加'), findsOneWidget);
      expect(find.textContaining('旧的无关错误'), findsNothing);
    },
  );

  testWidgets(
    'two deletions queued, leave, lock released late writes both and ends busy cleanly',
    (tester) async {
      start(_words(3));
      useWideWindow(tester);
      await openInShell(tester);

      final gate0 = Completer<void>();
      core.deleteGate = gate0;
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();
      // Second deletion enqueues 词0 (now blocked on gate0) and puts 词1 in undo.
      await tester.tap(find.bySemanticsLabel('删除 词1'));
      await tester.pump();

      bool? closed;
      unawaited(mayCloseWindow(controller).then((value) => closed = value));
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      expect(closed, isNull);
      expect(controller.busy, isTrue);

      // After 10 s leave proceeds, but pending marks stay until the queue drains.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      expect(controller.busy, isTrue);

      // Dispose the page while the lock is still held.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(controller.busy, isTrue);

      // Lock released late: both deletions write in order, busy ends, no exception.
      gate0.complete();
      await tester.pumpAndSettle();
      expect(core.deleted, ['词0', '词1']);
      expect(core.words.map((w) => w.word), ['词2']);
      expect(controller.busy, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'lock never released: leave times out, busy ends with error logged when core answers',
    (tester) async {
      start(_words(3));
      useWideWindow(tester);
      await openInShell(tester);

      final gate = Completer<void>();
      core.deleteGate = gate;
      await tester.tap(find.bySemanticsLabel('删除 词0'));
      await tester.pump();

      bool? closed;
      unawaited(mayCloseWindow(controller).then((value) => closed = value));
      await tester.pump();
      await tester.pump(const Duration(seconds: 11));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      expect(controller.busy, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(controller.busy, isTrue);

      // Core times out on the file lock and answers with the busy error.
      gate.completeError(StateError('词库正被其他程序使用，请稍后重试'));
      await tester.pumpAndSettle();
      expect(controller.busy, isFalse);
      expect(core.words.map((w) => w.word), ['词0', '词1', '词2']);
      expect(
        controller.operationLogs.any((l) => l.contains('词库正被其他程序使用，请稍后重试')),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
