import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/keyboard/key_commands.dart';
import 'package:keytao/src/ui/features/keyboard/key_panel.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_draft.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

Map<String, dynamic> _normalizeCommand(Map<String, dynamic> cmd) {
  final out = <String, dynamic>{'type': cmd['type']};
  final value = cmd['value'] as String?;
  if (value != null) out['value'] = value;
  final fallback = cmd['fallbackValue'] as String?;
  if (fallback != null && fallback.isNotEmpty) out['fallbackValue'] = fallback;
  return out;
}

Map<String, dynamic>? _maybeNormalize(Map<String, dynamic>? cmd) =>
    cmd == null ? null : _normalizeCommand(cmd);

String _expectedDrawnLabel(
  Map<String, dynamic> key, {
  required bool english,
  required String layer,
}) {
  final tap = resolveTapCommand(key, english: english, layer: layer);
  final rawLabel =
      (english && (key['asciiLabel'] as String?)?.isNotEmpty == true)
          ? key['asciiLabel'] as String
          : (key['label'] as String?) ?? '';
  final type = tap['type'] as String?;
  if (type == 'space') {
    final trimmed = rawLabel.trim();
    final weight = (key['weight'] as num?)?.toDouble() ?? 1.0;
    final isDefault = trimmed.isEmpty ||
        trimmed == '空格' ||
        trimmed == 'スペース' ||
        trimmed.toLowerCase() == 'space' ||
        (trimmed == '空白' && weight >= 1.5);
    return isDefault ? '方案名' : rawLabel;
  }
  if (type == 'enter') {
    return showsCustomFunctionKeyText(key['icon'] as String?, 'enter', rawLabel)
        ? rawLabel
        : '发送';
  }
  if (type == 'mode') {
    if (showsCustomFunctionKeyText(key['icon'] as String?, 'mode', rawLabel) &&
        rawLabel.isNotEmpty) {
      return rawLabel;
    }
    final targetEnglish = switch ((tap['value'] as String?)?.toLowerCase()) {
      'chinese' => false,
      'ascii' || 'english' => true,
      _ => english,
    };
    return targetEnglish ? 'En' : '中';
  }
  return rawLabel;
}

