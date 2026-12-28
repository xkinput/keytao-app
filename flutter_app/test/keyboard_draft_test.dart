import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_draft.dart';

KeyboardDraft _draft(Map<String, dynamic> layout, {bool english = false}) =>
    KeyboardDraft('id', jsonEncode(layout), english: english);

Map<String, dynamic> _key(String label, [Map<String, dynamic>? more]) => {
  'label': label,
  'value': label,
  ...?more,
};

void main() {
  test('English edits its own letters, and variants on the other layers', () {
    final draft = _draft({
      'rows': [
        [_key('q')],
      ],
      'asciiRows': [
        [
          _key('a', {'asciiLabel': 'A'}),
        ],
      ],
      'numberRows': [
        [_key('1')],
      ],
    });
    draft.setValue('label', 'Q');
    expect(draft.layout['rows'][0][0]['label'], 'Q');

    draft.setEnglish(true);
    expect(draft.value('label'), 'A');
    expect(draft.shared, isFalse);
    // An old variant goes, and an empty value does not bring it back.
    draft.setValue('label', '');
    expect(draft.layout['asciiRows'][0][0], {'label': '', 'value': 'a'});
    expect(draft.value('label'), '');

    draft.openLayer('numbers');
    expect(draft.shared, isTrue);
    expect(draft.value('label'), '1');
    draft.setValue('label', 'one');
    expect(draft.layout['numberRows'][0][0], {
      'label': '1',
      'value': '1',
      'asciiLabel': 'one',
    });
    draft.setValue('alternates', <Object>[]);
    expect(draft.key!.containsKey('asciiAlternates'), isFalse);
  });

  test('a swipe fills its hint, but never one that was typed', () {
    final draft = _draft({
      'rows': [
        [
          _key('q'),
          _key('w', {'hint': '2'}),
        ],
      ],
    });
    Map<String, dynamic> input(String value) => {
      'type': 'input',
      'value': value,
    };
    draft.setSwipe('swipeUp', input('1'));
    expect(draft.key!['hint'], '1');
    draft.setSwipe('swipeUp', input('!'));
    expect(draft.key!['hint'], '!');
    draft.setSwipe('swipeUp', {'type': 'shift'});
    expect(draft.key!.containsKey('hint'), isFalse);

    draft.setSwipe('swipeUp', input('1'));
    draft.setKey('hint', 'mine');
    draft.setSwipe('swipeUp', null);
    expect(draft.key!['hint'], 'mine');

    draft.select(0, 1);
    draft.setSwipe('swipeUp', input('3'));
    expect(draft.key!['hint'], '2');
    draft.setSwipe('swipeDown', input('4'));
    expect(draft.key!['bottomHint'], '4');
  });

  test('setting edit actions on long press or swipe fills and replaces edit hint signs while keeping own hints', () {
    final draft = _draft({
      'rows': [
        [
          _key('a'),
          _key('q', {'hint': '@'}),
          _key('x', {'hint': '\u2702\uFE0F'}),
        ],
      ],
    });
    Map<String, dynamic> editCmd(String verb) => {'type': 'edit', 'value': verb};

    // Empty hint gets filled on longPress edit action.
    draft.setValue('longPress', editCmd('selectAll'));
    expect(draft.key!['hint'], '\u2611');

    // Changing to another of the four edit actions replaces the edit sign.
    draft.setValue('longPress', editCmd('copy'));
    expect(draft.key!['hint'], '\u2750');

    // User can clear the filled hint.
    draft.setKey('hint', '');
    expect(draft.key!.containsKey('hint'), isFalse);

    // Swipe down fills bottomHint when empty and replaces an edit sign.
    draft.setSwipe('swipeDown', editCmd('paste'));
    expect(draft.key!['bottomHint'], '\u25A3');
    draft.setSwipe('swipeDown', editCmd('cut'));
    expect(draft.key!['bottomHint'], '\u2702');

    // Own hint stays untouched on both longPress and swipeUp.
    draft.select(0, 1);
    draft.setValue('longPress', editCmd('cut'));
    expect(draft.key!['hint'], '@');
    draft.setSwipe('swipeUp', editCmd('copy'));
    expect(draft.key!['hint'], '@');

    // Existing edit sign with variation selector is recognized and updated.
    draft.select(0, 2);
    draft.setValue('longPress', editCmd('paste'));
    expect(draft.key!['hint'], '\u25A3');
  });

  test('_autoHints only owns signs it wrote and never wipes file or user-typed edit signs', () {
    final draft = _draft({
      'rows': [
        [
          // Key with pre-existing file edit sign (like qwerty26 'a').
          _key('a', {
            'hint': '\u2611',
            'longPress': {'type': 'edit', 'value': 'selectAll'},
          }),
          // Empty key for manual edit & undo checks.
          _key('b'),
          // Second empty key to verify switching keys does not leak ownership.
          _key('c'),
        ],
      ],
    });
    Map<String, dynamic> editCmd(String verb) => {'type': 'edit', 'value': verb};

    // Case 1: Pre-existing file edit sign owned by longPress: selectAll stays intact when swipeUp changes.
    draft.setSwipe('swipeUp', editCmd('selectAll'));
    expect(draft.key!['hint'], '\u2611');
    draft.setSwipe('swipeUp', null);
    expect(draft.key!['hint'], '\u2611');
    draft.setSwipe('swipeUp', editCmd('copy'));
    expect(draft.key!['hint'], '\u2611');
    draft.setSwipe('swipeUp', null);
    expect(draft.key!['hint'], '\u2611');
    // Changing longPress itself away from selectAll allows updating the file edit sign.
    draft.setValue('longPress', editCmd('copy'));
    expect(draft.key!['hint'], '\u2750');

    // Case 2: Manual setKey('hint', ...) transfers ownership to the user and blocks automatic overwrites.
    draft.select(0, 1);
    draft.setSwipe('swipeUp', editCmd('copy'));
    expect(draft.key!['hint'], '\u2750');
    draft.setKey('hint', 'X');
    draft.setKey('hint', '\u2750');
    draft.setSwipe('swipeUp', null);
    expect(draft.key!['hint'], '\u2750');
    draft.setSwipe('swipeUp', editCmd('cut'));
    expect(draft.key!['hint'], '\u2750');
    draft.setValue('longPress', editCmd('paste'));
    expect(draft.key!['hint'], '\u2750');
    // Switching keys and returning still protects the user-typed hint.
    draft.select(0, 0);
    draft.select(0, 1);
    draft.setSwipe('swipeUp', editCmd('selectAll'));
    expect(draft.key!['hint'], '\u2750');
    // User-typed bottomHint is also protected.
    draft.setKey('bottomHint', '\u25A3');
    draft.setSwipe('swipeDown', editCmd('cut'));
    expect(draft.key!['bottomHint'], '\u25A3');

    // Case 3: Pure auto-filled sign IS undone cleanly when cleared on the same key,
    // and setting longPress does not overwrite a sign still owned by swipeUp.
    draft.select(0, 2);
    draft.setSwipe('swipeUp', editCmd('cut'));
    expect(draft.key!['hint'], '\u2702');
    draft.setValue('longPress', editCmd('copy'));
    expect(draft.key!['hint'], '\u2702');
    draft.setValue('longPress', null);
    expect(draft.key!['hint'], '\u2702');
    draft.setSwipe('swipeUp', null);
    expect(draft.key!.containsKey('hint'), isFalse);

    // Same clean undo for longPress auto-filled sign, while switching away commits ownership.
    draft.setValue('longPress', editCmd('paste'));
    expect(draft.key!['hint'], '\u25A3');
    draft.setValue('longPress', null);
    expect(draft.key!.containsKey('hint'), isFalse);

    draft.setSwipe('swipeUp', editCmd('copy'));
    expect(draft.key!['hint'], '\u2750');
    // Switch to another key and back: previous key's hint is now committed and preserved on clear.
    draft.select(0, 0);
    draft.select(0, 2);
    draft.setSwipe('swipeUp', null);
    expect(draft.key!['hint'], '\u2750');
  });

  test('a layer that goes takes only its own selection with it', () {
    final draft = _draft({
      'rows': [
        [_key('q')],
        [_key('w')],
      ],
    });
    draft
      ..addLayer('pad')
      ..addLayer('more');
    expect(draft.layers, ['letters', 'numbers', 'symbols', 'more', 'pad']);
    draft.deleteLayer('pad');
    expect(draft.layer, 'more');
    draft.deleteLayer('more');
    expect(draft.layer, 'letters');
    draft
      ..openLayer('letters')
      ..deleteLayer('letters');
    expect(draft.rows, hasLength(2));
  });

  test('a colour group that goes leaves its keys', () {
    final draft = _draft({
      'keyGroups': {'group2': <String, dynamic>{}},
      'rows': [
        [
          _key('q', {'group': 'group2'}),
        ],
      ],
      'asciiRows': [
        [
          _key('q', {'group': 'other'}),
        ],
      ],
      'layers': {
        'pad': [
          [
            _key('1', {'group': 'group2'}),
          ],
        ],
      },
    });
    // group2 is taken.
    draft.addGroup();
    expect(draft.groups, ['group2', 'group3']);
    draft.deleteGroup('group2');
    expect(draft.groups, ['group3']);
    expect(draft.layout['rows'][0][0], _key('q'));
    expect(draft.layout['layers']['pad'][0][0], _key('1'));
    expect(draft.layout['asciiRows'][0][0]['group'], 'other');
  });

  test('mnemonics are known from the keys', () {
    final draft = _draft({
      'rows': [
        [_key('q')],
      ],
    });
    draft.setPart('mnemonic', 'top', 'zh');
    expect(draft.hasMnemonics, isTrue);
    expect(draft.dirty, isTrue);
    draft.setPart('mnemonic', 'top', '');
    expect(draft.hasMnemonics, isFalse);
    expect(draft.key!.containsKey('mnemonic'), isFalse);
  });

  test('unknown JSON fields survive editing', () {
    final draft = _draft({
      'id': 'custom.future',
      'name': 'Future',
      'futureVersion': 42,
      'futureMeta': {'author': 'user', 'flags': ['a', 'b']},
      'keyGroups': {
        'g1': {
          'light': {'background': '#FFFFFF', 'customTone': 'warm'},
          'extraGroupProp': true,
        },
      },
      'rows': [
        [
          _key('q', {
            'customKeyTag': 'keep-me',
            'slots': {'topLeft': '1', 'customSlot': 'x'},
            'mnemonic': {'top': 'zh', 'customMnemonic': 'y'},
          }),
        ],
      ],
    });
    draft
      ..setBoard('height', 260)
      ..setValue('label', 'Q')
      ..setPart('slots', 'topCenter', '2')
      ..setGroupColor('g1', 'light', 'foreground', '#112233');
    final encoded =
        jsonDecode(jsonEncode(draft.layout)) as Map<String, dynamic>;
    expect(encoded['futureVersion'], 42);
    expect(encoded['futureMeta'], {'author': 'user', 'flags': ['a', 'b']});
    expect(encoded['keyGroups']['g1']['extraGroupProp'], isTrue);
    expect(encoded['keyGroups']['g1']['light']['customTone'], 'warm');
    expect(encoded['rows'][0][0]['label'], 'Q');
    expect(encoded['rows'][0][0]['customKeyTag'], 'keep-me');
    expect(encoded['rows'][0][0]['slots']['customSlot'], 'x');
    expect(encoded['rows'][0][0]['mnemonic']['customMnemonic'], 'y');
  });
}
