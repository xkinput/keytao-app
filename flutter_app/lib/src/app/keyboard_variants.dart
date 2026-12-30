import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

import '../rust/api/types.dart';
import 'builtin_schemes.dart';
import 'controller.dart';
import 'options.dart';

/// Base keyboard id without any `#<variant>` suffix.
String keyboardBaseId(String id) {
  final hash = id.indexOf('#');
  return hash < 0 ? id : id.substring(0, hash);
}

/// Variant id after `#`, or null when [id] has no variant suffix.
String? keyboardVariantId(String id) {
  final hash = id.indexOf('#');
  if (hash < 0 || hash + 1 >= id.length) return null;
  return id.substring(hash + 1);
}

String? _previewVariantId(String previewLayoutJson) {
  if (previewLayoutJson.isEmpty) return null;
  try {
    final decoded = jsonDecode(previewLayoutJson);
    if (decoded is Map && decoded['variantId'] is String) {
      final id = (decoded['variantId'] as String).trim();
      return id.isEmpty ? null : id;
    }
  } catch (_) {}
  return null;
}

/// Active variant of [keyboard], or its remembered last-used variant (from
/// `previewLayoutJson['variantId']`), or its main (first) variant; null for
/// keyboards without variants.
KeyboardVariantSummaryDto? activeVariantOf(KeyboardSummaryDto keyboard) {
  if (keyboard.variants.isEmpty) return null;
  if (keyboard.variants.where((v) => v.current).firstOrNull case final active?) {
    return active;
  }
  if (_previewVariantId(keyboard.previewLayoutJson) case final remembered?) {
    for (final variant in keyboard.variants) {
      if (variant.id == remembered ||
          keyboardVariantId(variant.id) == remembered) {
        return variant;
      }
    }
  }
  return keyboard.variants.first;
}

/// Variant matching [fullOrSuffixId] on [keyboard], falling back to
/// [activeVariantOf].
KeyboardVariantSummaryDto? variantOf(
  KeyboardSummaryDto keyboard,
  String? fullOrSuffixId,
) {
  if (keyboard.variants.isEmpty) return null;
  if (fullOrSuffixId != null && fullOrSuffixId.isNotEmpty) {
    for (final variant in keyboard.variants) {
      if (variant.id == fullOrSuffixId ||
          keyboardVariantId(variant.id) == fullOrSuffixId) {
        return variant;
      }
    }
  }
  return activeVariantOf(keyboard);
}

/// Display name for a keyboard and optional variant, e.g. `键道6 · 分号键盘`.
String keyboardVariantDisplayName(String keyboardName, String? variantName) {
  if (variantName == null || variantName.isEmpty) return keyboardName;
  return '$keyboardName · $variantName';
}

/// Projects a [variant] of [keyboard] into a standalone [KeyboardSummaryDto]
/// addressed by its `#` id and formatted name.
KeyboardSummaryDto variantAsSummary(
  KeyboardSummaryDto keyboard,
  KeyboardVariantSummaryDto variant,
) => KeyboardSummaryDto(
  id: variant.id,
  name: keyboardVariantDisplayName(keyboard.name, variant.name),
  description: keyboard.description,
  builtIn: keyboard.builtIn,
  current: variant.current,
  hasMnemonics: variant.hasMnemonics,
  recommendedSchemas: variant.recommendedSchemas,
  previewLayoutJson: variant.previewLayoutJson,
);

