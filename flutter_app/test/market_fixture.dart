import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';

import 'screenshots/shots.dart';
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
  String? contentHash,
  int downloadCount = 0,
  int likeCount = 0,
}) => MarketItemDto(
  id: id,
  kind: MarketKindDto.theme,
  name: name,
  description: description,
  author: MarketAuthorDto(id: authorId, name: authorName),
  formatVersion: formatVersion,
  contentHash: contentHash ?? marketHash('theme:$id'),
  contentBytes: BigInt.from(2048),
  publishedAt: publishedAt,
  downloadCount: downloadCount,
  likeCount: likeCount,
);

MarketItemDto makeMarketKeyboard({
  required String id,
  required String name,
  required String authorId,
  required String authorName,
  String description = '',
  int formatVersion = 2,
  String publishedAt = '2026-12-27',
  int downloadCount = 0,
  int likeCount = 0,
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
  downloadCount: downloadCount,
  likeCount: likeCount,
);

/// Prototype catalog matching `.agent-runs/redesign/parity/market-states.md`
/// and `.agent-runs/redesign/market-stats/make.py`.
List<MarketSeedItem> prototypeThemeSeeds() => [
  MarketSeedItem(
    backingThemeId: 'keytao.peach',
    item: makeMarketTheme(
      id: 't-01',
      name: '青瓷微雨',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '偏冷调青瓷配色，浅色通透、深色耐看，适合长时间文字录入。',
      publishedAt: '2026-12-27',
      downloadCount: 2316,
      likeCount: 418,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.keycap',
    item: makeMarketTheme(
      id: 't-02',
      name: '琥珀夜航',
      authorId: 'a-nan',
      authorName: '南风知意',
      description: '深蓝底配暖琥珀高亮，夜间码字不刺眼。',
      publishedAt: '2026-12-26',
      downloadCount: 1874,
      likeCount: 265,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.ridge',
    item: makeMarketTheme(
      id: 't-03',
      name: '雾竹烟雨',
      authorId: 'a-yan',
      authorName: '砚台',
      description: '内置水墨雾竹配柔和青灰键帽，保留清晰对比度。',
      publishedAt: '2026-12-25',
      downloadCount: 1530,
      likeCount: 502,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.peach',
    item: makeMarketTheme(
      id: 't-04',
      name: '早樱微醺',
      authorId: 'a-bai',
      authorName: '白露未晞',
      description: '淡粉梅色系，圆润键角，深色模式自动转为绛紫调。',
      publishedAt: '2026-12-24',
      downloadCount: 1206,
      likeCount: 331,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.blank',
    item: makeMarketTheme(
      id: 't-05',
      name: '旧纸松烟',
      authorId: 'a-zhu',
      authorName: '竹影清风',
      description: '宣纸米色竖排候选，仿古籍印刷观感。',
      publishedAt: '2026-12-23',
      downloadCount: 874,
      likeCount: 96,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.sky',
    item: makeMarketTheme(
      id: 't-06',
      name: '海盐气泡',
      authorId: 'a-wei',
      authorName: '微澜',
      description: '清透蓝白玻璃质感，大圆角候选中英区分明显。',
      publishedAt: '2026-12-22',
      downloadCount: 652,
      likeCount: 143,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.flow',
    item: makeMarketTheme(
      id: 't-07',
      name: '北境极光',
      authorId: 'a-bei',
      authorName: '北辰',
      description: '柔紫液态玻璃，注释置于词条下方，层次分明。',
      publishedAt: '2026-12-21',
      downloadCount: 431,
      likeCount: 88,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.keycap',
    item: makeMarketTheme(
      id: 't-08',
      name: '热拿铁键帽',
      authorId: 'a-shi',
      authorName: '拾光',
      description: '复古机械键帽立体阴影，暖棕咖配色。',
      publishedAt: '2026-12-20',
      downloadCount: 207,
      likeCount: 64,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.sky',
    item: makeMarketTheme(
      id: 't-09',
      name: '深海潮汐',
      authorId: 'a-yun',
      authorName: '云端客',
      description: '内置靛蓝潮汐配青碧高亮，昼夜两套色调独立调校。',
      publishedAt: '2026-12-19',
      downloadCount: 190,
      likeCount: 52,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.ridge',
    item: makeMarketTheme(
      id: 't-10',
      name: '莫高飞天',
      authorId: 'a-shan',
      authorName: '山月',
      description: '敦煌岩彩暖金与石青撞色，带细颗粒纸纹。',
      publishedAt: '2026-12-18',
      downloadCount: 175,
      likeCount: 49,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.peach',
    item: makeMarketTheme(
      id: 't-11',
      name: '薄荷糖果胶囊',
      authorId: 'a-ban',
      authorName: '半夏',
      description: '胶囊圆角按键配薄荷绿回车，轻快明朗。',
      publishedAt: '2026-12-17',
      downloadCount: 160,
      likeCount: 41,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.blank',
    item: makeMarketTheme(
      id: 't-12',
      name: '水墨阅读器高对比度极简清晰护眼版',
      authorId: 'a-anon',
      authorName: '键友',
      description: '仿电子纸黑白低干扰排版，无多余阴影与渐变。',
      publishedAt: '2026-12-16',
      downloadCount: 145,
      likeCount: 38,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.keycap',
    item: makeMarketTheme(
      id: 't-13',
      name: '朱砂印泥',
      authorId: 'a-qing',
      authorName: '青禾',
      description: '传统朱砂红高亮，配素雅浅灰底。',
      publishedAt: '2026-12-15',
      downloadCount: 130,
      likeCount: 35,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.flow',
    item: makeMarketTheme(
      id: 't-14',
      name: '深空星云',
      authorId: 'a-zhi',
      authorName: '知秋',
      description: '三色渐变底配点阵纹理，深色模式偏极夜紫。',
      publishedAt: '2026-12-14',
      downloadCount: 115,
      likeCount: 30,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.phosphor',
    item: makeMarketTheme(
      id: 't-15',
      name: '琥珀终端机',
      authorId: 'a-su',
      authorName: '苏叶',
      description: '等宽字体配复古扫描线，深色切换荧光绿终端。',
      publishedAt: '2026-12-13',
      downloadCount: 100,
      likeCount: 24,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.leaves',
    item: makeMarketTheme(
      id: 't-16',
      name: '青花釉里',
      authorId: 'a-wu',
      authorName: '雾里看花',
      description: '钴蓝配素白瓷面，清爽利落。',
      publishedAt: '2026-12-12',
      downloadCount: 85,
      likeCount: 19,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.peach',
    item: makeMarketTheme(
      id: 't-17',
      name: '橘海余晖',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '晚霞渐变背景，暖橘与玫红过渡自然。',
      formatVersion: 4,
      publishedAt: '2026-12-11',
      downloadCount: 70,
      likeCount: 15,
    ),
  ),
  MarketSeedItem(
    backingThemeId: 'keytao.liquid-glass',
    item: makeMarketTheme(
      id: 't-18',
      name: '霜雪毛玻璃',
      authorId: 'a-nan',
      authorName: '南风知意',
      description: '经典磨砂玻璃半透明面板，适配任意桌面壁纸。',
      publishedAt: '2026-12-10',
      downloadCount: 55,
      likeCount: 12,
    ),
  ),
];

List<MarketSeedItem> prototypeKeyboardSeeds() => [
  MarketSeedItem(
    backingKeyboardId: 'keytao.keytao26',
    item: makeMarketKeyboard(
      id: 'k-01',
      name: '键道分号高频滑键版',
      authorId: 'a-lin',
      authorName: '林间松',
      description: '保留分号与斜杠编码键，优化上滑光标与剪贴板编辑手势。',
      publishedAt: '2026-12-27',
      downloadCount: 1640,
      likeCount: 280,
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
      downloadCount: 1120,
      likeCount: 390,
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
      downloadCount: 930,
      likeCount: 175,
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
      downloadCount: 740,
      likeCount: 120,
    ),
  ),
  MarketSeedItem(
    backingKeyboardId: 'keytao.lssp_3x5',
    item: makeMarketKeyboard(
      id: 'k-05',
      name: '十六宫格宽键布局',
      authorId: 'a-shi',
      authorName: '拾光',
      description: '4×4 宽大按键减少误触，兼顾全拼与三拼习惯。',
      publishedAt: '2026-12-19',
      downloadCount: 520,
      likeCount: 95,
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
      downloadCount: 310,
      likeCount: 44,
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
  final List<
    ({MarketKindDto kind, String? query, String? cursor, MarketSortDto? sort})
  >
  listCalls = [];
  final List<String> loadCalls = [];
  final List<String> downloadReportCalls = [];
  final List<({String id, bool liked, bool reportDownloadFirst})> likeCalls =
      [];
  int marksCalls = 0;
  int mineCalls = 0;
  final List<String> appliedKeyboards = [];
  final List<KeyboardSummaryDto> localKeyboards = [];
  AccountUserDto? account;
  final Map<String, bool> marks = {};
  final List<MarketItemDto> mineItems = [];
  final Map<String, ({int downloadCount, int likeCount})> serverCounts = {};

  int activeLoads = 0;
  int peakActiveLoads = 0;
  int activeLikes = 0;
  int peakActiveLikes = 0;

  bool offline = false;
  bool statsSupported = true;
  bool failNextPage = false;
  bool failInstall = false;
  String? failingInstallId;
  Object? listError;
  Object? reportError;
  Object? installError;
  Object? blockError;
  Object? downloadReportError;
  Object? likeError;
  Object? marksError;
  Object? mineError;
  Completer<void>? keyboardLibraryHold;

  /// Optional custom hooks for race-condition / concurrency / slow-load tests.
  Future<MarketListPageDto> Function(
    MarketKindDto kind,
    String? query,
    String? cursor,
  )?
  onList;
  Future<MarketListPageDto> Function(
    MarketKindDto kind,
    String? query,
    String? cursor,
    MarketSortDto? sort,
  )?
  onListSorted;
  Future<MarketItemStatsDto> Function(String id)? onRecordDownload;
  Future<MarketItemStatsDto> Function(
    String id,
    bool liked,
    bool reportDownloadFirst,
  )?
  onSetLike;
  Future<MarketLoadedItemDto> Function(MarketItemDto item)? onLoad;
  Future<MarketInstallResultDto> Function(MarketItemDto item)? onInstall;
  Future<List<KeyboardSummaryDto>> Function()? onGetKeyboardLibrary;

  /// Seeds a downloaded theme directly into the local theme store and installed map.
  SkinTheme seedInstalledTheme(String marketId, {bool active = false}) {
    final seed = themeSeeds.firstWhere((s) => s.item.id == marketId);
    final base = this.find(seed.backingThemeId ?? 'keytao.peach');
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
    if (current == localId) current = 'keytao.blank';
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

  ({int downloadCount, int likeCount}) _countsFor(MarketItemDto item) {
    final override = serverCounts[item.id];
    if (override != null) return override;
    return (downloadCount: item.downloadCount, likeCount: item.likeCount);
  }

  MarketItemDto _withLiveCounts(MarketItemDto item) {
    if (!statsSupported) {
      return MarketItemDto(
        id: item.id,
        kind: item.kind,
        name: item.name,
        description: item.description,
        author: item.author,
        formatVersion: item.formatVersion,
        contentHash: item.contentHash,
        contentBytes: item.contentBytes,
        publishedAt: item.publishedAt,
        downloadCount: 0,
        likeCount: 0,
        status: item.status,
        note: item.note,
      );
    }
    final c = _countsFor(item);
    if (c.downloadCount == item.downloadCount && c.likeCount == item.likeCount) {
      return item;
    }
    return MarketItemDto(
      id: item.id,
      kind: item.kind,
      name: item.name,
      description: item.description,
      author: item.author,
      formatVersion: item.formatVersion,
      contentHash: item.contentHash,
      contentBytes: item.contentBytes,
      publishedAt: item.publishedAt,
      downloadCount: c.downloadCount,
      likeCount: c.likeCount,
      status: item.status,
      note: item.note,
    );
  }

  Future<MarketListPageDto> _defaultList(
    MarketKindDto kind,
    String? query,
    String? cursor,
    MarketSortDto? sort,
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
          _withLiveCounts(seed.item),
    ];
    final effectiveSort = sort ?? MarketSortDto.downloads;
    if (statsSupported) {
      filtered.sort((a, b) {
        final primary = switch (effectiveSort) {
          MarketSortDto.downloads => b.downloadCount.compareTo(a.downloadCount),
          MarketSortDto.likes => b.likeCount.compareTo(a.likeCount),
          MarketSortDto.newest => b.publishedAt.compareTo(a.publishedAt),
        };
        if (primary != 0) return primary;
        final byDate = b.publishedAt.compareTo(a.publishedAt);
        if (byDate != 0) return byDate;
        return a.id.compareTo(b.id);
      });
    }
    final offset = cursor == null ? 0 : (int.tryParse(cursor) ?? 0);
    final end = (offset + pageSize).clamp(0, filtered.length);
    final items = offset >= filtered.length
        ? <MarketItemDto>[]
        : filtered.sublist(offset, end);
    final nextCursor = end < filtered.length ? '$end' : null;
    return MarketListPageDto(
      items: items,
      nextCursor: nextCursor,
      statsSupported: statsSupported,
    );
  }

  Future<MarketItemStatsDto> _defaultRecordDownload(String id) async {
    if (!statsSupported) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    if (offline) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );
    }
    if (downloadReportError != null) throw downloadReportError!;
    final seed = _findSeed(id);
    if (seed == null) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    final c = _countsFor(seed.item);
    final isOwn = mineItems.any((m) => m.id == id || m.author.id == seed.item.author.id);
    if (!isOwn && !marks.containsKey(id)) {
      final next = (downloadCount: c.downloadCount + 1, likeCount: c.likeCount);
      serverCounts[id] = next;
      if (account != null) marks[id] = false;
      return MarketItemStatsDto(
        downloadCount: next.downloadCount,
        likeCount: next.likeCount,
        liked: marks[id] ?? false,
      );
    }
    return MarketItemStatsDto(
      downloadCount: c.downloadCount,
      likeCount: c.likeCount,
      liked: marks[id] ?? false,
    );
  }

  Future<MarketItemStatsDto> _defaultSetLike(
    String id,
    bool liked,
    bool reportDownloadFirst,
  ) async {
    if (!statsSupported) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    if (offline) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );
    }
    if (account == null) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.unauthorized,
        message: '请先登录 KeyTao 账号',
      );
    }
    if (likeError != null) throw likeError!;
    final seed = _findSeed(id);
    if (seed == null) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    if (mineItems.any((m) => m.id == id || m.author.id == seed.item.author.id)) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.ownItem,
        message: '不能喜欢自己分享的内容',
      );
    }
    if (reportDownloadFirst && !marks.containsKey(id)) {
      final c = _countsFor(seed.item);
      serverCounts[id] = (
        downloadCount: c.downloadCount + 1,
        likeCount: c.likeCount,
      );
      marks[id] = false;
    }
    if (!marks.containsKey(id)) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notDownloaded,
        message: '下载后才能喜欢',
      );
    }
    final prev = marks[id]!;
    final c = _countsFor(seed.item);
    var nextLikes = c.likeCount;
    if (prev != liked) {
      nextLikes = (c.likeCount + (liked ? 1 : -1)).clamp(0, 1 << 30);
      marks[id] = liked;
      serverCounts[id] = (downloadCount: c.downloadCount, likeCount: nextLikes);
    }
    return MarketItemStatsDto(
      downloadCount: c.downloadCount,
      likeCount: nextLikes,
      liked: liked,
    );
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
      final backing = this.find(seed?.backingThemeId ?? 'keytao.peach');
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
      final boardId = seed?.backingKeyboardId ?? 'keytao.keytao26';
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
    if (installError != null) throw installError!;
    if (failInstall || failingInstallId == item.id) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.unavailable,
        message: '下载失败',
      );
    }
    final existing = installed[item.id];
    if (existing != null &&
        existing.kind == item.kind &&
        existing.contentHash == item.contentHash) {
      if (item.kind == MarketKindDto.theme) {
        final local = themes.where((t) => t.id == existing.localId).firstOrNull;
        if (local != null) {
          return MarketInstallResultDto(
            itemId: item.id,
            kind: MarketKindDto.theme,
            localId: local.id,
            localName: local.name,
            disposition: 'alreadyInstalled',
            contentHash: item.contentHash,
            warnings: const [],
          );
        }
      } else {
        final local = localKeyboards
            .where((k) => k.id == existing.localId)
            .firstOrNull;
        if (local != null) {
          return MarketInstallResultDto(
            itemId: item.id,
            kind: MarketKindDto.keyboard,
            localId: local.id,
            localName: local.name,
            disposition: 'alreadyInstalled',
            contentHash: item.contentHash,
            warnings: const [],
          );
        }
      }
    }
    final seed = _findSeed(item.id);
    if (item.kind == MarketKindDto.theme) {
      final base = this.find(seed?.backingThemeId ?? 'keytao.peach');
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
      final boardId = seed?.backingKeyboardId ?? 'keytao.keytao26';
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
        final sort = args[#sort] as MarketSortDto?;
        listCalls.add((kind: kind, query: query, cursor: cursor, sort: sort));
        if (onListSorted != null) {
          return onListSorted!(kind, query, cursor, sort);
        }
        return onList != null
            ? onList!(kind, query, cursor)
            : _defaultList(kind, query, cursor, sort);
      case #crateApiMarketMarketRecordDownload:
        final id = args[#id] as String;
        downloadReportCalls.add(id);
        return onRecordDownload != null
            ? onRecordDownload!(id)
            : _defaultRecordDownload(id);
      case #crateApiMarketMarketSetLike:
        final id = args[#id] as String;
        final liked = args[#liked] as bool;
        final reportDownloadFirst = args[#reportDownloadFirst] as bool;
        likeCalls.add((
          id: id,
          liked: liked,
          reportDownloadFirst: reportDownloadFirst,
        ));
        activeLikes++;
        if (activeLikes > peakActiveLikes) peakActiveLikes = activeLikes;
        final likeFuture = onSetLike != null
            ? onSetLike!(id, liked, reportDownloadFirst)
            : _defaultSetLike(id, liked, reportDownloadFirst);
        return likeFuture.whenComplete(() => activeLikes--);
      case #crateApiMarketMarketMarks:
        marksCalls++;
        if (marksError != null) return Future<List<MarketMarkDto>>.error(marksError!);
        if (!statsSupported) {
          return Future<List<MarketMarkDto>>.error(
            const MarketErrorDto(
              code: MarketErrorCodeDto.notFound,
              message: '未找到该市场内容',
            ),
          );
        }
        if (account == null) {
          return Future<List<MarketMarkDto>>.error(
            const MarketErrorDto(
              code: MarketErrorCodeDto.unauthorized,
              message: '请先登录 KeyTao 账号',
            ),
          );
        }
        return Future.value([
          for (final entry in marks.entries)
            MarketMarkDto(id: entry.key, liked: entry.value),
        ]);
      case #crateApiMarketMarketMine:
        mineCalls++;
        if (mineError != null) return Future<MarketMineResultDto>.error(mineError!);
        if (account == null) {
          return Future<MarketMineResultDto>.error(
            const MarketErrorDto(
              code: MarketErrorCodeDto.unauthorized,
              message: '请先登录 KeyTao 账号',
            ),
          );
        }
        return Future.value(
          MarketMineResultDto(items: List.of(mineItems), limit: 30),
        );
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
        if (blockError != null) return Future<void>.error(blockError!);
        blockedAuthors.add(args[#authorId] as String);
        return Future<void>.value();
      case #crateApiMarketMarketUnblockAuthor:
        blockedAuthors.remove(args[#authorId] as String);
        return Future<void>.value();
      case #crateApiMarketMarketReport:
        if (reportError != null) return Future<void>.error(reportError!);
        reports.add((
          id: args[#id] as String,
          reason: args[#reason] as MarketReportReasonDto,
          detail: args[#detail] as String?,
        ));
        return Future<void>.value();
      case #crateApiCoreGetKeyboardLibrary:
        if (onGetKeyboardLibrary case final hook?) {
          return hook();
        }
        if (keyboardLibraryHold case final hold?) {
          return hold.future.then(
            (_) => List<KeyboardSummaryDto>.of(localKeyboards),
          );
        }
        return Future.value(List<KeyboardSummaryDto>.of(localKeyboards));
      case #crateApiCoreGetRecommendedKeyboardForSchema:
        return Future<KeyboardSummaryDto?>.value(null);
      case #crateApiCoreAccountSession:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountRefresh:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountLogin:
        account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        return Future.value(account!);
      case #crateApiCoreAccountLogout:
        account = null;
        return Future<void>.value();
      case #crateApiCoreFetchAiEntitlement:
        return Future.value('{}');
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

  @override
  Future<bool> login(String name, String password) async {
    if (loggingIn) return false;
    loggingIn = true;
    accountError = null;
    notifyListeners();
    try {
      accountUser =
          await marketCore.noSuchMethod(
                Invocation.method(#crateApiCoreAccountLogin, const [], {
                  #name: name,
                  #password: password,
                }),
              )
              as AccountUserDto;
      return true;
    } catch (failure) {
      accountError = failure.toString();
      return false;
    } finally {
      loggingIn = false;
      notifyListeners();
    }
  }

  @override
  Future<void> logout() async {
    await marketCore.noSuchMethod(
      Invocation.method(#crateApiCoreAccountLogout, const [], const {}),
    );
    accountUser = null;
    notifyListeners();
  }

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {
    accountUser = marketCore.account;
    notifyListeners();
  }
}

/// Recorded `marketShare` request.
class ShareRequest {
  const ShareRequest({
    required this.kind,
    required this.localId,
    required this.name,
    required this.description,
  });

  final MarketKindDto kind;
  final String localId;
  final String name;
  final String description;
}

/// Recorded `marketUpdate` request.
class UpdateRequest {
  const UpdateRequest({
    required this.id,
    this.name,
    this.description,
  });

  final String id;
  final String? name;
  final String? description;
}

/// In-memory Rust core mock for market share and "我的分享" tests.
class MarketShareCore extends SkinCore {
  MarketShareCore({bool withOwnItems = true, bool signedIn = true}) {
    current = 'keytao.blank';
    if (signedIn) {
      account = const AccountUserDto(
        id: 7,
        nickname: '键友',
        email: 'user@example.invalid',
      );
    }
    if (withOwnItems) {
      _addPrototypeOwnThemes();
    }
  }

  AccountUserDto? account;
  final ownPictureThemeIds = <String>{};
  final customKeyboardLayouts = <String, String>{};
  final customKeyboardNames = <String, String>{};

  final previewRequests = <(MarketKindDto, String)>[];
  final shareRequests = <ShareRequest>[];
  final updateRequests = <UpdateRequest>[];
  final withdrawRequests = <String>[];
  final loadRequests = <String>[];
  bool rotateHashOnUpdate = false;
  int _hashSeq = 1;
  int mineCalls = 0;

  Object? previewError;
  Object? shareError;
  Object? mineError;
  Object? updateError;
  Object? withdrawError;
  Object? loadError;

  Completer<void>? previewHold;
  Completer<void>? shareHold;
  Completer<void>? mineHold;
  Completer<void>? updateHold;
  Completer<void>? withdrawHold;

  List<MarketItemDto> mineItems = [];
  int mineLimit = 30;
  int _nextId = 100;

  final itemThemeIds = <String, String>{};
  final itemKeyboardLayouts = <String, String>{};

  void _addPrototypeOwnThemes() {
    for (final (id, name, from, accent, radius, ownPic) in const [
      ('my.celadon', '青瓷 · 夏', 'keytao.peach', '#0B7F73', 18, false),
      ('my.night', '夜航（副本）', 'keytao.keycap', '#D87A32', null, false),
      ('my.mist', '山雾 · 自选图', 'keytao.ridge', '#176553', 14, true),
    ]) {
      final base = this.find(from);
      final source = jsonDecode(jsonEncode(base.source)) as Map<String, dynamic>
        ..['meta']['id'] = id
        ..['meta']['name'] = name;
      for (final layer in [source, source['light'], source['dark']]) {
        if (layer is! Map) continue;
        final common = Map<String, dynamic>.from(layer['common'] as Map? ?? {});
        common['accentColor'] = accent;
        if (radius != null) common['cornerRadius'] = radius;
        layer['common'] = common;
      }
      themes.add(
        SkinTheme(
          id,
          name,
          source,
          {'light': resolve(source, false), 'dark': resolve(source, true)},
          builtIn: false,
        ),
      );
      if (ownPic) ownPictureThemeIds.add(id);
    }
  }

  /// Populates the 3 prototype "我的分享" items matching `market-states.md`.
  void seedPrototypeMine(ShotController controller) {
    final kbLayout = controller.keyboards
        .firstWhere((k) => k.id == 'keytao.keytao26')
        .previewLayoutJson;
    mineItems = [
      MarketItemDto(
        id: 'm-01',
        kind: MarketKindDto.theme,
        name: '青瓷 · 夏',
        description: '调浅了强调色并增大圆角，更适合浅色壁纸。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 3,
        contentHash: marketHash('mine:m-01'),
        contentBytes: BigInt.from(2048),
        publishedAt: '2026-12-26T08:00:00Z',
        status: MarketItemStatusDto.published,
      ),
      MarketItemDto(
        id: 'm-02',
        kind: MarketKindDto.keyboard,
        name: '键道分号自定义版',
        description: '空格上滑打开剪贴板，调窄回车键宽。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 2,
        contentHash: marketHash('mine:m-02'),
        contentBytes: BigInt.from(4096),
        publishedAt: '2026-12-22T08:00:00Z',
        status: MarketItemStatusDto.published,
      ),
      MarketItemDto(
        id: 'm-03',
        kind: MarketKindDto.theme,
        name: '晚霞海面',
        description: '暖橘与玫红渐变底色，夜间柔和不刺眼。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 3,
        contentHash: marketHash('mine:m-03'),
        contentBytes: BigInt.from(2048),
        publishedAt: '2026-12-18T08:00:00Z',
        status: MarketItemStatusDto.hidden,
        note: '介绍内容包含外部推广链接，已按规则下架',
      ),
    ];
    itemThemeIds['m-01'] = 'my.celadon';
    itemKeyboardLayouts['m-02'] = kbLayout;
    itemThemeIds['m-03'] = 'keytao.peach';
  }

  /// Registers a custom keyboard on [controller] and in this mock core.
  KeyboardSummaryDto addOwnKeyboard(
    ShotController controller, {
    String id = 'custom.1',
    String name = '键道分号自定义版',
    String baseId = 'keytao.keytao26',
  }) {
    final base = controller.keyboards.firstWhere((k) => k.id == baseId);
    final custom = KeyboardSummaryDto(
      id: id,
      name: name,
      description: base.description,
      builtIn: false,
      current: false,
      hasMnemonics: base.hasMnemonics,
      recommendedSchemas: base.recommendedSchemas,
      previewLayoutJson: base.previewLayoutJson,
    );
    controller.keyboards = [...controller.keyboards, custom];
    customKeyboardLayouts[id] = base.previewLayoutJson;
    customKeyboardNames[id] = name;
    return custom;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final args = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreAccountSession:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountRefresh:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountLogin:
        account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        return Future.value(account!);
      case #crateApiCoreAccountLogout:
        account = null;
        return Future<void>.value();
      case #crateApiCoreFetchAiEntitlement:
        return Future.value('{}');
      case #crateApiMarketMarketSharePreview:
        return _handleSharePreview(
          args[#kind] as MarketKindDto,
          args[#localId] as String,
        );
      case #crateApiMarketMarketShare:
        return _handleShare(
          args[#kind] as MarketKindDto,
          args[#localId] as String,
          args[#name] as String,
          args[#description] as String,
        );
      case #crateApiMarketMarketMine:
        return _handleMine();
      case #crateApiMarketMarketUpdate:
        return _handleUpdate(
          args[#id] as String,
          args[#name] as String?,
          args[#description] as String?,
        );
      case #crateApiMarketMarketWithdraw:
        return _handleWithdraw(args[#id] as String);
      case #crateApiMarketMarketLoad:
        return _handleLoad(args[#item] as MarketItemDto);
    }
    return super.noSuchMethod(invocation);
  }

  Future<MarketSharePreviewDto> _handleSharePreview(
    MarketKindDto kind,
    String localId,
  ) async {
    previewRequests.add((kind, localId));
    if (previewHold case final hold?) await hold.future;
    if (previewError case final error?) throw error;
    if (kind == MarketKindDto.theme) {
      final theme = this.find(localId);
      final light = _stripBackground(
        resolve(theme.source, false),
        ownPictureThemeIds.contains(localId),
      );
      final dark = _stripBackground(
        resolve(theme.source, true),
        ownPictureThemeIds.contains(localId),
      );
      return MarketSharePreviewDto(
        kind: kind,
        localId: localId,
        defaultName: theme.name,
        removedOwnPictures: ownPictureThemeIds.contains(localId),
        contentBytes: BigInt.from(1800),
        lightPreviewJson: jsonEncode(light),
        darkPreviewJson: jsonEncode(dark),
      );
    }
    final layoutJson = customKeyboardLayouts[localId] ?? '{}';
    final name = customKeyboardNames[localId] ?? localId;
    return MarketSharePreviewDto(
      kind: kind,
      localId: localId,
      defaultName: name,
      removedOwnPictures: false,
      contentBytes: BigInt.from(3200),
      keyboardPreview: KeyboardImportPreviewDto(
        id: localId,
        name: name,
        suggestedId: localId,
        suggestedName: name,
        conflict: false,
        builtInConflict: false,
        hasMnemonics: false,
        warnings: const [],
        previewLayoutJson: layoutJson,
      ),
    );
  }

  @override
  Map<String, dynamic> resolve(Map<String, dynamic> source, bool dark) {
    final look = super.resolve(source, dark);
    final font = look['font'];
    if (font is Map<String, dynamic>) {
      font['effectiveFamily'] ??= '.AppleSystemUIFont';
    }
    return look;
  }

  Map<String, dynamic> _stripBackground(
    Map<String, dynamic> look,
    bool strip,
  ) {
    if (!strip) return look;
    final copy = jsonDecode(jsonEncode(look)) as Map<String, dynamic>;
    (copy['panel'] as Map?)?.remove('backgroundImage');
    ((copy['mobile'] as Map?)?['keyboard'] as Map?)?.remove('backgroundImage');
    return copy;
  }

  Future<MarketItemDto> _handleShare(
    MarketKindDto kind,
    String localId,
    String name,
    String description,
  ) async {
    shareRequests.add(
      ShareRequest(
        kind: kind,
        localId: localId,
        name: name,
        description: description,
      ),
    );
    if (shareHold case final hold?) await hold.future;
    if (shareError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    final hash = '${kind.name}:$localId'.padRight(64, '0').substring(0, 64);
    final existing = mineItems
        .where((item) => item.kind == kind && item.contentHash == hash)
        .firstOrNull;
    if (existing != null) return existing;
    final id = 'm-${_nextId++}';
    final created = MarketItemDto(
      id: id,
      kind: kind,
      name: name,
      description: description,
      author: MarketAuthorDto(id: 'a-me', name: account?.nickname ?? '键友'),
      formatVersion: kind == MarketKindDto.theme ? 3 : 2,
      contentHash: hash,
      contentBytes: BigInt.from(2048),
      publishedAt: '2026-12-28T09:00:00Z',
      status: MarketItemStatusDto.published,
    );
    mineItems = [created, ...mineItems];
    if (kind == MarketKindDto.theme) {
      itemThemeIds[id] = localId;
    } else if (customKeyboardLayouts[localId] case final layout?) {
      itemKeyboardLayouts[id] = layout;
    }
    return created;
  }

  Future<MarketMineResultDto> _handleMine() async {
    mineCalls++;
    if (mineHold case final hold?) await hold.future;
    if (mineError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    return MarketMineResultDto(items: [...mineItems], limit: mineLimit);
  }

  Future<MarketItemDto> _handleUpdate(
    String id,
    String? name,
    String? description,
  ) async {
    updateRequests.add(
      UpdateRequest(id: id, name: name, description: description),
    );
    if (updateHold case final hold?) await hold.future;
    if (updateError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    final index = mineItems.indexWhere((item) => item.id == id);
    if (index < 0) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    final old = mineItems[index];
    final updated = MarketItemDto(
      id: old.id,
      kind: old.kind,
      name: name ?? old.name,
      description: description ?? old.description,
      author: old.author,
      formatVersion: old.formatVersion,
      contentHash: rotateHashOnUpdate
          ? 'updated:${old.id}:${_hashSeq++}'.padRight(64, '0').substring(0, 64)
          : old.contentHash,
      contentBytes: old.contentBytes,
      publishedAt: old.publishedAt,
      status: old.status,
      note: old.note,
    );
    mineItems = [
      for (var i = 0; i < mineItems.length; i++)
        if (i == index) updated else mineItems[i],
    ];
    return updated;
  }

  Future<void> _handleWithdraw(String id) async {
    withdrawRequests.add(id);
    if (withdrawHold case final hold?) await hold.future;
    if (withdrawError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    mineItems = [
      for (final item in mineItems)
        if (item.id != id) item,
    ];
  }

  Future<MarketLoadedItemDto> _handleLoad(MarketItemDto item) async {
    loadRequests.add('${item.id}:${item.contentHash}');
    if (loadError case final error?) throw error;
    if (item.kind == MarketKindDto.theme) {
      final themeId = itemThemeIds[item.id] ?? 'keytao.peach';
      final theme = this.find(themeId);
      return MarketLoadedItemDto(
        kind: MarketKindDto.theme,
        contentHash: item.contentHash,
        fromCache: true,
        lightPreviewJson: jsonEncode(resolve(theme.source, false)),
        darkPreviewJson: jsonEncode(resolve(theme.source, true)),
      );
    }
    final layoutJson = itemKeyboardLayouts[item.id] ?? '{}';
    return MarketLoadedItemDto(
      kind: MarketKindDto.keyboard,
      contentHash: item.contentHash,
      fromCache: true,
      keyboardPreview: KeyboardImportPreviewDto(
        id: item.id,
        name: item.name,
        suggestedId: item.id,
        suggestedName: item.name,
        conflict: false,
        builtInConflict: false,
        hasMnemonics: false,
        warnings: const [],
        previewLayoutJson: layoutJson,
      ),
    );
  }
}

/// Controller wired to [MarketShareCore] for share and "我的分享" tests.
class MarketShareController extends ShotController {
  MarketShareController(
    super.platform,
    this.core, {
    bool signedIn = true,
  }) {
    core.settings = uiSettings;
    if (signedIn) signIn();
  }

  final MarketShareCore core;

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) => core.resolve(source, dark);

  @override
  Future<bool> login(String name, String password) async {
    if (loggingIn) return false;
    loggingIn = true;
    accountError = null;
    notifyListeners();
    try {
      accountUser =
          await core.noSuchMethod(
                Invocation.method(#crateApiCoreAccountLogin, const [], {
                  #name: name,
                  #password: password,
                }),
              )
              as AccountUserDto;
      return true;
    } catch (failure) {
      accountError = failure.toString();
      return false;
    } finally {
      loggingIn = false;
      notifyListeners();
    }
  }

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {
    accountUser = core.account;
    notifyListeners();
  }
}

/// Pumps [child] inside the real [KeyTaoTheme] + [ShellFrame] environment.
Future<void> pumpMarketWidget(
  WidgetTester tester, {
  required MarketShareCore core,
  required MarketShareController controller,
  required Widget child,
  Size size = const Size(1200, 820),
  double textScale = 1.0,
  Brightness brightness = Brightness.light,
}) async {
  RustLib.dispose();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  addTearDown(controller.dispose);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final dispatcher = tester.platformDispatcher
    ..platformBrightnessTestValue = brightness;
  addTearDown(dispatcher.clearPlatformBrightnessTestValue);
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
      ),
      child: KeyTaoTheme(
        platform: controller.info.platform,
        scheme: brightness == Brightness.dark
            ? UiColorSchemeDto.dark
            : UiColorSchemeDto.light,
        home: ShellFrame(controller: controller, child: child),
      ),
    ),
  );
  await settleMarket(tester);
}

/// Advances frames without hanging on infinite pulse / spinner animations.
Future<void> settleMarket(WidgetTester tester, [int steps = 10]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}
