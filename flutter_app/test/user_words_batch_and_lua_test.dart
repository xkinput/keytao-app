import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/features/library/quick_add.dart';
import 'package:keytao/src/ui/features/library/submission.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, installedLocal;
import 'words_fixture.dart';

class _BatchLuaCore extends FakeCore {
  static const packages = [
    InstalledPackageDto(schemeKey: 'keytao', active: true, hasPackageZip: true, source: 'official'),
    InstalledPackageDto(schemeKey: 'rime_ice', active: false, hasPackageZip: true),
  ];

  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async => packages;

  final addedSingles = <(String, String, String)>[];
  final addedBatches = <(String, String)>[];
  final previewedBatchTexts = <String>[];
  final submittedPreviews = <String>[];
  final drafts = <(int, String, Object?)>[];
  bool automaticDrafts = false;
  bool failDraft = false;
  Object? prepareDeployFailure;
  Completer<void>? saveGate;
  LuaActionDto? pendingLuaAction;

  @override
  RimeDictPreviewDto crateApiCorePreviewRimeDictText({required String text}) {
    previewedBatchTexts.add(text);
    if (previewRimeDict case final handler?) return handler(text);
    return const RimeDictPreviewDto(validCount: 2, invalidCount: 0);
  }

  @override
  Future<void> crateApiCorePrepareQuickAddDeploy({
    required String packageKey,
    required List<UserWordDto> words,
  }) async {
    if (prepareDeployFailure case final failure?) throw failure;
    await super.crateApiCorePrepareQuickAddDeploy(
      packageKey: packageKey,
      words: words,
    );
  }

  @override
  Future<UserWordComparisonDto> crateApiCoreLookupUserWord({
    required String schemeKey,
    required String word,
    required String code,
  }) async => UserWordComparisonDto(
    entry: UserWordDto(id: 0, word: word, code: code),
    status: 'none',
    words: const [],
    codes: const [],
  );

  @override
  Future<UserWordMutationDto> crateApiCoreAddUserWord({
    required String schemeKey,
    required String word,
    required String code,
    String? weight,
  }) async {
    addedSingles.add((schemeKey, word, code));
    await saveGate?.future;
    return const UserWordMutationDto(alreadyExists: false);
  }

  @override
  Future<BatchAddUserWordsDto> crateApiCoreAddUserWordsBatch({
    required String schemeKey,
    required String text,
  }) async {
    addedBatches.add((schemeKey, text));
    return BatchAddUserWordsDto(
      addedCount: BigInt.from(2),
      duplicateCount: BigInt.zero,
      invalidLines: const [],
      addedEntries: const [
        UserWordDto(id: 1, word: '语句流', code: 'yjlu', weight: '100'),
        UserWordDto(id: 2, word: '键道输入', code: 'jdsr'),
      ],
    );
  }

  @override
  Future<bool> crateApiCoreContributionEnabled() async => automaticDrafts;

  @override
  Future<String> crateApiCoreDraftDictionaryContribution({
    required int expectedAccountId,
    required String schema,
    required String entriesJson,
    String? orderJson,
  }) async {
    drafts.add((expectedAccountId, schema, jsonDecode(entriesJson)));
    if (failDraft) throw StateError('offline');
    return jsonEncode({'message': '已创建公共草稿'});
  }

  @override
  Future<String> crateApiCoreAccountSubmitWords({
    required String previewJson,
  }) async {
    submittedPreviews.add(previewJson);
    final preview = jsonDecode(previewJson) as Map<String, dynamic>;
    return jsonEncode({'status': 'Submitted', 'items': preview['items']});
  }

  @override
  Future<LuaActionDto?> crateApiCoreClaimPendingLuaAction() async {
    final action = pendingLuaAction;
    pendingLuaAction = null;
    return action;
  }

  AccountUserDto sessionUser = const AccountUserDto(id: 7, name: 'tester');

  @override
  Future<AccountUserDto?> crateApiCoreAccountSession() async => sessionUser;
}