/// Resolves keyboards/variants recommended for [schemaId] strictly from
/// declared `recommendedSchemas` (exact, case-insensitive).
///
/// Order: [preferred] (when it matches a declared candidate), then active
/// keyboard (active variant first), own keyboards, and built-in keyboards.
List<KeyboardSummaryDto> resolveRecommendedKeyboards(
  List<KeyboardSummaryDto> library,
  String schemaId, {
  KeyboardSummaryDto? preferred,
}) {
  final normalized = schemaId.trim().toLowerCase();
  if (normalized.isEmpty) return const [];

  bool declares(List<String> schemas) =>
      schemas.any((schema) => schema.trim().toLowerCase() == normalized);

  final ranked = <({int tier, int order, KeyboardSummaryDto summary})>[];
  var order = 0;
  for (final keyboard in library) {
    if (keyboard.variants.isNotEmpty) {
      for (final variant in keyboard.variants) {
        if (!declares(variant.recommendedSchemas)) continue;
        final tier = keyboard.current
            ? (variant.current ? 0 : 1)
            : (!keyboard.builtIn ? 2 : 3);
        ranked.add((
          tier: tier,
          order: order++,
          summary: variantAsSummary(keyboard, variant),
        ));
      }
    } else if (declares(keyboard.recommendedSchemas)) {
      final tier = keyboard.current ? 0 : (!keyboard.builtIn ? 2 : 3);
      ranked.add((tier: tier, order: order++, summary: keyboard));
    }
  }
  if (ranked.isEmpty) return const [];

  ranked.sort((a, b) {
    final byTier = a.tier.compareTo(b.tier);
    return byTier != 0 ? byTier : a.order.compareTo(b.order);
  });

  final result = [for (final item in ranked) item.summary];
  if (preferred != null) {
    var index = result.indexWhere((k) => k.id == preferred.id);
    if (index < 0 && keyboardVariantId(preferred.id) == null) {
      final base = keyboardBaseId(preferred.id);
      index = result.indexWhere((k) => keyboardBaseId(k.id) == base);
    }
    if (index > 0) {
      final picked = result.removeAt(index);
      result.insert(0, picked);
    }
  }
  return result;
}

/// Static catalog entry for a recommended scheme item: package key, Rime
/// schema id, and exact menu display name (from CDN packages & bundled data,
/// stripped of YAML comments and quotes).
typedef SchemeCatalogEntry = ({
  String packageKey,
  String schemaId,
  String itemName,
});

