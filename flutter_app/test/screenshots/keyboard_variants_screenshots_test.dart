import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/keyboard/recommended_keyboard_dialog.dart';
import 'package:keytao/src/ui/features/keyboard/recommended_schemes_dialog.dart';

import '../keyboard_fixture.dart';
import 'shots.dart';

class _VariantShots extends ShotController with KeyboardCalls {
  _VariantShots(super.platform) {
    // Seed realistic installed packages so the recommended item dialogs show
    // a clear mix of 使用中, 切换 and 安装.
    isolatedPackages = const [
      IsolatedPackageDto(
        packageKey: 'keytao',
        displayName: '键道6',
        active: true,
        ready: true,
        schemas: [
          SchemaDto(id: 'keytao', name: '键道6'),
          SchemaDto(id: 'keytao-dz', name: '键道6单字'),
          SchemaDto(id: 'keytao-bj', name: '键道6并击'),
          SchemaDto(id: 'keytao-yjl', name: '键道6语句流'),
        ],
      ),
      IsolatedPackageDto(
        packageKey: 'local-bundled-keytao-pinyin-t9',
        displayName: '九键拼音',
        active: false,
        ready: true,
        schemas: [SchemaDto(id: 'keytao_pinyin_t9', name: '九键拼音')],
      ),
      IsolatedPackageDto(
        packageKey: 'rime_ice',
        displayName: '雾凇拼音',
        active: false,
        ready: true,
        schemas: [
          SchemaDto(id: 'rime_ice', name: '雾凇拼音'),
          SchemaDto(id: 't9', name: '中文九键'),
          SchemaDto(id: 'double_pinyin_flypy', name: '小鹤双拼'),
        ],
      ),
      IsolatedPackageDto(
        packageKey: 'kagiroi',
        displayName: 'カギロイ',
        active: false,
        ready: true,
        schemas: [
          SchemaDto(id: 'kagiroi_flick', name: 'カギロイ~フリック'),
          SchemaDto(id: 'kagiroi', name: 'カギロイ'),
        ],
      ),
    ];
    schemas = const [
      SchemaDto(id: 'keytao', name: '键道6'),
      SchemaDto(id: 'keytao-dz', name: '键道6单字'),
      SchemaDto(id: 'keytao-bj', name: '键道6并击'),
      SchemaDto(id: 'keytao-yjl', name: '键道6语句流'),
    ];
    currentSchemaId = 'keytao';
    rimeAddons['rime_ice']!.status = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.06.30',
      englishAvailable: false,
    );
    wanxiang = const AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      variant: 'base',
      englishAvailable: false,
    );
    for (final keyboard in keyboards) {
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      documents[keyboard.id] = jsonEncode({
        ...layout,
        'asciiRows': layout['rows'],
        ...keyboardLayers,
      });
      for (final variant in keyboard.variants) {
        final vLayout =
            jsonDecode(variant.previewLayoutJson) as Map<String, dynamic>;
        documents[variant.id] = jsonEncode({
          ...vLayout,
          'asciiRows': vLayout['rows'],
          ...keyboardLayers,
        });
      }
    }
  }
}

void main() => shots((s) async {
  BuildContext context() => s.tester.element(find.byType(PageScaffold).last);

  Future<_VariantShots> openLibrary() async {
    final c = _VariantShots(s.platform);
    await s.open(c, page: AppPage.skin);
    unawaited(openKeyboardLibrary(context(), c));
    await s.settle();
    return c;
  }

  // 1. 键盘方案 library (all 8 built-in keyboards with variants & 推荐用于).
  final lib = await openLibrary();
  await s.shootFull('library');

  // 2. Recommended scheme lists: 九键拼音, 标准 26 键 (long), 键道6, 日语 (12/26).
  Future<void> shootList(
    String keyboardId,
    String shotName, {
    String? variantId,
    bool makeCurrent = false,
  }) async {
    final c = await openLibrary();
    if (makeCurrent) {
      await c.applyKeyboardProfile(variantId ?? keyboardId);
      if (keyboardId == 'keytao.pinyin9') {
        c.currentSchemaId = 'keytao_pinyin_t9';
        c.isolatedPackages = [
          for (final pkg in c.isolatedPackages)
            IsolatedPackageDto(
              packageKey: pkg.packageKey,
              displayName: pkg.displayName,
              active: pkg.packageKey == 'local-bundled-keytao-pinyin-t9',
              ready: pkg.ready,
              schemas: pkg.schemas,
            ),
        ];
        c.schemas = const [SchemaDto(id: 'keytao_pinyin_t9', name: '九键拼音')];
      }
      await s.settle();
    }
    final board = c.keyboards.firstWhere((k) => k.id == keyboardId);
    unawaited(
      showRecommendedSchemesDialog(
        context(),
        c,
        board,
        initialVariantId: variantId,
      ),
    );
    await s.settle();
    await s.shoot(shotName);
  }

  await shootList('keytao.pinyin9', 'list-pinyin9', makeCurrent: true);
  await shootList('keytao.qwerty26', 'list-qwerty26');
  await shootList('keytao.keytao26', 'list-keytao26');
  await shootList(
    'keytao.japanese',
    'list-japanese-12',
    variantId: 'keytao.japanese#main',
  );
  await shootList(
    'keytao.japanese',
    'list-japanese-26',
    variantId: 'keytao.japanese#romaji',
  );

  // 3. Recommended keyboard dialog after scheme change (with variant names).
  final rec = await openLibrary();
  unawaited(
    showRecommendedKeyboardDialog(
      context(),
      rec,
      resolveRecommendedKeyboards(rec.keyboards, 'keytao'),
    ),
  );
  await s.settle();
  await s.shoot('dialog-recommended');

  // 4. 方案库 with 日语 tag & カギロイ / 日本語ローマ字 / 注音.
  final input = _VariantShots(s.platform);
  await s.open(input, page: AppPage.input);
  await s.shootFull('scheme-library');

  // 5. Editor title showing the active variant (键道6 · 分号键盘).
  await openLibrary();
  unawaited(openKeyboardEditor(context(), lib, id: 'keytao.keytao26#semicolon'));
  await s.settle();
  await s.shoot('editor-variant');

  // 6. Narrow phone with 1.5x text scale check.
  if (s.phone) {
    s.tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(s.tester.platformDispatcher.clearTextScaleFactorTestValue);
    await openLibrary();
    await s.shoot('library-text15');
    s.tester.platformDispatcher.clearTextScaleFactorTestValue();
  }
});
