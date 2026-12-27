import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/library/dictionary_page.dart';
import 'package:keytao/src/ui/features/library/learning_page.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:keytao/src/ui/shell_frame.dart' show ShellFrame;

import 'shots.dart';

const _words = {
  '词库同步': 'cktb',
  '语法模型': 'yfmx',
  '生椰拿铁': 'eynt',
  '苏堤春晓': 'sdjx',
  '葱油拌面': 'cybm',
  '灰度发布': 'hdfb',
  '需求评审': 'xqpe',
  '回滚方案': 'hgfx',
  '城市漫步': 'jemb',
  '多维表格': 'dwbg',
  '对齐一下': 'dqyx',
  '情绪价值': 'qxjf',
};

const _phrases = [
  ('又', 'a'),
  ('宾', 'bb'),
  ('并不比', 'bbb'),
  ('彬彬', 'bbbb'),
  ('并不表示', 'bbbe'),
  ('宾部', 'bbbj'),
  ('不卑不亢', 'bbbk'),
  ('并不曾', 'bbc'),
  ('宾词', 'bbck'),
  ('步骤', 'bjfd'),
  ('不敢想', 'bgx'),
  ('不高兴', 'bgx'),
  ('比', 'bk'),
  ('笔画', 'bkhq'),
];

const _sentence = [
  ('夜色', 'yese'),
  ('落下', 'llxs'),
  ('来', 'lh'),
  ('时', 'ek'),
  ('，', ''),
  ('桌前', 'flqm'),
  ('只', 'fk'),
  ('剩下', 'erxs'),
];

class _Core extends ShotCore {
  List<UserWordDto> userWords = [
    for (final MapEntry(key: word, value: code) in _words.entries)
      UserWordDto(
        id: _words.keys.toList().indexOf(word),
        word: word,
        code: code,
      ),
  ];
  Completer<void>? wordsGate;
  Object? wordsFailure, dictionaryFailure;
  bool codes = true, schemas = true;
  Completer<void>? planGate;
  String typed = '';