/// Constant table of (packageKey, schemaId, itemName) built from the CDN
/// packages (`scheme-items.txt`) and bundled data. Helper schemes ("勿选",
/// reverse lookup, phrase/abbrev converters) and broken items are omitted.
const List<SchemeCatalogEntry> recommendedSchemeCatalog = [
  // 九键拼音 (T9)
  (
    packageKey: 'local-bundled-keytao-pinyin-t9',
    schemaId: 'keytao_pinyin_t9',
    itemName: '九键拼音',
  ),
  (packageKey: 'rime_ice', schemaId: 't9', itemName: '中文九键'),
  (packageKey: 'rime_mint', schemaId: 't9', itemName: '中文九键'),
  (packageKey: 'rime_frost', schemaId: 'rime_frost_t9', itemName: '中文九键'),
  (packageKey: 'wanxiang', schemaId: 'wanxiang_t9', itemName: '万象九键'),

  // 键道6 & family
  (packageKey: 'keytao', schemaId: 'keytao', itemName: '键道6'),
  (packageKey: 'keytao', schemaId: 'keytao-dz', itemName: '键道6单字'),
  (packageKey: 'keytao', schemaId: 'keytao-bj', itemName: '键道6并击'),
  (packageKey: 'keytao', schemaId: 'keytao-yjl', itemName: '键道6语句流'),
  (packageKey: 'xmjd', schemaId: 'xmjd6', itemName: '键道6·仰望星空'),
  (packageKey: 'txjx', schemaId: 'txjx', itemName: '天行键'),
  (packageKey: 'snow_jiandao', schemaId: 'snow_jiandao', itemName: '冰雪键道'),

  // Colemak DH
  (packageKey: 'keydo', schemaId: 'keydo', itemName: '键道·我流'),

  // 李氏三拼
  (
    packageKey: 'triple_pinyin_lssp',
    schemaId: 'triple_pinyin_lssp',
    itemName: '李氏三拼',
  ),

  // 注音
  (packageKey: 'bopomofo', schemaId: 'bopomofo', itemName: '注音'),
  (packageKey: 'bopomofo', schemaId: 'bopomofo_tw', itemName: '注音·臺灣正體'),

  // 笔画
  (packageKey: 'local-bundled-stroke', schemaId: 'stroke', itemName: '五笔画'),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_stroke_t9',
    itemName: '九宫格笔画',
  ),

  // 日语
  (packageKey: 'kagiroi', schemaId: 'kagiroi_flick', itemName: 'カギロイ~フリック'),
  (packageKey: 'kagiroi', schemaId: 'kagiroi', itemName: 'カギロイ'),
  (packageKey: 'jaroomaji', schemaId: 'jaroomaji', itemName: '日本語ローマ字'),

  // 标准 26 键 — 主流拼音方案
  (packageKey: 'rime_ice', schemaId: 'rime_ice', itemName: '雾凇拼音'),
  (packageKey: 'rime_frost', schemaId: 'rime_frost', itemName: '白霜拼音'),
  (packageKey: 'rime_mint', schemaId: 'rime_mint', itemName: '薄荷拼音-全拼输入'),
  (
    packageKey: 'rime_mint',
    schemaId: 'rime_mint_flypy',
    itemName: '薄荷拼音-小鹤混输',
  ),
  (packageKey: 'wanxiang', schemaId: 'wanxiang', itemName: '万象拼音'),
  (packageKey: 'wanxiang', schemaId: 'wanxiang_lite', itemName: '万象拼音Lite'),
  (packageKey: 'wanxiang', schemaId: 'wanxiang_pro', itemName: '万象拼音PRO'),
  (packageKey: 'wanxiang', schemaId: 'wanxiang_pure', itemName: '万象拼音Pure'),

  // 双拼 — 雾凇、薄荷、小鹤双拼包
  (packageKey: 'rime_ice', schemaId: 'double_pinyin', itemName: '自然码双拼'),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin',
    itemName: '自然码双拼-薄荷定制',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin',
    itemName: '自然碼雙拼',
  ),
  (
    packageKey: 'rime_ice',
    schemaId: 'double_pinyin_abc',
    itemName: '智能 ABC 双拼',
  ),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin_abc',
    itemName: '智能ABC双拼-薄荷定制',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin_abc',
    itemName: '智能ABC雙拼',
  ),
  (packageKey: 'rime_ice', schemaId: 'double_pinyin_flypy', itemName: '小鹤双拼'),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin_flypy',
    itemName: '小鹤双拼-薄荷定制',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin_flypy',
    itemName: '小鶴雙拼',
  ),
  (packageKey: 'rime_ice', schemaId: 'double_pinyin_mspy', itemName: '微软双拼'),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin_mspy',
    itemName: '微软双拼-薄荷定制',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin_mspy',
    itemName: '微軟雙拼',
  ),
  (packageKey: 'rime_ice', schemaId: 'double_pinyin_sogou', itemName: '搜狗双拼'),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin_sogou',
    itemName: '搜狗双拼-薄荷定制',
  ),
  (
    packageKey: 'rime_ice',
    schemaId: 'double_pinyin_ziguang',
    itemName: '紫光双拼',
  ),
  (
    packageKey: 'rime_mint',
    schemaId: 'double_pinyin_ziguang',
    itemName: '紫光双拼-薄荷定制',
  ),
  (
    packageKey: 'rime_ice',
    schemaId: 'double_pinyin_jiajia',
    itemName: '拼音加加双拼',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin_pyjj',
    itemName: '拼音加加雙拼',
  ),
  (
    packageKey: 'local-rime-flypy',
    schemaId: 'double_pinyin_st',
    itemName: '四通雙拼',
  ),

  // 白霜双拼
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin',
    itemName: '白霜自然码双拼',
  ),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin_abc',
    itemName: '白霜智能ABC双拼',
  ),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin_flypy',
    itemName: '白霜小鹤双拼',
  ),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin_mspy',
    itemName: '白霜微软双拼',
  ),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin_sogou',
    itemName: '白霜搜狗双拼',
  ),
  (
    packageKey: 'rime_frost',
    schemaId: 'rime_frost_double_pinyin_ziguang',
    itemName: '白霜紫光双拼',
  ),

  // 内置朙月拼音
  (
    packageKey: 'local-bundled-luna-pinyin',
    schemaId: 'luna_pinyin',
    itemName: '朙月拼音',
  ),
  (
    packageKey: 'local-bundled-luna-pinyin-simp',
    schemaId: 'luna_pinyin_simp',
    itemName: '朙月拼音·简化字',
  ),
  (
    packageKey: 'local-bundled-luna-quanpin',
    schemaId: 'luna_quanpin',
    itemName: '全拼',
  ),
  (
    packageKey: 'local-bundled-luna-pinyin-fluency',
    schemaId: 'luna_pinyin_fluency',
    itemName: '朙月拼音·语句流',
  ),
  (
    packageKey: 'local-bundled-luna-pinyin-tw',
    schemaId: 'luna_pinyin_tw',
    itemName: '朙月拼音·台湾正体',
  ),

  // 袖珍拼音 & 地球拼音
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'pinyin_simp',
    itemName: '袖珍简化字拼音',
  ),
  (packageKey: 'rime_mint', schemaId: 'terra_pinyin', itemName: '地球拼音-薄荷定制'),
  (packageKey: 'local-rime-wubi06', schemaId: 'terra_pinyin', itemName: '地球拼音'),

  // 五笔
  (packageKey: 'local-rime-wubi86', schemaId: 'wubi86', itemName: '五笔86'),
  (packageKey: 'local-rime-wubi98', schemaId: 'wubi98', itemName: '五笔98'),
  (packageKey: 'local-rime-wubi86', schemaId: 'wubi_pinyin', itemName: '五笔·拼音'),
  (packageKey: 'local-rime-wubi86', schemaId: 'wubi_trad', itemName: '五筆·簡入繁出'),
  (
    packageKey: 'rime_mint',
    schemaId: 'wubi86_jidian',
    itemName: '五笔86-极点五笔',
  ),
  (packageKey: 'rime_mint', schemaId: 'wubi98_mint', itemName: '五笔98-五笔小筑'),
  (packageKey: 'rime_frost', schemaId: 'rime_frost_wubi86', itemName: '白霜五笔86'),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_tygfhzb',
    itemName: '新世紀五筆通規詞庫版(CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_tygfhzb_dz',
    itemName: '新世紀五筆通規單字版(CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_tygfhzb_cjbcq',
    itemName: '新世紀五筆通規詞庫版[出簡不出全](CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_big5',
    itemName: '新世紀五筆大五碼詞庫版(CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_big5_dz',
    itemName: '新世紀五筆大五碼單字版(CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_gb18030-2000_dz',
    itemName: '新世紀五筆GB18030單字版(CNMan)',
  ),
  (
    packageKey: 'local-rime-wubi06',
    schemaId: 'wubi06_unicodecjk',
    itemName: '新世紀五筆超集單字版(CNMan)',
  ),
];

