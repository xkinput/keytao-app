import 'dart:convert';
import 'dart:math' as math;

import 'key_commands.dart';

import '../../mobile_keyboard_preview.dart'
    show editActionHintSigns, editIconGlyphFor;

typedef KeyRow = List<Map<String, dynamic>>;

/// Key fields that English edits through their ascii variant.
const _asciiFields = {
  'label': 'asciiLabel',
  'value': 'asciiValue',
  'action': 'asciiAction',
  'longPress': 'asciiLongPress',
  'alternates': 'asciiAlternates',
};

const builtInLayers = {'letters': '主键盘', 'numbers': '数字层', 'symbols': '符号层'};

String layerLabel(String layer) => builtInLayers[layer] ?? layer;

/// A keyboard layout while it is edited: the document, the selected key and
/// every change to them.
class KeyboardDraft {
  KeyboardDraft(this.id, String layoutJson, {this._english = false})
    : _opened = id,
      layout = jsonDecode(layoutJson) as Map<String, dynamic> {
    _selectFirst();
  }

  String id;
  final String _opened;
  Map<String, dynamic> layout;
  bool dirty = false;

  String _layer = 'letters';
  String get layer => _layer;

  (int, int)? _selected;
  (int, int)? get selected => _selected;

  /// English edits its own letters, and its variants on the other layers.
  bool _english;
  bool get english => _english;

  // Hints the editor filled from a swipe, by field, for the key it filled.
  final Map<String, String> _autoHints = {};
  Object? _autoHintOwner;
  // Hint fields explicitly typed by the user in this session.
  final Set<Object> _userHints = {};

  Object _userHintSlot(String field) =>
      (id, _layer, _ownEnglishLayer ? english : false, _selected, field);

  // ---------------------------------------------------------------- reading

  String get name => (layout['name'] as String?) ?? '';
  bool get hasMnemonics => layout['hasMnemonics'] == true;

  /// The layout as the preview draws it.
  Map<String, dynamic> get preview =>
      english && (layout['asciiRows'] as List?)?.isNotEmpty == true
      ? {
          ...layout,
          'rows': layout['asciiRows'],
          if (layout['numberRow'] == 'embedded') 'numberRow': 'auto',
        }
      : layout;

  bool get _hasAsciiRows => (layout['asciiRows'] as List?)?.isNotEmpty == true;

  String get _lettersField => english && _hasAsciiRows ? 'asciiRows' : 'rows';

  List<KeyRow> _rowsOf(String layer) => _parse(switch (layer) {
    'letters' => layout[_lettersField],
    'numbers' => layout['numberRows'],
    'symbols' => layout['symbolRows'],
    _ => (layout['layers'] as Map<String, dynamic>?)?[layer],
  });

  static List<KeyRow> _parse(Object? raw) {
    if (raw is! List) return [];
    return [
      for (final row in raw)
        if (row is List)
          [
            for (final key in row)
              if (key is Map) Map<String, dynamic>.from(key),
          ],
    ];
  }

  /// The keys of the current layer.
  List<KeyRow> get rows => _rowsOf(_layer);

  List<String> get layers {
    final custom =
        ((layout['layers'] as Map?)?.keys ?? const <dynamic>[])
            .map((name) => name.toString())
            .where(
              (name) => name.isNotEmpty && !builtInLayers.containsKey(name),
            )
            .toList()
          ..sort();
    return [...builtInLayers.keys, ...custom];
  }

  List<String> get groups =>
      ((layout['keyGroups'] as Map?)?.keys ?? const <dynamic>[])
          .map((name) => name.toString())
          .toList();

  Map<String, dynamic>? get key {
    final at = _selected;
    if (at == null) return null;
    final rows = this.rows;
    if (at.$1 < 0 || at.$1 >= rows.length) return null;
    if (at.$2 < 0 || at.$2 >= rows[at.$1].length) return null;
    return rows[at.$1][at.$2];
  }

  /// Names a text field on [what]. The first save of a built-in keyboard
  /// changes the [id], but not what is being typed.
  String scopeOf(String what) => '$_opened-$what';

  /// Names the selected key for the text fields that edit it.
  String get scope => scopeOf(
    '$_layer-${english ? 'en' : 'zh'}-${_selected?.$1}-${_selected?.$2}',
  );

  /// The English letters are a layout of their own, apart from the Chinese
  /// ones (when `asciiRows` is present).
  bool get ownEnglishLayer => english && _layer == 'letters' && _hasAsciiRows;
  bool get _ownEnglishLayer => ownEnglishLayer;