  Future<T> _answer<T>(T value, Object? failure) async {
    await wordsGate?.future;
    if (failure != null) throw failure;
    return value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final named = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreListUserWords:
        return _answer(
          named[#schemeKey] == 'xmjd'
              ? userWords.take(5).toList()
              : named[#schemeKey] == 'local-custom'
              ? <UserWordDto>[]
              : userWords,
          wordsFailure,
        );
      case #crateApiCoreCompareUserWords:
        return _answer([
          for (final word in userWords)
            UserWordComparisonDto(
              entry: word,
              status: word.id % 5 == 0 ? 'code_taken' : 'new',
              words: [if (word.id % 5 == 0) '测试'],
              codes: const [],
            ),
        ], wordsFailure);
      case #crateApiCoreLookupUserWord:
        return Future.value(
          UserWordComparisonDto(
            entry: UserWordDto(
              id: 0,
              word: named[#word] as String,
              code: named[#code] as String,
            ),
            status: 'code_taken',
            words: const ['测试'],
            codes: const [],
          ),
        );
      case #crateApiCoreAccountSyncUserDictionary:
        return Future.value(
          UserDictionarySyncDto(
            fileName: 'keytao',
            count: BigInt.zero,
            message: '',
            pending: false,
            localDeletions: const [],
            serverDeletions: const [],
          ),
        );
      case #crateApiCoreSearchStockWords:
        return Future.value(const <UserWordDto>[]);
      case #crateApiCoreAccountPendingWords:
        return Future.value(
          jsonEncode([
            for (final word in ['苏堤春晓', '城市漫步'])
              {'word': word, 'code': _words[word]},
          ]),
        );
      case #crateApiCoreDeleteUserWord ||
          #crateApiCoreReleaseUserWordsStockCache:
        return Future<void>.value();
      case #crateApiCoreContributionEnabled:
        return Future.value(true);
      case #crateApiCoreDictionaryContributionDrafts:
        return Future.value(
          jsonEncode([
            {
              'items': [
                for (final word in ['词库同步', '语法模型', '生椰拿铁']) {'word': word},
              ],
            },
          ]),
        );
      case #crateApiCorePackageSchemas:
        if (!schemas) return Future.value(const <PackageSchemaDto>[]);
        return Future.value(const [
          PackageSchemaDto(id: 'keytao', name: '键道6', selected: true),
          PackageSchemaDto(id: 'keytao-yjl', name: '键道6语句流', selected: false),
        ]);
      case #crateApiCoreBrowseDictionary:
        if (dictionaryFailure case final failure?) {
          return Future<DictionaryPageDto>.error(failure);
        }
        final query = named[#query] as String;
        final rows = [
          for (final (word, code) in _phrases)
            if (named[#exactCode] as bool
                ? code == query
                : code.startsWith(query) || word.contains(query))
              DictionaryRowDto(
                word: word,
                code: code,
                weight: word.length == 1 ? '10' : '100',
                table: word.length == 1 ? 'keytao.single' : 'keytao.phrase',
                overridden: word == '不敢想',
              ),
        ];
        // As many as a full page, with more behind it.
        final many = query.isEmpty && (named[#offset] as int) < 200;
        return Future.value(
          DictionaryPageDto(
            rows: many
                ? [for (var i = 0; i < 40; i++) rows[i % rows.length]]
                : rows,
            total: many ? 213 : rows.length,
            tables: const ['keytao.phrase', 'keytao.single'],
          ),
        );
      case #crateApiCoreLearningRuntimeInfo:
        return Future.value(
          jsonEncode({
            'activeSchemaId': 'keytao',
            'activeSchemaName': '键道6',
            'schemas': [
              {'id': 'keytao', 'name': '键道6'},
              {'id': 'xmjd', 'name': '星猫键道·顶功'},
            ],
          }),
        );
      case #crateApiCorePlanLearningSentence:
        return (planGate?.future ?? Future<void>.value()).then(
          (_) => jsonEncode({
            'schemaId': 'keytao',
            'schemaName': '键道6',
            'segments': [
              if (codes)
                for (final (text, code) in _sentence)
                  {
                    'text': text,
                    'learnable': code.isNotEmpty,
                    'primaryCode': code,
                    'codes': [code],
                    'isPhrase': text.length > 1,
                    'missing': false,
                  },
            ],
          }),
        );
      case #crateApiCoreAccountPrepareSubmission:
        final entry = {'word': '灰度发布', 'code': 'hdfb'};
        return Future.value(
          jsonEncode({
            'account_id': 1,
            'items': [
              entry,
              {'word': '生椰拿铁', 'code': 'eynt'},
            ],
            'already_pending': <Object>[],
            'already_published': <Object>[],
            'order_weights': {'灰度发布': 101},
            'conflicts': [
              {
                'word': '情绪价值',
                'code': 'qxjf',
                'message': '词条「情绪价值」在编码「qxjf」的组合已存在',
              },
            ],
            'warnings': [
              {...entry, 'message': '编码「hdfb」已被词条「后缀」占用，将创建重码'},
            ],
          }),
        );
      case #crateApiCoreEditDictionary:
        return Future<void>.value();
      case #crateApiCoreDraftDictionaryContribution:
        return Future.value(jsonEncode({'message': '已加入公共词库草稿'}));
      case #crateApiCoreLearningResetSession || #crateApiCoreLearningProcessKey:
        final key = named[#keycode] as int?;
        typed = key == null
            ? ''
            : key > 127
            ? typed.substring(0, typed.length - 1)
            : typed + String.fromCharCode(key);
        return Future.value(
          jsonEncode({
            'available': true,
            'preedit': typed,
            'candidates': [
              if (typed == 'ye')
                for (final (i, (text, comment)) in const [
                  ('也', ''),
                  ('夜色', '~se'),
                  ('业', '~aiaa'),
                ].indexed)
                  {'label': '${i + 1}', 'text': text, 'comment': comment},
            ],
          }),
        );
      case #crateApiCoreGetRimeSyncSettings:
        return Future.value(
          RimeSyncSettingsDto(
            installationId: 'keytao-pc',
            syncDir: '',
            effectiveSyncDir: r'D:\KeyTao\sync',
            defaultSyncDir: r'D:\KeyTao\sync',
            packageSyncDir: r'D:\KeyTao\sync',
            lastSyncAt: BigInt.from(
              DateTime(2026, 12, 26, 21, 40).millisecondsSinceEpoch,
            ),
          ),
        );
      case #crateApiCoreLearningCloseSession:
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

late _Core _core;

class _Controller extends ShotController {
  _Controller(super.platform);

  @override
  void signIn() => accountUser = const AccountUserDto(
    id: 1,
    nickname: '键友',
    email: 'rime@example.invalid',
    level: AccountLevelDto(value: 3, name: '编辑', approvedCount: 40),
    badges: [
      AccountBadgeDto(key: 'sponsor', name: '赞助者'),
      AccountBadgeDto(key: 'admin', name: '管理员'),
    ],
  );

  /// Another program holds the files.
  @override
  Future<bool> deployActivePackage({
    String? schemeKey,
    String? dictionaryPackage,
    String? dictionarySchema,
  }) async {
    error = '词典文件正被占用';
    return false;
  }

  /// Stops halfway.
  @override
  Future<bool> downloadCloudPackage(String id) {
    cloudTransferProgress = CloudTransferProgressDto(
      direction: 'download',
      schemeKey: id,
      bytesTransferred: BigInt.from(8000000),
      totalBytes: BigInt.from(19293798),
    );
    notifyListeners();
    return Completer<bool>().future;
  }
}

Future<void> _escape(Shots s) async {
  await s.tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await s.settle();
}

/// Daily use with the official scheme, whose words can be shared.
ShotController _app(
  Shots s, {
  bool signedIn = false,
  BridgePlatform? platform,
}) {
  final c = _Controller(platform ?? s.platform);
  c.installedPackages = [
    for (final package in c.installedPackages)
      InstalledPackageDto(
        schemeKey: package.schemeKey,
        version: package.version,
        source: package.schemeKey == 'keytao' ? 'official' : package.source,
        displayName: package.displayName,
        active: package.active,
        hasPackageZip: true,
        logoPath: package.logoPath,
      ),
  ];
  if (signedIn) {
    c
      ..signIn()
      ..lastSchemeSyncAt = '2026-12-26T21:40:08'
      ..cloudPackages = [
        for (final (id, name, version, size, date) in const [
          ('keytao', '键道6', '2026.12.20', 19293798, '2026-12-20T09:12:36'),
          ('xmjd', '星猫键道·顶功', '2026.11.30', 10171187, '2026-12-02T22:05:11'),
        ])
          {
            'id': id,
            'schemeKey': id,
            'name': name,
            'version': version,
            'size': size,
            'createAt': date,
          },
      ];
  }
  return c;
}

BuildContext _page(Shots s) => s.tester.element(find.byType(ShellFrame).first);

Finder _row(String word) => find.bySemanticsLabel(RegExp('^$word，'));

Future<void> _overview(Shots s) async {
  Future<ShotController> open({
    bool signedIn = false,
    BridgePlatform? platform,
  }) async {
    final c = _app(s, signedIn: signedIn, platform: platform);
    await s.open(c, page: AppPage.library);
    return c;
  }

  await open();
  await s.shoot('library');
  await s.shootFull('library-full');
  await open(signedIn: true);
  await s.shoot('library-signed-in');
  await s.shootFull('library-signed-in-full');
  await s.tap(find.bySemanticsLabel('删除云端方案 星猫键道·顶功'));
  await s.shoot('library-delete');
  await _escape(s);
  await s.tap(find.bySemanticsLabel('下载云端方案 键道6'));
  await s.shoot('library-download');

  final c = _app(s)
    ..userWordsReport = const UserWordsReportDto(
      removed: [UserWordDto(id: 1, word: '词库同步', code: 'cktb')],
      conflicts: [ShotController.conflict],
    )
    ..userWordsReportScheme = 'keytao';
  await s.open(c, page: AppPage.library);
  await s.shoot('library-notice');

  await open(platform: s.phone ? null : BridgePlatform.android);
  await s.tap(find.text('常用短语'));
  await s.shoot('library-phrases');

  if (s.phone) return;
  await open(platform: BridgePlatform.windows);
  await s.tap(find.byKey(const ValueKey('rime-sync-button')));
  await s.shoot('library-rime-sync');
}

Future<void> _userWords(Shots s) async {
  Future<ShotController> open({bool signedIn = true}) async {
    final c = _app(s, signedIn: signedIn);
    await s.open(c, page: AppPage.library);
    unawaited(openUserWords(_page(s), c));
    await s.settle();
    return c;
  }

  await open(signedIn: false);
  await s.shoot('library-words');
  await s.shootFull('library-words-full');
  s.scroll.jumpTo(0);
  await s.tap(find.text('添加'));
  await s.shoot('library-words-add');
  await s.tap(find.textContaining(RegExp(r'^(添加并部署|保存)$')));
  await s.shoot('library-words-errors');
  await s.tap(find.textContaining('批量添加').last);
  await s.tester.enterText(
    find.byKey(const ValueKey('batch')),
    '锁空秩序\tdsg\n一行没有编码',
  );
  await s.shoot('library-words-batch');
  await _escape(s);
  await s.tap(find.text('放弃'));
  await s.tap(_row('词库同步'));
  await s.shoot('library-words-edit');

  await open();
  await s.shoot('library-words-signed-in');
  if (find.bySemanticsLabel('更多').evaluate().isNotEmpty) {
    await s.tap(find.bySemanticsLabel('更多').first);
    await s.shoot('library-words-more');
    await _escape(s);
  }
  await s.tap(find.textContaining('检测并提交'));
  await s.shoot('library-words-submit');
  await _escape(s);
  await s.tap(find.bySemanticsLabel('选择 语法模型'));
  await s.tap(find.bySemanticsLabel('选择 葱油拌面'));
  await s.tap(find.bySemanticsLabel('删除 生椰拿铁'));
  await s.shoot('library-words-ticked');
  await s.tester.pump(const Duration(seconds: 5));
  s.scroll.jumpTo(0);
  await s.settle();
  await s.tester.enterText(find.byType(EditableText), '没有');
  await s.shoot('library-words-none');

  final few = _core.userWords;
  _core.userWords = [
    for (var i = 0; i < 60; i++)
      UserWordDto(
        id: i,
        word: '${few[i % few.length].word}${i ~/ few.length + 1}',
        code: few[i % few.length].code,
      ),
  ];
  await open();
  s.scroll.jumpTo(400);
  await s.shoot('library-words-scrolled');
  _core.userWords = few;

  final c = await open();
  c.pendingDictionarySync = UserDictionarySyncDto(
    fileName: 'keytao',
    count: BigInt.two,
    message: '',
    pending: true,
    localDeletions: const [
      UserDictionaryDeletionDto(word: '词库同步', code: 'cktb'),
    ],
    serverDeletions: const [
      UserDictionaryDeletionDto(word: '语法模型', code: 'yfmx'),
    ],
  );
  c.showToast('');
  await s.shoot('library-words-deletions');

  _core.userWords = [];
  await open();
  await s.shoot('library-words-empty');
  _core.wordsFailure = StateError('无法读取自造词文件');
  await open();
  await s.shoot('library-words-error');
  _core
    ..wordsFailure = null
    ..wordsGate = Completer();
  await open();
  await s.shoot('library-words-loading');
  _core.wordsGate!.complete();
  await s.settle();
}

Future<void> _dictionary(Shots s) async {
  Future<ShotController> open({bool signedIn = true}) async {
    final c = _app(s, signedIn: signedIn);
    await s.open(c, page: AppPage.library);
    unawaited(openDictionaryEditor(_page(s), c));
    await s.settle();
    return c;
  }

  await open(signedIn: false);
  await s.shoot('library-dict');
  await s.shootFull('library-dict-full');
  await open();
  await s.shoot('library-dict-signed-in');
  await s.tap(find.bySemanticsLabel('同步与草稿 (1)').first);
  await s.shoot('library-dict-sync');
  await _escape(s);
  await s.tester.enterText(find.byType(EditableText), 'bgx');
  await s.tester.pump(const Duration(milliseconds: 300));
  await s.shoot('library-dict-same');
  await s.tap(_row('不敢想'));
  await s.shoot('library-dict-editor');
  await s.tap(find.text('还原此编码'));
  await s.shoot('library-dict-restore');
  await _escape(s);
  await s.tap(find.bySemanticsLabel('编辑 不敢想'));
  await s.shoot('library-dict-editor-menu');
  await s.tap(find.text('修改编码'));
  await s.shoot('library-dict-recode');
  await _escape(s);
  await s.tap(find.bySemanticsLabel('编辑 不高兴'));
  await s.tap(find.text('置顶'));
  await s.tap(find.text('保存并部署'));
  await s.shoot('library-dict-failed');

  await open();
  await s.tester.enterText(find.byType(EditableText), '没有');
  await s.tester.pump(const Duration(milliseconds: 300));
  await s.shoot('library-dict-none');
  _core.schemas = false;
  await open();
  await s.shoot('library-dict-no-dictionary');
  _core
    ..schemas = true
    ..dictionaryFailure = StateError('无法读取 keytao.phrase.dict.yaml');
  await open();
  await s.shoot('library-dict-error');
}

Future<void> _learning(Shots s) async {
  Future<void> open() async {
    final c = _app(s);
    await s.open(c, page: AppPage.library);
    unawaited(showLearningPage(_page(s), controller: c));
    await s.settle();
  }

  Finder key(String id) => find.byKey(ValueKey('learning-key-$id'));

  await open();
  await s.shoot('library-learning');
  await s.tap(key('y'));
  await s.tap(key('e'));
  await s.shoot('library-learning-typing');
  await s.shootFull('library-learning-full');
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.keyS, character: '是');
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
  await s.shoot('library-learning-ime');
  await s.tester.pump(const Duration(seconds: 4));
  await s.tap(find.text('自定义'));
  await s.shoot('library-learning-custom');
  _core.codes = false;
  await open();
  await s.shoot('library-learning-no-codes');
  _core.planGate = Completer();
  await open();
  await s.shoot('library-learning-loading');
  _core.planGate!.complete();
  await s.settle();
}

void main() {
  _Core core() => _core = _Core();
  // Without the small windows for one word the App shows its own forms.
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          quickAddChannel,
          (_) async => throw MissingPluginException(),
        );
  });
  group('overview', () => shots(_overview, core: core));
  group('user words', () => shots(_userWords, core: core));
  group('dictionary', () => shots(_dictionary, core: core));
  group('learning', () => shots(_learning, core: core));
}
