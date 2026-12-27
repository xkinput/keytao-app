import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/library/dictionary_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:keytao/src/ui/theme.dart';

import 'controller_parity_test.dart' show FakeCore, installedLocal;
import 'words_fixture.dart' show expectCodeField;

class EditorCore extends FakeCore {
  EditorCore({this.package = 'keytao', this.selected = true});
  final String package;
  final bool selected;
  List<String> words = ['不高兴', '不敢想'];
  List<String>? saved;
  String? recoded;
  String? replacement;
  Map<String, List<String>>? otherCodes;
  final destinationWords = <String, List<String>>{};
  final hidden = <String, List<String>>{};
  int edits = 0;
  bool overridden = false;
  String? savedCode;

  @override
  Future<void> crateApiCoreReleaseUserWordsStockCache() async {}

  @override
  Future<List<PackageSchemaDto>> crateApiCorePackageSchemas({
    required String schemeKey,
    bool? includeModelTranslators,
  }) async => [
    PackageSchemaDto(id: 'keytao-yjl', name: '键道6语句流', selected: selected),
  ];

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
    if (table == 'remove.txt') {
      final rows = [
        for (final entry in hidden.entries)
          for (final word in entry.value)
            DictionaryRowDto(word: word, code: entry.key, weight: '', table: table!, overridden: true),
      ];
      return DictionaryPageDto(rows: rows, total: rows.length, tables: [table!]);
    }
    final rows = destinationWords[query] ?? (otherCodes != null && query != 'bgx' ? <String>[] : words);
    return DictionaryPageDto(
      rows: [
        for (final word in rows)
          DictionaryRowDto(word: word, code: destinationWords.containsKey(query) ? query : 'bgx',
              weight: '100', table: 'keytao.phrase', overridden: overridden),
      ],
      total: rows.length,
      tables: const ['keytao.phrase'],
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
    expect(package, this.package);
    edits++;
    expect(schema, 'keytao-yjl');
    savedCode = code;
    expect(expected, destinationWords[code] ?? (code == 'bgx' ? words : <String>[]));
    saved = [...ordered];
    if (code == 'bgx') {
      words = ordered.where((w) => w != recodeWord).toList();
    } else {
      destinationWords[code] = [...ordered];
    }
    recoded = newCode;
    replacement = replacementWord;
  }

  @override
  Future<bool> crateApiCoreContributionEnabled() async => true;

  @override
  Future<List<String>> crateApiCoreDictionaryCandidateCodes({
    required String package, required String schema, required String word,
  }) async => otherCodes?[word] ?? [];

  @override
  Future<String> crateApiCoreDictionaryContributionDrafts() async => '[]';

  @override
  Future<String> crateApiCoreDraftDictionaryContribution({
    required int expectedAccountId,
    required String schema,
    required String entriesJson,
    String? orderJson,
  }) async {
    calls.add('draftDictionaryContribution');
    return '{"message":"draft"}';
  }
}