  /// Chinese and English share what is edited.
  bool get shared => english && !_ownEnglishLayer;

  /// The ascii variant in English, or the base value when unset.
  Object? value(String field) {
    final key = this.key;
    if (key == null) return null;
    if (!english) return key[field];
    // R6: in English a key without asciiAction but with asciiValue runs
    // input(asciiValue), so 主动作 is 跟随默认 rather than the Chinese action.
    if (field == 'action' &&
        key['asciiAction'] == null &&
        (key['asciiValue'] as String?)?.isNotEmpty == true) {
      return null;
    }
    final ascii = _asciiFields[field];
    if (ascii == null) return key[field];
    if (key.containsKey(ascii)) {
      final own = key[ascii];
      if (_ownEnglishLayer) return own;
      return own == null ||
              (own is String && own.isEmpty) ||
              (own is List && own.isEmpty)
          ? key[field]
          : own;
    }
    return key[field];
  }

  Map<String, dynamic>? command(String field) => commandOf(value(field));

  static Map<String, dynamic>? commandOf(Object? raw) =>
      raw is Map ? Map<String, dynamic>.from(raw) : null;

  // -------------------------------------------------------------- selection

  /// Whether [layer] is drawn with the Section D tabbed emoji/symbol page
  /// layout (first row tabs, optional last row footer).
  static bool isTabbedSymbolLayer(String layer, List<KeyRow> rows) {
    if (layer != 'symbols' && !layer.startsWith('symbols_')) return false;
    if (rows.length < 2) return false;
    final nonEmpty = rows.first.where(
      (k) =>
          ((k['label'] as String?)?.isNotEmpty ?? false) ||
          ((k['value'] as String?)?.isNotEmpty ?? false),
    );
    if (nonEmpty.isEmpty) return false;
    bool isTabKey(Map<String, dynamic> k) {
      final action = k['action'];
      return action is Map &&
          action['type'] == 'keyboardMode' &&
          (action['value'] as String?)?.isNotEmpty == true;
    }

    bool isPlainKey(Map<String, dynamic> k) {
      final action = k['action'];
      return action == null ||
          (action is Map &&
              const {
                'keyboardMode',
                'input',
                'directInput',
                'rimeInput',
              }.contains(action['type']));
    }

    return nonEmpty.every((k) => isTabKey(k) || isPlainKey(k)) &&
        nonEmpty.any(
          (k) =>
              isTabKey(k) &&
              !const {
                'letters',
                'numbers',
                'back',
              }.contains((k['action'] as Map)['value']),
        );
  }

  /// Index of the non-editable footer row on a Section D tabbed symbol/emoji
  /// page, or null if this layer has no protected footer row.
  static int? tabbedFooterRowIndex(String layer, List<KeyRow> rows) {
    if (!isTabbedSymbolLayer(layer, rows)) return null;
    final nonEmptyLast = rows.last.where(
      (k) =>
          ((k['label'] as String?)?.isNotEmpty ?? false) ||
          ((k['value'] as String?)?.isNotEmpty ?? false),
    );
    if (nonEmptyLast.isEmpty) return null;
    final isFooter = nonEmptyLast.every((k) {
      final action = k['action'];
      return action is Map &&
          const {
            'keyboardMode',
            'space',
            'backspace',
            'enter',
            'mode',
          }.contains(action['type']);
    });
    return isFooter ? rows.length - 1 : null;
  }

  int? get _protectedFooterRow => tabbedFooterRowIndex(_layer, rows);

  void _selectFirst() {
    final rows = this.rows;
    if (rows.isEmpty) {
      _selected = null;
      return;
    }
    if (isTabbedSymbolLayer(_layer, rows)) {
      final footerRow = tabbedFooterRowIndex(_layer, rows);
      final bodyEnd = footerRow ?? rows.length;
      for (var r = 1; r < bodyEnd; r++) {
        for (var c = 0; c < rows[r].length; c++) {
          final k = rows[r][c];
          final action = k['action'];
          if (action is Map &&
              !const {
                'input',
                'directInput',
                'rimeInput',
              }.contains(action['type'])) {
            continue;
          }
          if (((k['label'] as String?)?.isNotEmpty ?? false) ||
              ((k['value'] as String?)?.isNotEmpty ?? false)) {
            _selected = (r, c);
            return;
          }
        }
      }
    }
    _selected = rows.first.isNotEmpty ? (0, 0) : null;
  }