/// One resolved row in `<keyboard> · 推荐方案`.
@immutable
class RecommendedSchemeItem {
  const RecommendedSchemeItem({
    required this.packageKey,
    required this.packageName,
    required this.schemaId,
    required this.itemName,
    required this.installed,
    required this.inUse,
  });

  final String packageKey;
  final String packageName;
  final String schemaId;
  final String itemName;
  final bool installed;
  final bool inUse;

  bool get installable =>
      packageKey.isNotEmpty &&
      (isBundledSchemePackage(packageKey) ||
          packageKey == 'wanxiang' ||
          packageKey == 'easy_en' ||
          schemeAssets.containsKey(packageKey) ||
          recommendedSchemes.containsKey(packageKey) ||
          const {
            'rime_ice',
            'rime_mint',
            'rime_frost',
            'triple_pinyin_lssp',
            'kagiroi',
            'jaroomaji',
            'bopomofo',
          }.contains(packageKey));
}

String _normalizePackageKey(String key) =>
    key.startsWith('builtin/') ? key.substring('builtin/'.length) : key;

/// Package label shown in small text above the scheme item name.
String recommendedPackageLabel(
  AppController controller,
  String packageKey, {
  String? isolatedDisplayName,
}) {
  final normalized = _normalizePackageKey(packageKey);
  if (isBundledSchemePackage(normalized)) return '内置';
  if (normalized == 'xmjd' || normalized == 'xmjd-feiding') {
    return schemes['xmjd']!;
  }
  if (isolatedDisplayName != null && isolatedDisplayName.isNotEmpty) {
    return isolatedDisplayName;
  }
  if (normalized == 'wanxiang') return AppStrings.wanxiang;
  if (controller.rimeAddons[normalized] case final slot?) return slot.title;
  return schemes[normalized] ??
      recommendedSchemes[normalized]?.name ??
      schemeDisplayName(normalized);
}

