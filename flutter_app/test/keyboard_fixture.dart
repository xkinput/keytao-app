import 'dart:async';
import 'dart:convert';

import 'package:flutter/semantics.dart' show SemanticsRole;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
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
  final addedVariants = <({String sourceId, String name, String? mainVariantName, bool apply})>[];
  final renamedVariants = <(String id, String newName)>[];
  final deletedVariants = <String>[];
  final toolbars = <List<Map<String, dynamic>>>[];
  final imports = <({String text, bool overwrite})>[];
  final shared = <String>[];
  final documents = <String, String>{};
  final lastVariants = <String, String>{};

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

  KeyboardSummaryDto _keyboard(String id) {
    final base = keyboardBaseId(id);
    return keyboards.firstWhere((keyboard) => keyboard.id == base);
  }

  static KeyboardSummaryDto summary(
    KeyboardSummaryDto of, {
    String? id,
    String? name,
    bool? builtIn,
    bool? current,
    String? layoutJson,
    List<KeyboardVariantSummaryDto>? variants,
  }) => KeyboardSummaryDto(
    id: id ?? of.id,
    name: name ?? of.name,
    description: of.description,
    builtIn: builtIn ?? of.builtIn,
    current: current ?? of.current,
    hasMnemonics: of.hasMnemonics,
    recommendedSchemas: of.recommendedSchemas,
    previewLayoutJson: layoutJson ?? of.previewLayoutJson,
    variants: variants ?? of.variants,
  );

  static String _withVariantId(String rawJson, String? variantId) {
    final map = Map<String, dynamic>.from(jsonDecode(rawJson) as Map);
    if (variantId == null || variantId.isEmpty) {
      map.remove('variantId');
    } else {
      map['variantId'] = variantId;
    }
    return jsonEncode(map);
  }

  void _rememberCurrentVariant() {
    for (final k in keyboards) {
      if (!k.current || k.variants.isEmpty) continue;
      final active = k.variants.where((v) => v.current).firstOrNull;
      if (active != null) {
        lastVariants[k.id] = keyboardVariantId(active.id) ?? 'main';
      }
    }
  }

  KeyboardSummaryDto _asInactive(KeyboardSummaryDto k) {
    if (k.variants.isEmpty) return summary(k, current: false);
    final remembered = lastVariants[k.id];
    final preview = variantOf(k, remembered) ?? k.variants.first;
    final previewSuffix = keyboardVariantId(preview.id) ?? 'main';
    return summary(
      k,
      current: false,
      layoutJson: _withVariantId(preview.previewLayoutJson, previewSuffix),
      variants: [
        for (final v in k.variants)
          KeyboardVariantSummaryDto(
            id: v.id,
            name: v.name,
            current: false,
            hasMnemonics: v.hasMnemonics,
            recommendedSchemas: v.recommendedSchemas,
            previewLayoutJson: v.previewLayoutJson,
          ),
      ],
    );
  }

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
    clearPreviewKeyboardVariant(id);
    _rememberCurrentVariant();
    final base = keyboardBaseId(id);
    final suffix = keyboardVariantId(id);
    keyboards = [
      for (final k in keyboards)
        if (k.id != base)
          _asInactive(k)
        else if (k.variants.isEmpty)
          summary(k, current: true)
        else
          () {
            final chosen =
                variantOf(k, suffix == null ? lastVariants[base] : id) ??
                k.variants.first;
            final chosenSuffix = keyboardVariantId(chosen.id) ?? 'main';
            lastVariants[base] = chosenSuffix;
            return summary(
              k,
              current: true,
              layoutJson: _withVariantId(chosen.previewLayoutJson, chosenSuffix),
              variants: [
                for (final v in k.variants)
                  KeyboardVariantSummaryDto(
                    id: v.id,
                    name: v.name,
                    current: v.id == chosen.id,
                    hasMnemonics: v.hasMnemonics,
                    recommendedSchemas: v.recommendedSchemas,
                    previewLayoutJson: v.previewLayoutJson,
                  ),
              ],
            );
          }(),
    ];
    pendingRecommendedKeyboards = [];
    notifyListeners();
    return true;
  }

  @override
  Future<KeyboardDocumentDto> getKeyboardDocument(String id) async {
    await _call();
    final keyboard = _keyboard(id);
    final variant = keyboard.variants.isEmpty ? null : variantOf(keyboard, id);
    final docId = variant?.id ?? keyboard.id;
    final raw =
        documents[docId] ??
        documents[keyboard.id] ??
        variant?.previewLayoutJson ??
        keyboard.previewLayoutJson;
    return KeyboardDocumentDto(
      id: docId,
      name: keyboard.name,
      description: keyboard.description,
      builtIn: keyboard.builtIn,
      current: variant?.current ?? keyboard.current,
      hasMnemonics: variant?.hasMnemonics ?? keyboard.hasMnemonics,
      recommendedSchemas:
          variant?.recommendedSchemas ?? keyboard.recommendedSchemas,
      layoutJson: jsonEncode({
        ...jsonDecode(raw) as Map,
        'name': keyboard.name,
      }),
    );
  }

  /// A built-in keyboard is saved as a copy, keeping all variants.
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
    final baseId = keyboardBaseId(id);
    final suffix = keyboardVariantId(id);
    final nextId = old.builtIn ? 'my.${baseId.split('.').last}' : baseId;
    final nextName = old.builtIn
        ? '${layout['name']}（自定义）'
        : '${layout['name']}';
    final nextVariants = [
      for (final v in old.variants)
        () {
          final vSuffix = keyboardVariantId(v.id) ?? 'main';
          final edited =
              suffix != null ? vSuffix == suffix : v == old.variants.first;
          return KeyboardVariantSummaryDto(
            id: '$nextId#$vSuffix',
            name: v.name,
            current: apply && edited,
            hasMnemonics: v.hasMnemonics,
            recommendedSchemas: v.recommendedSchemas,
            previewLayoutJson: edited ? layoutJson : v.previewLayoutJson,
          );
        }(),
    ];
    final result = summary(
      old,
      id: nextId,
      name: nextName,
      builtIn: false,
      current: apply,
      layoutJson: layoutJson,
      variants: nextVariants,
    );
    final docKey = suffix != null && nextVariants.isNotEmpty
        ? '$nextId#$suffix'
        : result.id;
    documents[docKey] = jsonEncode({...layout, 'name': result.name});
    if (apply) {
      _rememberCurrentVariant();
      if (nextVariants.isNotEmpty) {
        final chosenSuffix = suffix ?? 'main';
        lastVariants[nextId] = chosenSuffix;
      }
    }
    keyboards = [
      for (final k in keyboards)
        if (k.id != result.id) apply ? _asInactive(k) : k,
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
    final src = _keyboard(id);
    final copyId = 'my.copy${keyboards.length}';
    final copy = summary(
      src,
      id: copyId,
      name: newName ?? '${src.name}（副本）',
      builtIn: false,
      current: false,
      variants: [
        for (final v in src.variants)
          KeyboardVariantSummaryDto(
            id: '$copyId#${keyboardVariantId(v.id) ?? 'main'}',
            name: v.name,
            current: false,
            hasMnemonics: v.hasMnemonics,
            recommendedSchemas: v.recommendedSchemas,
            previewLayoutJson: v.previewLayoutJson,
          ),
      ],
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
    final base = keyboardBaseId(id);
    final renamed = summary(_keyboard(base), name: newName);
    keyboards = [for (final k in keyboards) k.id == base ? renamed : k];
    notifyListeners();
    return renamed;
  }

  @override
  Future<bool> deleteKeyboardProfile(String id) async {
    await _call();
    final base = keyboardBaseId(id);
    clearPreviewKeyboardVariant(base);
    lastVariants.remove(base);
    keyboards = [
      for (final k in keyboards)
        if (k.id != base) k,
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<KeyboardVariantEditResultDto> addKeyboardVariant(
    String sourceId,
    String name, {
    String? mainVariantName,
    bool apply = false,
  }) async {
    await _call();
    final trimmed = name.trim();
    addedVariants.add((
      sourceId: sourceId,
      name: trimmed,
      mainVariantName: mainVariantName?.trim(),
      apply: apply,
    ));
    final src = _keyboard(sourceId);
    final forked = src.builtIn;
    final finalId = forked ? 'my.${src.id.split('.').last}' : src.id;
    final finalName = forked ? '${src.name}（自定义）' : src.name;
    final usedIds = {
      for (final v in src.variants) keyboardVariantId(v.id) ?? 'main',
    };
    var n = 2;
    while (usedIds.contains('v$n')) {
      n++;
    }
    final newVid = 'v$n';
    final srcVariant = src.variants.isEmpty ? null : variantOf(src, sourceId);
    final copiedLayout =
        documents[srcVariant?.id ?? src.id] ??
        srcVariant?.previewLayoutJson ??
        src.previewLayoutJson;
    final activeSuffix = src.current
        ? (keyboardVariantId(activeVariantOf(src)?.id ?? '') ?? 'main')
        : null;
    final becomesActive = apply || src.current;
    final nextActiveSuffix = apply ? newVid : (activeSuffix ?? 'main');

    final existingVariants = src.variants.isEmpty
        ? [
            KeyboardVariantSummaryDto(
              id: '$finalId#main',
              name: (mainVariantName ?? '默认').trim(),
              current: becomesActive && nextActiveSuffix == 'main',
              hasMnemonics: src.hasMnemonics,
              recommendedSchemas: src.recommendedSchemas,
              previewLayoutJson: src.previewLayoutJson,
            ),
          ]
        : [
            for (final v in src.variants)
              () {
                final vs = keyboardVariantId(v.id) ?? 'main';
                return KeyboardVariantSummaryDto(
                  id: '$finalId#$vs',
                  name: v.name,
                  current: becomesActive && nextActiveSuffix == vs,
                  hasMnemonics: v.hasMnemonics,
                  recommendedSchemas: v.recommendedSchemas,
                  previewLayoutJson: v.previewLayoutJson,
                );
              }(),
          ];
    final addedVariant = KeyboardVariantSummaryDto(
      id: '$finalId#$newVid',
      name: trimmed,
      current: becomesActive && nextActiveSuffix == newVid,
      hasMnemonics: srcVariant?.hasMnemonics ?? src.hasMnemonics,
      recommendedSchemas:
          srcVariant?.recommendedSchemas ?? src.recommendedSchemas,
      previewLayoutJson: _withVariantId(copiedLayout, newVid),
    );
    final allVariants = [...existingVariants, addedVariant];
    if (becomesActive) {
      _rememberCurrentVariant();
      lastVariants[finalId] = nextActiveSuffix;
    }
    final previewJson = allVariants
        .firstWhere(
          (v) =>
              keyboardVariantId(v.id) ==
              (becomesActive
                  ? nextActiveSuffix
                  : (lastVariants[finalId] ?? 'main')),
          orElse: () => allVariants.first,
        )
        .previewLayoutJson;
    final result = summary(
      src,
      id: finalId,
      name: finalName,
      builtIn: false,
      current: becomesActive,
      layoutJson: previewJson,
      variants: allVariants,
    );
    documents['$finalId#$newVid'] = copiedLayout;
    if (forked) {
      for (final v in existingVariants) {
        final vs = keyboardVariantId(v.id) ?? 'main';
        documents[v.id] =
            documents['${src.id}#$vs'] ??
            documents[src.id] ??
            v.previewLayoutJson;
      }
    }
    keyboards = [
      for (final k in keyboards)
        if (k.id != result.id) becomesActive ? _asInactive(k) : k,
      result,
    ];
    notifyListeners();
    return KeyboardVariantEditResultDto(
      summary: result,
      openId: '$finalId#$newVid',
    );
  }

  @override
  Future<KeyboardVariantEditResultDto> renameKeyboardVariant(
    String id,
    String newName,
  ) async {
    await _call();
    final trimmed = newName.trim();
    renamedVariants.add((id, trimmed));
    final src = _keyboard(id);
    final suffix = keyboardVariantId(id) ?? 'main';
    final forked = src.builtIn;
    final finalId = forked ? 'my.${src.id.split('.').last}' : src.id;
    final finalName = forked ? '${src.name}（自定义）' : src.name;
    final becomesActive = src.current;
    final nextVariants = [
      for (final v in src.variants)
        () {
          final vs = keyboardVariantId(v.id) ?? 'main';
          return KeyboardVariantSummaryDto(
            id: '$finalId#$vs',
            name: vs == suffix ? trimmed : v.name,
            current: becomesActive && v.current,
            hasMnemonics: v.hasMnemonics,
            recommendedSchemas: v.recommendedSchemas,
            previewLayoutJson: v.previewLayoutJson,
          );
        }(),
    ];
    final result = summary(
      src,
      id: finalId,
      name: finalName,
      builtIn: false,
      current: becomesActive,
      variants: nextVariants,
    );
    if (forked) {
      for (final v in nextVariants) {
        final vs = keyboardVariantId(v.id) ?? 'main';
        documents[v.id] =
            documents['${src.id}#$vs'] ??
            documents[src.id] ??
            v.previewLayoutJson;
      }
    }
    if (becomesActive) {
      _rememberCurrentVariant();
      final activeSuffix = keyboardVariantId(
        nextVariants.where((v) => v.current).firstOrNull?.id ?? '',
      );
      if (activeSuffix != null) lastVariants[finalId] = activeSuffix;
    }
    keyboards = [
      for (final k in keyboards)
        if (k.id != result.id) becomesActive ? _asInactive(k) : k,
      result,
    ];
    notifyListeners();
    return KeyboardVariantEditResultDto(
      summary: result,
      openId: '$finalId#$suffix',
    );
  }

  @override
  Future<KeyboardVariantEditResultDto> deleteKeyboardVariant(String id) async {
    await _call();
    deletedVariants.add(id);
    final src = _keyboard(id);
    final suffix = keyboardVariantId(id) ?? 'main';
    if (suffix == 'main') throw StateError('主布局变体不可删除');
    final forked = src.builtIn;
    final finalId = forked ? 'my.${src.id.split('.').last}' : src.id;
    final finalName = forked ? '${src.name}（自定义）' : src.name;
    final becomesActive = src.current;
    final remaining = [
      for (final v in src.variants)
        if ((keyboardVariantId(v.id) ?? 'main') != suffix) v,
    ];
    final hasVariants = remaining.length > 1;
    final nextVariants = hasVariants
        ? [
            for (final v in remaining)
              () {
                final vs = keyboardVariantId(v.id) ?? 'main';
                final deletedWasCurrent = src.variants.any(
                  (old) =>
                      (keyboardVariantId(old.id) ?? 'main') == suffix &&
                      old.current,
                );
                return KeyboardVariantSummaryDto(
                  id: '$finalId#$vs',
                  name: v.name,
                  current:
                      becomesActive &&
                      (deletedWasCurrent ? vs == 'main' : v.current),
                  hasMnemonics: v.hasMnemonics,
                  recommendedSchemas: v.recommendedSchemas,
                  previewLayoutJson: v.previewLayoutJson,
                );
              }(),
          ]
        : const <KeyboardVariantSummaryDto>[];
    clearPreviewKeyboardVariant(id);
    clearPreviewKeyboardVariant(finalId);
    if (becomesActive) {
      _rememberCurrentVariant();
      if (hasVariants) {
        final activeSuffix =
            keyboardVariantId(
              nextVariants.where((v) => v.current).firstOrNull?.id ?? '',
            ) ??
            'main';
        lastVariants[finalId] = activeSuffix;
      } else {
        lastVariants.remove(finalId);
      }
    } else if (!forked) {
      if (!hasVariants) {
        lastVariants.remove(finalId);
      } else if (lastVariants[finalId] == suffix) {
        lastVariants[finalId] = 'main';
      }
    }
    final resultPreview = hasVariants
        ? nextVariants
              .firstWhere(
                (v) =>
                    keyboardVariantId(v.id) ==
                    (lastVariants[finalId] ?? 'main'),
                orElse: () => nextVariants.first,
              )
              .previewLayoutJson
        : _withVariantId(src.previewLayoutJson, null);
    final result = summary(
      src,
      id: finalId,
      name: finalName,
      builtIn: false,
      current: becomesActive,
      layoutJson: resultPreview,
      variants: nextVariants,
    );
    if (forked) {
      documents[finalId] =
          documents['${src.id}#main'] ??
          documents[src.id] ??
          src.previewLayoutJson;
      for (final v in nextVariants) {
        final vs = keyboardVariantId(v.id) ?? 'main';
        documents[v.id] =
            documents['${src.id}#$vs'] ??
            documents[src.id] ??
            v.previewLayoutJson;
      }
    }
    keyboards = [
      for (final k in keyboards)
        if (k.id != result.id) becomesActive ? _asInactive(k) : k,
      result,
    ];
    notifyListeners();
    return KeyboardVariantEditResultDto(
      summary: result,
      openId: hasVariants ? '$finalId#main' : finalId,
    );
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
  String? variantId,
  bool hasMnemonics = false,
  bool withRowSpan = false,
}) => jsonEncode({
  'id': id,
  'variantId': ?variantId,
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
}) {
  final currentBase = keyboardBaseId(currentId);
  final currentSuffix = keyboardVariantId(currentId);
  final keytao26MainJson = sampleLayoutJson(
    id: 'keytao.keytao26',
    name: '键道6',
    variantId: 'main',
    hasMnemonics: true,
  );
  final keytao26SemiJson = sampleLayoutJson(
    id: 'keytao.keytao26',
    name: '键道6',
    variantId: 'semicolon',
    hasMnemonics: true,
  );
  final lssp3x5Json = sampleLayoutJson(
    id: 'keytao.lssp_3x5',
    name: '李氏三拼',
    variantId: 'main',
    withRowSpan: true,
  );
  final lssp4x4Json = sampleLayoutJson(
    id: 'keytao.lssp_3x5',
    name: '李氏三拼',
    variantId: '4x4',
    withRowSpan: true,
  );
  final jp12Json = sampleLayoutJson(
    id: 'keytao.japanese',
    name: '日语',
    variantId: 'main',
  );
  final jp26Json = sampleLayoutJson(
    id: 'keytao.japanese',
    name: '日语',
    variantId: 'romaji',
  );

  bool isVariantCurrent(String base, String variantId, {bool isMain = false}) =>
      currentBase == base &&
      (currentSuffix == variantId || (currentSuffix == null && isMain));

  return [
    KeyboardSummaryDto(
      id: 'keytao.qwerty26',
      name: '标准 26 键',
      description: '默认',
      builtIn: true,
      current: currentBase == 'keytao.qwerty26',
      hasMnemonics: false,
      recommendedSchemas: const ['rime_ice', 'rime_mint', 'wanxiang'],
      previewLayoutJson: sampleLayoutJson(
        id: 'keytao.qwerty26',
        name: '标准 26 键',
      ),
    ),
    KeyboardSummaryDto(
      id: 'keytao.keytao26',
      name: '键道6',
      description: '26键与分号键盘',
      builtIn: true,
      current: currentBase == 'keytao.keytao26',
      hasMnemonics: true,
      recommendedSchemas: const [
        'keytao',
        'keytao-dz',
        'keytao-bj',
        'keytao-yjl',
        'xmjd6',
        'txjx',
        'snow_jiandao',
      ],
      previewLayoutJson: isVariantCurrent('keytao.keytao26', 'semicolon')
          ? keytao26SemiJson
          : keytao26MainJson,
      variants: [
        KeyboardVariantSummaryDto(
          id: 'keytao.keytao26#main',
          name: '26 键',
          current: isVariantCurrent('keytao.keytao26', 'main', isMain: true),
          hasMnemonics: true,
          recommendedSchemas: const [
            'keytao',
            'keytao-dz',
            'keytao-bj',
            'keytao-yjl',
            'xmjd6',
            'txjx',
            'snow_jiandao',
          ],
          previewLayoutJson: keytao26MainJson,
        ),
        KeyboardVariantSummaryDto(
          id: 'keytao.keytao26#semicolon',
          name: '分号键盘',
          current: isVariantCurrent('keytao.keytao26', 'semicolon'),
          hasMnemonics: true,
          recommendedSchemas: const [
            'keytao',
            'keytao-dz',
            'keytao-bj',
            'keytao-yjl',
            'xmjd6',
            'txjx',
            'snow_jiandao',
          ],
          previewLayoutJson: keytao26SemiJson,
        ),
      ],
    ),
    KeyboardSummaryDto(
      id: 'keytao.keydo30',
      name: 'Colemak DH',
      description: '我流',
      builtIn: true,
      current: currentBase == 'keytao.keydo30',
      hasMnemonics: true,
      recommendedSchemas: const ['keydo'],
      previewLayoutJson: sampleLayoutJson(
        id: 'keytao.keydo30',
        name: 'Colemak DH',
        hasMnemonics: true,
      ),
    ),
    KeyboardSummaryDto(
      id: 'keytao.pinyin9',
      name: 'T9 键盘',
      description: '九宫格',
      builtIn: true,
      current: currentBase == 'keytao.pinyin9',
      hasMnemonics: false,
      recommendedSchemas: const [
        'keytao_pinyin_t9',
        't9',
        'rime_frost_t9',
        'wanxiang_t9',
      ],
      previewLayoutJson: sampleLayoutJson(id: 'keytao.pinyin9', name: 'T9 键盘'),
    ),
    KeyboardSummaryDto(
      id: 'keytao.lssp_3x5',
      name: '李氏三拼',
      description: '3×5 与 4×4',
      builtIn: true,
      current: currentBase == 'keytao.lssp_3x5',
      hasMnemonics: false,
      recommendedSchemas: const ['triple_pinyin_lssp'],
      previewLayoutJson: isVariantCurrent('keytao.lssp_3x5', '4x4')
          ? lssp4x4Json
          : lssp3x5Json,
      variants: [
        KeyboardVariantSummaryDto(
          id: 'keytao.lssp_3x5#main',
          name: '3×5',
          current: isVariantCurrent('keytao.lssp_3x5', 'main', isMain: true),
          hasMnemonics: false,
          recommendedSchemas: const ['triple_pinyin_lssp'],
          previewLayoutJson: lssp3x5Json,
        ),
        KeyboardVariantSummaryDto(
          id: 'keytao.lssp_3x5#4x4',
          name: '4×4',
          current: isVariantCurrent('keytao.lssp_3x5', '4x4'),
          hasMnemonics: false,
          recommendedSchemas: const ['triple_pinyin_lssp'],
          previewLayoutJson: lssp4x4Json,
        ),
      ],
    ),
    KeyboardSummaryDto(
      id: 'keytao.japanese',
      name: '日语',
      description: '12 键与 26 键',
      builtIn: true,
      current: currentBase == 'keytao.japanese',
      hasMnemonics: false,
      recommendedSchemas: const ['kagiroi_flick', 'kagiroi', 'jaroomaji'],
      previewLayoutJson: isVariantCurrent('keytao.japanese', 'romaji')
          ? jp26Json
          : jp12Json,
      variants: [
        KeyboardVariantSummaryDto(
          id: 'keytao.japanese#main',
          name: '12 键',
          current: isVariantCurrent('keytao.japanese', 'main', isMain: true),
          hasMnemonics: false,
          recommendedSchemas: const ['kagiroi_flick'],
          previewLayoutJson: jp12Json,
        ),
        KeyboardVariantSummaryDto(
          id: 'keytao.japanese#romaji',
          name: '26 键',
          current: isVariantCurrent('keytao.japanese', 'romaji'),
          hasMnemonics: false,
          recommendedSchemas: const ['kagiroi', 'jaroomaji'],
          previewLayoutJson: jp26Json,
        ),
      ],
    ),
  ];
}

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
