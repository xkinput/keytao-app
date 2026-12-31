import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart' show showAppDialog;
import 'package:keytao/src/ui/features/library/word_editor.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'screenshots/shots.dart' show loadShotFonts;

class _SuggestCore implements RustLibApi {
  final List<String> requestedWords = [];
  final List<(String, String)> addedWords = [];
  Future<CodeSuggestionDto> Function(String word)? onSuggest;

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
        addedWords.add((named[#word] as String, named[#code] as String));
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
    CodeSuggestionItemDto(code: 'fxk', takenBy: '复选框'),
    CodeSuggestionItemDto(code: 'fxko'),
    CodeSuggestionItemDto(code: 'fxkoo'),
    CodeSuggestionItemDto(code: 'fxkooo'),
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
    await tester.pump(const Duration(milliseconds: 420));
    await tester.pump();
    expect(core.requestedWords, ['高铁', '高铁站', '方案库']);
    expect(_editable(tester, 'code').controller.text, 'gtqo');
  });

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