bool _isPackageInstalled(AppController controller, String packageKey) {
  final normalized = _normalizePackageKey(packageKey);
  if (normalized == 'wanxiang' && controller.wanxiang?.installed == true) {
    return true;
  }
  if (normalized == 'easy_en' && controller.addon?.installed == true) {
    return true;
  }
  if (controller.rimeAddons[normalized]?.installed == true) return true;
  if (controller.isolatedPackages.any(
    (pkg) => _normalizePackageKey(pkg.packageKey) == normalized,
  )) {
    return true;
  }
  if (controller.installedPackages.any(
    (pkg) =>
        _normalizePackageKey(pkg.schemeKey) == normalized && pkg.hasPackageZip,
  )) {
    return true;
  }
  if (controller.activeSchemeDownloaded &&
      _normalizePackageKey(controller.activeSchemeKey) == normalized) {
    return true;
  }
  return false;
}

Map<String, List<SchemaDto>> _installedSchemasByPackage(
  AppController controller,
) {
  final result = <String, List<SchemaDto>>{};
  for (final pkg in controller.isolatedPackages) {
    final key = _normalizePackageKey(pkg.packageKey);
    final list = pkg.active && controller.schemas.isNotEmpty
        ? controller.schemas
        : pkg.schemas;
    result[key] = list;
  }
  final activeKey = _normalizePackageKey(controller.activeSchemeKey);
  if (activeKey.isNotEmpty &&
      controller.schemas.isNotEmpty &&
      !result.containsKey(activeKey)) {
    result[activeKey] = controller.schemas;
  }
  return result;
}

String _displayItemName({
  required String packageKey,
  required String schemaId,
  required String rawName,
}) {
  if (isBundledSchemePackage(packageKey) &&
      schemaId.toLowerCase() == 'stroke' &&
      rawName == '五筆畫') {
    return '五笔画';
  }
  return rawName;
}

