import 'dart:async';
import 'dart:convert';

import 'package:flutter/semantics.dart' show SemanticsRole;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_section.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';

import 'view_fixture.dart';

/// The keyboard library of the core in memory, for tests and screenshots.
mixin KeyboardCalls on AppController {
  final applied = <String>[];
  final saved = <(String id, Map<String, dynamic> layout)>[];
  final toolbars = <List<Map<String, dynamic>>>[];
  final imports = <({String text, bool overwrite})>[];
  final shared = <String>[];
  final documents = <String, String>{};

  /// Every call throws it, or fails with it.
  String? failure;

  /// Every call waits for it.
  Future<void>? gate;

  /// Answers of the core to an import.
  KeyboardImportPreviewDto? importPreview;
  List<String> importWarnings = const [];
  bool exportNeedsFile = false;

  Future<void> _call() async {
    await gate;
    if (failure case final failure?) throw StateError(failure);
  }

  KeyboardSummaryDto _keyboard(String id) =>
      keyboards.firstWhere((keyboard) => keyboard.id == id);

  static KeyboardSummaryDto summary(
    KeyboardSummaryDto of, {
    String? id,
    String? name,
    bool? builtIn,
    bool? current,
    String? layoutJson,
  }) => KeyboardSummaryDto(
    id: id ?? of.id,
    name: name ?? of.name,
    description: of.description,
    builtIn: builtIn ?? of.builtIn,
    current: current ?? of.current,
    hasMnemonics: of.hasMnemonics,
    recommendedSchemas: of.recommendedSchemas,
    previewLayoutJson: layoutJson ?? of.previewLayoutJson,
  );

  @override
  Future<bool> applyKeyboardProfile(String id) async {
    try {
      await _call();
    } on StateError catch (failure) {
      error = failure.message;
      notifyListeners();
      return false;
    }
    applied.add(id);
    keyboards = [for (final k in keyboards) summary(k, current: k.id == id)];
    pendingRecommendedKeyboards = [];
    notifyListeners();
    return true;
  }

  @override
  Future<KeyboardDocumentDto> getKeyboardDocument(String id) async {
    await _call();
    final keyboard = _keyboard(id);
    return KeyboardDocumentDto(
      id: keyboard.id,
      name: keyboard.name,
      description: keyboard.description,
      builtIn: keyboard.builtIn,
      current: keyboard.current,
      hasMnemonics: keyboard.hasMnemonics,
      recommendedSchemas: keyboard.recommendedSchemas,
      layoutJson: jsonEncode({
        ...jsonDecode(documents[id] ?? keyboard.previewLayoutJson) as Map,
        'name': keyboard.name,
      }),
    );
  }

  /// A built-in keyboard is saved as a copy.
  @override
  Future<KeyboardSummaryDto> saveKeyboardDocument(
    String id,
    String layoutJson, {
    bool apply = true,
  }) async {
    await _call();
    final layout = jsonDecode(layoutJson) as Map<String, dynamic>;
    saved.add((id, layout));
    final old = _keyboard(id);
    final result = summary(
      old,
      id: old.builtIn ? 'my.${id.split('.').last}' : id,
      name: old.builtIn ? '${layout['name']}（自定义）' : '${layout['name']}',
      builtIn: false,
      current: apply,
      layoutJson: layoutJson,
    );
    documents[result.id] = jsonEncode({...layout, 'name': result.name});
    keyboards = [
      for (final k in keyboards)
        if (k.id != result.id) apply ? summary(k, current: false) : k,
      result,
    ];
    notifyListeners();
    return result;
  }

  @override
  Future<KeyboardSummaryDto> duplicateKeyboardProfile(
    String id, {
    String? newName,
  }) async {
    await _call();
    final copy = summary(
      _keyboard(id),
      id: 'my.copy${keyboards.length}',
      name: newName ?? '${_keyboard(id).name}（副本）',
      builtIn: false,
      current: false,
    );
    keyboards = [...keyboards, copy];
    notifyListeners();
    return copy;
  }

  @override
  Future<KeyboardSummaryDto> renameKeyboardProfile(
    String id,
    String newName,
  ) async {
    await _call();
    final renamed = summary(_keyboard(id), name: newName);
    keyboards = [for (final k in keyboards) k.id == id ? renamed : k];
    notifyListeners();
    return renamed;
  }

  @override
  Future<bool> deleteKeyboardProfile(String id) async {
    await _call();
    keyboards = [
      for (final k in keyboards)
        if (k.id != id) k,
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<KeyboardExportDto> exportKeyboardProfile(String id) async {
    await _call();
    return KeyboardExportDto(
      id: id,
      fileName: '$id.json',
      json: '{}',
      shareString: 'keytao-keyboard:$id',
      useFile: exportNeedsFile,
    );
  }

  @override
  Future<void> shareKeyboardFile(KeyboardExportDto keyboard) async =>
      shared.add(keyboard.fileName);

  @override
  Future<KeyboardImportPreviewDto> previewKeyboardImport(String text) async {
    await _call();
    return importPreview ?? importOf(keyboards.first);
  }

  static KeyboardImportPreviewDto importOf(
    KeyboardSummaryDto keyboard, {
    bool conflict = false,
    bool builtInConflict = false,
  }) => KeyboardImportPreviewDto(
    id: keyboard.id,
    name: keyboard.name,
    suggestedId: '${keyboard.id}-copy',
    suggestedName: '${keyboard.name}（副本）',
    conflict: conflict || builtInConflict,
    builtInConflict: builtInConflict,
    hasMnemonics: keyboard.hasMnemonics,
    warnings: const [],
    previewLayoutJson: keyboard.previewLayoutJson,
  );

  @override
  Future<KeyboardImportResultDto> importKeyboardProfile(
    String text, {
    bool overwrite = false,
  }) async {
    await _call();
    imports.add((text: text, overwrite: overwrite));
    final preview = importPreview ?? importOf(keyboards.first);
    return KeyboardImportResultDto(
      id: preview.id,
      name: preview.conflict && !overwrite
          ? preview.suggestedName
          : preview.name,
      disposition: !preview.conflict
          ? 'imported'
          : overwrite
          ? 'overwritten'
          : 'copied',
      warnings: importWarnings,
    );
  }

  @override
  Future<bool> saveMobileToolbarButtons(
    List<Map<String, dynamic>> buttons,
  ) async {
    await gate;
    if (failure case final failure?) {
      error = failure;
      return false;
    }
    mobileToolbarButtons = [
      for (final button in buttons)
        jsonDecode(jsonEncode(button)) as Map<String, dynamic>,
    ];
    toolbars.add(mobileToolbarButtons);
    notifyListeners();
    return true;
  }
}

String sampleLayoutJson({
  required String id,
  required String name,
  bool hasMnemonics = false,
  bool withRowSpan = false,
}) => jsonEncode({
  'id': id,
  'name': name,
  'hasMnemonics': hasMnemonics,
  'numberRow': withRowSpan ? 'embedded' : 'auto',
  'keyGroups': {
    'row1': {
      'light': {'background': '#F5DEB3', 'foreground': '#263442'},
      'dark': {'background': '#4A3F2B', 'foreground': '#F5E9D3'},
    },
  },
  'height': 266,
  'candidateBarHeight': 52,
  'horizontalGap': 4,
  'verticalGap': 5,
  'outerInset': 5,
  'maxKeyHeight': 54,
  'rows': withRowSpan
      ? [
          [
            {'label': '1', 'value': '1'},
            {'label': '2', 'value': '2'},
          ],
          [
            {
              'label': '，',
              'rowSpan': 2,
              'stack': [
                {'label': '，'},
                {'label': '。'},
              ],
            },
            {
              'label': 'b',
              'group': 'row1',
              'slots': {
                'topLeft': 'Q',
                'topCenter': 'ˉ',
                'bottomCenter': 'a,an,ang 一',
              },
            },
          ],
          [
            {
              'label': 'd',
              'slots': {'topLeft': 'A', 'bottomCenter': 'ia,ian,iang'},
            },
          ],
        ]
      : [
          [
            {
              'label': 'q',
              'value': 'q',
              'hint': '1',
              if (hasMnemonics)
                'mnemonic': {
                  'top': 'zh',
                  'bottomLines': ['iu ua'],
                  'tone': 'outer',
                },
            },
            {'label': 'w', 'value': 'w', 'hint': '2'},
          ],
          [
            {
              'label': '数',
              'hint': '符',
              'action': {'type': 'keyboardMode', 'value': 'numbers'},
            },
            {
              'label': '空格',
              'weight': 3.5,
              'action': {'type': 'space'},
            },
          ],
        ],
  'numberRows': [
    [
      {'label': '1', 'value': '1'},
      {'label': '2', 'value': '2'},
      {
        'label': '返回',
        'action': {'type': 'keyboardMode', 'value': 'back'},
      },
    ],
  ],
  'symbolRows': [
    [
      {'label': '，', 'value': '，'},
      {'label': '。', 'value': '。'},
    ],
  ],
});

List<KeyboardSummaryDto> sixKeyboards({
  String currentId = 'keytao.qwerty26',
}) => [
  KeyboardSummaryDto(
    id: 'keytao.qwerty26',
    name: '标准 26 键',
    description: '默认',
    builtIn: true,
    current: currentId == 'keytao.qwerty26',
    hasMnemonics: false,
    recommendedSchemas: const ['rime_mint'],
    previewLayoutJson: sampleLayoutJson(id: 'keytao.qwerty26', name: '标准 26 键'),
  ),
  KeyboardSummaryDto(
    id: 'keytao.keytao30',
    name: '键道6 分号键盘',
    description: '30键',
    builtIn: true,
    current: currentId == 'keytao.keytao30',
    hasMnemonics: true,
    recommendedSchemas: const ['keytao'],
    previewLayoutJson: sampleLayoutJson(
      id: 'keytao.keytao30',
      name: '键道6 分号键盘',
      hasMnemonics: true,
    ),
  ),
  KeyboardSummaryDto(
    id: 'keytao.keytao26',
    name: '键道6 键盘',
    description: '26键助记',
    builtIn: true,
    current: currentId == 'keytao.keytao26',
    hasMnemonics: true,
    recommendedSchemas: const ['keytao'],
    previewLayoutJson: sampleLayoutJson(
      id: 'keytao.keytao26',
      name: '键道6 键盘',
      hasMnemonics: true,
    ),
  ),
  KeyboardSummaryDto(
    id: 'keytao.keydo30',
    name: '键道·我流',
    description: '我流',
    builtIn: true,
    current: currentId == 'keytao.keydo30',
    hasMnemonics: true,
    recommendedSchemas: const ['keydo'],
    previewLayoutJson: sampleLayoutJson(
      id: 'keytao.keydo30',
      name: '键道·我流',
      hasMnemonics: true,
    ),
  ),
  KeyboardSummaryDto(
    id: 'keytao.lssp_3x5',
    name: '李氏三拼 3×5',
    description: '3x5',
    builtIn: true,
    current: currentId == 'keytao.lssp_3x5',
    hasMnemonics: false,
    recommendedSchemas: const ['triple_pinyin_lssp'],
    previewLayoutJson: sampleLayoutJson(
      id: 'keytao.lssp_3x5',
      name: '李氏三拼 3×5',
      withRowSpan: true,
    ),
  ),
  KeyboardSummaryDto(
    id: 'keytao.lssp_4x4',
    name: '李氏三拼 4×4',
    description: '4x4',
    builtIn: true,
    current: currentId == 'keytao.lssp_4x4',
    hasMnemonics: false,
    recommendedSchemas: const ['triple_pinyin_lssp'],
    previewLayoutJson: sampleLayoutJson(
      id: 'keytao.lssp_4x4',
      name: '李氏三拼 4×4',
      withRowSpan: true,
    ),
  ),
];

/// Six built-in keyboards on a phone; the first one is in use.
class KeyboardController extends ViewController with KeyboardCalls {
  KeyboardController([super.platform = BridgePlatform.android]) {
    keyboards = sixKeyboards();
  }

  /// What the pages saved elsewhere.
  final settings = <Map<String, Object>>[];
  final sounds = <String>[];

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) async {
    settings.add(patch);
    return true;
  }

  @override
  Future<bool> resetAndroidSettings() async {
    settings.add(const {});
    return true;
  }

  @override
  Future<bool> saveMobileKeySounds({
    required bool enabled,
    required int volume,
    required String profile,
    bool preview = false,
  }) async {
    sounds.add('$enabled $volume $profile $preview');
    return true;
  }

  @override
  Future<bool> setMobileKeySoundSlot(String slot, String selection) async {
    sounds.add('$slot=$selection');
    return true;
  }

  @override
  Future<bool> deleteCustomKeySoundFromLibrary(String filename) async {
    sounds.add('delete $filename');
    return true;
  }

  @override
  Future<void> previewMobileKeySound(
    String source, {
    String slot = 'standard',
  }) async => sounds.add('play $source $slot');
}

/// The App with [controller] in a window of [size].
Future<void> openApp(
  WidgetTester tester,
  AppController controller,
  Size size, {
  AppPage page = AppPage.skin,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  addTearDown(controller.dispose);
  controller.activePage = page;
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: AppShell(controller: controller),
    ),
  );
  await tester.pumpAndSettle();
}

