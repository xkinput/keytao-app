import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart' show CandidateQuickAction;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/features/library/dictionary_page.dart';
import 'package:keytao/src/ui/features/library/learning_page.dart';
import 'package:keytao/src/ui/features/library/phrases_dialog.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:keytao/src/ui/shell_frame.dart' show ShellFrame;

import 'shots.dart';

/// The words and the dictionary that the prototype shows, taken out of it.
final _sample = jsonDecode(
  File('test/fixtures/prototype_words.json').readAsStringSync(),
) as Map<String, dynamic>;
final _own = [for (final row in _sample['words'] as List) _Own(row as List)];

/// Of the user: word, code, new/same/taken/off, sent for review, and the words
/// that have the code already.
class _Own {
  _Own(List row)
    : word = row[0] as String,
      code = row[1] as String,
      status = row[2] as String,
      waiting = row[3] == 'wait',
      others = (row[4] as List).cast();
  final String word, code, status;
  final bool waiting;
  final List<String> others;
}

const _sentence = [
  ('夜色', 'yese'),
  ('落下', 'llxs'),
  ('来', 'lh'),
  ('时', 'ek'),
  ('，', ''),
  ('桌前', 'flqm'),
  ('只', 'fko'),
  ('剩下', 'erxs'),
  ('屏幕', 'pgmj'),
  ('的', 'd'),
  ('光', 'gx'),
  ('和', 'h'),
  ('键盘', 'jmpf'),
  ('轻微', 'qgww'),
  ('的', 'd'),
  ('回声', 'hberi'),
  ('。', ''),
];

