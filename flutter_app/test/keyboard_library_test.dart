import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/input_page.dart';
import 'package:keytao/src/ui/keyboard_editor_page.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/skin_previews.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, deployedLocal;
import 'view_fixture.dart';

Widget _testApp(Widget child) => KeyTaoTheme(
  platform: BridgePlatform.android,
  home: FScaffold(child: child),
);

String _sampleLayoutJson({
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

class _KeyboardTestController extends ViewController {
  _KeyboardTestController([super.platform = BridgePlatform.android]);

  final List<String> appliedIds = [];
  final List<(String id, String layoutJson)> savedDocuments = [];
  final List<List<Map<String, dynamic>>> savedToolbarButtons = [];
  final Map<String, String> documents = {};

  @override
  Future<bool> saveMobileToolbarButtons(
    List<Map<String, dynamic>> buttons,
  ) async {
    final copy = [
      for (final b in buttons)
        jsonDecode(jsonEncode(b)) as Map<String, dynamic>,
    ];
    mobileToolbarButtons = copy;
    savedToolbarButtons.add(copy);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> applyKeyboardProfile(String id) async {
    appliedIds.add(id);
    keyboards = [
      for (final kb in keyboards)
        KeyboardSummaryDto(
          id: kb.id,
          name: kb.name,
          description: kb.description,
          builtIn: kb.builtIn,
          current: kb.id == id,
          hasMnemonics: kb.hasMnemonics,
          recommendedSchemas: kb.recommendedSchemas,
          previewLayoutJson: kb.previewLayoutJson,
        ),
    ];
    recommendedKeyboards = keyboards
        .where((kb) => recommendedKeyboards.any((rec) => rec.id == kb.id))
        .toList();
    pendingRecommendedKeyboards = [];
    notifyListeners();
    return true;
  }

  @override
  Future<KeyboardDocumentDto> getKeyboardDocument(String id) async {
    final kb = keyboards.firstWhere((k) => k.id == id);
    return KeyboardDocumentDto(
      id: kb.id,
      name: kb.name,
      description: kb.description,
      builtIn: kb.builtIn,
      current: kb.current,
      hasMnemonics: kb.hasMnemonics,
      recommendedSchemas: kb.recommendedSchemas,
      layoutJson: documents[id] ?? kb.previewLayoutJson,
    );
  }

  @override
  Future<KeyboardSummaryDto> saveKeyboardDocument(
    String id,
    String layoutJson, {
    bool apply = true,
  }) async {
    savedDocuments.add((id, layoutJson));
    final decoded = jsonDecode(layoutJson) as Map<String, dynamic>;
    final nextId = id.startsWith('keytao.') ? 'my.${id.substring(7)}' : id;
    final nextName = id.startsWith('keytao.')
        ? '${decoded['name']}（自定义）'
        : '${decoded['name']}';
    documents[nextId] = layoutJson;
    final summary = KeyboardSummaryDto(
      id: nextId,
      name: nextName,
      description: decoded['description'] as String?,
      builtIn: false,
      current: apply,
      hasMnemonics: decoded['hasMnemonics'] == true,
      recommendedSchemas: const [],
      previewLayoutJson: layoutJson,
    );
    keyboards = [
      for (final kb in keyboards)
        if (kb.id != nextId)
          KeyboardSummaryDto(
            id: kb.id,
            name: kb.name,
            description: kb.description,
            builtIn: kb.builtIn,
            current: apply ? false : kb.current,
            hasMnemonics: kb.hasMnemonics,
            recommendedSchemas: kb.recommendedSchemas,
            previewLayoutJson: kb.previewLayoutJson,
          ),
      summary,
    ];
    notifyListeners();
    return summary;
  }
}

List<KeyboardSummaryDto> _sixKeyboards({String currentId = 'keytao.qwerty26'}) =>
    [
      KeyboardSummaryDto(
        id: 'keytao.qwerty26',
        name: '标准 26 键',
        description: '默认',
        builtIn: true,
        current: currentId == 'keytao.qwerty26',
        hasMnemonics: false,
        recommendedSchemas: const ['rime_mint'],
        previewLayoutJson: _sampleLayoutJson(
          id: 'keytao.qwerty26',
          name: '标准 26 键',
        ),
      ),
      KeyboardSummaryDto(
        id: 'keytao.keytao30',
        name: '键道6 分号键盘',
        description: '30键',
        builtIn: true,
        current: currentId == 'keytao.keytao30',
        hasMnemonics: true,
        recommendedSchemas: const ['keytao'],
        previewLayoutJson: _sampleLayoutJson(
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
        previewLayoutJson: _sampleLayoutJson(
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
        previewLayoutJson: _sampleLayoutJson(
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
        previewLayoutJson: _sampleLayoutJson(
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
        previewLayoutJson: _sampleLayoutJson(
          id: 'keytao.lssp_4x4',
          name: '李氏三拼 4×4',
          withRowSpan: true,
        ),
      ),
    ];

class _RecommendationCore extends FakeCore {
  final library = _sixKeyboards(currentId: 'keytao.keytao26');

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      library;

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async => library
      .where((k) => k.recommendedSchemas.contains(schemaId))
      .firstOrNull;

  @override
  Future<void> crateApiCoreSelectSchema({required String schemaId}) async {
    previewSchemaList = SchemaListDto(current: schemaId, schemas: const []);
  }
}

void main() {
  testWidgets(
    'a symbol strip scrolls to its last item',
    (tester) async {
      final controller = ViewController(BridgePlatform.android);
      addTearDown(controller.dispose);
      final theme = controller.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: 20,
        systemDark: false,
      );
      await tester.pumpWidget(
        _testApp(
          MobileKeyboardPreview(
            schemeName: 'Demo',
            theme: theme,
            fullHeight: true,
            showToolbar: false,
            layoutOverride: {
              'rows': [
                [
                  {
                    'label': 'strip',
                    'stackItemHeight': 40,
                    'stack': [
                      for (var i = 0; i < 8; i++)
                        {'label': 's$i', 'value': '$i'},
                    ],
                  },
                  {'label': 'a'},
                ],
              ],
            },
            onKeyTap: (_, _) {},
          ),
        ),
      );
      expect(find.text('s0').hitTestable(), findsOneWidget);
      expect(find.text('s7').hitTestable(), findsNothing);
      await tester.drag(
        find.byKey(const ValueKey('keyboard-preview-key-strip')),
        const Offset(0, -550),
      );
      await tester.pumpAndSettle();
      expect(find.text('s7').hitTestable(), findsOneWidget);
    },
  );
  test(
    'switch keeps either recommended layout and only offers keydo for keydo',
    () async {
      final api = _RecommendationCore()..local = deployedLocal;
      RustLib.initMock(api: api);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: 'test',
          userRoot: '/isolated/keyboard-recommendations',
        ),
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      expect(await c.selectSchema('keytao'), isTrue);
      expect(c.recommendedKeyboards.map((k) => k.id), [
        'keytao.keytao30',
        'keytao.keytao26',
      ]);
      expect(c.pendingRecommendedKeyboards, isEmpty);
      expect(await c.selectSchema('keydo'), isTrue);
      expect(c.pendingRecommendedKeyboards.map((k) => k.id), ['keytao.keydo30']);
    },
  );

  testWidgets(
    'skin page manages keyboards and input settings use the selected layout',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      c.recommendedKeyboards = [c.keyboards[1], c.keyboards[2]];

      await tester.pumpWidget(
        _testApp(
          SizedBox(
            height: 1350,
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SkinPage(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('键盘').hitTestable());
      await tester.pumpAndSettle();

      // Compact cards show names, recommendation tag on recommended card, and 更多键盘 button.
      expect(
        find.byKey(const ValueKey('keyboard-library-more-button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('keyboard-profile-grid')),
        findsOneWidget,
      );
      for (final kb in c.keyboards) {
        expect(find.byKey(ValueKey('keyboard-card-${kb.id}')), findsOneWidget);
        expect(find.text(kb.name), findsAtLeastNWidgets(1));
      }
      for (final kb in c.recommendedKeyboards) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey('keyboard-card-${kb.id}')),
            matching: find.text('推荐'),
          ),
          findsOneWidget,
        );
      }

      // Active keyboard is qwerty26 (no mnemonics) -> mnemonic switch hidden.
      expect(find.text('开启键盘助记'), findsNothing);

      // Tap recommended compact card directly to switch.
      final targetCard = find.byKey(
        const ValueKey('keyboard-card-keytao.keytao30'),
      );
      await tester.ensureVisible(targetCard);
      await tester.pumpAndSettle();
      await tester.tap(targetCard);
      await tester.pumpAndSettle();
      expect(c.appliedIds, ['keytao.keytao30']);

      await tester.pumpWidget(_testApp(InputSettingsPage(controller: c)));
      await tester.pumpAndSettle();
      expect(find.text('开启键盘助记'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '更多键盘 opens detail page with key tap editing, instant live preview, and save',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      c.recommendedKeyboards = [c.keyboards[1], c.keyboards[2]];
      final keyboard = c.keyboards.firstWhere((item) => item.current);
      final layout = jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      (layout['rows'][1] as List).add({
        'label': '⇧',
        'action': {'type': 'shift'},
      });
      final asciiRows = [
        [
          {'label': 'p', 'value': 'p'},
          {'label': 'En', 'action': {'type': 'mode', 'value': 'toggle'}},
        ],
      ];
      c.documents[keyboard.id] = jsonEncode({...layout, 'asciiRows': asciiRows});

      await tester.pumpWidget(
        _testApp(
          SizedBox(
            height: 920,
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SkinPage(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('键盘').hitTestable());
      await tester.pumpAndSettle();

      // Open keyboard detail page via 更多键盘.
      await tester.ensureVisible(
        find.byKey(const ValueKey('keyboard-library-more-button')),
      );
      await tester.tap(
        find.byKey(const ValueKey('keyboard-library-more-button')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('keyboard-detail-page')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('keyboard-detail-live-preview')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('keyboard-key-inspector')),
        findsOneWidget,
      );

      // A function key's icon is edited independently of its input action.
      await tester.tap(find.byKey(const ValueKey('keyboard-editable-key-1-2')));
      await tester.pumpAndSettle();
      final iconSelect = find.byKey(const ValueKey('key-icon-select'));
      await tester.ensureVisible(iconSelect);
      await tester.tap(iconSelect);
      await tester.pumpAndSettle();
      await tester.tap(find.text('实心').last);
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(
        tester.element(find.byKey(const ValueKey('keyboard-editable-key-0-1'))),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('keyboard-editable-key-0-1')));
      await tester.pumpAndSettle();
      expect(find.textContaining('第 1 行 · 第 2 键'), findsOneWidget);

      // Edit key label -> live preview updates immediately!
      await tester.enterText(find.byKey(const ValueKey('key-label-input')), 'W!');
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('keyboard-detail-live-preview')),
          matching: find.text('W!'),
        ),
        findsOneWidget,
      );

      // 效果测试 mode has been removed, and toolbar settings are global (not bound to keyboards).
      expect(find.byKey(const ValueKey('mode-test-keyboard')), findsNothing);
      expect(find.byKey(const ValueKey('mode-toolbar-settings')), findsNothing);

      // Save edited built-in keyboard -> forks and persists via controller.
      await tester.tap(find.text('保存为自定义'));
      await tester.pumpAndSettle();
      expect(c.savedDocuments.length, 1);
      expect(c.savedDocuments.first.$1, 'keytao.qwerty26');
      final savedJson =
          jsonDecode(c.savedDocuments.first.$2) as Map<String, dynamic>;
      expect(savedJson['rows'][1][2]['icon'], 'filled');
      expect(savedJson['asciiRows'], asciiRows);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'global mobile toolbar editor lives in settings and saves independently of keyboards',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');

      await tester.pumpWidget(_testApp(InputSettingsPage(controller: c)));
      await tester.pumpAndSettle();

      final openToolbarBtn = find.byKey(
        const ValueKey('mobile-toolbar-editor-button'),
      );
      await tester.ensureVisible(openToolbarBtn);
      await tester.pumpAndSettle();
      await tester.tap(openToolbarBtn);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('mobile-toolbar-editor-page')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('toolbar-preset-undo')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toolbar-preset-undo')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('toolbar-item-ai')), findsOneWidget);
      expect(find.byKey(const ValueKey('toolbar-item-undo')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('mobile-toolbar-live-preview')),
          matching: find.text('撤销'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('toolbar-save-button')));
      await tester.pumpAndSettle();
      expect(c.savedToolbarButtons.length, 1);
      expect(
        c.savedToolbarButtons.first.map((b) => b['id']),
        containsAll(['ai', 'undo']),
      );
      expect(c.savedDocuments, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'English letters layer can clear label, value, longPress, and alternates to empty without reverting',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      final keyboard = c.keyboards.firstWhere((item) => item.current);
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      layout['asciiRows'] = [
        [
          {
            'label': 'q',
            'value': 'q',
            'longPress': {'type': 'input', 'value': '1'},
            'alternates': [
              {'label': '1', 'value': '1'},
              {
                'label': '123',
                'action': {'type': 'keyboardMode', 'value': 'numbers'},
              },
            ],
          },
          {'label': 'w', 'value': 'w'},
        ],
      ];
      c.documents[keyboard.id] = jsonEncode(layout);

      await tester.pumpWidget(
        _testApp(
          KeyboardDetailPage(
            controller: c,
            previewTheme: c.resolveCandidatePanelPreview(
              colorScheme: UiColorSchemeDto.light,
              accentColor: '#2563EB',
              fontSize: 16,
              systemDark: false,
            ),
            schemeName: '键道6',
            initialKeyboardId: keyboard.id,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to English mode (edits asciiRows directly).
      await tester.tap(find.text('中文'));
      await tester.pumpAndSettle();
      expect(find.text('英文'), findsOneWidget);

      // Clear label and value to empty strings.
      await tester.enterText(find.byKey(const ValueKey('key-label-input')), '');
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('key-value-input')), '');
      await tester.pumpAndSettle();

      // Switch to 长按与候选 tab, delete the only alternate, and clear longPress to 无.
      await tester.tap(find.byKey(const ValueKey('inspector-tab-longPress')));
      await tester.pumpAndSettle();
      // Delete the alternate bubble item (first trash icon inside the longPress tab).
      final inspector = find.byKey(const ValueKey('keyboard-key-inspector'));
      Future<void> tapVisible(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Finder alternateLabel(int index) => find.descendant(
        of: find.byKey(ValueKey('alt-label-$index')),
        matching: find.byType(EditableText),
      );

      expect(tester.widget<EditableText>(alternateLabel(0)).controller.text, '1');
      expect(find.text('切换键盘层 (keyboardMode)'), findsOneWidget);
      await tapVisible(find.byKey(const ValueKey('alt-down-0')));
      expect(tester.widget<EditableText>(alternateLabel(0)).controller.text, '123');
      expect(tester.widget<EditableText>(alternateLabel(1)).controller.text, '1');
      await tapVisible(find.byKey(const ValueKey('alt-up-1')));
      expect(tester.widget<EditableText>(alternateLabel(0)).controller.text, '1');
      await tapVisible(find.byKey(const ValueKey('alt-delete-1')));
      final trashIcons = find.descendant(
        of: inspector,
        matching: find.byIcon(AppIcons.trash),
      );
      await tester.ensureVisible(trashIcons.last);
      await tester.pumpAndSettle();
      await tester.tap(trashIcons.last);
      await tester.pumpAndSettle();
      await tapVisible(find.text('添加候选'));
      expect(tester.widget<EditableText>(alternateLabel(0)).controller.text, '★');
      await tapVisible(find.byKey(const ValueKey('alt-delete-0')));

      // Change longPress command type dropdown to '无 / 跟随默认'.
      final longPressSelect = find.descendant(
        of: inspector,
        matching: find.text('常规输入 (input)'),
      );
      await tester.ensureVisible(longPressSelect);
      await tester.pumpAndSettle();
      await tester.tap(longPressSelect);
      await tester.pumpAndSettle();
      final noneItem = find.text('无 / 跟随默认').last;
      await tester.ensureVisible(noneItem);
      await tester.pumpAndSettle();
      await tester.tap(noneItem, warnIfMissed: false);
      await tester.pumpAndSettle();

      // Save and inspect saved asciiRows JSON.
      await tester.tap(find.text('保存为自定义'));
      await tester.pumpAndSettle();
      expect(c.savedDocuments.length, 1);
      final saved =
          jsonDecode(c.savedDocuments.first.$2) as Map<String, dynamic>;
      final qKey = saved['asciiRows'][0][0] as Map<String, dynamic>;
      expect(qKey['label'], '');
      expect(qKey['value'], '');
      expect(qKey.containsKey('longPress'), isFalse);
      expect(qKey.containsKey('asciiLongPress'), isFalse);
      expect(qKey.containsKey('alternates'), isFalse);
      expect(qKey.containsKey('asciiAlternates'), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Long press alternate actions save in display order',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      final keyboard = c.keyboards.firstWhere((item) => item.current);
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      layout['rows'] = [
        [
          {
            'label': 'q',
            'value': 'q',
            'longPress': {'type': 'input', 'value': '1'},
            'alternates': [
              {'label': '1', 'value': '1'},
              {
                'label': '123',
                'action': {'type': 'keyboardMode', 'value': 'numbers'},
              },
            ],
          },
          {'label': 'w', 'value': 'w'},
        ],
      ];
      c.documents[keyboard.id] = jsonEncode(layout);

      await tester.pumpWidget(
        _testApp(
          KeyboardDetailPage(
            controller: c,
            previewTheme: c.resolveCandidatePanelPreview(
              colorScheme: UiColorSchemeDto.light,
              accentColor: '#2563EB',
              fontSize: 16,
              systemDark: false,
            ),
            schemeName: '键道6',
            initialKeyboardId: keyboard.id,
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tapVisible(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tapVisible(find.byKey(const ValueKey('inspector-tab-longPress')));
      final label = find.byKey(const ValueKey('alt-label-0'));
      await tester.ensureVisible(label);
      await tester.enterText(label, 'Custom');
      await tester.pumpAndSettle();
      final inputTypes = find.text('常规输入 (input)');
      await tapVisible(inputTypes.last);
      await tapVisible(find.text('打开功能面板 (panel)').last);
      expect(find.text('功能面板'), findsOneWidget);
      await tapVisible(find.text('打开功能面板 (panel)').last);
      await tapVisible(find.text('高级编辑命令 (edit)').last);
      expect(find.text('编辑动作'), findsOneWidget);
      await tapVisible(find.text('高级编辑命令 (edit)').last);
      await tapVisible(find.byWidgetPredicate(
        (widget) => widget is FSelectItem<String> && widget.value == 'keyboardMode',
      ));
      await tapVisible(find.text('numbers').first);
      await tapVisible(find.text('返回上一层 (back)').last);
      await tapVisible(find.byKey(const ValueKey('alt-down-0')));
      await tapVisible(find.text('添加候选'));
      await tapVisible(find.byKey(const ValueKey('alt-delete-2')));
      await tapVisible(find.byKey(const ValueKey('layer-chip-numbers')));
      await tapVisible(find.text('中文'));
      await tapVisible(find.byKey(const ValueKey('inspector-tab-longPress')));
      expect(find.text('长按候选气泡 (asciiAlternates)'), findsOneWidget);
      final asciiCount = find.byTooltip('删除候选').evaluate().length;
      await tapVisible(find.text('添加候选'));
      await tapVisible(find.byKey(ValueKey('alt-delete-$asciiCount')));
      await tapVisible(find.text('添加候选'));
      await tapVisible(find.text('保存为自定义'));
      final saved = jsonDecode(c.savedDocuments.single.$2) as Map<String, dynamic>;
      expect(saved['rows'][0][0]['alternates'], [
        {'label': '123', 'action': {'type': 'keyboardMode', 'value': 'numbers'}},
        {'label': 'Custom', 'action': {'type': 'keyboardMode', 'value': 'back'}},
      ]);
      expect(saved['numberRows'][0][0]['asciiAlternates'].last, {
        'label': '★',
        'action': {'type': 'input', 'value': '★'},
      });
    },
  );

  testWidgets(
    'mobile shell prompts to switch to recommended keyboard with live preview',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _KeyboardTestController();
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      c.pendingRecommendedKeyboards = [c.keyboards[1], c.keyboards[2]];

      await tester.pumpWidget(_testApp(AppShell(controller: c)));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('recommended-keyboard-dialog')),
        findsOneWidget,
      );
      expect(find.text('切换推荐键盘'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('recommended-keyboard-dialog')),
          matching: find.byType(MobileKeyboardPreview),
        ),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('recommended-keyboard-dialog')),
          matching: find.text('键道6 键盘'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换为 键道6 键盘'));
      await tester.pumpAndSettle();
      expect(c.appliedIds, ['keytao.keytao26']);
      expect(c.pendingRecommendedKeyboards, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop skin page exposes mobile keyboard library, editor, and preview switcher',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final c = _KeyboardTestController(BridgePlatform.macOs);
      c.keyboards = _sixKeyboards(currentId: 'keytao.qwerty26');
      c.recommendedKeyboards = [c.keyboards[1]];

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SkinPage(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // A wide window has room for both previews.
      expect(find.byType(SkinCandidates), findsOneWidget);
      expect(find.byType(MobileKeyboardPreview), findsOneWidget);

      // A smaller one switches between them.
      tester.view.physicalSize = const Size(700, 900);
      await tester.pumpAndSettle();
      expect(find.byType(SkinCandidates), findsNWidgets(2));
      expect(find.byType(MobileKeyboardPreview), findsNothing);
      await tester.tap(find.text('移动端键盘').hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(SkinCandidates), findsNothing);
      expect(find.byType(MobileKeyboardPreview), findsNWidgets(2));
      await tester.tap(find.text('双端预览').hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(SkinCandidates), findsOneWidget);
      expect(find.byType(MobileKeyboardPreview), findsOneWidget);

      tester.view.physicalSize = const Size(1280, 900);
      await tester.pumpAndSettle();
      await tester.tap(find.text('键盘').hitTestable());
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mobile-keyboard-library')),
        findsOneWidget,
      );

      // Open visual keyboard editor from PC.
      await tester.ensureVisible(
        find.byKey(const ValueKey('keyboard-library-more-button')),
      );
      await tester.tap(
        find.byKey(const ValueKey('keyboard-library-more-button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('keyboard-detail-page')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('keyboard-key-inspector')),
        findsOneWidget,
      );
      // Verify desktop two-pane studio workbench: phone-proportioned preview on left, inspector beside it on right!
      final previewRect = tester.getRect(
        find.byType(MobileKeyboardPreview).first,
      );
      final inspectorRect = tester.getRect(
        find.byKey(const ValueKey('keyboard-key-inspector')),
      );
      expect(previewRect.width, lessThanOrEqualTo(400));
      expect(previewRect.height, lessThanOrEqualTo(370));
      expect(inspectorRect.left, greaterThan(previewRect.right));
      expect(tester.takeException(), isNull);
    },
  );
}