void main() {
  for (final action in CandidateQuickAction.values) {
    testWidgets('trusted ${action.name} edits a candidate immediately and retries only deployment', (tester) async {
      final api = EditorCore()
        ..otherCodes = {'不敢想': ['bgx']}
        ..deployFailure = 'offline deploy';
      RustLib.initMock(api: api);
      final c = AppController(info: const BridgeInfo(platform: BridgePlatform.macOs,
          appVersion: 'test', userRoot: '/isolated/dictionary'), quickAddWindow: true)
        ..local = installedLocal;
      final messages = <MethodCall>[];
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(quickAddChannel, (call) async { messages.add(call); return null; });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(quickAddChannel, null);
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
        controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl',
        initialWord: '不敢想', initialCode: 'bg', shortcut: true, quickAction: action,
      )));
      await tester.pumpAndSettle();
      expect(api.savedCode, 'bgx');
      expect(api.saved, action == CandidateQuickAction.pin ? ['不敢想', '不高兴'] : ['不高兴']);
      expect(find.text('保存并部署'), findsNothing);
      expect(messages.where((call) => call.method == 'close'), isEmpty);
      api.deployFailure = null;
      await tester.tap(find.text('重试部署'));
      await tester.pumpAndSettle();
      expect(api.edits, 1);
      expect(messages.last.method, 'close');
      expect(messages.last.arguments, true);
      expect(api.calls, isNot(contains('draftDictionaryContribution')));
    });
  }

  for (final action in CandidateQuickAction.values) {
    testWidgets('repeating ${action.name} redeploys the saved overlay without editing it', (tester) async {
      final api = EditorCore()..overridden = true;
      if (action == CandidateQuickAction.hide) {
        api.words.remove('不高兴');
        api.hidden['bgx'] = ['不高兴'];
      }
      RustLib.initMock(api: api);
      final c = AppController(info: const BridgeInfo(platform: BridgePlatform.macOs,
          appVersion: 'test', userRoot: '/isolated/dictionary'), quickAddWindow: true)..local = installedLocal;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(quickAddChannel, (_) async => null);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(quickAddChannel, null);
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
        controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl', initialWord: '不高兴',
        initialCode: 'bgx', shortcut: true, quickAction: action,
      )));
      await tester.pumpAndSettle();
      expect(api.edits, 0);
      expect(api.deployedPackages, [('keytao', 'keytao-yjl')]);
    });
  }
  for (final replay in [false, true]) {
    testWidgets(replay
        ? 'a replayed hide never hides a second matching completion implicitly'
        : 'nonliteral spelling can select its actual dictionary code', (tester) async {
      final code = replay ? 'bgx' : 'bu gan xiang';
      final api = EditorCore()..otherCodes = {'不敢想': [code]};
      if (replay) {
        api.hidden['bg'] = ['不敢想'];
      } else {
        api.destinationWords[code] = ['不敢想'];
      }
      RustLib.initMock(api: api);
      final c = AppController(info: const BridgeInfo(platform: BridgePlatform.macOs,
          appVersion: 'test', userRoot: '/isolated/dictionary'), quickAddWindow: true)..local = installedLocal;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(quickAddChannel, (_) async => null);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(quickAddChannel, null);
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
        controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl', initialWord: '不敢想',
        initialCode: 'bg', shortcut: true, quickAction: CandidateQuickAction.hide,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('选择「不敢想」的词库编码'), findsOneWidget);
      expect(api.edits, 0);
      await tester.tap(find.text(replay ? '取消' : code));
      await tester.pumpAndSettle();
      if (replay) {
        expect(api.deployedPackages, isEmpty);
      } else {
        expect(api.edits, 1);
        expect(api.savedCode, code);
        expect(api.saved, isEmpty);
      }
    });
  }
  for (final action in ['insert before', 'insert after', 'insert at another code', 'insert at an empty code', 'insert from a generated word',
      'rename', 'rename and recode', 'choose a code', 'reject a missing word']) {
    testWidgets('candidate popup resolves the clicked rank and can $action', (tester) async {
      final insert = action.startsWith('insert');
      final api = EditorCore()..otherCodes = {'不敢想': switch (action) {
        'choose a code' => ['bga', 'bgx'],
        'reject a missing word' || 'insert from a generated word' => [],
        _ => ['bgx'],
      }};
      api.destinationWords['ab'] = ['甲', '乙'];
      RustLib.initMock(api: api);
      final c = AppController(
        info: const BridgeInfo(platform: BridgePlatform.macOs, appVersion: 'test', userRoot: '/isolated/dictionary'),
        quickAddWindow: true,
      )..local = installedLocal;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(quickAddChannel, (_) async => null);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(quickAddChannel, null);
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
        controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl',
        initialWord: '不敢想', initialCode: 'bg', shortcut: true, insertAtCandidate: insert,
      )));
      if (action == 'choose a code') {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      } else {
        await tester.pumpAndSettle();
      }
      if (action == 'reject a missing word') {
        expect(find.textContaining('可编辑词库中没有'), findsOneWidget);
        expect(api.saved, isNull);
        expect(api.deployedPackages, isEmpty);
        return;
      }
      if (action == 'choose a code') {
        expect(find.text('选择「不敢想」的词库编码'), findsOneWidget);
        expect(api.saved, isNull);
        await tester.tap(find.text('bgx'));
        await tester.pumpAndSettle();
      }
      final sourceCode = action == 'insert from a generated word' ? 'bg' : 'bgx';
      expect(find.text('同码词条 · $sourceCode'), findsOneWidget);
      final field = find.descendant(of: find.byKey(const ValueKey('candidate-word')), matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(field).controller.text, insert ? '' : '不敢想');
      if (insert) {
        expectCodeField(tester, find.byKey(const ValueKey('insertion-code')));
        final code = find.descendant(of: find.byKey(const ValueKey('insertion-code')), matching: find.byType(EditableText));
        expect(tester.widget<EditableText>(code).controller.text, sourceCode);
        expect(find.text(action == 'insert from a generated word' ? '第 1 位' : '第 3 位 · 在「不敢想」之后'), findsOneWidget);
        if (action == 'insert at another code' || action == 'insert at an empty code') {
          await tester.enterText(code, action == 'insert at another code' ? 'ab' : 'empty');
          await tester.pump(const Duration(milliseconds: 200));
          await tester.pumpAndSettle();
        }
      }
      if (action == 'insert before' || action == 'insert at another code') {
        await tester.tap(find.text(action == 'insert before' ? '第 3 位 · 在「不敢想」之后' : '第 3 位 · 在「乙」之后'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(action == 'insert before' ? '第 2 位 · 在「不敢想」之前' : '第 2 位 · 在「甲」之后').last);
        await tester.pumpAndSettle();
      }
      await tester.enterText(field, '插入词');
      await tester.pumpAndSettle();
      if (action == 'rename and recode') {
        await tester.tap(find.text('改码 · bgx'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText).last, 'abc');
        await tester.pumpAndSettle();
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('保存并部署'));
      await tester.pumpAndSettle();
      expect(api.saved, switch (action) {
        'insert before' => ['不高兴', '插入词', '不敢想'],
        'insert after' => ['不高兴', '不敢想', '插入词'],
        'insert at another code' => ['甲', '插入词', '乙'],
        'insert at an empty code' || 'insert from a generated word' => ['插入词'],
        'rename and recode' => ['不高兴', '不敢想'],
        _ => ['不高兴', '插入词'],
      });
      expect(api.savedCode, switch (action) {
        'insert at another code' => 'ab', 'insert at an empty code' => 'empty', _ => sourceCode,
      });
      if (api.savedCode != 'bgx') expect(api.words, ['不高兴', '不敢想']);
      if (action == 'rename and recode') {
        expect(api.recoded, 'abc');
        expect(api.replacement, '插入词');
      }
      expect(api.deployedPackages, [('keytao', 'keytao-yjl')]);
    });
  }
  testWidgets('shortcut reports a deferred deploy before closing a saved change', (tester) async {
    final api = EditorCore(selected: false);
    RustLib.initMock(api: api);
    final c = AppController(
      info: const BridgeInfo(platform: BridgePlatform.macOs, appVersion: 'test', userRoot: '/isolated/dictionary'),
      quickAddWindow: true,
    )..local = installedLocal;
    final messages = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(quickAddChannel, (call) async {
      messages.add(call);
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(quickAddChannel, null);
      c.dispose();
      await api.events.close();
      RustLib.dispose();
    });
    await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
      controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl',
      initialWord: '不敢想', initialCode: 'bgx', shortcut: true,
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('编辑 不敢想'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(find.textContaining('启用此子方案'), findsOneWidget);
    expect(api.saved, ['不敢想', '不高兴']);
    expect(api.deployedPackages, isEmpty);
    expect(messages.where((call) => call.method == 'close'), isEmpty);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(messages.last.method, 'close');
    expect(messages.last.arguments, true);
  });

  testWidgets('shortcut window opens the originating chain and retries deployment without editing twice', (tester) async {
    final api = EditorCore();
    RustLib.initMock(api: api);
    final c = AppController(
      info: const BridgeInfo(platform: BridgePlatform.macOs, appVersion: 'test', userRoot: '/isolated/dictionary'),
      quickAddWindow: true,
    )..local = installedLocal;
    final messages = <(String, Object?)>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(quickAddChannel, (method) async {
      messages.add((method.method, method.arguments));
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(quickAddChannel, null);
      c.dispose();
      await api.events.close();
      RustLib.dispose();
    });
    await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(
      controller: c, initialPackage: 'keytao', initialSchema: 'keytao-yjl',
      initialWord: '不敢想', initialCode: 'bgx', shortcut: true,
    )));
    await tester.pumpAndSettle();
    expect(find.text('同码词条 · bgx'), findsOneWidget);
    expect(find.text('Rime 词库'), findsNothing);
    await tester.tap(find.bySemanticsLabel('编辑 不敢想'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶'));
    await tester.pumpAndSettle();
    api.deployFailure = 'offline deploy';
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(api.saved, ['不敢想', '不高兴']);
    expect(messages, [('setBusy', true), ('setBusy', false)]);
    api.saved = null;
    api.deployFailure = null;
    await tester.tap(find.text('重试部署'));
    await tester.pumpAndSettle();
    expect(api.saved, isNull);
    expect(api.deployedPackages, [('keytao', 'keytao-yjl'), ('keytao', 'keytao-yjl')]);
    expect(messages.last, ('close', true));
  });

  testWidgets('switching accounts invalidates an open private overlay edit', (tester) async {
    final core = EditorCore();
    RustLib.initMock(api: core);
    final c = AppController(info: const BridgeInfo(
      platform: BridgePlatform.macOs, appVersion: 'test', userRoot: '/isolated/dictionary',
    ))
      ..accountUser = const AccountUserDto(id: 7)
      ..local = installedLocal;
    addTearDown(() async {
      c.dispose();
      await core.events.close();
      RustLib.dispose();
    });
    await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(controller: c)));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^不敢想，')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('编辑 不敢想'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶'));
    await tester.pumpAndSettle();
    c.accountUser = const AccountUserDto(id: 8);
    c.showToast('account changed');
    await tester.pumpAndSettle();
    c.accountUser = const AccountUserDto(id: 7);
    c.showToast('account changed');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(core.saved, isNull);
    expect(core.calls, isNot(contains('deployActivePackage')));
    expect(find.textContaining('账号已切换'), findsOneWidget);
    // The form stays open with its changes.
    expect(find.text('保存并部署'), findsOneWidget);
  });

  testWidgets('a local package reusing a KeyTao schema only edits locally', (tester) async {
    final core = EditorCore(package: 'local-keytao');
    RustLib.initMock(api: core);
    final c = AppController(info: const BridgeInfo(
      platform: BridgePlatform.macOs, appVersion: 'test', userRoot: '/isolated/dictionary',
    ))
      ..accountUser = const AccountUserDto(id: 7)
      ..local = const LocalSchemaDto(
        installed: true, deployed: true, installedScheme: 'local-keytao', schemas: ['keytao-yjl'],
      );
    addTearDown(() async {
      c.dispose();
      await core.events.close();
      RustLib.dispose();
    });
    await tester.pumpWidget(KeyTaoTheme(platform: c.info.platform, home: DictionaryEditor(controller: c)));
    await tester.pumpAndSettle();
    expect(find.text('同步与草稿'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('^不敢想，')));
    await tester.pumpAndSettle();
    expect(find.text('纳入公共词库草稿'), findsNothing);
    await tester.tap(find.bySemanticsLabel('编辑 不敢想'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并部署'));
    await tester.pumpAndSettle();
    expect(core.saved, ['不敢想', '不高兴']);
    expect(core.calls, contains('deployActivePackage'));
    expect(core.calls, isNot(contains('draftDictionaryContribution')));
  });

  testWidgets(
    'offline editing preserves the initial chain and deploys reorder and recode',
    (tester) async {
      final core = EditorCore();
      RustLib.initMock(api: core);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/dictionary',
        ),
      )
        ..local = installedLocal
        ..installedPackages = const [
          InstalledPackageDto(schemeKey: 'keytao', active: true, hasPackageZip: true, source: 'official'),
        ];
      addTearDown(() async {
        c.dispose();
        await core.events.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: DictionaryEditor(controller: c),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('登录或注册'), findsOneWidget);
      expect(find.text('自动创建公共词库草稿'), findsNothing);
      await tester.tap(find.bySemanticsLabel(RegExp('^不敢想，')));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('编辑 不敢想'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('置顶'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并部署'));
      await tester.pumpAndSettle();
      expect(core.saved, ['不敢想', '不高兴']);
      expect(core.calls.where((v) => v == 'deployActivePackage'), hasLength(1));

      await tester.tap(find.bySemanticsLabel(RegExp('^不高兴，')));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('编辑 不高兴'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改编码'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).last, 'bgx');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('请输入不同的编码'), findsOneWidget);
      await tester.enterText(find.byType(EditableText).last, 'bgxx');
      await tester.pump();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并部署'));
      await tester.pumpAndSettle();
      expect(core.recoded, 'bgxx');
      expect(core.calls.where((v) => v == 'deployActivePackage'), hasLength(2));
    },
  );
}
