import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:material_ui/material_ui.dart';

import 'words_fixture.dart';

const _entry = UserWordDto(id: 0, word: '测试词', code: 'csci');
const _conflictingEntry = UserWordDto(id: 1, word: '冲突词', code: 'cfci');

class _DeleteCore implements RustLibApi {
  final deleted = <Invocation>[];
  final actions = <String>[];
  bool hasEntry = true;
  Completer<void>? deleteGate;
  Object? deleteFailure;
  final prepared = <List<dynamic>>[];
  final submitted = <List<dynamic>>[];
  bool warnBeforeSubmit = false;
  bool includeConflict = false;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiCoreListUserWords:
        return Future.value(<UserWordDto>[
          if (hasEntry) _entry,
          if (includeConflict) _conflictingEntry,
        ]);
      case #crateApiCoreCompareUserWords:
        return Future.value([
          if (hasEntry)
            const UserWordComparisonDto(
              entry: _entry,
              status: 'none',
              words: [],
              codes: [],
            ),
          if (includeConflict)
            const UserWordComparisonDto(
              entry: _conflictingEntry,
              status: 'code_taken',
              words: ['已有词'],
              codes: [],
            ),
        ]);
      case #crateApiCoreDeleteUserWord:
        actions.add('delete');
        deleted.add(invocation);
        if (deleteFailure case final failure?) {
          return Future<void>.error(failure);
        }
        hasEntry = false;
        return deleteGate?.future ?? Future<void>.value();
      case #crateApiCoreAccountPendingWords:
        return Future.value('[]');
      case #crateApiCoreAccountPrepareSubmission:
        final request = jsonDecode(invocation.namedArguments[#entriesJson] as String)
            as Map<String, dynamic>;
        final items = request['entries'] as List<dynamic>;
        prepared.add(items);
        return Future.value(jsonEncode({
          'account_id': 1,
          'items': items,
          'already_pending': [],
          'already_published': [],
          'conflicts': [],
          'warnings': [
            if (warnBeforeSubmit) {'message': '请核对编码'},
          ],
        }));
      case #crateApiCoreAccountSubmitWords:
        final preview = jsonDecode(invocation.namedArguments[#previewJson] as String)
            as Map<String, dynamic>;
        final items = preview['items'] as List<dynamic>;
        submitted.add(items);
        return Future.value(jsonEncode({'status': 'Submitted', 'items': items}));
      default:
        throw StateError('Unexpected bridge call: ${invocation.memberName}');
    }
  }
}

class _UserWordsController extends AppController {
  _UserWordsController(this.actions)
    : super(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      );

  final List<String> actions;

  @override
  void scheduleUserDictionarySync() {}

  @override
  Future<bool> syncUserDictionary({
    UserDictionarySyncDto? confirmedDeletions,
    bool automatic = false,
    bool blockUi = true,
  }) async {
    actions.add('sync');
    return true;
  }
}

void main() {
  late _DeleteCore core;
  late AppController controller;

  setUp(() {
    core = _DeleteCore();
    RustLib.initMock(api: core);
    controller = _UserWordsController(core.actions)
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'local-a',
          active: false,
          hasPackageZip: true,
        ),
        InstalledPackageDto(
          schemeKey: 'local-b',
          active: false,
          hasPackageZip: true,
        ),
      ];
  });

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  Future<void> openPage(
    WidgetTester tester, {
    String schemeKey = 'local-a',
  }) async {
    useWideWindow(tester);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: UserWordsPage(controller: controller, schemeKey: schemeKey),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('删除 ${_entry.word}'));
    await tester.pumpAndSettle();
    expect(core.deleted, isEmpty);
  }

  testWidgets('the undo line expires after 4 s and commits deletion once', (
    tester,
  ) async {
    await openPage(tester);
    expect(find.text('已删除 ${_entry.word}'), findsOneWidget);
    expect(find.text('撤销'), findsOneWidget);
    // openPage lets the line appear, which takes less than a second.
    await tester.pump(const Duration(seconds: 3));
    expect(core.deleted, isEmpty);

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(core.deleted, hasLength(1));
    expect(core.deleted.single.namedArguments, {
      #schemeKey: 'local-a',
      #id: _entry.id,
      #expectedWord: _entry.word,
      #expectedCode: _entry.code,
      #expectedWeight: _entry.weight,
      #expectedRemove: _entry.remove,
    });
    expect(controller.busy, isFalse);
  });

  testWidgets('undo keeps the word without persisting a deletion', (
    tester,
  ) async {
    await openPage(tester);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));

    expect(core.deleted, isEmpty);
    expect(controller.busy, isFalse);
    expect(find.text(_entry.word), findsOneWidget);
  });

  testWidgets('leaving the page commits before the undo timeout', (
    tester,
  ) async {
    await openPage(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));

    expect(core.deleted, hasLength(1));
    expect(controller.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'switching schemes commits the pending word to its original scheme',
    (tester) async {
      await openPage(tester);
      await pick(tester, '方案', 'local-b');
      await tester.pumpAndSettle();

      expect(core.deleted, hasLength(1));
      expect(core.deleted.single.namedArguments[#schemeKey], 'local-a');
      expect(find.text('撤销'), findsNothing);
      expect(controller.busy, isFalse);
    },
  );

  testWidgets('adding a word first commits the pending deletion', (
    tester,
  ) async {
    await openPage(tester);
    String? openedPackage;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(quickAddChannel, (call) async {
      expect(call.method, 'open');
      expect(core.deleted, hasLength(1));
      openedPackage = (call.arguments as Map)['packageKey'] as String?;
      return false;
    });
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();

    expect(core.deleted, hasLength(1));
    expect(find.text('撤销'), findsNothing);
    expect(openedPackage, 'local-a');
  });

  testWidgets('sync waits for the pending deletion to be committed', (
    tester,
  ) async {
    controller.accountUser = const AccountUserDto(id: 1);
    await openPage(tester, schemeKey: 'keytao');
    core.actions.clear();
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();

    expect(core.actions, ['delete', 'sync']);
    expect(core.deleted, hasLength(1));
    expect(controller.busy, isFalse);
  });

  testWidgets('detect and submit needs no checkbox and reviews warnings', (
    tester,
  ) async {
    core.includeConflict = true;
    controller
      ..accountUser = const AccountUserDto(id: 1)
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'official',
        ),
      ];
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: UserWordsPage(controller: controller, schemeKey: 'keytao'),
      ),
    );
    await tester.pumpAndSettle();
    expect(core.prepared, isEmpty);

    core.warnBeforeSubmit = true;
    await tester.tap(find.text('检测并提交（1）'));
    await tester.pumpAndSettle();
    expect(core.submitted, isEmpty);
    expect(find.text('警告 1'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    core.warnBeforeSubmit = false;
    await tester.tap(find.text('检测并提交（1）'));
    await tester.pumpAndSettle();
    expect(core.prepared, hasLength(2));
    expect(core.submitted.single, [
      {'word': _entry.word, 'code': _entry.code},
    ]);
    expect(find.text('已提交审核'), findsOneWidget);
  });

  testWidgets('leaving during an action flush does not write twice', (
    tester,
  ) async {
    await openPage(tester);
    core.deleteGate = Completer<void>();
    await pick(tester, '方案', 'local-b');
    expect(core.deleted, hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    core.deleteGate!.complete();
    await tester.pumpAndSettle();

    expect(core.deleted, hasLength(1));
    expect(controller.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed deletion restores the word and stops the next action', (
    tester,
  ) async {
    await openPage(tester);
    core.deleteFailure = StateError('删除失败');
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();

    expect(core.deleted, hasLength(1));
    expect(find.text(_entry.word), findsOneWidget);
    expect(find.textContaining('删除失败'), findsOneWidget);
    expect(find.text('快捷添加自造词'), findsNothing);
    expect(controller.busy, isFalse);
  });

  testWidgets('a quick delete after undo can still be flushed on leaving', (
    tester,
  ) async {
    await openPage(tester);
    await tester.tap(find.text('撤销'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.tap(find.bySemanticsLabel('删除 ${_entry.word}'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    expect(core.deleted, hasLength(1));
    expect(controller.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the time of an undone deletion does not end a newer one', (
    tester,
  ) async {
    await openPage(tester);
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('撤销'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.tap(find.bySemanticsLabel('删除 ${_entry.word}'));
    await tester.pumpAndSettle();
    // The first 4 s are over by now.
    await tester.pump(const Duration(seconds: 3));

    expect(core.deleted, isEmpty);
    expect(find.text(_entry.word), findsNothing);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));

    expect(core.deleted, isEmpty);
    expect(find.text(_entry.word), findsOneWidget);
    expect(controller.busy, isFalse);
  });

  testWidgets('undo stays in reach while the list is filtered', (tester) async {
    await openPage(tester);
    await tester.enterText(find.byType(EditableText), 'zzz');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的词语'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(core.deleted, isEmpty);
  });
}