  void select(int row, int column) {
    final footerRow = _protectedFooterRow;
    if (footerRow != null && row == footerRow) return;
    final next = (row, column);
    if (_selected != next) _autoHints.clear();
    _selected = next;
  }

  /// Moves the selection to a neighbour; at an edge it stays.
  void moveSelection(int rows, int columns) {
    final all = this.rows, at = _selected;
    if (at == null || all.isEmpty) return _selectFirst();
    final footerRow = tabbedFooterRowIndex(_layer, all);
    final maxRow = footerRow != null ? footerRow - 1 : all.length - 1;
    if (maxRow < 0) return;
    final row = (at.$1 + rows).clamp(0, maxRow);
    if (all[row].isEmpty) return;
    final next = (row, (at.$2 + columns).clamp(0, all[row].length - 1));
    if (_selected != next) _autoHints.clear();
    _selected = next;
  }

  /// Goes on with the document that was saved. What changed since [sent] went
  /// to the core stays, and still has to be saved.
  void rebase(String id, String layoutJson, {required String sent}) {
    final before = jsonDecode(sent) as Map<String, dynamic>, now = layout;
    this.id = id;
    layout = jsonDecode(layoutJson) as Map<String, dynamic>;
    dirty = false;
    for (final field in {...before.keys, ...now.keys}) {
      if (jsonEncode(before[field]) == jsonEncode(now[field])) continue;
      dirty = true;
      if (now.containsKey(field)) {
        layout[field] = now[field];
      } else {
        layout.remove(field);
      }
    }
    if (!layers.contains(_layer)) _layer = 'letters';
    if (key == null) _selectFirst();
  }

  void openLayer(String layer) {
    _layer = layer;
    _selectFirst();
  }

  void setEnglish(bool english) {
    if (_english == english) return;
    _english = english;
    if (_layer == 'symbols' || _layer == 'symbols_en') {
      _layer = english && layers.contains('symbols_en')
          ? 'symbols_en'
          : 'symbols';
    }
    if (key == null) _selectFirst();
  }

  // ---------------------------------------------------------------- changes

  void _edit(void Function() change) {
    change();
    _updateMnemonics();
    dirty = true;
  }

  /// Changes a field of the board. Null removes it.
  void setBoard(String field, Object? value) => _edit(() {
    if (value == null) {
      layout.remove(field);
    } else {
      layout[field] = value;
    }
    // A height that follows the screen would hide the one that is set.
    if (field == 'height' || field == 'verticalGap') {
      layout['adaptiveHeight'] = false;
    }
  });

  /// Changes the selected key.
  void editKey(void Function(Map<String, dynamic> key) change) {
    final at = _selected;
    if (at == null) return;
    _edit(() {
      final rows = this.rows;
      if (at.$1 < 0 ||
          at.$1 >= rows.length ||
          at.$2 < 0 ||
          at.$2 >= rows[at.$1].length) {
        return;
      }
      final key = Map<String, dynamic>.from(rows[at.$1][at.$2]);
      change(key);
      rows[at.$1][at.$2] = key;
      _write(_layer, rows);
    });
  }

  /// Sets a field that both languages share. Null and '' remove it.
  void setKey(String field, Object? value) => editKey((key) {
    if (field == 'hint' || field == 'bottomHint') {
      _autoHints.remove(field);
      final slot = _userHintSlot(field);
      if (value == null || value == '') {
        _userHints.remove(slot);
      } else {
        _userHints.add(slot);
      }
    }
    if (value == null || value == '') {
      key.remove(field);
    } else {
      key[field] = value;
    }
  });

