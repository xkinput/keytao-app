import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart'
    show Pressable, showAppDialog;
import 'package:keytao/src/ui/features/library/word_editor.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'screenshots/shots.dart' show loadShotFonts;

class _SuggestCore implements RustLibApi {
  final List<String> requestedWords = [];
  final List<(String, String)> addedWords = [];
  Future<CodeSuggestionDto?> Function(String word)? onSuggest;
  Future<UserWordMutationDto> Function(String word, String code)? onAddWord;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final named = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreSuggestKeytaoCodes:
        final word = named[#word] as String;
        requestedWords.add(word);
        if (onSuggest != null) return onSuggest!(word);
        return Future.value(const CodeSuggestionDto(codes: []));
      case #crateApiCoreAddUserWord:
        final word = named[#word] as String;
        final code = named[#code] as String;
        addedWords.add((word, code));
        if (onAddWord != null) return onAddWord!(word, code);
        return Future.value(const UserWordMutationDto(alreadyExists: false));
      case #crateApiCoreContributionEnabled:
        return Future.value(false);
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

class _TestController extends AppController {
  _TestController()
    : super(
        info: const BridgeInfo(
          platform: BridgePlatform.linux,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      );

  @override
  void scheduleUserDictionaryPull() {}

  @override
  void scheduleUserDictionarySync() {}

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}
}

const _fanganku = CodeSuggestionDto(
  suggestion: 'fxko',
  codes: [
    CodeSuggestionItemDto(code: 'fxko'),
    CodeSuggestionItemDto(code: 'fxkoo'),
    CodeSuggestionItemDto(code: 'fxkooo'),
    CodeSuggestionItemDto(code: 'fxk', takenBy: '复选框'),
  ],
);

const _gaotiezhan = CodeSuggestionDto(
  suggestion: 'gtqo',
  codes: [
    CodeSuggestionItemDto(code: 'gtq', takenBy: '高铁站'),
    CodeSuggestionItemDto(code: 'gtqo'),
    CodeSuggestionItemDto(code: 'gtqoi'),
    CodeSuggestionItemDto(code: 'gtqoio'),
  ],
);

Future<UserWordComparisonDto> _neutralLookup(String word, String code) async =>
    UserWordComparisonDto(
      entry: UserWordDto(id: 0, word: word, code: code),
      status: 'new',
      words: const [],
      codes: const [],
    );

EditableText _editable(WidgetTester tester, String key) => tester.widget(
  find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(EditableText)),
);

void main() {
  late _SuggestCore core;
  late _TestController controller;

  setUp(() {
    core = _SuggestCore();
    RustLib.initMock(api: core);
    controller = _TestController()
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'official',
        ),
      ];
  });

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  Future<void> mountEditor(
    WidgetTester tester, {
    String schemeKey = 'keytao',
    String? sourcePackage,
    String? schemaId,
    UserWordDto? entry,
    String? initialWord,
    String? initialCode,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      KeyTaoTheme(
        key: UniqueKey(),
        platform: BridgePlatform.linux,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () {
              showAppDialog<bool>(
                context,
                dismissible: false,
                builder: (_) => WordEditor(
                  controller: controller,
                  schemeKey: schemeKey,
                  sourcePackage: sourcePackage,
                  schemaId: schemaId,
                  entry: entry,
                  initialWord: initialWord,
                  initialCode: initialCode,
                  lookup: _neutralLookup,
                  onChanged: () {},
                ),
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('Rule 1 & 2: 400ms debounce, auto-fill selected, chip order, tap to switch, immediate initialWord', (
    tester,
  ) async {
    core.onSuggest = (word) async => switch (word) {
      '方案库' => _fanganku,
      '高铁站' => _gaotiezhan,
      _ => const CodeSuggestionDto(codes: []),
    };
    await mountEditor(tester);

    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 300));
    expect(core.requestedWords, isEmpty);

    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(core.requestedWords, ['方案库']);

    final codeField = _editable(tester, 'code');
    expect(codeField.controller.text, 'fxko');
    expect(
      codeField.controller.selection,
      const TextSelection(baseOffset: 0, extentOffset: 4),
    );

    // Chip order matches picture: free first (fxko, fxkoo, fxkooo), taken by other word last (fxk 复选框).
    final xFxko = tester.getTopLeft(find.text('fxko').last).dx;
    final xFxkoo = tester.getTopLeft(find.text('fxkoo')).dx;
    final xFxk = tester.getTopLeft(find.text('fxk')).dx;
    expect(find.text('复选框'), findsOneWidget);
    expect(xFxko, lessThan(xFxkoo));
    expect(xFxkoo, lessThan(xFxk));

    // Chip touch height >= 40.
    expect(
      tester.getSize(find.byKey(const ValueKey('code-suggest-chip-fxko'))).height,
      greaterThanOrEqualTo(40),
    );

    // Tapping another chip (including a taken one) puts its code into the field.
    await tester.tap(find.byKey(const ValueKey('code-suggest-chip-fxkoo')));
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, 'fxkoo');

    await tester.tap(find.byKey(const ValueKey('code-suggest-chip-fxk')));
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, 'fxk');

    // Opening with initialWord requests immediately (no 400ms wait) and shows 已收录 first.
    core.requestedWords.clear();
    await mountEditor(tester, initialWord: '高铁站');
    await tester.pump();
    expect(core.requestedWords, ['高铁站']);
    expect(_editable(tester, 'code').controller.text, 'gtqo');
    expect(
      _editable(tester, 'code').controller.selection,
      const TextSelection(baseOffset: 0, extentOffset: 4),
    );
    expect(find.text('已收录'), findsOneWidget);
    final xGtq = tester.getTopLeft(find.text('gtq')).dx;
    final xGtqo = tester.getTopLeft(find.text('gtqo').last).dx;
    expect(xGtq, lessThan(xGtqo));

    // Saving accepts the auto-filled suggestion directly.
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(core.addedWords, [('高铁站', 'gtqo')]);
  });

  testWidgets('Rule 1 edit mode: chips show, existing code is never overwritten', (
    tester,
  ) async {
    core.onSuggest = (_) async => _fanganku;
    await mountEditor(
      tester,
      entry: const UserWordDto(id: 1, word: '方案库', code: 'custom'),
    );
    await tester.pump();
    expect(core.requestedWords, ['方案库']);
    expect(_editable(tester, 'code').controller.text, 'custom');
    expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsOneWidget);
  });

  testWidgets('Rule 3: user-typed code is never overwritten; emptying gives suggestion back', (
    tester,
  ) async {
    core.onSuggest = (_) async => _fanganku;
    await mountEditor(tester);

    await tester.enterText(find.byKey(const ValueKey('code')), 'fx');
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();

    expect(_editable(tester, 'code').controller.text, 'fx');
    expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsOneWidget);
    expect(find.text('复选框'), findsOneWidget);

    // Emptying the code field restores the suggestion (selected).
    await tester.enterText(find.byKey(const ValueKey('code')), '');
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, 'fxko');
    expect(
      _editable(tester, 'code').controller.selection,
      const TextSelection(baseOffset: 0, extentOffset: 4),
    );
  });

  testWidgets('Rule 4: only keytao package requests and reserves space; other schemes do not', (
    tester,
  ) async {
    core.onSuggest = (_) async => _fanganku;
    await mountEditor(tester, schemeKey: 'xmjd');
    final xmjdHeight = tester.getSize(find.byType(WordEditor)).height;
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(core.requestedWords, isEmpty);
    expect(find.byKey(const ValueKey('code-suggest-row')), findsNothing);

    await mountEditor(tester, schemeKey: 'keytao-dz');
    final keytaoHeight = tester.getSize(find.byType(WordEditor)).height;
    expect(find.byKey(const ValueKey('code-suggest-row')), findsOneWidget);
    expect(keytaoHeight, greaterThan(xmjdHeight));
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(core.requestedWords, ['方案库']);
  });

  testWidgets('Rule 5: offline/error/empty shows no error or spinner and height never jumps', (
    tester,
  ) async {
    var fail = true;
    core.onSuggest = (_) async {
      if (fail) throw StateError('offline');
      return _fanganku;
    };
    await mountEditor(tester);
    final initialHeight = tester.getSize(find.byType(WordEditor)).height;

    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(find.textContaining('offline'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.getSize(find.byType(WordEditor)).height, initialHeight);

    // When chips later arrive for a word, card height stays identical.
    fail = false;
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库啊');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsOneWidget);
    expect(tester.getSize(find.byType(WordEditor)).height, initialHeight);
  });

  testWidgets('Rule 6: late answer for old word is dropped; same word uses in-memory cache', (
    tester,
  ) async {
    final first = Completer<CodeSuggestionDto>();
    final second = Completer<CodeSuggestionDto>();
    core.onSuggest = (word) {
      if (word == '高铁') return first.future;
      if (word == '高铁站') return second.future;
      return Future.value(_fanganku);
    };
    await mountEditor(tester);

    await tester.enterText(find.byKey(const ValueKey('word')), '高铁');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.enterText(find.byKey(const ValueKey('word')), '高铁站');
    await tester.pump(const Duration(milliseconds: 420));
    expect(core.requestedWords, ['高铁', '高铁站']);

    second.complete(_gaotiezhan);
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, 'gtqo');

    // Late answer for old word '高铁' must be dropped.
    first.complete(
      const CodeSuggestionDto(
        suggestion: 'gt',
        codes: [CodeSuggestionItemDto(code: 'gt')],
      ),
    );
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, 'gtqo');
    expect(find.byKey(const ValueKey('code-suggest-chip-gt')), findsNothing);
    expect(find.byKey(const ValueKey('code-suggest-chip-gtqo')), findsOneWidget);

    // Switch to 方案库 (new request), then back to 高铁站 (served from cache, no 4th request).
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(core.requestedWords, ['高铁', '高铁站', '方案库']);
    expect(_editable(tester, 'code').controller.text, 'fxko');

    await tester.enterText(find.byKey(const ValueKey('word')), '高铁站');
    await tester.pump();
    expect(core.requestedWords, ['高铁', '高铁站', '方案库']);
    expect(_editable(tester, 'code').controller.text, 'gtqo');
  });

  testWidgets('Shared parity fixture (C1-C14): chips, words, interactions, and schemes', (
    tester,
  ) async {
    final fixture = jsonDecode(
      File('../crates/keytao-app-core/fixtures/code_suggest_parity.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;

    // C7: word validation
    for (final rawCase in fixture['wordValidationCases'] as List<dynamic>) {
      final c = rawCase as Map<String, dynamic>;
      expect(
        normalizeSuggestWord(c['input'] as String),
        c['expected'],
        reason: c['id'] as String,
      );
    }

    // C13-C14: scheme checks
    for (final rawCase in fixture['schemeChecks'] as List<dynamic>) {
      final c = rawCase as Map<String, dynamic>;
      expect(
        isKeytaoSuggestPackage(
          c['packageKey'] as String?,
          c['schemaId'] as String?,
        ),
        c['expected'],
        reason: c['id'] as String,
      );
    }

    // C1-C6: normalized Rust result -> chip order and auto-fill
    for (final rawCase in fixture['parseCases'] as List<dynamic>) {
      final c = rawCase as Map<String, dynamic>;
      final id = c['id'] as String;
      final word = c['word'] as String;
      final norm = c['normalizedResult'] as Map<String, dynamic>;
      final dto = CodeSuggestionDto(
        suggestion: norm['suggestion'] as String?,
        codes: [
          for (final item in norm['codes'] as List<dynamic>)
            CodeSuggestionItemDto(
              code: (item as Map<String, dynamic>)['code'] as String,
              takenBy: item['taken_by'] as String?,
            ),
        ],
      );
      core.onSuggest = (_) async => dto;
      await mountEditor(tester, initialWord: word);
      await tester.pump();
      final expectedSuggestion = c['expectedSuggestion'] as String?;
      expect(
        _editable(tester, 'code').controller.text,
        expectedSuggestion ?? '',
        reason: '$id: auto-filled suggestion',
      );
      final expectedChips = (c['expectedChips'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      double? prevX;
      for (final chip in expectedChips) {
        final chipFinder = find.byKey(
          ValueKey('code-suggest-chip-${chip['code']}'),
        );
        expect(chipFinder, findsOneWidget, reason: '$id: chip ${chip['code']}');
        final x = tester.getTopLeft(chipFinder).dx;
        if (prevX != null) {
          expect(prevX, lessThan(x), reason: '$id: chip order');
        }
        prevX = x;
        final secondary = chip['secondary'] as String?;
        if (secondary != null) {
          expect(
            find.descendant(of: chipFinder, matching: find.text(secondary)),
            findsOneWidget,
            reason: '$id: secondary $secondary',
          );
        }
      }
      if (expectedChips.isEmpty) {
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('code-suggest-row')),
            matching: find.byType(Pressable),
          ),
          findsNothing,
          reason: '$id: no chips',
        );
      }
    }

    // C8-C12: interaction cases from shared fixture
    final interactions = fixture['interactionCases'] as Map<String, dynamic>;
    final c8 = interactions['C8'] as Map<String, dynamic>;
    final c9 = interactions['C9'] as Map<String, dynamic>;
    final c10 = interactions['C10'] as Map<String, dynamic>;
    final c11 = interactions['C11'] as Map<String, dynamic>;
    final c12 = interactions['C12'] as Map<String, dynamic>;

    var failSuggest = false;
    core.onSuggest = (word) async {
      if (failSuggest) return null;
      if (word == c11['firstWord']) {
        final s = c11['firstSuggestion'] as String;
        return CodeSuggestionDto(
          suggestion: s,
          codes: [CodeSuggestionItemDto(code: s)],
        );
      }
      return _fanganku;
    };
    await mountEditor(tester);
    await tester.enterText(
      find.byKey(const ValueKey('word')),
      c8['word'] as String,
    );
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, c8['initialSuggestion']);
    await tester.enterText(
      find.byKey(const ValueKey('code')),
      c8['typed'] as String,
    );
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, c8['expectedCode']);
    // C10: clearing user code restores suggestion selected; C9: emptying selected removes it.
    await tester.enterText(find.byKey(const ValueKey('code')), '');
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, c10['expectedAfterClear']);
    await tester.enterText(find.byKey(const ValueKey('code')), '');
    await tester.pump();
    expect(
      _editable(tester, 'code').controller.text,
      c9['expectedAfterBackspace'],
    );

    // C11 & C12: word change clears stale code & blocks premature save; failure leaves empty.
    await mountEditor(tester);
    await tester.enterText(
      find.byKey(const ValueKey('word')),
      c11['firstWord'] as String,
    );
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(_editable(tester, 'code').controller.text, c11['firstSuggestion']);
    failSuggest = true;
    await tester.enterText(
      find.byKey(const ValueKey('word')),
      c11['secondWord'] as String,
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      _editable(tester, 'code').controller.text,
      c11['expectedCodeBeforeReply'],
    );
    if (c11['expectedSubmitBlocked'] == true) {
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(core.addedWords, isEmpty);
    }
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(
      _editable(tester, 'code').controller.text,
      c12['expectedCodeAfterFailure'],
    );

    // C13 Widget check: easy_en schema inside keytao package disables suggestions.
    failSuggest = false;
    core.requestedWords.clear();
    core.onSuggest = (_) async => _fanganku;
    await mountEditor(
      tester,
      schemeKey: 'keytao',
      sourcePackage: 'keytao',
      schemaId: 'easy_en',
    );
    await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
    await tester.pump(const Duration(milliseconds: 450));
    expect(core.requestedWords, isEmpty);
    expect(find.byKey(const ValueKey('code-suggest-row')), findsNothing);
  });

  testWidgets(
    'Word change clears stale preselected code and chips immediately, keeps user code, and leaves empty on failure',
    (tester) async {
      const fangan = CodeSuggestionDto(
        suggestion: 'fa',
        codes: [CodeSuggestionItemDto(code: 'fa')],
      );
      var fail = false;
      core.onSuggest = (word) async {
        if (fail) return null;
        return word == '方案' ? fangan : _fanganku;
      };
      await mountEditor(tester);

      // Fill '方案' -> 'fa' selected.
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');
      expect(find.byKey(const ValueKey('code-suggest-chip-fa')), findsOneWidget);

      // Change word to '方案库' -> stale 'fa' and old chips cleared immediately; premature Save is blocked.
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 100));
      expect(_editable(tester, 'code').controller.text, isEmpty);
      expect(find.byKey(const ValueKey('code-suggest-chip-fa')), findsNothing);
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(core.addedWords, isEmpty);

      // Failed fetch (null) leaves code and chips empty and is NOT cached.
      fail = true;
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, isEmpty);
      expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsNothing);

      // Retry after recovery succeeds because failed null result was not cached.
      fail = false;
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fxko');
      expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsOneWidget);

      // User-typed code is NEVER touched when changing word.
      await tester.enterText(find.byKey(const ValueKey('code')), 'mycd');
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('word')), '高铁站');
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'mycd');
      expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsNothing);
    },
  );

  testWidgets(
    'Submit cancels pending suggest timer and in-flight answer never mutates code or chips while saving',
    (tester) async {
      final suggestCompleter = Completer<CodeSuggestionDto?>();
      final saveCompleter = Completer<UserWordMutationDto>();
      core.onSuggest = (_) => suggestCompleter.future;
      core.onAddWord = (word, code) => saveCompleter.future;
      await mountEditor(tester);

      // User types word + own code, starts fetch, then taps 保存 while fetch is in flight.
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.enterText(find.byKey(const ValueKey('code')), 'fa');
      await tester.pump();

      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(core.addedWords, [('方案库', 'fa')]);

      // Suggestion arrives while save is in flight -> must not change code or chips.
      suggestCompleter.complete(_fanganku);
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');
      expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsNothing);

      saveCompleter.complete(const UserWordMutationDto(alreadyExists: false));
      await tester.pumpAndSettle();

      // Pending debounce timer is cancelled on submit so no request fires after submit starts.
      core.requestedWords.clear();
      final save2 = Completer<UserWordMutationDto>();
      core.onAddWord = (word, code) => save2.future;
      await mountEditor(tester);
      await tester.enterText(find.byKey(const ValueKey('word')), '高铁站');
      await tester.enterText(find.byKey(const ValueKey('code')), 'gtz');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('保存'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(core.requestedWords, isEmpty);
      save2.complete(const UserWordMutationDto(alreadyExists: false));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'A collapsed composing range or a preedit within the wait never loses the request',
    (tester) async {
      core.onSuggest = (_) async => _fanganku;
      await mountEditor(tester);
      final word = _editable(tester, 'word').controller;
      Future<void> type(String text, TextRange composing, int ms) async {
        word.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
          composing: composing,
        );
        await tester.pump(Duration(milliseconds: ms));
        await tester.pump();
      }

      await type('方案', const TextRange.collapsed(2), 450);
      expect(core.requestedWords, ['方案']);

      await type('方案库', TextRange.empty, 100);
      await type('方案库 ', const TextRange(start: 3, end: 4), 50);
      await type('方案库', TextRange.empty, 450);
      expect(core.requestedWords, ['方案', '方案库']);
    },
  );

  testWidgets(
    'Composing word suppresses suggestion request until committed, and tapping code field keeps selection',
    (tester) async {
      core.onSuggest = (_) async => _fanganku;
      await mountEditor(tester);

      final wordCtrl = _editable(tester, 'word').controller;
      wordCtrl.value = const TextEditingValue(
        text: '方案库',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      await tester.pump(const Duration(milliseconds: 450));
      expect(core.requestedWords, isEmpty);

      // Commit composing text -> requests after debounce.
      wordCtrl.value = const TextEditingValue(
        text: '方案库',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange.empty,
      );
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(core.requestedWords, ['方案库']);
      expect(_editable(tester, 'code').controller.text, 'fxko');

      // Tapping into code field keeps full selection so typing replaces it.
      await tester.tap(find.byKey(const ValueKey('code')));
      await tester.pump();
      expect(
        _editable(tester, 'code').controller.selection,
        const TextSelection(baseOffset: 0, extentOffset: 4),
      );
    },
  );

  testWidgets(
    'MF3, MF4, R2-F4, and official package check: composing clears stale/in-flight, failed save reschedules, touched code kept, non-official keytao disabled',
    (tester) async {
      const fangan = CodeSuggestionDto(
        suggestion: 'fa',
        codes: [CodeSuggestionItemDto(code: 'fa')],
      );

      // MF3a: editing word while OS IME composing clears stale code & chip immediately.
      core.onSuggest = (word) async => word == '方案' ? fangan : _fanganku;
      await mountEditor(tester);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');
      final wordCtrl = _editable(tester, 'word').controller;
      wordCtrl.value = const TextEditingValue(
        text: '方案库',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, isEmpty);
      expect(find.byKey(const ValueKey('code-suggest-chip-fa')), findsNothing);
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(core.addedWords, isEmpty);

      // MF3b: late reply for old word is dropped while composing a new word.
      final fanganCompleter = Completer<CodeSuggestionDto?>();
      core.onSuggest = (_) => fanganCompleter.future;
      await mountEditor(tester);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      _editable(tester, 'word').controller.value = const TextEditingValue(
        text: '方案k',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 2, end: 3),
      );
      await tester.pump();
      fanganCompleter.complete(fangan);
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, isEmpty);

      // MF4: after failed save cancels pending suggest, suggestions for current word come back.
      core.onSuggest = (_) async => _fanganku;
      core.onAddWord = (_, _) async => const UserWordMutationDto(alreadyExists: true);
      await mountEditor(tester);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.enterText(find.byKey(const ValueKey('code')), 'fxk');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(find.text('已存在'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
      expect(find.byKey(const ValueKey('code-suggest-chip-fxko')), findsOneWidget);

      // R2-F4: collapsing selection / pasting identical text over auto-filled code counts as user's own code.
      core.onSuggest = (word) async => word == '方案' ? fangan : _fanganku;
      await mountEditor(tester);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      _editable(tester, 'code').controller.value = const TextEditingValue(
        text: 'fa',
        selection: TextSelection.collapsed(offset: 2),
      );
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');

      // Item 8: official scheme names count as 键道6 only when installed package is official.
      controller.installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'local',
        ),
      ];
      expect(controller.userDictionaryPackage('keytao-dz'), 'keytao-dz');
      core.requestedWords.clear();
      await mountEditor(tester, schemeKey: 'keytao');
      expect(find.byKey(const ValueKey('code-suggest-row')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 450));
      expect(core.requestedWords, isEmpty);
    },
  );

  testWidgets(
    'render App editor screenshots (light/dark/large/non-keytao)',
    (tester) async {
      final outDir =
          Platform.environment['CODE_SUGGEST_SHOTS_DIR'] ??
          '/Users/rea/code/keytao-org/keytao-app/.agent-runs/redesign/code-suggest';
      Directory(outDir).createSync(recursive: true);
      await tester.runAsync(loadShotFonts);
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      core.onSuggest = (word) async => switch (word) {
        '方案库' => _fanganku,
        '高铁站' => _gaotiezhan,
        _ => const CodeSuggestionDto(codes: []),
      };

      Future<void> capture({
        required String fileName,
        required UiColorSchemeDto scheme,
        required String schemeKey,
        required String word,
        double textScale = 1.0,
      }) async {
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(1280, 1080);
        addTearDown(tester.view.reset);
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: MediaQuery(
              data: MediaQueryData(
                size: const Size(640, 540),
                devicePixelRatio: 2.0,
                textScaler: TextScaler.linear(textScale),
              ),
              child: KeyTaoTheme(
                key: UniqueKey(),
                platform: BridgePlatform.macOs,
                scheme: scheme,
                home: Builder(
                  builder: (context) => GestureDetector(
                    key: const ValueKey('open-shot-dialog'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      showAppDialog<bool>(
                        context,
                        dismissible: false,
                        builder: (_) => WordEditor(
                          controller: controller,
                          schemeKey: schemeKey,
                          initialWord: word,
                          lookup: _neutralLookup,
                          onChanged: () {},
                        ),
                      );
                    },
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('open-shot-dialog')));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pumpAndSettle();
        final boundary =
            boundaryKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2.0);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          File('$outDir/$fileName').writeAsBytesSync(bytes!.buffer.asUint8List());
        });
      }

      await capture(
        fileName: 'app-editor-fanganku-light.png',
        scheme: UiColorSchemeDto.light,
        schemeKey: 'keytao',
        word: '方案库',
      );
      await capture(
        fileName: 'app-editor-fanganku-dark.png',
        scheme: UiColorSchemeDto.dark,
        schemeKey: 'keytao',
        word: '方案库',
      );
      await capture(
        fileName: 'app-editor-gaotiezhan-dark.png',
        scheme: UiColorSchemeDto.dark,
        schemeKey: 'keytao',
        word: '高铁站',
      );
      await capture(
        fileName: 'app-editor-gaotiezhan-light-large.png',
        scheme: UiColorSchemeDto.light,
        schemeKey: 'keytao',
        word: '高铁站',
        textScale: 1.5,
      );
      await capture(
        fileName: 'app-editor-xmjd-light.png',
        scheme: UiColorSchemeDto.light,
        schemeKey: 'xmjd',
        word: '方案库',
      );
    },
    skip: Platform.environment['CODE_SUGGEST_SHOTS'] != '1',
  );
}