void main() {
  late _BatchLuaCore core;
  late AppController controller;

  setUp(() {
    // These tests exercise the embedded form on a host without native windows.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(quickAddChannel, (_) async => throw MissingPluginException());
    core = _BatchLuaCore();
    RustLib.initMock(api: core);
    controller =
        AppController(
            info: const BridgeInfo(
              platform: BridgePlatform.macOs,
              appVersion: 'test',
              userRoot: '/isolated/keytao',
            ),
          )
          ..local = installedLocal
          ..installedPackages = _BatchLuaCore.packages;
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(quickAddChannel, null);
    controller.dispose();
    await core.events.close();
    RustLib.dispose();
  });

  Future<void> openQuickAdd(
    WidgetTester tester, {
    String schema = 'keytao-yjl',
  }) async {
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showQuickAddUserWordDialog(
                context,
                controller,
                schemaId: schema,
                initialWord: '合成词',
                initialCode: 'hcce',
              ),
              child: const Text('打开加词'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开加词'));
    await tester.pumpAndSettle();
  }

  Future<void> saveQuickAdd(WidgetTester tester) async {
    await tester.tap(find.text('添加并部署'));
    await tester.pumpAndSettle();
    controller.onPause();
  }

  testWidgets('quick add opens a separate window without pushing a main route', (tester) async {
    const channel = MethodChannel('ink.rea.keytao/quick-add');
    MethodCall? opened;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opened = call;
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await openQuickAdd(tester);
    expect(opened?.method, 'open');
    expect((opened!.arguments as Map)['code'], 'hcce');
    expect(find.text('添加并部署'), findsNothing);
    expect(core.addedSingles, isEmpty);
  });

  test(
    'handleLuaActionUrl and pollPendingLuaAction queue add_user_word',
    () async {
      expect(
        controller.handleLuaActionUrl(
          'keytao://ime/add-word?schema=keytao-yjl&word=%E8%AF%AD%E5%8F%A5%E6%B5%81&code=yjlu',
        ),
        isTrue,
      );
      expect(controller.hasPendingLuaAction, isTrue);
      final fromUrl = controller.takePendingLuaAction()!;
      expect(fromUrl.action, 'add_user_word');
      expect(fromUrl.schema, 'keytao-yjl');
      expect(fromUrl.word, '语句流');
      expect(fromUrl.code, 'yjlu');
      expect(controller.hasPendingLuaAction, isFalse);

      core.pendingLuaAction = const LuaActionDto(
        action: 'add_user_word',
        schema: 'keytao',
      );
      await controller.pollPendingLuaAction();
      expect(controller.hasPendingLuaAction, isTrue);
      expect(controller.takePendingLuaAction()?.schema, 'keytao');
    },
  );

  testWidgets('iOS adds a word inside the App', (tester) async {
    controller.dispose();
    controller = AppController(info: const BridgeInfo(
      platform: BridgePlatform.ios, appVersion: 'test', userRoot: '/isolated/keytao',
    ))..local = installedLocal;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await openQuickAdd(tester);
    expect(find.byType(DialogPane), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(core.addedSingles, isEmpty);
  });

  testWidgets('submission sheet keeps its actions above the keyboard', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.reset);
    late BuildContext context;
    await tester.pumpWidget(KeyTaoTheme(
      platform: BridgePlatform.android,
      home: Builder(builder: (value) {
        context = value;
        return const SizedBox();
      }),
    ));
    final result = reviewDictionaryDraft(context, {
      'items': [{'word': '合成词', 'code': 'hcce'}],
      'conflicts': const [],
      'warnings': const [],
    });
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('确认提交')).bottom, lessThan(844 - 300));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
  });

  testWidgets('standalone form stays open after deploy failure and retries without writing twice', (tester) async {
    final native = <(String, Object?)>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(quickAddChannel, (call) async {
      native.add((call.method, call.arguments));
      return null;
    });
    core.deployFailure = 'dictionary read error';
    await tester.pumpWidget(KeyTaoTheme(
      platform: controller.info.platform,
      home: Scaffold(body: quickAddForm(controller, package: 'keytao',
          schema: 'keytao-yjl', initialWord: '合成词', initialCode: 'hcce', standalone: true)),
    ));
    await tester.tap(find.text('添加并部署'));
    await tester.pumpAndSettle();
    expect(native, [('setBusy', true), ('setBusy', false)]);
    expect(find.textContaining('dictionary read error'), findsOneWidget);
    core.deployFailure = null;
    await tester.tap(find.text('重试部署'));
    await tester.pumpAndSettle();
    controller.onPause();
    expect(native.last, ('close', true));
    expect(core.addedSingles, hasLength(1));
    expect(core.deployedPackages, [('keytao', 'keytao-yjl'), ('keytao', 'keytao-yjl')]);
    expect(core.preparedAddedWords.single.$1, 'keytao');
    expect(core.preparedAddedWords.single.$2.single.code, 'hcce');
  });

  testWidgets('libjd active scheme auto-deploys user word edits', (
    tester,
  ) async {
    controller
      ..inputEngine = 'libjd_engine'
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'rime_ice',
          active: true,
          hasPackageZip: true,
          engine: 'libjd_engine',
        ),
      ]
      ..local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        installedScheme: 'rime_ice',
        schemas: ['rime_ice'],
      );
    expect(controller.isUsingLibjd, isTrue);
    controller.markUserWordsChanged('rime_ice');
    await tester.pump(const Duration(milliseconds: 200));
    expect(core.calls.where((c) => c == 'deployActivePackage'), hasLength(1));
  });

  testWidgets('a targeted retry keeps a different package scheduled for deployment', (tester) async {
    controller
      ..inputEngine = 'libjd_engine'
      ..local = const LocalSchemaDto(installed: true, deployed: true, installedScheme: 'xmjd', schemas: ['xmjd6'])
      ..installedPackages = const [
        InstalledPackageDto(schemeKey: 'xmjd', active: true, hasPackageZip: true, engine: 'libjd_engine'),
      ]
      ..currentSchemaId = 'xmjd6';
    controller.markUserWordsChanged('xmjd');
    await controller.deployActivePackage(schemeKey: 'keytao', dictionaryPackage: 'keytao', dictionarySchema: 'keytao-yjl');
    await tester.pump(AppController.userWordsDeployDebounceDuration);
    expect(core.deployedPackages, [('keytao', 'keytao-yjl'), ('xmjd', 'xmjd6')]);
    controller.onPause();
  });

  testWidgets(
    'batch save deploys once and explicit consent creates one draft without submitting',
    (tester) async {
      controller.accountUser = const AccountUserDto(id: 7, name: 'tester');
      await openQuickAdd(tester);

      expect(find.text('快捷添加自造词'), findsOneWidget);
      expect(find.text('提交到加词平台'), findsNothing);
      expect(checkbox(tester).value, isFalse);
      expect(find.text('添加并部署'), findsOneWidget);

      await tester.tap(find.text('批量添加（Rime 格式）').last);
      await tester.pumpAndSettle();

      const rimeText =
          '---\nname: sample\n...\n# comment\n语句流\tyjlu\t100\n键道输入\tjdsr\n';
      await tester.enterText(find.byType(EditableText).first, rimeText);
      await tester.pumpAndSettle();

      expect(find.text('已识别 2 条词条'), findsOneWidget);

      await tester.ensureVisible(find.text('自动提交到 KeyTao 加词网站'));
      await tester.tap(find.text('自动提交到 KeyTao 加词网站'));
      await saveQuickAdd(tester);

      expect(core.addedBatches, hasLength(1));
      expect(core.addedBatches.single.$1, 'keytao');
      expect(core.calls.where((c) => c == 'deployActivePackage'), hasLength(1));

      expect(core.drafts, hasLength(1));
      expect(core.drafts.single.$1, 7);
      expect(core.drafts.single.$2, 'keytao-yjl');
      expect(core.drafts.single.$3, {
        'package': 'keytao',
        'explicitConsent': true,
        'entries': [
          {'word': '语句流', 'code': 'yjlu'},
          {'word': '键道输入', 'code': 'jdsr'},
        ],
      });
      expect(find.text('确认提交'), findsNothing);
      expect(core.submittedPreviews, isEmpty);
    },
  );

  testWidgets('logged out users can save with the website option disabled', (
    tester,
  ) async {
    await openQuickAdd(tester);
    expect(checkbox(tester).enabled, isFalse);
    expect(checkbox(tester).value, isFalse);
    expect(find.textContaining('登录或注册'), findsOneWidget);
    await saveQuickAdd(tester);
    expect(core.addedSingles.single, ('keytao', '合成词', 'hcce'));
    expect(core.drafts, isEmpty);
  });

  testWidgets('an account preference can be unchecked for a private entry', (
    tester,
  ) async {
    controller.accountUser = const AccountUserDto(id: 7, name: 'tester');
    core.automaticDrafts = true;
    await openQuickAdd(tester);
    expect(checkbox(tester).value, isTrue);
    await tester.tap(find.text('自动提交到 KeyTao 加词网站'));
    await saveQuickAdd(tester);
    expect(core.addedSingles, hasLength(1));
    expect(core.drafts, isEmpty);
  });

  testWidgets(
    'a failed automatic draft preserves the saved word and reports the failure',
    (tester) async {
      controller.accountUser = const AccountUserDto(id: 7, name: 'tester');
      core.automaticDrafts = true;
      core.failDraft = true;
      await openQuickAdd(tester);
      await saveQuickAdd(tester);
      expect(core.drafts.single.$3, {
        'package': 'keytao',
        'entries': [
          {'word': '合成词', 'code': 'hcce'},
        ],
      });
      expect(core.addedSingles, hasLength(1));
      expect(controller.takePendingToast(), contains('词条已保存，公共草稿未完成'));
    },
  );

  testWidgets('an account switch during local save invalidates consent', (
    tester,
  ) async {
    controller.accountUser = const AccountUserDto(id: 7);
    core.saveGate = Completer<void>();
    await openQuickAdd(tester);
    await tester.tap(find.text('自动提交到 KeyTao 加词网站'));
    await tester.tap(find.text('添加并部署'));
    await tester.pump();
    expect(core.addedSingles, hasLength(1));
    controller.accountUser = core.sessionUser = const AccountUserDto(id: 8);
    core.saveGate!.complete();
    await tester.pumpAndSettle();
    controller.onPause();
    expect(core.drafts, isEmpty);
    expect(core.submittedPreviews, isEmpty);
  });

  testWidgets('a different account must opt in again for an already open form', (
    tester,
  ) async {
    core.automaticDrafts = true;
    controller.accountUser = const AccountUserDto(id: 7);
    await openQuickAdd(tester);
    expect(checkbox(tester).value, isTrue);
    controller.accountUser = core.sessionUser = const AccountUserDto(id: 8);
    controller.showToast('account changed');
    await tester.pumpAndSettle();
    expect(checkbox(tester).value, isFalse);
    await saveQuickAdd(tester);
    expect(core.drafts, isEmpty);
    expect(core.addedSingles, hasLength(1));
  });

  for (final batch in [false, true]) {
    testWidgets(
      'retrying deployment keeps the saved ${batch ? 'batch' : 'word'} and its consent',
      (tester) async {
        controller.accountUser = const AccountUserDto(id: 7);
        core.deployFailure = 'dictionary read error';
        await openQuickAdd(tester);
        if (batch) {
          await tester.tap(find.text('批量添加（Rime 格式）').last);
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byType(EditableText).first,
            '语句流\tyjlu\n键道输入\tjdsr',
          );
        }
        await tester.ensureVisible(find.text('自动提交到 KeyTao 加词网站'));
        await tester.tap(find.text('自动提交到 KeyTao 加词网站'));
        await tester.tap(find.text('添加并部署'));
        await tester.pumpAndSettle();
        expect(find.textContaining('dictionary read error'), findsOneWidget);
        expect(find.text('重试部署'), findsOneWidget);
        expect(
          checkbox(tester).enabled,
          isFalse,
        );
        expect(core.drafts, isEmpty);
        controller.local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          installedScheme: 'rime_ice',
          schemas: ['rime_ice'],
        );
        controller.currentSchemaId = 'rime_ice';
        core.deployFailure = null;
        await tester.tap(find.text('重试部署'));
        await tester.pumpAndSettle();
        controller.onPause();
        expect(
          core.calls.where((c) => c == 'deployActivePackage'),
          hasLength(2),
        );
        expect(core.deployedPackages, [
          ('keytao', 'keytao-yjl'),
          ('keytao', 'keytao-yjl'),
        ]);
        expect(core.addedSingles, hasLength(batch ? 0 : 1));
        expect(core.addedBatches, hasLength(batch ? 1 : 0));
        expect(core.drafts, hasLength(1));
        expect(core.submittedPreviews, isEmpty);
        expect(find.text('快捷添加自造词'), findsNothing);
      },
    );
  }

  testWidgets('non-KeyTao quick add dialog hides website contribution', (
    tester,
  ) async {
    controller.local = const LocalSchemaDto(
      installed: true,
      deployed: true,
      installedScheme: 'rime_ice',
      schemas: ['rime_ice'],
    );
    await openQuickAdd(tester, schema: 'rime_ice');

    expect(find.text('快捷添加自造词'), findsOneWidget);
    expect(find.byType(AppCheckbox), findsNothing);
    expect(find.text('自动提交到 KeyTao 加词网站'), findsNothing);
    expect(find.text('添加并部署'), findsOneWidget);
  });

  testWidgets(
    'quick add during a running deployment explains the word was not added yet',
    (tester) async {
      await openQuickAdd(tester);
      await tester.enterText(find.byType(EditableText).at(0), '并发词');
      await tester.enterText(find.byType(EditableText).at(1), 'bfc');
      controller.busy = true;
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();

      expect(core.addedSingles, isEmpty);
      expect(find.textContaining('词条尚未添加'), findsOneWidget);
      expect(find.text('添加并部署'), findsOneWidget);

      controller.busy = false;
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();
      expect(core.addedSingles, [('keytao', '并发词', 'bfc')]);
      expect(core.calls.where((c) => c == 'deployActivePackage'), hasLength(1));
    },
  );

  testWidgets(
    'prepareQuickAddDeploy failure tells user the word was saved and retries deploy',
    (tester) async {
      core.prepareDeployFailure = StateError('runtime locked');
      await openQuickAdd(tester);
      await tester.enterText(find.byType(EditableText).at(0), '保留词');
      await tester.enterText(find.byType(EditableText).at(1), 'blc');
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();

      expect(core.addedSingles, [('keytao', '保留词', 'blc')]);
      expect(find.textContaining('词条已保存到本地'), findsOneWidget);
      expect(find.textContaining('runtime locked'), findsOneWidget);
      expect(find.text('重试部署'), findsOneWidget);

      core.prepareDeployFailure = null;
      await tester.tap(find.text('重试部署'));
      await tester.pumpAndSettle();
      expect(core.addedSingles, [('keytao', '保留词', 'blc')]);
      expect(core.calls.where((c) => c == 'deployActivePackage'), hasLength(1));
      expect(find.text('快捷添加自造词'), findsNothing);
    },
  );

  testWidgets(
    'batch preview uses Rust bridge counts and surfaces header errors without importing',
    (tester) async {
      await openQuickAdd(tester);
      await tester.tap(find.text('批量添加（Rime 格式）').last);
      await tester.pumpAndSettle();

      core.previewRimeDict = (_) =>
          const RimeDictPreviewDto(validCount: 3, invalidCount: 1);
      const reversed =
          'name: reversed\ncolumns: [code, text]\n...\nyjlu\t语句流\n';
      await tester.enterText(find.byType(EditableText).first, reversed);
      await tester.pumpAndSettle();

      expect(core.previewedBatchTexts, contains(reversed));
      expect(find.text('已识别 3 条词条，1 行格式无效将被忽略'), findsOneWidget);

      core.previewRimeDict = (_) =>
          throw StateError('词库表头 columns 缺少 code 列，无法导入');
      await tester.enterText(
        find.byType(EditableText).first,
        '---\ncolumns: [text, weight]\n...\n词\t1\n',
      );
      await tester.pumpAndSettle();

      expect(find.text('词库表头 columns 缺少 code 列，无法导入'), findsOneWidget);
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();
      expect(core.addedBatches, isEmpty);
      expect(find.text('词库表头 columns 缺少 code 列，无法导入'), findsOneWidget);
    },
  );
}