  /// Sets a field for the current language; an empty value clears it. On the
  /// English letters, clearing removes both an old `ascii*` override and the
  /// base field, so that the key stays empty instead of going back to a
  /// cloned default.
  void setValue(String field, Object? value) => editKey((key) {
    final isEmpty =
        value == null || value == '' || (value is List && value.isEmpty);
    // R6: editing 键面文字 removes accessibilityLabel so VoiceOver/TalkBack
    // does not keep reading the old name.
    if (field == 'label') {
      key.remove('accessibilityLabel');
    }
    // R6 + M7.1: editing 输入值 in Chinese removes rimeValue if it matched the
    // old value, and drops a redundant non-explicit text action so it cannot
    // hijack the new value.
    if (!english && field == 'value') {
      final oldValue =
          (key['value'] as String?) ?? (key['label'] as String?) ?? '';
      if (key['rimeValue'] == oldValue) {
        key.remove('rimeValue');
      }
      final rawAction = commandOf(key['action']);
      if (rawAction != null && !isExplicitAction(rawAction, oldValue)) {
        key.remove('action');
      }
    }
    var target = field;
    if (_ownEnglishLayer) {
      key.remove(_asciiFields[field]);
      // On asciiRows, setting an explicit action must not stay shadowed by an
      // inherited asciiValue; keep the old English value on `value` in case
      // the user clears the action later.
      if (field == 'action' && !isEmpty) {
        final oldAsciiValue = key.remove('asciiValue');
        if (oldAsciiValue is String && oldAsciiValue.isNotEmpty) {
          key['value'] = oldAsciiValue;
        }
      }
    } else if (english) {
      target = _asciiFields[field] ?? field;
    }
    if (!isEmpty) {
      key[target] = value;
    } else if (target == 'label' || target == 'value') {
      key[target] = '';
    } else {
      key.remove(target);
    }
    // M2/M7.2: typing custom 键面文字 on a function key auto-writes icon: "label",
    // and clearing or restoring a default label removes it.
    if (field == 'label') {
      final tapType =
          resolveTapCommand(key, english: english, layer: _layer)['type']
              as String?;
      if (functionIconActionTypes.contains(tapType)) {
        final text = (value as String?) ?? '';
        if (text.isNotEmpty && !isDefaultFunctionKeyLabel(tapType, text)) {
          key['icon'] = 'label';
        } else if (key['icon'] == 'label') {
          key.remove('icon');
        }
      }
    }
    if (field == 'longPress') {
      final owner = (id, _layer, english, _selected);
      if (_autoHintOwner != owner) {
        _autoHints.clear();
        _autoHintOwner = owner;
      }
      _syncEditHint(
        key,
        editedField: target,
        hintField: 'hint',
        sign: value is Map ? _editSignForCommand(value) : null,
        cleared: isEmpty,
      );
    }
  });

  static String? _editSignForCommand(Map? command) {
    if (command == null || command['type'] != 'edit') return null;
    return editActionHintSigns[command['value']];
  }

  static bool _otherCommandHasEditSign(
    Map<String, dynamic> key,
    String editedField,
    String glyph,
  ) {
    for (final field in const [
      'action',
      'asciiAction',
      'longPress',
      'asciiLongPress',
      'swipeUp',
      'swipeDown',
      'swipeLeft',
      'swipeRight',
    ]) {
      if (field == editedField) continue;
      if (_editSignForCommand(key[field] as Map?) == glyph) return true;
    }
    return false;
  }

  void _syncEditHint(
    Map<String, dynamic> key, {
    required String editedField,
    required String hintField,
    required String? sign,
    required bool cleared,
  }) {
    final current = (key[hintField] as String?) ?? '';
    final currentGlyph = editIconGlyphFor(current);
    final ownedByOther =
        currentGlyph != null &&
        _otherCommandHasEditSign(key, editedField, currentGlyph);
    if (sign != null) {
      if (current.isEmpty) {
        key[hintField] = sign;
        _autoHints[hintField] = sign;
      } else if (_userHints.contains(_userHintSlot(hintField)) ||
          ownedByOther) {
        return;
      } else if (current == _autoHints[hintField]) {
        key[hintField] = sign;
        _autoHints[hintField] = sign;
      } else if (currentGlyph != null) {
        key[hintField] = sign;
        _autoHints.remove(hintField);
      }
      return;
    }
    if (cleared &&
        current.isNotEmpty &&
        current == _autoHints[hintField] &&
        !ownedByOther) {
      key.remove(hintField);
      _autoHints.remove(hintField);
    }
  }

