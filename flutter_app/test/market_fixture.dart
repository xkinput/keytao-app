import 'dart:async';
import 'dart:convert';

import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';

import 'skin_fixture.dart';

/// A single seeded catalog item with its backing local theme or keyboard id
/// so [MarketCore] can synthesize resolved previews and local imports.
class MarketSeedItem {
  const MarketSeedItem({
    required this.item,
    this.backingThemeId,
    this.backingKeyboardId,
    this.broken = false,
  });

  final MarketItemDto item;
  final String? backingThemeId;
  final String? backingKeyboardId;
  final bool broken;
}

/// Deterministic 64-hex hash derived from an opaque tag.
String marketHash(String tag) {
  final bytes = utf8.encode(tag);
  final buf = StringBuffer();
  for (var i = 0; i < 32; i++) {
    final v = (bytes[i % bytes.length] * 31 + i * 17) & 0xff;
    buf.write(v.toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

MarketItemDto makeMarketTheme({
  required String id,
  required String name,
  required String authorId,
  required String authorName,
  String description = '',
  int formatVersion = 3,
  String publishedAt = '2026-12-27',
}) => MarketItemDto(
  id: id,
  kind: MarketKindDto.theme,
  name: name,
  description: description,
  author: MarketAuthorDto(id: authorId, name: authorName),
  formatVersion: formatVersion,
  contentHash: marketHash('theme:$id'),
  contentBytes: BigInt.from(2048),
  publishedAt: publishedAt,
);

MarketItemDto makeMarketKeyboard({
  required String id,
  required String name,
  required String authorId,
  required String authorName,
  String description = '',
  int formatVersion = 2,
  String publishedAt = '2026-12-27',
}) => MarketItemDto(
  id: id,
  kind: MarketKindDto.keyboard,
  name: name,
  description: description,
  author: MarketAuthorDto(id: authorId, name: authorName),
  formatVersion: formatVersion,
  contentHash: marketHash('keyboard:$id'),
  contentBytes: BigInt.from(4096),
  publishedAt: publishedAt,
);

/// Prototype catalog matching `.agent-runs/redesign/parity/market-states.md`.
List<MarketSeedItem> prototypeThemeSeeds() => [
  MarketSeedItem(
    backingThemeId: 'keytao.celadon',
    item: makeMarketTheme(
      id: 't-01',
      name: '青瓷微雨',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '偏冷调青瓷配色，浅色通透、深色耐看，适合长时间文字录入。',
      publishedAt: '2026-12-27',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.night-watch',
    item: makeMarketTheme(
      id: 't-02',
      name: '琥珀夜航',
      authorId: 'a-nan',
      authorName: '南风知意',
      description: '深蓝底配暖琥珀高亮，夜间码字不刺眼。',
      publishedAt: '2026-12-26',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.art-ink',
    item: makeMarketTheme(
      id: 't-03',
      name: '雾竹烟雨',
      authorId: 'a-yan',
      authorName: '砚台',
      description: '内置水墨雾竹配柔和青灰键帽，保留清晰对比度。',
      publishedAt: '2026-12-25',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.sakura-plum',
    item: makeMarketTheme(
      id: 't-04',
      name: '早樱微醺',
      authorId: 'a-bai',
      authorName: '白露未晞',
      description: '淡粉梅色系，圆润键角，深色模式自动转为绛紫调。',
      publishedAt: '2026-12-24',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.paper-ink',
    item: makeMarketTheme(
      id: 't-05',
      name: '旧纸松烟',
      authorId: 'a-zhu',
      authorName: '竹影清风',
      description: '宣纸米色竖排候选，仿古籍印刷观感。',
      publishedAt: '2026-12-23',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.sea-salt',
    item: makeMarketTheme(
      id: 't-06',
      name: '海盐气泡',
      authorId: 'a-wei',
      authorName: '微澜',
      description: '清透蓝白玻璃质感，大圆角候选中英区分明显。',
      publishedAt: '2026-12-22',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.aurora',
    item: makeMarketTheme(
      id: 't-07',
      name: '北境极光',
      authorId: 'a-bei',
      authorName: '北辰',
      description: '柔紫液态玻璃，注释置于词条下方，层次分明。',
      publishedAt: '2026-12-21',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.keycap-latte',
    item: makeMarketTheme(
      id: 't-08',
      name: '热拿铁键帽',
      authorId: 'a-shi',
      authorName: '拾光',
      description: '复古机械键帽立体阴影，暖棕咖配色。',
      publishedAt: '2026-12-20',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.art-tide',
    item: makeMarketTheme(
      id: 't-09',
      name: '深海潮汐',
      authorId: 'a-yun',
      authorName: '云端客',
      description: '内置靛蓝潮汐配青碧高亮，昼夜两套色调独立调校。',
      publishedAt: '2026-12-19',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.dunhuang',
    item: makeMarketTheme(
      id: 't-10',
      name: '莫高飞天',
      authorId: 'a-shan',
      authorName: '山月',
      description: '敦煌岩彩暖金与石青撞色，带细颗粒纸纹。',
      publishedAt: '2026-12-18',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.candy-pill',
    item: makeMarketTheme(
      id: 't-11',
      name: '薄荷糖果胶囊',
      authorId: 'a-ban',
      authorName: '半夏',
      description: '胶囊圆角按键配薄荷绿回车，轻快明朗。',
      publishedAt: '2026-12-17',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.eink',
    item: makeMarketTheme(
      id: 't-12',
      name: '水墨阅读器高对比度极简清晰护眼版',
      authorId: 'a-anon',
      authorName: '键友',
      description: '仿电子纸黑白低干扰排版，无多余阴影与渐变。',
      publishedAt: '2026-12-16',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.cinnabar',
    item: makeMarketTheme(
      id: 't-13',
      name: '朱砂印泥',
      authorId: 'a-qing',
      authorName: '青禾',
      description: '传统朱砂红高亮，配素雅浅灰底。',
      publishedAt: '2026-12-15',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.nebula',
    item: makeMarketTheme(
      id: 't-14',
      name: '深空星云',
      authorId: 'a-zhi',
      authorName: '知秋',
      description: '三色渐变底配点阵纹理，深色模式偏极夜紫。',
      publishedAt: '2026-12-14',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.terminal',
    item: makeMarketTheme(
      id: 't-15',
      name: '琥珀终端机',
      authorId: 'a-su',
      authorName: '苏叶',
      description: '等宽字体配复古扫描线，深色切换荧光绿终端。',
      publishedAt: '2026-12-13',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.qinghua',
    item: makeMarketTheme(
      id: 't-16',
      name: '青花釉里',
      authorId: 'a-wu',
      authorName: '雾里看花',
      description: '钴蓝配素白瓷面，清爽利落。',
      publishedAt: '2026-12-12',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.sunset',
    item: makeMarketTheme(
      id: 't-17',
      name: '橘海余晖',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '晚霞渐变背景，暖橘与玫红过渡自然。',
      formatVersion: 4,
      publishedAt: '2026-12-11',
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.frosted-glass',
    item: makeMarketTheme(
      id: 't-18',
      name: '霜雪毛玻璃',
      authorId: 'a-nan',
      authorName: '南风知意',
      description: '经典磨砂玻璃半透明面板，适配任意桌面壁纸。',
      publishedAt: '2026-12-10',
    ),
  ),
];

List<MarketSeedItem> prototypeKeyboardSeeds() => [
  MarketSeedItem(
    backingKeyboardId: 'keytao.keytao30',
    item: makeMarketKeyboard(
      id: 'k-01',
      name: '键道分号高频滑键版',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '保留分号与斜杠编码键，优化上滑光标与剪贴板编辑手势。',
      publishedAt: '2026-12-27',
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.keydo30',
    item: makeMarketKeyboard(
      id: 'k-02',
      name: '我流 Colemak 舒手排布',
      authorId: 'a-bei',
      authorName: '北辰',
      description: '基于 Colemak-DH 的 30 键音形布局，高频键集中在主行。',
      publishedAt: '2026-12-25',
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.lssp_3x5',
    item: makeMarketKeyboard(
      id: 'k-03',
      name: '三拼十五宫格速录',
      authorId: 'a-qing',
      authorName: '青禾',
      description: '大键面十五宫格，内置顶部数字行与左侧快捷标点栏。',
      publishedAt: '2026-12-23',
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.pinyin9',
    item: makeMarketKeyboard(
      id: 'k-04',
      name: '单手九键清爽版',
      authorId: 'a-ban',
      authorName: '半夏',
      description: '精简九宫格拼音排布，左侧常驻高频中文标点，适合单手拇指输入。',
      publishedAt: '2026-12-21',
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.lssp_4x4',
    item: makeMarketKeyboard(
      id: 'k-05',
      name: '十六宫格宽键布局',
      authorId: 'a-shi',
      authorName: '拾光',
      description: '4×4 宽大按键减少误触，兼顾全拼与三拼习惯。',
      publishedAt: '2026-12-19',
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.keytao26',
    item: makeMarketKeyboard(
      id: 'k-06',
      name: '键道标准 26 键助记版',
      authorId: 'a-anon',
      authorName: '键友',
      description: '标准 QWERTY 排布配键道6 完整音形助记，方便新手上手。',
      formatVersion: 3,
      publishedAt: '2026-12-17',
    ),
  ),
];

/// In-memory mock of the Rust core + online market bridge for widget and
/// screenshot tests.
class MarketCore extends SkinCore {
  MarketCore({
    List<MarketSeedItem>? themeSeeds,
    List<MarketSeedItem>? keyboardSeeds,
    this.pageSize = 12,
  }) : themeSeeds = themeSeeds ?? prototypeThemeSeeds(),
       keyboardSeeds = keyboardSeeds ?? prototypeKeyboardSeeds();

  final List<MarketSeedItem> themeSeeds;
  final List<MarketSeedItem> keyboardSeeds;
  int pageSize;

  final Map<String, InstalledMarketItemDto> installed = {};
  final Set<String> blockedAuthors = {};
  final List<({String id, MarketReportReasonDto reason, String? detail})>
  reports = [];
  final List<({MarketKindDto kind, String? query, String? cursor})> listCalls =
      [];
  final List<String> loadCalls = [];
  final List<String> appliedKeyboards = [];
  final List<KeyboardSummaryDto> localKeyboards = [];

  int activeLoads = 0;
  int peakActiveLoads = 0;

  bool offline = false;
  bool failNextPage = false;
  bool failInstall = false;
  String? failingInstallId;
  MarketErrorDto? listError;

  /// Optional custom hooks for race-condition / concurrency / slow-load tests.
  Future<MarketListPageDto> Function(
    MarketKindDto kind,
    String? query,
    String? cursor,
  )?
  onList;
  Future<MarketLoadedItemDto> Function(MarketItemDto item)? onLoad;
  Future<MarketInstallResultDto> Function(MarketItemDto item)? onInstall;

  /// Seeds a downloaded theme directly into the local theme store and installed map.
  SkinTheme seedInstalledTheme(String marketId, {bool active = false}) {
    final seed = themeSeeds.firstWhere((s) => s.item.id == marketId);
    final base = find(seed.backingThemeId ?? 'keytao.celadon');
    final copy = fork(base, name: seed.item.name);
    installed[marketId] = InstalledMarketItemDto(
      kind: MarketKindDto.theme,
      localId: copy.id,
      contentHash: seed.item.contentHash,
    );
    if (active) current = copy.id;
    return copy;
  }

  /// Seeds a downloaded keyboard into [localKeyboards] and [installed].
  KeyboardSummaryDto seedInstalledKeyboard(
    String marketId,
    List<KeyboardSummaryDto> templates, {
    bool active = false,
  }) {
    final seed = keyboardSeeds.firstWhere((s) => s.item.id == marketId);
    final tmpl = templates.firstWhere(
      (k) => k.id == seed.backingKeyboardId,
      orElse: () => templates.first,
    );
    final localId = 'custom.mkt.$marketId';
    if (active) {
      for (var i = 0; i < localKeyboards.length; i++) {
        localKeyboards[i] = _withCurrent(localKeyboards[i], false);
      }
    }
    final created = KeyboardSummaryDto(
      id: localId,
      name: seed.item.name,
      description: seed.item.description,
      builtIn: false,
      current: active,
      hasMnemonics: tmpl.hasMnemonics,
      recommendedSchemas: const [],
      previewLayoutJson: tmpl.previewLayoutJson,
    );
    localKeyboards
      ..removeWhere((k) => k.id == localId)
      ..add(created);
    installed[marketId] = InstalledMarketItemDto(
      kind: MarketKindDto.keyboard,
      localId: localId,
      contentHash: seed.item.contentHash,
    );
    return created;
  }

  /// Removes a theme locally (simulating user deleting it on 皮肤与键盘).
  void deleteLocalTheme(String localId) {
    themes.removeWhere((t) => t.id == localId);
    if (current == localId) current = 'keytao.standard';
  }

  /// Removes a keyboard locally (simulating user deleting it on 键盘方案).
  void deleteLocalKeyboard(String localId) {
    localKeyboards.removeWhere((k) => k.id == localId);
  }

  /// Withdraws an item from the server catalog without touching local stores.
  void withdrawFromServer(String marketId) {
    themeSeeds.removeWhere((s) => s.item.id == marketId);
    keyboardSeeds.removeWhere((s) => s.item.id == marketId);
  }

  static KeyboardSummaryDto _withCurrent(KeyboardSummaryDto k, bool current) =>
      KeyboardSummaryDto(
        id: k.id,
        name: k.name,
        description: k.description,
        builtIn: k.builtIn,
        current: current,
        hasMnemonics: k.hasMnemonics,
        recommendedSchemas: k.recommendedSchemas,
        previewLayoutJson: k.previewLayoutJson,
      );

  MarketSeedItem? _findSeed(String id) {
    for (final s in themeSeeds) {
      if (s.item.id == id) return s;
    }
    for (final s in keyboardSeeds) {
      if (s.item.id == id) return s;
    }
    return null;
  }

  Future<MarketListPageDto> _defaultList(
    MarketKindDto kind,
    String? query,
    String? cursor,
  ) async {
    if (listError != null) throw listError!;
    if (offline) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );
    }
    if (cursor != null && failNextPage) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.unavailable,
        message: '加载下一页失败',
      );
    }
    final source = kind == MarketKindDto.theme ? themeSeeds : keyboardSeeds;
    final q = (query ?? '').trim().toLowerCase();
    final filtered = [
      for (final seed in source)
        if (!blockedAuthors.contains(seed.item.author.id) &&
            (q.isEmpty || seed.item.name.toLowerCase().contains(q)))
          seed.item,
    ];
    final offset = cursor == null ? 0 : (int.tryParse(cursor) ?? 0);
    final end = (offset + pageSize).clamp(0, filtered.length);
    final items = offset >= filtered.length
        ? <MarketItemDto>[]
        : filtered.sublist(offset, end);
    final nextCursor = end < filtered.length ? '$end' : null;
    return MarketListPageDto(items: items, nextCursor: nextCursor);
  }

  Future<MarketLoadedItemDto> _defaultLoad(MarketItemDto item) async {
    final seed = _findSeed(item.id);
    if (seed?.broken == true) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.invalid,
        message: '内容解析失败',
      );
    }
    if (offline) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );
    }
    if (item.kind == MarketKindDto.theme) {
      if (item.formatVersion > 3) {
        throw const MarketErrorDto(
          code: MarketErrorCodeDto.needsAppUpdate,
          message: '需要更新 App',
        );
      }
      final backing = find(seed?.backingThemeId ?? 'keytao.celadon');
      Map<String, dynamic> withFont(Map<String, dynamic> raw) {
        final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
        final font = copy['font'];
        if (font is Map && font['effectiveFamily'] == null) {
          font['effectiveFamily'] = 'packages/forui/Inter';
        }
        return copy;
      }
      return MarketLoadedItemDto(
        kind: MarketKindDto.theme,
        contentHash: item.contentHash,
        fromCache: false,
        lightPreviewJson: jsonEncode(withFont(backing.looks['light'])),
        darkPreviewJson: jsonEncode(withFont(backing.looks['dark'])),
      );
    } else {
      if (item.formatVersion > 2) {
        throw const MarketErrorDto(
          code: MarketErrorCodeDto.needsAppUpdate,
          message: '需要更新 App',
        );
      }
      final boardId = seed?.backingKeyboardId ?? 'keytao.keytao30';
      final match = localKeyboards.where((k) => k.id == boardId).firstOrNull ??
          localKeyboards.first;
      return MarketLoadedItemDto(
        kind: MarketKindDto.keyboard,
        contentHash: item.contentHash,
        fromCache: false,
        keyboardPreview: KeyboardImportPreviewDto(
          id: boardId,
          name: item.name,
          suggestedId: 'custom.mkt.${item.id}',
          suggestedName: item.name,
          conflict: false,
          builtInConflict: false,
          hasMnemonics: match.hasMnemonics,
          warnings: const [],
          previewLayoutJson: match.previewLayoutJson,
        ),
      );
    }
  }

  Future<MarketInstallResultDto> _defaultInstall(MarketItemDto item) async {
    if (offline) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );
    }
    if (failInstall || failingInstallId == item.id) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.unavailable,
        message: '下载失败',
      );
    }
    final seed = _findSeed(item.id);
    if (item.kind == MarketKindDto.theme) {
      final base = find(seed?.backingThemeId ?? 'keytao.celadon');
      final copy = fork(base, name: item.name);
      installed[item.id] = InstalledMarketItemDto(
        kind: MarketKindDto.theme,
        localId: copy.id,
        contentHash: item.contentHash,
      );
      return MarketInstallResultDto(
        itemId: item.id,
        kind: MarketKindDto.theme,
        localId: copy.id,
        localName: copy.name,
        disposition: 'imported',
        contentHash: item.contentHash,
        warnings: const [],
      );
    } else {
      final boardId = seed?.backingKeyboardId ?? 'keytao.keytao30';
      final tmpl = localKeyboards.where((k) => k.id == boardId).firstOrNull ??
          localKeyboards.first;
      final localId = 'custom.mkt.${item.id}';
      final created = KeyboardSummaryDto(
        id: localId,
        name: item.name,
        description: item.description,
        builtIn: false,
        current: false,
        hasMnemonics: tmpl.hasMnemonics,
        recommendedSchemas: const [],
        previewLayoutJson: tmpl.previewLayoutJson,
      );
      localKeyboards
        ..removeWhere((k) => k.id == localId)
        ..add(created);
      installed[item.id] = InstalledMarketItemDto(
        kind: MarketKindDto.keyboard,
        localId: localId,
        contentHash: item.contentHash,
      );
      return MarketInstallResultDto(
        itemId: item.id,
        kind: MarketKindDto.keyboard,
        localId: localId,
        localName: created.name,
        disposition: 'imported',
        contentHash: item.contentHash,
        warnings: const [],
      );
    }
  }

  Map<String, InstalledMarketItemDto> _liveInstalled() {
    final themeIds = {for (final t in themes) t.id};
    final keyboardIds = {for (final k in localKeyboards) k.id};
    return {
      for (final entry in installed.entries)
        if (entry.value.kind == MarketKindDto.theme
            ? themeIds.contains(entry.value.localId)
            : keyboardIds.isEmpty || keyboardIds.contains(entry.value.localId))
          entry.key: entry.value,
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final args = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiMarketMarketList:
        final kind = args[#kind] as MarketKindDto;
        final query = args[#query] as String?;
        final cursor = args[#cursor] as String?;
        listCalls.add((kind: kind, query: query, cursor: cursor));
        return onList != null
            ? onList!(kind, query, cursor)
            : _defaultList(kind, query, cursor);
      case #crateApiMarketMarketLoad:
        final item = args[#item] as MarketItemDto;
        loadCalls.add(item.id);
        activeLoads++;
        if (activeLoads > peakActiveLoads) peakActiveLoads = activeLoads;
        final future = onLoad != null ? onLoad!(item) : _defaultLoad(item);
        return future.whenComplete(() => activeLoads--);
      case #crateApiMarketMarketInstall:
        final item = args[#item] as MarketItemDto;
        return onInstall != null ? onInstall!(item) : _defaultInstall(item);
      case #crateApiMarketMarketInstalledItems:
        return Future.value(_liveInstalled());
      case #crateApiMarketMarketBlockedAuthors:
        return Future.value(blockedAuthors.toList());
      case #crateApiMarketMarketBlockAuthor:
        blockedAuthors.add(args[#authorId] as String);
        return Future<void>.value();
      case #crateApiMarketMarketUnblockAuthor:
        blockedAuthors.remove(args[#authorId] as String);
        return Future<void>.value();
      case #crateApiMarketMarketReport:
        reports.add((
          id: args[#id] as String,
          reason: args[#reason] as MarketReportReasonDto,
          detail: args[#detail] as String?,
        ));
        return Future<void>.value();
      case #crateApiCoreGetKeyboardLibrary:
        return Future.value(List<KeyboardSummaryDto>.of(localKeyboards));
      case #crateApiCoreGetRecommendedKeyboardForSchema:
        return Future<KeyboardSummaryDto?>.value(null);
      case #crateApiCoreApplyKeyboard:
        final id = args[#id] as String;
        appliedKeyboards.add(id);
        KeyboardSummaryDto? applied;
        for (var i = 0; i < localKeyboards.length; i++) {
          final updated = _withCurrent(
            localKeyboards[i],
            localKeyboards[i].id == id,
          );
          localKeyboards[i] = updated;
          if (updated.id == id) applied = updated;
        }
        return Future.value(applied ?? localKeyboards.first);
    }
    return super.noSuchMethod(invocation);
  }
}

/// Controller paired with [MarketCore], seeding local keyboards automatically
/// so both theme and keyboard browse/install/apply flows work end to end.
class MarketController extends SkinController {
  MarketController(super.platform, MarketCore super.core, {super.userRoot})
    : marketCore = core {
    if (marketCore.localKeyboards.isEmpty) {
      marketCore.localKeyboards.addAll(keyboards);
    } else {
      keyboards = List<KeyboardSummaryDto>.of(marketCore.localKeyboards);
    }
  }

  final MarketCore marketCore;
}
