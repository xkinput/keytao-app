import 'dart:convert';

import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';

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
      layoutJson: documents[id] ?? keyboard.previewLayoutJson,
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