  /// Sets a swipe and keeps the matching hint filled with its text.
  void setSwipe(String field, Map<String, dynamic>? command) {
    final owner = (id, _layer, english, _selected);
    if (_autoHintOwner != owner) {
      _autoHints.clear();
      _autoHintOwner = owner;
    }
    editKey((key) {
      if (command == null) {
        key.remove(field);
      } else {
        key[field] = command;
      }
      final hintField = switch (field) {
        'swipeUp' => 'hint',
        'swipeDown' => 'bottomHint',
        _ => null,
      };
      if (hintField == null) return;
      final editSign = _editSignForCommand(command);
      if (editSign != null) {
        _syncEditHint(
          key,
          editedField: field,
          hintField: hintField,
          sign: editSign,
          cleared: false,
        );
        return;
      }
      final current = (key[hintField] as String?) ?? '';
      final currentGlyph = editIconGlyphFor(current);
      // Never touch a hint the user typed, the file brought, or another command owns.
      if (current.isNotEmpty &&
          (current != _autoHints[hintField] ||
              _userHints.contains(_userHintSlot(hintField)) ||
              (currentGlyph != null &&
                  _otherCommandHasEditSign(key, field, currentGlyph)))) {
        return;
      }
      // The text-producing commands, as the effect test treats them.
      final text =
          const {'input', 'directInput', 'rimeInput'}.contains(command?['type'])
          ? (command!['value'] as String?) ?? ''
          : '';
      if (text.isEmpty) {
        key.remove(hintField);
        _autoHints.remove(hintField);
      } else {
        key[hintField] = text;
        _autoHints[hintField] = text;
      }
    });
  }

  /// Changes a field inside [part] of the key, such as `slots`. What is empty
  /// goes.
  void setPart(String part, String field, Object? value) => editKey((key) {
    final next = {
      if (key[part] case final Map old) ...Map<String, dynamic>.from(old),
      field: value,
    };
    next.removeWhere(
      (_, value) =>
          value == null || value == '' || value is List && value.isEmpty,
    );
    if (next.isEmpty) {
      key.remove(part);
    } else {
      key[part] = next;
    }
  });

  void _write(String layer, List<KeyRow> rows) {
    switch (layer) {
      case 'letters':
        layout[_lettersField] = rows;
      case 'numbers':
        layout['numberRows'] = rows;
      case 'symbols':
        layout['symbolRows'] = rows;
      default:
        layout['layers'] = {..._customLayers, layer: rows};
    }
  }

  Map<String, dynamic> get _customLayers =>
      Map<String, dynamic>.from((layout['layers'] as Map?) ?? const {});

  void _updateMnemonics() {
    bool any(List<KeyRow> rows) => rows.any(
      (row) => row.any((key) {
        final mnemonic = key['mnemonic'];
        if (mnemonic is! Map) return false;
        final top = (mnemonic['top'] as String?)?.trim() ?? '';
        final badge = (mnemonic['topBadge'] as String?)?.trim() ?? '';
        final bottom = (mnemonic['bottomLines'] as List?) ?? const [];
        return top.isNotEmpty ||
            badge.isNotEmpty ||
            bottom.any((line) => line.toString().trim().isNotEmpty);
      }),
    );
    layout['hasMnemonics'] =
        any(_parse(layout['rows'])) ||
        _customLayers.keys.any((name) => any(_rowsOf(name)));
  }

  /// Takes a whole layout, from the JSON dialog.
  void replaceLayout(Map<String, dynamic> next) => _edit(() {
    layout = _copy(next);
    _autoHints.clear();
    _userHints.clear();
    openLayer('letters');
  });

  static Map<String, dynamic> _copy(Map<String, dynamic> source) =>
      jsonDecode(jsonEncode(source)) as Map<String, dynamic>;

  // ----------------------------------------------------------------- layers

  void addLayer(String name) => _edit(() {
    layout['layers'] = _customLayers
      ..putIfAbsent(
        name,
        () => [
          [
            {'label': '1', 'value': '1'},
            {'label': '2', 'value': '2'},
            {'label': '3', 'value': '3'},
            {
              'label': '返回',
              'action': {'type': 'keyboardMode', 'value': 'back'},
            },
          ],
        ],
      );
    _layer = name;
    _selected = (0, 0);
  });

  void deleteLayer(String name) {
    if (builtInLayers.containsKey(name)) return;
    _edit(() {
      layout['layers'] = _customLayers..remove(name);
      if (_layer == name) openLayer('letters');
    });
  }

  // ----------------------------------------------------------- keys and rows

  bool get canMoveLeft => (_selected?.$2 ?? 0) > 0;
  bool get canMoveRight =>
      key != null && _selected!.$2 < rows[_selected!.$1].length - 1;
  bool get canDeleteKey => key != null && rows[_selected!.$1].length > 1;
  bool get canDeleteRow {
    final at = _selected;
    if (key == null || at == null) return false;
    final footerRow = _protectedFooterRow;
    if (footerRow != null) {
      return at.$1 > 0 && at.$1 < footerRow;
    }
    return rows.length > 1;
  }