void main() {
  test('shared key_actions.json fixture matches Dart effectiveKeyCommand', () {
    final file = File('../crates/keytao-theme/fixtures/key_actions.json');
    expect(file.existsSync(), isTrue);
    final fixture = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;

    for (final raw in fixture['tapCases'] as List) {
      final tc = raw as Map<String, dynamic>;
      final key = Map<String, dynamic>.from(tc['key'] as Map);
      final english = tc['language'] == 'en';
      final layer = tc['layer'] as String;
      final expected = Map<String, dynamic>.from(tc['expected'] as Map);
      final actual = resolveTapCommand(key, english: english, layer: layer);
      expect(_normalizeCommand(actual), expected, reason: 'tap ${tc['name']}');
      final viaEffective = effectiveKeyCommand(
        key,
        KeyGesture.tap,
        english: english,
        layer: layer,
      );
      expect(
        _maybeNormalize(viaEffective),
        expected,
        reason: 'effective tap ${tc['name']}',
      );
    }

    for (final raw in fixture['stackCases'] as List) {
      final sc = raw as Map<String, dynamic>;
      final item = Map<String, dynamic>.from(sc['item'] as Map);
      final english = sc['language'] == 'en';
      final layer = sc['layer'] as String;
      final expected = Map<String, dynamic>.from(sc['expected'] as Map);
      final actual = resolveStackItemCommand(
        item,
        english: english,
        layer: layer,
      );
      expect(
        _normalizeCommand(actual),
        expected,
        reason: 'stack ${sc['name']}',
      );
    }

    for (final raw in fixture['alternateCases'] as List) {
      final ac = raw as Map<String, dynamic>;
      final key = Map<String, dynamic>.from(ac['key'] as Map);
      final english = ac['language'] == 'en';
      final layer = ac['layer'] as String;
      final expectedFirst = ac['expectedFirst'] == null
          ? null
          : Map<String, dynamic>.from(ac['expectedFirst'] as Map);
      final expectedCount = ac['expectedCount'] as int;
      final actual = resolveExplicitAlternates(
        key,
        english: english,
        layer: layer,
      );
      expect(actual.length, expectedCount, reason: 'alt count ${ac['name']}');
      expect(
        actual.isEmpty ? null : _normalizeCommand(actual.first),
        expectedFirst,
        reason: 'alt first ${ac['name']}',
      );
      final viaEffective = effectiveKeyCommand(
        key,
        KeyGesture.longPress,
        english: english,
        layer: layer,
      );
      expect(
        _maybeNormalize(viaEffective),
        expectedFirst,
        reason: 'effective lp ${ac['name']}',
      );
    }
  });

  test(
    'editing every distinct built-in key shape via KeyboardDraft produces exact phone behavior',
    () {
      final goldenFile = File(
        '../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt',
      );
      expect(goldenFile.existsSync(), isTrue);

      final seenShapes = <String>{};
      final cases = <Map<String, dynamic>>[];
      var counter = 0;

      String nextToken(String prefix) => '${prefix}_${++counter}';

      for (final line in goldenFile.readAsLinesSync()) {
        final tab = line.indexOf('\t');
        if (tab <= 0) continue;
        final tag = line.substring(0, tab);
        if (!tag.endsWith(' yaml')) continue;
        final layoutJson = line.substring(tab + 1);
        final layout = jsonDecode(layoutJson) as Map<String, dynamic>;
        final kbId = tag.substring(0, tag.length - ' yaml'.length);

        final layerSpecs = <({String layer, bool english, List<dynamic> rows})>[
          if (layout['rows'] is List)
            (layer: 'letters', english: false, rows: layout['rows'] as List),
          if (layout['asciiRows'] is List)
            (
              layer: 'letters',
              english: true,
              rows: layout['asciiRows'] as List,
            ),
          if (layout['numberRows'] is List) ...[
            (
              layer: 'numbers',
              english: false,
              rows: layout['numberRows'] as List,
            ),
            (
              layer: 'numbers',
              english: true,
              rows: layout['numberRows'] as List,
            ),
          ],
          if (layout['symbolRows'] is List) ...[
            (
              layer: 'symbols',
              english: false,
              rows: layout['symbolRows'] as List,
            ),
            (
              layer: 'symbols',
              english: true,
              rows: layout['symbolRows'] as List,
            ),
          ],
          if (layout['layers'] is Map)
            for (final entry in (layout['layers'] as Map).entries)
              if (entry.value is List) ...[
                (
                  layer: entry.key as String,
                  english: false,
                  rows: entry.value as List,
                ),
                (
                  layer: entry.key as String,
                  english: true,
                  rows: entry.value as List,
                ),
              ],
        ];

        for (final spec in layerSpecs) {
          final parsedRows = [
            for (final r in spec.rows)
              if (r is List)
                [
                  for (final k in r)
                    if (k is Map) Map<String, dynamic>.from(k),
                ],
          ];
          final footerRow = KeyboardDraft.tabbedFooterRowIndex(
            spec.layer,
            parsedRows,
          );
          final isSymbolLayer =
              spec.layer == 'symbols' || spec.layer.startsWith('symbols_');

          for (var r = 0; r < parsedRows.length; r++) {
            if (footerRow != null && r == footerRow) continue;
            for (var c = 0; c < parsedRows[r].length; c++) {
              final k = parsedRows[r][c];
              // Stack container keys dispatch their stack items, not tap/swipe.
              if ((k['stack'] as List?)?.isNotEmpty == true) continue;

              final fields = k.keys.toList()..sort();
              final actType = (k['action'] as Map?)?['type'] as String? ?? '';
              final asciiActType =
                  (k['asciiAction'] as Map?)?['type'] as String? ?? '';
              final layerKind = isSymbolLayer
                  ? 'symbols'
                  : (spec.layer == 'letters' || spec.layer == 'numbers'
                        ? spec.layer
                        : 'custom');
              final shapeKey =
                  '$layerKind|${spec.english ? 'en' : 'zh'}|${fields.join(',')}|$actType|$asciiActType';
              if (!seenShapes.add(shapeKey)) continue;

              // Helper to open a fresh draft at this exact key/layer/language.
              KeyboardDraft openDraft() {
                final d = KeyboardDraft(kbId, layoutJson);
                if (spec.layer != 'letters') d.openLayer(spec.layer);
                if (spec.english) d.setEnglish(true);
                // Re-open custom layer if setEnglish swapped symbols <-> symbols_en
                if (d.layer != spec.layer) d.openLayer(spec.layer);
                d.select(r, c);
                return d;
              }

              final baseDraft = openDraft();
              final baseKey = Map<String, dynamic>.from(baseDraft.key!);
              final baseTap = resolveTapCommand(
                baseKey,
                english: spec.english,
                layer: spec.layer,
              );
              final baseTapType = baseTap['type'] as String?;
              final isBackspace = baseTapType == 'backspace';
              final isSpace = baseTapType == 'space';
              final hasBlockingAction =
                  baseDraft.english && !baseDraft.ownEnglishLayer
                      ? KeyboardDraft.commandOf(baseKey['asciiAction']) != null
                      : baseDraft.command('action') != null;

              Map<String, dynamic> snapshot(Map<String, dynamic> key) {
                final alts = resolveExplicitAlternates(
                  key,
                  english: spec.english,
                  layer: spec.layer,
                );
                return {
                  'tap': _normalizeCommand(
                    resolveTapCommand(
                      key,
                      english: spec.english,
                      layer: spec.layer,
                    ),
                  ),
                  'longPress': _maybeNormalize(
                    effectiveKeyCommand(
                      key,
                      KeyGesture.longPress,
                      english: spec.english,
                      layer: spec.layer,
                      flickKeysEnabled: false,
                    ),
                  ),
                  'swipeUp': _maybeNormalize(
                    effectiveKeyCommand(
                      key,
                      KeyGesture.swipeUp,
                      english: spec.english,
                      layer: spec.layer,
                      flickKeysEnabled: false,
                    ),
                  ),
                  'swipeDown': _maybeNormalize(
                    effectiveKeyCommand(
                      key,
                      KeyGesture.swipeDown,
                      english: spec.english,
                      layer: spec.layer,
                      flickKeysEnabled: false,
                    ),
                  ),
                  'swipeLeft': _maybeNormalize(
                    effectiveKeyCommand(
                      key,
                      KeyGesture.swipeLeft,
                      english: spec.english,
                      layer: spec.layer,
                      flickKeysEnabled: false,
                    ),
                  ),
                  'swipeRight': _maybeNormalize(
                    effectiveKeyCommand(
                      key,
                      KeyGesture.swipeRight,
                      english: spec.english,
                      layer: spec.layer,
                      flickKeysEnabled: false,
                    ),
                  ),
                  'drawnLabel': _expectedDrawnLabel(
                    key,
                    english: spec.english,
                    layer: spec.layer,
                  ),
                  'alternatesCount': alts.length,
                  'firstAlternate': alts.isEmpty
                      ? null
                      : _normalizeCommand(alts.first),
                };
              }

              final baseSnap = snapshot(baseKey);

              void recordEdit(
                String editKind,
                void Function(KeyboardDraft d) mutate,
                void Function(Map<String, dynamic> after, Map<String, dynamic> snap)
                    verify,
              ) {
                final d = openDraft();
                mutate(d);
                final after = Map<String, dynamic>.from(d.key!);
                final snap = snapshot(after);
                verify(after, snap);
                cases.add({
                  'name': '$shapeKey::$editKind',
                  'source': '$kbId:${spec.layer}[$r][$c]',
                  'language': spec.english ? 'en' : 'zh',
                  'layer': spec.layer,
                  'editKind': editKind,
                  'key': after,
                  'expected': snap,
                });
              }

              // 1. 键面文字 (label)
              final newLabel = nextToken('LBL');
              recordEdit('label', (d) => d.setValue('label', newLabel), (
                after,
                snap,
              ) {
                expect(
                  snap['drawnLabel'],
                  newLabel,
                  reason: '$shapeKey label must draw new label',
                );
                expect(
                  after.containsKey('accessibilityLabel'),
                  isFalse,
                  reason: '$shapeKey editing label clears accessibilityLabel',
                );
                // Other gestures unchanged
                expect(snap['swipeUp'], baseSnap['swipeUp']);
                expect(snap['swipeDown'], baseSnap['swipeDown']);
                expect(snap['swipeLeft'], baseSnap['swipeLeft']);
                expect(snap['swipeRight'], baseSnap['swipeRight']);
              });

              // 2. 输入值 (value) — only where offered (!hasBlockingAction)
              if (!hasBlockingAction) {
                final newValue = nextToken('VAL');
                recordEdit('value', (d) => d.setValue('value', newValue), (
                  after,
                  snap,
                ) {
                  final rawActType =
                      (after['action'] as Map?)?['type'] as String?;
                  final isTextBase = rawActType == null ||
                      const {'input', 'directInput', 'rimeInput'}
                          .contains(rawActType);
                  final expectedType =
                      isSymbolLayer && (spec.english || isTextBase)
                          ? 'directInput'
                          : 'input';
                  // If rimeValue existed and differed from old value, it stays (visible field).
                  final remainingRime = after['rimeValue'] as String?;
                  if (!spec.english &&
                      !isSymbolLayer &&
                      remainingRime != null &&
                      remainingRime.isNotEmpty) {
                    expect(snap['tap']['type'], 'rimeInput');
                    expect(snap['tap']['value'], remainingRime);
                    expect(snap['tap']['fallbackValue'], newValue);
                  } else {
                    expect(snap['tap']['type'], expectedType);
                    expect(snap['tap']['value'], newValue);
                  }
                  expect(snap['swipeLeft'], baseSnap['swipeLeft']);
                  expect(snap['swipeRight'], baseSnap['swipeRight']);
                });
              }

              // 3. 主动作 (action)
              final newActionVal = nextToken('ACT');
              final newAction = {'type': 'directInput', 'value': newActionVal};
              // On symbol layers, text actions become directInput(valueForMode), so test a non-text action there.
              final chosenAction = isSymbolLayer
                  ? {'type': 'edit', 'value': 'paste'}
                  : newAction;
              recordEdit('action', (d) => d.setValue('action', chosenAction), (
                after,
                snap,
              ) {
                expect(
                  snap['tap'],
                  chosenAction,
                  reason: '$shapeKey edited action must win tap',
                );
                expect(snap['swipeLeft'], baseSnap['swipeLeft']);
                expect(snap['swipeRight'], baseSnap['swipeRight']);
              });

              // 4. 长按动作 (longPress)
              final newLpVal = nextToken('LP');
              final newLp = {'type': 'directInput', 'value': newLpVal};
              recordEdit('longPress', (d) => d.setValue('longPress', newLp), (
                after,
                snap,
              ) {
                expect(
                  snap['longPress'],
                  newLp,
                  reason: '$shapeKey edited longPress must run on long press',
                );
                expect(snap['tap'], baseSnap['tap']);
                expect(snap['swipeLeft'], baseSnap['swipeLeft']);
                expect(snap['swipeRight'], baseSnap['swipeRight']);
              });

              // 5. 四向滑动 (swipes where offered)
              final newUpVal = nextToken('UP');
              final newUp = {'type': 'directInput', 'value': newUpVal};
              recordEdit('swipeUp', (d) => d.setSwipe('swipeUp', newUp), (
                after,
                snap,
              ) {
                expect(snap['swipeUp'], newUp);
                expect(snap['tap'], baseSnap['tap']);
                expect(snap['swipeDown'], baseSnap['swipeDown']);
              });

              final newDownVal = nextToken('DN');
              final newDown = {'type': 'directInput', 'value': newDownVal};
              recordEdit('swipeDown', (d) => d.setSwipe('swipeDown', newDown), (
                after,
                snap,
              ) {
                expect(snap['swipeDown'], newDown);
                expect(snap['tap'], baseSnap['tap']);
                expect(snap['swipeUp'], baseSnap['swipeUp']);
              });

              if (!isSpace && !isBackspace) {
                final newLeftVal = nextToken('LT');
                final newLeft = {'type': 'directInput', 'value': newLeftVal};
                recordEdit(
                  'swipeLeft',
                  (d) => d.setSwipe('swipeLeft', newLeft),
                  (after, snap) {
                    expect(snap['swipeLeft'], newLeft);
                    expect(snap['tap'], baseSnap['tap']);
                    expect(snap['swipeRight'], baseSnap['swipeRight']);
                  },
                );

                final newRightVal = nextToken('RT');
                final newRight = {'type': 'directInput', 'value': newRightVal};
                recordEdit(
                  'swipeRight',
                  (d) => d.setSwipe('swipeRight', newRight),
                  (after, snap) {
                    expect(snap['swipeRight'], newRight);
                    expect(snap['tap'], baseSnap['tap']);
                    expect(snap['swipeLeft'], baseSnap['swipeLeft']);
                  },
                );
              }

              // 6. 长按候选 (alternates)
              final newAltVal = nextToken('ALT');
              final newAlt = {
                'label': newAltVal,
                'action': {'type': 'directInput', 'value': newAltVal},
              };
              recordEdit(
                'alternates',
                (d) => d.setValue('alternates', [newAlt]),
                (after, snap) {
                  final alts = resolveExplicitAlternates(
                    after,
                    english: spec.english,
                    layer: spec.layer,
                  );
                  expect(
                    alts.any(
                      (cmd) =>
                          cmd['type'] == 'directInput' &&
                          cmd['value'] == newAltVal,
                    ),
                    isTrue,
                    reason: '$shapeKey edited alternate must appear in popup',
                  );
                  expect(snap['tap'], baseSnap['tap']);
                },
              );

              // 7. 上提示 (hint)
              // Single unique CJK/symbol char for hint when testing fallback on keyless-longPress shapes.
              const uniqueHint = '※';
              recordEdit('hint', (d) => d.setKey('hint', uniqueHint), (
                after,
                snap,
              ) {
                expect(after['hint'], uniqueHint);
                expect(snap['tap'], baseSnap['tap']);
                final hasExplicitLpOrAlts =
                    (spec.english && after['asciiLongPress'] != null) ||
                    after['longPress'] != null ||
                    (after['alternates'] as List?)?.isNotEmpty == true ||
                    (spec.english &&
                        (after['asciiAlternates'] as List?)?.isNotEmpty == true);
                if (!isBackspace && !hasExplicitLpOrAlts) {
                  expect(snap['longPress'], {
                    'type': 'input',
                    'value': uniqueHint,
                  });
                }
              });

              // 8. Rime 编码值 (rimeValue) — only offered when !english && !isSymbolLayer && !hasBlockingAction
              if (!spec.english && !isSymbolLayer && !hasBlockingAction) {
                final newRime = nextToken('RM');
                recordEdit('rimeValue', (d) => d.setKey('rimeValue', newRime), (
                  after,
                  snap,
                ) {
                  expect(snap['tap']['type'], 'rimeInput');
                  expect(snap['tap']['value'], newRime);
                });
              }
            }
          }
        }
      }

      expect(seenShapes.length, greaterThan(40));
      expect(cases.length, greaterThan(200));

      final outFile = File(
        '../crates/keytao-theme/fixtures/edited_key_shapes.json',
      );
      final buf = StringBuffer()
        ..writeln('{')
        ..writeln('  "shapeCount": ${seenShapes.length},')
        ..writeln('  "caseCount": ${cases.length},')
        ..writeln('  "cases": [');
      for (var i = 0; i < cases.length; i++) {
        final comma = i + 1 < cases.length ? ',' : '';
        buf.writeln('    ${jsonEncode(cases[i])}$comma');
      }
      buf
        ..writeln('  ]')
        ..write('}');
      final encoded = buf.toString();
      if (Platform.environment['UPDATE_EDITED_SHAPES'] == '1' ||
          !outFile.existsSync()) {
        outFile.writeAsStringSync('$encoded\n');
      } else {
        expect(
          outFile.readAsStringSync().trim(),
          encoded.trim(),
          reason:
              'edited_key_shapes.json drifted; re-run with UPDATE_EDITED_SHAPES=1',
        );
      }
    },
  );

  group('R6 editor cleanup and Item B real command descriptions', () {
    test('editing value in Chinese removes matching rimeValue and keeps differing rimeValue', () {
      final draft = KeyboardDraft(
        'my.test',
        jsonEncode({
          'rows': [
            [
              {'label': 'あ', 'value': 'a', 'rimeValue': 'a', 'accessibilityLabel': 'あ行'},
              {'label': 'b', 'value': 'b', 'rimeValue': 'q'},
            ],
          ],
          'asciiRows': [
            [
              {'label': 'a', 'value': 'a'},
            ],
          ],
        }),
      );
      draft.select(0, 0);
      draft.setValue('value', 'x');
      expect(draft.key!['value'], 'x');
      expect(draft.key!.containsKey('rimeValue'), isFalse);

      draft.setValue('label', '新');
      expect(draft.key!['label'], '新');
      expect(draft.key!.containsKey('accessibilityLabel'), isFalse);

      draft.select(0, 1);
      draft.setValue('value', 'y');
      expect(draft.key!['value'], 'y');
      expect(draft.key!['rimeValue'], 'q');
    });

    test('in English a key without asciiAction but with asciiValue reports null action (跟随默认)', () {
      final draft = KeyboardDraft(
        'my.test',
        jsonEncode({
          'rows': [
            [
              {
                'label': '，',
                'value': '，',
                'asciiLabel': ',',
                'asciiValue': ',',
                'action': {'type': 'edit', 'value': 'paste'},
              },
            ],
          ],
          'numberRows': [
            [
              {
                'label': '，',
                'value': '，',
                'asciiLabel': ',',
                'asciiValue': ',',
                'action': {'type': 'edit', 'value': 'paste'},
              },
            ],
          ],
        }),
      );
      draft.openLayer('numbers');
      draft.setEnglish(true);
      expect(draft.command('action'), isNull);

      final rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
      );
      expect(rows.first.summary, '输入 ,');
    });

    test('actionRows reports real effective commands including backspace 连续删除 and swipe fallbacks', () {
      final draft = KeyboardDraft(
        'my.test',
        jsonEncode({
          'rows': [
            [
              {
                'label': 's',
                'value': ';',
                'asciiLabel': '.',
                'asciiValue': '.',
                'longPress': {'type': 'input', 'value': '>'},
              },
              {
                'label': '⌫',
                'action': {'type': 'backspace'},
                'swipeUp': {'type': 'edit', 'value': 'clearAll'},
              },
              {
                'label': 'k',
                'value': 'k',
                'hint': '8',
              },
              {
                'label': 'z',
                'value': 'z',
              },
            ],
          ],
        }),
      );

      // Key 0: tap 输入 ;, longPress 输入 >, swipeUp falls back to 输入 >, swipeDown with flick on -> 输入 >
      draft.select(0, 0);
      var rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
        flickKeysEnabled: true,
      );
      expect(rows[0].summary, '输入 ;');
      expect(rows[1].summary, '输入 >');
      expect(rows[2].summary, '输入 >');
      expect(rows[3].summary, '输入 >');
      expect(rows[4].summary, '无');
      expect(rows[5].summary, '无');

      // With flick off, swipeDown is 无.
      rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
        flickKeysEnabled: false,
      );
      expect(rows[3].summary, '无');

      // Key 1: backspace without longPress shows 连续删除; swipeUp shows 清空内容; no left/right rows.
      draft.select(0, 1);
      rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
      );
      expect(rows.length, 4);
      expect(rows[0].summary, '退格删除');
      expect(rows[1].summary, '连续删除');
      expect(rows[2].summary, '清空内容');
      expect(rows[3].summary, '无');

      // Key 2: 1-char hint becomes longPress and swipeUp summary.
      draft.select(0, 2);
      rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
        flickKeysEnabled: false,
      );
      expect(rows[1].summary, '输入 8');
      expect(rows[2].summary, '输入 8');
      expect(rows[3].summary, '无');

      // Key 3: plain key with no longPress/hint/swipes shows 无 everywhere except tap.
      draft.select(0, 3);
      rows = actionRows(
        draft: draft,
        edit: (fn) => fn(),
        open: null,
        onOpen: (_) {},
      );
      expect(rows[0].summary, '输入 z');
      expect(rows[1].summary, '无');
      expect(rows[2].summary, '无');
      expect(rows[3].summary, '无');
    });
  });

  group('R4 mobile keyboard preview matches phone display rules', () {
    testWidgets(
      'space replaces only default labels and keeps narrow 空白 and custom labels; shift/backspace show custom labels',
      (tester) async {
        final themes = jsonDecode(
          File('test/fixtures/candidate_panel_themes.json').readAsStringSync(),
        ) as Map<String, dynamic>;
        final theme = Map<String, dynamic>.from(
          themes.values.first as Map,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MobileKeyboardPreview(
                theme: theme,
                schemeName: '键道6',
                fullHeight: true,
                layoutOverride: {
                  'id': 'my.preview_test',
                  'name': 'Preview Test',
                  'rows': [
                    [
                      {'label': '空格', 'weight': 2.0, 'action': {'type': 'space'}},
                      {'label': '空白', 'weight': 0.72, 'action': {'type': 'space'}},
                      {'label': '我的空格', 'weight': 3.0, 'action': {'type': 'space'}},
                    ],
                    [
                      {'label': '大写', 'action': {'type': 'shift'}},
                      {'label': '删', 'action': {'type': 'backspace'}},
                      {'label': '', 'action': {'type': 'backspace'}},
                      {'label': '回退', 'icon': 'filled', 'action': {'type': 'backspace'}},
                    ],
                  ],
                },
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('键道6'), findsOneWidget);
        expect(find.text('空白'), findsOneWidget);
        expect(find.text('我的空格'), findsOneWidget);
        expect(find.text('大写'), findsOneWidget);
        expect(find.text('删'), findsOneWidget);
        // Empty-label backspace uses outline icon; icon=filled backspace uses filled icon.
        expect(find.byIcon(AppIcons.backspace), findsOneWidget);
        expect(find.byIcon(AppIcons.backspaceFilled), findsOneWidget);
        expect(find.text('回退'), findsNothing);
      },
    );
  });

  group('Repair M2/M4/M5/M7/M8 failing-first regression checks', () {
    test('M4: space-only hint counts as none and VS16 emoji counts as one character', () {
      expect(
        resolveExplicitAlternates({'label': 'a', 'value': 'a', 'hint': '   '}, english: false),
        isEmpty,
      );
      final vs16 = resolveExplicitAlternates({'label': 'a', 'value': 'a', 'hint': '❤️'}, english: false);
      expect(vs16.length, 1);
      expect(vs16.first['value'], '❤️');
    });

    test('M5: English symbol layer prefers asciiValue over Chinese action', () {
      final key = {
        'label': '，',
        'value': '，',
        'asciiValue': ',',
        'action': {'type': 'directInput', 'value': '！'},
      };
      expect(
        resolveTapCommand(key, english: true, layer: 'symbols'),
        {'type': 'directInput', 'value': ','},
      );
      expect(
        resolveStackItemCommand(key, english: true, layer: 'symbols'),
        {'type': 'directInput', 'value': ','},
      );
    });

    test('M7.4: empty asciiValue on shared layer falls back to Chinese value in draft', () {
      final draft = KeyboardDraft(
        'my.test',
        jsonEncode({
          'id': 'my.test',
          'name': 'Test',
          'rows': [
            [
              {'label': '，', 'value': '，', 'asciiValue': ''},
            ],
          ],
        }),
      );
      draft.setEnglish(true);
      expect(draft.value('value'), '，');
    });

    test('M2/M7.2: editing 键面文字 on function keys auto-manages icon: label', () {
      final draft = KeyboardDraft(
        'my.fn',
        jsonEncode({
          'id': 'my.fn',
          'name': 'Fn',
          'rows': [
            [
              {'label': '⇧', 'action': {'type': 'shift'}},
              {'label': '发送', 'action': {'type': 'enter'}},
              {'label': '中/英', 'action': {'type': 'mode', 'value': 'toggle'}},
            ],
          ],
        }),
      );
      draft.select(0, 0);
      draft.setValue('label', '大写');
      expect(draft.key!['icon'], 'label');
      draft.setValue('label', '⇧');
      expect(draft.key!['icon'], isNull);

      draft.select(0, 1);
      draft.setValue('label', '冲');
      expect(draft.key!['icon'], 'label');
      draft.setValue('label', '发送');
      expect(draft.key!['icon'], isNull);

      draft.select(0, 2);
      draft.setValue('label', '切');
      expect(draft.key!['icon'], 'label');
      draft.setValue('label', '');
      expect(draft.key!['icon'], isNull);
    });

    testWidgets('M7.1, M7.2, M7.3: non-explicit action shows fields; icon select has 默认; stack edits English & clears rimeValue', (tester) async {
      final draft = KeyboardDraft(
        'my.m7',
        jsonEncode({
          'id': 'my.m7',
          'name': 'M7',
          'rows': [
            [
              {
                'label': '，',
                'value': '，',
                'rimeValue': 'a',
                'action': {'type': 'input', 'value': '，'},
              },
              {
                'label': '发送',
                'action': {'type': 'enter'},
              },
              {
                'label': '符号',
                'value': '，',
                'stack': [
                  {
                    'label': '，',
                    'value': '，',
                    'rimeValue': '，',
                    'asciiLabel': ',',
                    'asciiValue': ',',
                  },
                ],
              },
            ],
          ],
        }),
      );

      Widget buildPanel(KeyTab tab) => KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (context, setState) => KeyPanel(
                draft: draft,
                edit: (fn) => setState(fn),
                tab: tab,
                onTab: (_) {},
                open: null,
                onOpen: (_) {},
                withActions: true,
              ),
            ),
          ),
        ),
      );

      // M7.1: non-explicit input action must NOT hide 输入值 or Rime 编码值.
      draft.select(0, 0);
      await tester.pumpWidget(buildPanel(KeyTab.show));
      expect(find.byKey(const ValueKey('key-value-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('key-rime-input')), findsOneWidget);

      // M7.2: Enter key offers 功能键图标 with 默认.
      draft.select(0, 1);
      await tester.pumpWidget(buildPanel(KeyTab.show));
      expect(find.byKey(const ValueKey('key-icon-select')), findsOneWidget);

      // M7.3 + Small 6: Stack item edits asciiLabel/asciiValue in English,
      // clears matching rimeValue in Chinese, and centerLeft/centerRight slots exist.
      draft.select(0, 2);
      draft.setEnglish(true);
      await tester.pumpWidget(buildPanel(KeyTab.more));
      expect(find.byKey(const ValueKey('slot-centerLeft')), findsOneWidget);
      expect(find.byKey(const ValueKey('slot-centerRight')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('stack-value-0')), ';');
      await tester.pump();
      expect((draft.key!['stack'] as List).first['asciiValue'], ';');
      expect((draft.key!['stack'] as List).first['value'], '，');

      draft.setEnglish(false);
      await tester.pumpWidget(buildPanel(KeyTab.more));
      await tester.enterText(find.byKey(const ValueKey('stack-value-0')), '！');
      await tester.pump();
      expect((draft.key!['stack'] as List).first['value'], '！');
      expect((draft.key!['stack'] as List).first['rimeValue'], isNull);
    });

    testWidgets('M8 preview: asciiLongPress on Space hides voice icon only in English mode', (tester) async {
      final themes = jsonDecode(
        File('test/fixtures/candidate_panel_themes.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final theme = Map<String, dynamic>.from(themes.values.first as Map);
      final layout = {
        'id': 'my.m8_voice',
        'name': 'M8 Voice',
        'rows': [
          [
            {
              'label': '空格',
              'weight': 4.0,
              'action': {'type': 'space'},
              'asciiLongPress': {'type': 'input', 'value': '@'},
            },
          ],
        ],
      };

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MobileKeyboardPreview(
              theme: theme,
              schemeName: '键道6',
              fullHeight: true,
              asciiMode: false,
              spaceVoiceAvailable: true,
              layoutOverride: layout,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byIcon(AppIcons.microphone), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MobileKeyboardPreview(
              theme: theme,
              schemeName: '键道6',
              fullHeight: true,
              asciiMode: true,
              spaceVoiceAvailable: true,
              layoutOverride: layout,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byIcon(AppIcons.microphone), findsNothing);
    });
  });
}