class _Core extends ShotCore {
  List<UserWordDto> userWords = [
    for (final (index, own) in _own.indexed)
      UserWordDto(
        id: index,
        word: own.word,
        code: own.code,
        remove: own.status == 'off',
      ),
  ];
  Completer<void>? wordsGate;
  Object? wordsFailure, dictionaryFailure;
  bool codes = true, schemas = true;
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
        return _answer(switch (named[#schemeKey]) {
          'xmjd' => [
            for (final (index, row) in (_sample['xmjd'] as List).indexed)
              UserWordDto(
                id: index,
                word: row[0] as String,
                code: row[1] as String,
              ),
          ],
          'keytao' => userWords,
          _ => <UserWordDto>[],
        }, wordsFailure);
      case #crateApiCoreCompareUserWords:
        return _answer([
          for (final word
              in named[#schemeKey] == 'keytao' ? userWords : <UserWordDto>[])
            if (_own.where((own) => own.word == word.word).firstOrNull
                case final own)
              UserWordComparisonDto(
                entry: word,
                status: switch (own?.status) {
                  'taken' => 'code_taken',
                  'same' => 'identical',
                  _ => 'new',
                },
                words: own?.others ?? const [],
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
            words: const ['后缀'],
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
            for (final own in _own)
              if (own.waiting) {'word': own.word, 'code': own.code},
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
                for (final word in ['版本回退', '键道入门']) {'word': word},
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
        final query = named[#query] as String, table = named[#table] as String?;
        final found = [
          for (final row in _sample['rows'] as List)
            if (row case [
              final String word,
              final String code,
              final int weight,
              final String source,
              final int same,
              final int edited,
            ])
              if ((named[#exactCode] as bool
                      ? code == query
                      : code.startsWith(query) || word.contains(query)) &&
                  (table == null || table == source) &&
                  (same == 1 || named[#homographsOnly] != true) &&
                  (edited == 1 || named[#modifiedOnly] != true))
                DictionaryRowDto(
                  word: word,
                  code: code,
                  weight: '$weight',
                  table: source,
                  overridden: edited == 1,
                ),
        ];
        return Future.value(
          DictionaryPageDto(
            rows: found
                .skip(named[#offset] as int)
                .take(named[#limit] as int)
                .toList(),
            total: found.length,
            tables: {
              for (final row in _sample['rows'] as List) row[3] as String,
            }.toList()..sort(),
          ),
        );
      case #crateApiCoreDictionaryCandidateCodes:
        return Future.value([
          for (final row in _sample['rows'] as List)
            if (row[0] == named[#word]) row[1] as String,
        ]);
      case #crateApiCoreLearningRuntimeInfo:
        return Future.value(
          jsonEncode({
            'activeSchemaId': codes ? 'keytao' : 'flypy_local',
            'activeSchemaName': codes ? '键道6' : '小鹤双拼',
            'schemas': [
              {'id': 'keytao', 'name': '键道6'},
              {'id': 'xmjd', 'name': '星猫键道·顶功'},
              {'id': 'txjx', 'name': '天行键'},
              {'id': 'flypy_local', 'name': '小鹤双拼'},
            ],
          }),
        );
      case #crateApiCorePlanLearningSentence:
        return Future.value(
          jsonEncode({
            'schemaId': codes ? 'keytao' : 'flypy_local',
            'schemaName': codes ? '键道6' : '小鹤双拼',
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
              {'word': '新质生产力', 'code': 'xfel'},
              {'word': '生椰拿铁', 'code': 'eynt'},
            ],
            'already_pending': <Object>[],
            'already_published': <Object>[],
            'order_weights': {'灰度发布': 101},
            'conflicts': [
              {
                'word': '新质生产力',
                'code': 'xfel',
                'message': '词条 "新质生产力" 与编码 "xfel" 的组合已存在，不能重复添加',
              },
            ],
            'warnings': [
              {...entry, 'message': '编码 "hdfb" 已被词条 "后缀" 占用，将创建重码（建议权重: 101）'},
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
                  ('也', '~aiaa'),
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
      case #crateApiCoreFetchLearningSentences:
        return Completer<String>().future;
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
    error = '请在当前操作完成后重试';
    return false;
  }

  /// Stops halfway.
  @override
  Future<bool> downloadCloudPackage(String id) {
    cloudTransferProgress = CloudTransferProgressDto(
      direction: 'download',
      schemeKey: id,
      bytesTransferred: BigInt.from(1929380),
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
        schemeKey: package.source == 'local' ? 'txjx' : package.schemeKey,
        version: package.version,
        source: package.schemeKey == 'keytao' ? 'official' : null,
        active: package.active,
        hasPackageZip: true,
        logoPath: package.logoPath,
      ),
  ];
  c.androidSettings = patchAndroidSettings(c.androidSettings!, {
    'phrases': [for (final text in _sample['phrases'] as List) text as String],
  });
  if (signedIn) {
    c
      ..signIn()
      ..followAccountSync = true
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
    ..userWordsReport = UserWordsReportDto(
      removed: [
        for (final id in [1, 2])
          UserWordDto(id: id, word: '词$id', code: 'c$id'),
      ],
      conflicts: List.filled(6, ShotController.conflict),
    )
    ..userWordsReportScheme = 'keytao';
  final all = _core.userWords;
  _core.userWords = [
    for (final word in all)
      if (word.word != '群公告' && word.word != '梗图') word,
  ];
  await s.open(c, page: AppPage.library);
  await s.shoot('library-notice');
  _core.userWords = all;

  if (s.phone) {
    await open();
    await s.tap(find.text('常用短语'));
  } else {
    final c = await open();
    unawaited(showPhrasesDialog(_page(s), c));
    await s.settle();
  }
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
    '低空经济\tdkjj\n提示词\tdec\n一行没有编码',
  );
  await s.shoot('library-words-batch');
  await _escape(s);
  await s.tap(find.text('放弃'));
  await s.tap(_row('灰度发布'));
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
    count: BigInt.from(4),
    message: '',
    pending: true,
    localDeletions: const [
      UserDictionaryDeletionDto(word: '对齐一下', code: 'dqyx'),
      UserDictionaryDeletionDto(word: '特种兵旅游', code: 'tfby'),
    ],
    serverDeletions: const [
      UserDictionaryDeletionDto(word: '小步快跑', code: 'xbkp'),
      UserDictionaryDeletionDto(word: '长明灯', code: 'jmd', remove: true),
    ],
  );
  c.showToast('');
  await s.shoot('library-words-deletions');

  await open(signedIn: false);
  await s.tap(find.byKey(const ValueKey('words-scheme')));
  await s.tap(find.text('天行键').last);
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

  Future<void> search(String text) async {
    await s.tester.enterText(find.byType(EditableText).first, text);
    await s.tester.pump(const Duration(milliseconds: 300));
    await s.settle();
  }

  await open(signedIn: false);
  await s.shoot('library-dict');
  await s.shootFull('library-dict-full');
  await s.tap(find.text('仅重码'));
  await s.shoot('library-dict-same');
  await search('ekekov');
  await s.tap(_row('实事'));
  await s.shoot('library-dict-editor');
  await s.tap(find.bySemanticsLabel('编辑 时事'));
  await s.shoot('library-dict-editor-menu');
  await open(signedIn: false);
  await search('xbjkoo');
  await s.tap(_row('心计'));
  await s.tap(find.text('还原此编码'));
  await s.shoot('library-dict-restore');
  await _escape(s);
  await s.tap(find.bySemanticsLabel('编辑 心悸'));
  await s.tap(find.text('置顶'));
  await s.tap(find.text('保存并部署'));
  await search('');
  await s.shoot('library-dict-failed');
  final synced = await open();
  await s.shoot('library-dict-signed-in');
  synced.pendingDictionarySync = UserDictionarySyncDto(
    fileName: 'keytao',
    count: BigInt.from(4),
    message: '',
    pending: true,
    localDeletions: const [
      UserDictionaryDeletionDto(word: '对齐一下', code: 'dqyx'),
      UserDictionaryDeletionDto(word: '特种兵旅游', code: 'tfby'),
    ],
    serverDeletions: const [
      UserDictionaryDeletionDto(word: '小步快跑', code: 'xbkp'),
      UserDictionaryDeletionDto(word: '长明灯', code: 'jmd', remove: true),
    ],
  );
  await s.tap(find.bySemanticsLabel('同步与草稿 (1)').first);
  await s.shoot('library-dict-sync');
  await _escape(s);
  await search('xbjkoo');
  await s.tap(_row('心计'));
  await s.tap(find.bySemanticsLabel('编辑 心计'));
  await s.tap(find.text('修改编码'));
  await s.shoot('library-dict-recode');

  await open();
  await s.tester.enterText(find.byType(EditableText), '没有');
  await s.tester.pump(const Duration(milliseconds: 300));
  await s.shoot('library-dict-none');
  _core.schemas = false;
  final noDict = _app(s, signedIn: false)
    ..installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'flypy_local',
        source: 'local',
        displayName: '小鹤双拼',
        active: true,
        hasPackageZip: true,
      ),
    ];
  await s.open(noDict, page: AppPage.library);
  unawaited(openDictionaryEditor(_page(s), noDict));
  await s.settle();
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
  await s.shootFull('library-learning-full');
  await s.tap(key('y'));
  await s.tap(key('e'));
  await s.shoot('library-learning-typing');
  await open();
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.keyS, character: '是');
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
  await s.shoot('library-learning-ime');
  await s.tester.pump(const Duration(seconds: 4));
  await s.tap(find.text('自定义'));
  await s.shoot('library-learning-custom');
  await open();
  await s.tap(key('y'));
  await s.shoot('library-learning-wrong', last: key('q'));
  await open();
  final letters = [for (final (_, code) in _sentence) ...code.split('')];
  final last = letters.removeLast();
  for (final letter in letters) {
    await s.tester.tap(key(letter));
    await s.tester.pump();
  }
  await s.shoot('library-learning-done', last: key(last));
  _core.codes = false;
  await open();
  await s.shoot('library-learning-no-codes');
  _core.codes = true;
  await open();
  await s.tap(find.byKey(const ValueKey('learning-fetch-remote')));
  await s.shoot('library-learning-loading');
}

/// What the candidate menu of the input method opens.
Future<void> _candidateMenu(Shots s) async {
  for (final (state, word, insert, quick) in const [
    ('edit', '实事', false, null),
    ('insert', '石狮', true, null),
    ('code', '时', false, CandidateQuickAction.pin),
    ('missing', '石狮', false, CandidateQuickAction.hide),
  ]) {
    final c = _app(s);
    await s.open(c, page: AppPage.library);
    unawaited(
      showShortcutWordEditor(
        _page(s),
        c,
        package: 'keytao',
        schema: 'keytao',
        code: 'e',
        word: word,
        insertAtCandidate: insert,
        quickAction: quick,
      ),
    );
    await s.settle();
    await s.shoot('library-candidate-$state');
  }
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
  group('candidate menu', () => shots(_candidateMenu, core: core));
}
