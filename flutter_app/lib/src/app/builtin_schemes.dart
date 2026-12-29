import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;

import 'controller.dart';
import 'strings.dart';

class BundledSchemeChoice {
  const BundledSchemeChoice(this.id, this.name);

  final String id;
  final String name;
  String get packageKey => 'local-bundled-${id.replaceAll('_', '-')}';
}

const t9BundledScheme = BundledSchemeChoice('keytao_pinyin_t9', '九键拼音');

const _bundledSchemes = [
  BundledSchemeChoice('luna_pinyin', '朙月拼音'),
  BundledSchemeChoice('luna_pinyin_simp', '朙月拼音·简化字'),
  t9BundledScheme,
  BundledSchemeChoice('luna_quanpin', '全拼'),
  BundledSchemeChoice('luna_pinyin_fluency', '朙月拼音·语句流'),
  BundledSchemeChoice('luna_pinyin_tw', '朙月拼音·台湾正体'),
  BundledSchemeChoice('stroke', '五笔画'),
];

bool isBundledSchemePackage(String key) =>
    _bundledSchemes.any((choice) => choice.packageKey == key);

String? bundledSchemeName(String key) => _bundledSchemes
    .where((choice) => choice.packageKey == key)
    .firstOrNull
    ?.name;

BundledSchemeChoice? bundledSchemeChoiceFor(String key) => _bundledSchemes
    .where((choice) => choice.packageKey == key)
    .firstOrNull;

extension BuiltinSchemeLibrary on AppController {
  Future<List<BundledSchemeChoice>> listBundledSchemes() async {
    final directory = info.bundledSchemeDirectory;
    if (directory == null) return [];
    if (isAndroid) {
      if (!storageReady) return [];
      await android.prepareRimeData();
    }
    return [
      for (final choice in _bundledSchemes)
        if (await File(
          choice.id == t9BundledScheme.id
              ? '$directory/luna_pinyin.dict.yaml'
              : '$directory/${choice.id}.schema.yaml',
        ).exists())
          choice,
    ];
  }

  Future<void> addBundledScheme(BundledSchemeChoice choice) async {
    if (installedPackageFor(choice.packageKey) != null) return;
    final directory = info.bundledSchemeDirectory;
    if (directory == null || !_bundledSchemes.any((s) => s.id == choice.id)) {
      throw StateError('此设备没有该内置方案');
    }
    if (isAndroid) {
      if (!storageReady) throw StateError(AppStrings.storagePermission);
      await android.prepareRimeData();
    }
    final temp = await Directory.systemTemp.createTemp('keytao-bundled-');
    try {
      final source = await Directory('${temp.path}/bundled-${choice.id}')
          .create();
      final schema = '${choice.id}.schema.yaml';
      if (choice.id == t9BundledScheme.id) {
        final content = await rootBundle.loadString('assets/$schema');
        await File('${source.path}/$schema').writeAsString(content);
      } else {
        await File('$directory/$schema').copy('${source.path}/$schema');
      }
      // Rime resolves the remaining engine resources in the shared directory.
      for (final file in [
        'luna_pinyin.dict.yaml',
        if (choice.id != t9BundledScheme.id) 'stroke.dict.yaml',
      ]) {
        await File('$directory/$file').copy('${source.path}/$file');
      }
      final added = await importLocalScheme(
        bundledDirectory: source.path,
        bundledSchemaId: choice.id,
        bundledDisplayName: choice.name,
      );
      if (!added) throw StateError(packageError ?? '添加内置方案失败');
    } finally {
      await temp.delete(recursive: true);
    }
  }
}