  /// Inserts the first body entry on an empty tabbed emoji/symbol page.
  void insertFirstEntry() => _edit(() {
    final rows = this.rows;
    if (rows.isEmpty) return;
    rows.insert(1, [
      {'label': '新', 'value': '新'},
    ]);
    _write(_layer, rows);
    _selected = (1, 0);
  });

  void _editRows(void Function(List<KeyRow> rows, int row, int column) change) {
    final at = _selected;
    if (at == null) return;
    _edit(() {
      final rows = this.rows;
      if (at.$1 >= rows.length) return;
      final footerRow = tabbedFooterRowIndex(_layer, rows);
      if (footerRow != null && at.$1 == footerRow) return;
      change(rows, at.$1, at.$2);
      _userHints.clear();
      _write(_layer, rows);
    });
  }

  void insertKey({required bool after}) => _editRows((rows, row, column) {
    final index = after ? column + 1 : column;
    rows[row].insert(index, {'label': '新', 'value': '新'});
    _selected = (row, index);
  });

  void duplicateKey() => _editRows((rows, row, column) {
    if (column >= rows[row].length) return;
    rows[row].insert(column + 1, _copy(rows[row][column]));
    _selected = (row, column + 1);
  });

  void moveKey(int delta) => _editRows((rows, row, column) {
    final next = column + delta;
    if (next < 0 || next >= rows[row].length) return;
    rows[row].insert(next, rows[row].removeAt(column));
    _selected = (row, next);
  });

  void deleteKey() => _editRows((rows, row, column) {
    if (rows[row].length <= 1) return;
    rows[row].removeAt(column);
    _autoHints.clear();
    _selected = (row, math.min(column, rows[row].length - 1));
  });

  void insertRow({required bool below}) => _editRows((rows, row, _) {
    final footerRow = tabbedFooterRowIndex(_layer, rows);
    var index = below ? row + 1 : row;
    if (footerRow != null) {
      index = index.clamp(1, footerRow);
    }
    rows.insert(index, [
      for (final letter in const ['a', 'b', 'c'])
        {'label': letter, 'value': letter},
    ]);
    _selected = (index, 0);
  });

  void deleteRow() => _editRows((rows, row, _) {
    final footerRow = tabbedFooterRowIndex(_layer, rows);
    if (footerRow != null) {
      if (row == 0 || row >= footerRow) return;
      rows.removeAt(row);
      _autoHints.clear();
      final nextFooter = rows.length - 1;
      _selected = (math.min(row, math.max(0, nextFooter - 1)), 0);
      return;
    }
    if (rows.length <= 1) return;
    rows.removeAt(row);
    _autoHints.clear();
    _selected = (math.min(row, rows.length - 1), 0);
  });

  // ----------------------------------------------------------- colour groups

  Map<String, dynamic> get _groups =>
      Map<String, dynamic>.from((layout['keyGroups'] as Map?) ?? const {});

  void addGroup() => _edit(() {
    final groups = _groups;
    var index = groups.length + 1;
    while (groups.containsKey('group$index')) {
      index++;
    }
    groups['group$index'] = {
      'light': {'background': '#E8F0FE', 'foreground': '#1A365D'},
      'dark': {'background': '#2A3B55', 'foreground': '#E2EEFF'},
    };
    layout['keyGroups'] = groups;
  });

  String groupColor(String group, String mode, String field) =>
      (((_groups[group] as Map?)?[mode] as Map?)?[field] as String?) ?? '';

  /// An empty [color] goes back to the colour of the theme.
  void setGroupColor(
    String group,
    String mode,
    String field,
    String color,
  ) => _edit(() {
    final groups = _groups;
    final data = Map<String, dynamic>.from((groups[group] as Map?) ?? const {});
    final colors = Map<String, dynamic>.from((data[mode] as Map?) ?? const {});
    if (color.trim().isEmpty) {
      colors.remove(field);
    } else {
      colors[field] = color.trim();
    }
    groups[group] = data..[mode] = colors;
    layout['keyGroups'] = groups;
  });

  /// Keys of the group go back to the colours of the theme.
  void deleteGroup(String group) => _edit(() {
    layout['keyGroups'] = _groups..remove(group);
    void clear(Object? rows) {
      if (rows is! List) return;
      for (final row in rows) {
        if (row is! List) continue;
        for (final key in row) {
          if (key is Map && key['group'] == group) key.remove('group');
        }
      }
    }

    for (final field in const [
      'rows',
      'asciiRows',
      'numberRows',
      'symbolRows',
    ]) {
      clear(layout[field]);
    }
    _customLayers.values.forEach(clear);
  });
}