/// Resolves all recommended scheme items for [recommendedSchemas] against
/// [controller]'s installed packages and [recommendedSchemeCatalog].
///
/// When a package is installed and provides live schema metadata, the live
/// schema name (matching the phone keyboard menu) is used; otherwise the
/// constant table supplies the name. [targetKeyboardCurrent] controls whether
/// the currently active schema item reports `inUse == true`.
List<RecommendedSchemeItem> resolveRecommendedSchemeItems(
  AppController controller,
  List<String> recommendedSchemas, {
  bool targetKeyboardCurrent = true,
}) {
  if (recommendedSchemas.isEmpty) return const [];

  final installedSchemas = _installedSchemasByPackage(controller);
  final isolatedByKey = {
    for (final pkg in controller.isolatedPackages)
      _normalizePackageKey(pkg.packageKey): pkg,
  };
  final activePkgKey = _normalizePackageKey(
    controller.isolatedPackages
            .where((pkg) => pkg.active)
            .firstOrNull
            ?.packageKey ??
        controller.activeSchemeKey,
  );
  final activeSchemaLower =
      (controller.currentSchemaId ?? activePkgKey).trim().toLowerCase();

  final items = <RecommendedSchemeItem>[];
  final seen = <(String, String)>{};

  void addItem({
    required String packageKey,
    required String schemaId,
    required String fallbackName,
    String? isolatedDisplayName,
  }) {
    final normalizedPkg = _normalizePackageKey(packageKey);
    final lowerSchema = schemaId.trim().toLowerCase();
    if (!seen.add((normalizedPkg, lowerSchema))) return;

    final installed =
        normalizedPkg.isNotEmpty &&
        _isPackageInstalled(controller, normalizedPkg);
    final liveSchema = installedSchemas[normalizedPkg]
        ?.where((s) => s.id.trim().toLowerCase() == lowerSchema)
        .firstOrNull;
    final itemName = _displayItemName(
      packageKey: normalizedPkg,
      schemaId: schemaId,
      rawName: (installed && liveSchema != null && liveSchema.name.isNotEmpty)
          ? liveSchema.name
          : fallbackName,
    );
    final packageName = normalizedPkg.isEmpty
        ? ''
        : recommendedPackageLabel(
            controller,
            normalizedPkg,
            isolatedDisplayName:
                isolatedDisplayName ??
                isolatedByKey[normalizedPkg]?.displayName,
          );
    final isSchemaActive =
        installed &&
        controller.activeSchemeDownloaded &&
        activePkgKey == normalizedPkg &&
        activeSchemaLower == lowerSchema;
    items.add(
      RecommendedSchemeItem(
        packageKey: normalizedPkg,
        packageName: packageName,
        schemaId: liveSchema?.id ?? schemaId,
        itemName: itemName,
        installed: installed,
        inUse: targetKeyboardCurrent && isSchemaActive,
      ),
    );
  }

  for (final rawId in recommendedSchemas) {
    final schemaId = rawId.trim();
    if (schemaId.isEmpty) continue;
    final lower = schemaId.toLowerCase();
    var matchedAny = false;

    for (final entry in recommendedSchemeCatalog) {
      if (entry.schemaId.toLowerCase() != lower) continue;
      matchedAny = true;
      // 星猫键道 shares one catalog entry between xmjd and xmjd-feiding.
      var pkgKey = entry.packageKey;
      if (pkgKey == 'xmjd' &&
          !_isPackageInstalled(controller, 'xmjd') &&
          _isPackageInstalled(controller, 'xmjd-feiding')) {
        pkgKey = 'xmjd-feiding';
      }
      addItem(
        packageKey: pkgKey,
        schemaId: entry.schemaId,
        fallbackName: entry.itemName,
      );
    }

    // Also pick up any installed package that carries this schema id (e.g. a
    // local/custom package or an additional package that ships the schema).
    for (final MapEntry(key: pkgKey, value: list) in installedSchemas.entries) {
      final found = list
          .where((s) => s.id.trim().toLowerCase() == lower)
          .firstOrNull;
      if (found == null) continue;
      matchedAny = true;
      addItem(
        packageKey: pkgKey,
        schemaId: found.id,
        fallbackName: found.name.isNotEmpty ? found.name : found.id,
        isolatedDisplayName: isolatedByKey[pkgKey]?.displayName,
      );
    }

    if (!matchedAny) {
      addItem(packageKey: '', schemaId: schemaId, fallbackName: schemaId);
    }
  }

  return items;
}

/// Formats the one-line summary shown on a keyboard card, e.g.
/// `推荐用于：九键拼音、中文九键 等 5 项` or `推荐用于：カギロイ~フリック`.
String formatRecommendedSummary(List<RecommendedSchemeItem> items) {
  if (items.isEmpty) return '';
  if (items.length == 1) return '推荐用于：${items.first.itemName}';
  if (items.length == 2) {
    if (items[0].itemName == items[1].itemName) {
      return '推荐用于：${items[0].itemName} 等 2 项';
    }
    return '推荐用于：${items[0].itemName}、${items[1].itemName}';
  }
  final preview = <String>[];
  for (final item in items) {
    if (!preview.contains(item.itemName)) {
      preview.add(item.itemName);
      if (preview.length == 2) break;
    }
  }
  return '推荐用于：${preview.join('、')} 等 ${items.length} 项';
}
