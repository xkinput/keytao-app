import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart' show showAppDialog;
import 'package:keytao/src/ui/features/library/word_editor.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

class _ReviewSuggestCore implements RustLibApi {
  final List<String> requestedWords = [];
  final List<(String, String)> addedWords = [];
  Future<CodeSuggestionDto> Function(String word)? onSuggest;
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

const _fangan = CodeSuggestionDto(
  suggestion: 'fa',
  codes: [CodeSuggestionItemDto(code: 'fa')],
);

const _fanganku = CodeSuggestionDto(
  suggestion: 'fxko',
  codes: [
    CodeSuggestionItemDto(code: 'fxk', takenBy: '复选框'),
    CodeSuggestionItemDto(code: 'fxko'),
    CodeSuggestionItemDto(code: 'fxkoo'),
    CodeSuggestionItemDto(code: 'fxkooo'),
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
  find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(EditableText),
  ),
);

void main() {
  late _ReviewSuggestCore core;
  late _TestController controller;

  setUp(() {
    core = _ReviewSuggestCore();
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

  testWidgets('Parity C3/C7/C10 & scheme checks in Flutter WordEditor', (
    tester,
  ) async {
    // C3: suggestion 'c' is not first free code in [a(甲), b, c]
    core.onSuggest = (word) async => switch (word) {
      '测词' => const CodeSuggestionDto(
        suggestion: 'c',
        codes: [
          CodeSuggestionItemDto(code: 'a', takenBy: '甲'),
          CodeSuggestionItemDto(code: 'b'),
          CodeSuggestionItemDto(code: 'c'),
        ],
      ),
      '方案库' => _fanganku,
      _ => const CodeSuggestionDto(codes: []),
    };
    await mountEditor(tester);

    // C3 chip order: Flutter promotes preferred 'c' ahead of 'b' -> [c, b, a].
    await tester.enterText(find.byKey(const ValueKey('word')), '测词');
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    final xC = tester.getTopLeft(find.byKey(const ValueKey('code-suggest-chip-c'))).dx;
    final xB = tester.getTopLeft(find.byKey(const ValueKey('code-suggest-chip-b'))).dx;
    final xA = tester.getTopLeft(find.byKey(const ValueKey('code-suggest-chip-a'))).dx;
    expect(xC, lessThan(xB));
    expect(xB, lessThan(xA));
    expect(_editable(tester, 'code').controller.text, 'c');

    // C7: non-Han/emoji/33-char never request; U+3007 & mixed Latin+Han do.
    core.requestedWords.clear();
    await tester.enterText(find.byKey(const ValueKey('word')), '😀hello');
    await tester.pump(const Duration(milliseconds: 450));
    expect(core.requestedWords, isEmpty);

    await tester.enterText(find.byKey(const ValueKey('word')), '高${'😀' * 32}');
    await tester.pump(const Duration(milliseconds: 450));
    expect(core.requestedWords, isEmpty);

    await tester.enterText(find.byKey(const ValueKey('word')), '〇');
    await tester.pump(const Duration(milliseconds: 450));
    expect(core.requestedWords, ['〇']);

    // Scheme check: 键道·我流 (keydo), own copy (local-keytao), market keytao-* must be disabled.
    for (final nonKeytao in ['keydo', 'local-keytao', 'local-keytao-market']) {
      core.requestedWords.clear();
      await mountEditor(tester, schemeKey: nonKeytao, sourcePackage: nonKeytao);
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 450));
      expect(core.requestedWords, isEmpty, reason: 'scheme $nonKeytao must not request');
      expect(find.byKey(const ValueKey('code-suggest-row')), findsNothing);
    }
  });

  testWidgets(
    'PROOF F1: fast typing word change + Save within 400ms must NOT save stale code of previous word',
    (tester) async {
      core.onSuggest = (word) async => switch (word) {
        '方案' => _fangan,
        '方案库' => _fanganku,
        _ => const CodeSuggestionDto(codes: []),
      };
      await mountEditor(tester);

      // Step 1: type '方案' -> auto-fills 'fa'
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');

      // Step 2: user continues typing '库' -> word is '方案库', immediately taps 保存 within 400ms.
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('保存'));
      await tester.pump();

      expect(
        core.addedWords,
        isEmpty,
        reason: 'Must not save previous word code "fa" for new word "方案库"',
      );
    },
  );

  testWidgets(
    'PROOF F2: offline/error after word change must clear previous word auto-filled code',
    (tester) async {
      var fail = false;
      core.onSuggest = (word) async {
        if (fail) throw StateError('offline');
        return _fangan;
      };
      await mountEditor(tester);

      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fa');

      fail = true;
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();

      expect(
        _editable(tester, 'code').controller.text,
        isEmpty,
        reason: 'Stale auto-filled code "fa" must not survive failed fetch for "方案库"',
      );
    },
  );

  testWidgets(
    'PROOF F3: late suggestion arriving while save is in flight must not mutate code field',
    (tester) async {
      final suggestCompleter = Completer<CodeSuggestionDto>();
      final saveCompleter = Completer<UserWordMutationDto>();
      core.onSuggest = (word) {
        if (word == '方案') return Future.value(_fangan);
        return suggestCompleter.future;
      };
      core.onAddWord = (word, code) => saveCompleter.future;
      await mountEditor(tester);

      // Fill '方案' -> 'fa', then edit to '方案库' and start fetch, then press 保存.
      await tester.enterText(find.byKey(const ValueKey('word')), '方案');
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 420));

      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(core.addedWords, [('方案库', 'fa')]);

      // Suggestion for '方案库' arrives WHILE save is still in flight.
      suggestCompleter.complete(_fanganku);
      await tester.pump();

      expect(
        _editable(tester, 'code').controller.text,
        'fa',
        reason: 'In-flight suggestion must not overwrite code field while saving',
      );

      saveCompleter.complete(const UserWordMutationDto(alreadyExists: false));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'PROOF F4: tapping into code field with preselected suggestion should keep selection so typing replaces it',
    (tester) async {
      core.onSuggest = (_) async => _fanganku;
      await mountEditor(tester, initialWord: '方案库');
      await tester.pump();
      expect(_editable(tester, 'code').controller.text, 'fxko');

      // Real user taps the code field directly with mouse/finger.
      await tester.tap(find.byKey(const ValueKey('code')));
      await tester.pump();

      final sel = _editable(tester, 'code').controller.selection;
      expect(
        sel,
        const TextSelection(baseOffset: 0, extentOffset: 4),
        reason: 'Tapping code field collapses selection ($sel), so typing appends instead of replacing',
      );
    },
  );

  testWidgets(
    'PROOF F5: quick-add for keytao package with schemaId=easy_en disagrees with iOS (should disable suggest)',
    (tester) async {
      core.onSuggest = (_) async => _fanganku;
      await mountEditor(
        tester,
        schemeKey: 'keytao',
        sourcePackage: 'keytao',
        schemaId: 'easy_en',
      );
      await tester.enterText(find.byKey(const ValueKey('word')), '方案库');
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        core.requestedWords,
        isEmpty,
        reason: 'easy_en schema inside keytao package should agree with iOS and disable suggest',
      );
    },
  );
}