/// The sections of the area as a page of the App, without the skin page.
Future<void> openSections(
  WidgetTester tester,
  AppController controller,
  Size size,
) async {
  await openApp(tester, controller, size, page: AppPage.about);
  unawaited(
    openSubPage(
      tester.element(find.byType(AppShell)),
      controller,
      (_) => PageScaffold(
        title: 'sections',
        children: [
          KeyboardSection(controller: controller),
          if (controller.isMobile) FeedbackSection(controller: controller),
        ],
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder byKey(String key) => find.byKey(ValueKey(key));

/// The control with the accessible name [label].
Finder button(String label) => find.byWidgetPredicate(
  (widget) => widget is Pressable && widget.label == label,
);

/// The line [label] of an open menu or of the choices of a select.
Finder entry(String label) => find.byWidgetPredicate(
  (widget) =>
      widget is Pressable &&
      widget.label == label &&
      (widget.role == SemanticsRole.menuItem ||
          widget.role == SemanticsRole.menuItemRadio),
);

/// The part [value] of the segmented control with the key [control].
Finder segment<T>(String control, T value) => find.descendant(
  of: byKey(control),
  matching: find.byKey(ValueKey<T>(value)),
);

/// Scrolls up, which brings the header of a phone page back.
Future<void> showHeader(WidgetTester tester) async {
  final page = find.byType(CustomScrollView).last;
  final position = tester
      .state<ScrollableState>(
        find.descendant(of: page, matching: find.byType(Scrollable)).first,
      )
      .position;
  position.jumpTo(0);
  await tester.pumpAndSettle();
}

/// Presses [target] after bringing it into view.
Future<void> press(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  if (target.hitTestable().evaluate().isEmpty) await showHeader(tester);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

/// Presses the button that says [text] in front of everything else.
Future<void> pressText(WidgetTester tester, String text) =>
    press(tester, find.text(text).hitTestable().last);
