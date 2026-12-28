import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' as market;
import '../../../rust/api/market.dart'
    show
        InstalledMarketItemDto,
        MarketErrorCodeDto,
        MarketErrorDto,
        MarketInstallResultDto,
        MarketItemDto,
        MarketKindDto,
        MarketLoadedItemDto,
        MarketReportReasonDto;
import '../../../rust/api/types.dart';
import '../skin/theme_thumbnail.dart' show ThemeLooks;
import 'market_share_support.dart'
    show classifyMarketError, decodePreviewTheme, marketCatalogRevision;

/// Loading status of a single market item's rendered preview.
enum MarketPreviewStatus { idle, loading, ready, broken, needsUpdate }

@immutable
class MarketPreviewEntry {
  const MarketPreviewEntry({
    required this.status,
    this.themeLooks,
    this.keyboardPreview,
    this.contentHash,
  });

  const MarketPreviewEntry.idle() : this(status: MarketPreviewStatus.idle);
  const MarketPreviewEntry.loading()
    : this(status: MarketPreviewStatus.loading);
  const MarketPreviewEntry.broken() : this(status: MarketPreviewStatus.broken);
  const MarketPreviewEntry.needsUpdate()
    : this(status: MarketPreviewStatus.needsUpdate);

  final MarketPreviewStatus status;
  final ThemeLooks? themeLooks;
  final KeyboardImportPreviewDto? keyboardPreview;
  final String? contentHash;
}

/// Shared state for the online market browse slice: list, paging, debounced
/// race-safe search, bounded lazy preview cache, installed items, and blocked
/// authors. One instance per [AppController].
class MarketState extends ChangeNotifier {
  MarketState._(this.controller) {
    _lastThemeRevision = controller.themeLibraryRevision;
    _lastKeyboards = controller.keyboards;
    _cachedActiveThemeId = controller.activeThemeId;
    controller.addListener(_onControllerChanged);
    _catalogRevision = marketCatalogRevision(controller);
    _catalogRevision.addListener(_onCatalogChanged);
  }

  static final _all = Expando<MarketState>();

  /// Returns the single [MarketState] associated with [controller].
  static MarketState of(AppController controller) =>
      _all[controller] ??= MarketState._(controller);

  static const maxThemeFormatVersion = 3;
  static const maxKeyboardFormatVersion = 2;
  static const searchDebounce = Duration(milliseconds: 300);
  static const maxConcurrentPreviews = 4;

  /// Maximum number of resolved theme/keyboard previews kept in memory at once.
  /// Scrolling through 200 items evicts the least-recently-used entries beyond
  /// this bound while the Rust disk cache avoids redundant network fetches.
  static const maxCachedPreviews = 40;

  static bool needsAppUpdate(MarketItemDto item) => switch (item.kind) {
    MarketKindDto.theme => item.formatVersion > maxThemeFormatVersion,
    MarketKindDto.keyboard => item.formatVersion > maxKeyboardFormatVersion,
  };

  final AppController controller;
  late final ValueNotifier<int> _catalogRevision;
  bool _catalogDirty = false;

  MarketKindDto _kind = MarketKindDto.theme;
  String _query = '';
  String _submittedQuery = '';
  List<MarketItemDto> _items = [];
  String? _nextCursor;
  bool _loading = false;
  bool _hasLoaded = false;
  bool _loadingMore = false;
  bool _offline = false;
  String? _error;
  String? _loadMoreError;

  Timer? _searchTimer;
  int _listSeq = 0;
  bool _initialized = false;
  bool _disposed = false;

  Map<String, InstalledMarketItemDto> _installed = {};
  Set<String> _blockedAuthors = {};
  final Map<String, String> _authorNames = {};
  final Map<String, double?> _downloads = {};
  final Map<String, String> _downloadErrors = {};
  String? _applyingId;
  String? _cachedActiveThemeId;
  int _lastThemeRevision = -1;
  List<KeyboardSummaryDto> _lastKeyboards = const [];

  // Bounded LRU preview cache (itemId -> ready MarketPreviewEntry).
  final LinkedHashMap<String, MarketPreviewEntry> _previewCache =
      LinkedHashMap<String, MarketPreviewEntry>();
  final Set<String> _brokenPreviews = {};
  final Map<String, ValueNotifier<MarketPreviewEntry>> _previewNotifiers = {};
  final Map<String, int> _previewWatchers = {};
  final Set<String> _priorityIds = {};
  final List<MarketItemDto> _previewQueue = [];
  final Set<String> _inFlightPreviews = {};
  bool _pumpScheduled = false;
  int _peakConcurrentPreviews = 0;

  bool _hasWatchers(String itemId) => (_previewWatchers[itemId] ?? 0) > 0;

  MarketKindDto get kind => _kind;
  String get query => _query;
  String get submittedQuery => _submittedQuery;
  bool get loading => _loading;
  bool get hasLoaded => _hasLoaded;
  bool get loadingMore => _loadingMore;
  bool get hasMore => _nextCursor != null;
  bool get offline => _offline;
  String? get error => _error;
  String? get loadMoreError => _loadMoreError;
  String? get applyingId => _applyingId;

  int get cachedPreviewCount => _previewCache.length;
  int get inFlightPreviewCount => _inFlightPreviews.length;
  int get peakConcurrentPreviews => _peakConcurrentPreviews;

  List<String> get blockedAuthors => _blockedAuthors.toList(growable: false);
  String blockedAuthorName(String authorId) => _authorNames[authorId] ?? '键友';

  List<MarketItemDto> get visibleItems => [
    for (final item in _items)
      if (!_blockedAuthors.contains(item.author.id)) item,
  ];

  bool isDownloading(String itemId) => _downloads.containsKey(itemId);
  double? downloadProgress(String itemId) => _downloads[itemId];
  String? downloadError(String itemId) => _downloadErrors[itemId];

  bool isInstalled(MarketItemDto item) {
    final rec = _installed[item.id];
    if (rec == null) return false;
    if (rec.kind == MarketKindDto.keyboard &&
        controller.keyboards.isNotEmpty &&
        !controller.keyboards.any((k) => k.id == rec.localId)) {
      return false;
    }
    return true;
  }

  /// Whether pressing 「使用」 for [item] can start immediately without waiting
  /// on an unrelated library operation.
  bool canUseItem(MarketItemDto item) {
    if (_applyingId != null) return false;
    return item.kind == MarketKindDto.theme
        ? controller.canSaveTheme
        : !controller.busy;
  }

  bool isActive(MarketItemDto item) {
    final rec = _installed[item.id];
    if (rec == null) return false;
    if (rec.kind == MarketKindDto.theme) {
      final activeId = controller.activeThemeId ?? _cachedActiveThemeId;
      return activeId != null && rec.localId == activeId;
    }
    return controller.keyboards.any((k) => k.id == rec.localId && k.current);
  }

  void _onControllerChanged() {
    if (_disposed) return;
    var dirty = false;
    if (controller.activeThemeId != null &&
        controller.activeThemeId != _cachedActiveThemeId) {
      _cachedActiveThemeId = controller.activeThemeId;
      dirty = true;
    }
    final themesChanged = controller.themeLibraryRevision != _lastThemeRevision;
    final keyboardsChanged = !identical(controller.keyboards, _lastKeyboards);
    if (themesChanged || keyboardsChanged) {
      _lastThemeRevision = controller.themeLibraryRevision;
      _lastKeyboards = controller.keyboards;
      unawaited(syncLocalState());
      dirty = true;
    }
    if (dirty) _notify();
  }

  void _onCatalogChanged() {
    if (_disposed) return;
    _catalogDirty = true;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _searchTimer?.cancel();
    controller.removeListener(_onControllerChanged);
    _catalogRevision.removeListener(_onCatalogChanged);
    for (final notifier in _previewNotifiers.values) {
      notifier.dispose();
    }
    _previewNotifiers.clear();
    _previewWatchers.clear();
    super.dispose();
  }

  /// Ensures local installed/blocked state is fresh and loads the first page
  /// when opening the market page (or reloads after sharing, editing, or
  /// withdrawing).
  Future<void> ensureLoaded() async {
    unawaited(syncLocalState());
    if (_initialized) {
      await refreshIfCatalogChanged();
      return;
    }
    _initialized = true;
    _catalogDirty = false;
    await _fetchFirstPage(showSkeleton: true);
  }

  /// Reloads the public list if the share/mine slice signaled a catalog change.
  Future<void> refreshIfCatalogChanged() async {
    if (_disposed || !_catalogDirty) return;
    _catalogDirty = false;
    await _fetchFirstPage(showSkeleton: _items.isEmpty);
  }

  /// Re-reads locally installed market items, blocked authors, and the active
  /// theme id so local deletions on 皮肤与键盘 / 键盘方案 take effect immediately.
  Future<void> syncLocalState() async {
    try {
      final installed = await market.marketInstalledItems();
      final blocked = await market.marketBlockedAuthors();
      if (_disposed) return;
      _installed = installed;
      _blockedAuthors = blocked.toSet();
      if (controller.activeThemeId != null) {
        _cachedActiveThemeId = controller.activeThemeId;
      } else if (_installed.values.any((e) => e.kind == MarketKindDto.theme)) {
        try {
          final themes = await core.getThemeLibrary();
          final current = themes.where((t) => t.current).firstOrNull;
          if (current != null) _cachedActiveThemeId = current.id;
        } catch (_) {}
      }
      _notify();
    } catch (_) {
      // Local state reads are best-effort; keep existing state on transient errors.
    }
  }

  void setKind(MarketKindDto next) {
    if (_kind == next) return;
    _searchTimer?.cancel();
    _kind = next;
    _items = [];
    _nextCursor = null;
    _error = null;
    _loadMoreError = null;
    _loadingMore = false;
    unawaited(_fetchFirstPage(showSkeleton: true));
  }

  void onSearchChanged(String raw) {
    final next = raw.length > 64 ? raw.substring(0, 64) : raw;
    if (next == _query) return;
    _query = next;
    _searchTimer?.cancel();
    _notify();
    _searchTimer = Timer(searchDebounce, () {
      if (_disposed) return;
      _submittedQuery = _query.trim();
      unawaited(_fetchFirstPage(showSkeleton: true));
    });
  }

  void submitSearch([String? raw]) {
    _searchTimer?.cancel();
    if (raw != null) {
      _query = raw.length > 64 ? raw.substring(0, 64) : raw;
    }
    _submittedQuery = _query.trim();
    unawaited(_fetchFirstPage(showSkeleton: true));
  }

  void clearSearch() {
    _searchTimer?.cancel();
    if (_query.isEmpty && _submittedQuery.isEmpty) return;
    _query = '';
    _submittedQuery = '';
    unawaited(_fetchFirstPage(showSkeleton: true));
  }

  Future<void> refresh() async {
    _searchTimer?.cancel();
    _submittedQuery = _query.trim();
    await Future.wait([
      syncLocalState(),
      _fetchFirstPage(showSkeleton: _items.isEmpty),
    ]);
  }

  Future<void> retry() async {
    _offline = false;
    _error = null;
    _loadMoreError = null;
    _downloadErrors.clear();
    _brokenPreviews.clear();
    _notify();
    await Future.wait([
      syncLocalState(),
      _fetchFirstPage(showSkeleton: _items.isEmpty),
    ]);
    // Re-queue mounted cards whose previews were still idle due to offline state.
    for (final item in visibleItems) {
      final cached = _previewCache[item.id];
      if (_hasWatchers(item.id) &&
          !needsAppUpdate(item) &&
          (cached == null || cached.contentHash != item.contentHash)) {
        _enqueuePreview(item);
      }
    }
  }

  bool _isOfflineError(Object failure) =>
      failure is MarketErrorDto && failure.code == MarketErrorCodeDto.offline;

  Future<void> _fetchFirstPage({required bool showSkeleton}) async {
    final seq = ++_listSeq;
    final kind = _kind;
    final q = _submittedQuery;
    if (showSkeleton) {
      _loading = true;
    }
    _loadingMore = false;
    _error = null;
    _loadMoreError = null;
    _notify();

    try {
      final page = await market.marketList(
        kind: kind,
        query: q.isEmpty ? null : q,
        cursor: null,
      );
      if (_disposed || seq != _listSeq) return;
      for (final item in page.items) {
        _authorNames[item.author.id] = item.author.name;
      }
      _items = List<MarketItemDto>.of(page.items);
      _nextCursor = page.nextCursor;
      _offline = false;
      _error = null;
      _hasLoaded = true;
      _catalogDirty = false;
    } catch (failure) {
      if (_disposed || seq != _listSeq) return;
      if (_isOfflineError(failure)) {
        _offline = true;
        _error = null;
      } else {
        _error = classifyMarketError(failure).message;
      }
    } finally {
      if (!_disposed && seq == _listSeq) {
        _loading = false;
        _notify();
      }
    }
  }

  Future<void> loadMore() async {
    if (_loading || _loadingMore || _nextCursor == null || _loadMoreError != null) {
      return;
    }
    final seq = _listSeq;
    final cursor = _nextCursor;
    final kind = _kind;
    final q = _submittedQuery;
    _loadingMore = true;
    _loadMoreError = null;
    _notify();

    try {
      final page = await market.marketList(
        kind: kind,
        query: q.isEmpty ? null : q,
        cursor: cursor,
      );
      if (_disposed || seq != _listSeq) return;
      final seen = {for (final item in _items) item.id};
      for (final item in page.items) {
        _authorNames[item.author.id] = item.author.name;
        if (seen.add(item.id)) {
          _items.add(item);
        }
      }
      _nextCursor = page.nextCursor;
      _offline = false;
    } catch (failure) {
      if (_disposed || seq != _listSeq) return;
      // Keep every item already loaded on screen.
      if (_isOfflineError(failure)) {
        _offline = true;
        _loadMoreError = '当前离线，加载更多失败';
      } else {
        _loadMoreError = classifyMarketError(failure).message;
      }
    } finally {
      if (!_disposed && seq == _listSeq) {
        _loadingMore = false;
        _notify();
      }
    }
  }

  Future<void> retryLoadMore() async {
    _loadMoreError = null;
    _notify();
    await loadMore();
  }

  // ---------- Lazy preview loading (max 4 concurrent, LRU cap 40) ----------

  ValueListenable<MarketPreviewEntry> watchPreview(MarketItemDto item) {
    _previewWatchers[item.id] = (_previewWatchers[item.id] ?? 0) + 1;
    if (needsAppUpdate(item)) {
      return _notifierFor(item.id, const MarketPreviewEntry.needsUpdate());
    }
    final cached = _previewCache[item.id];
    if (cached != null && cached.contentHash == item.contentHash) {
      // Promote to most-recently-used.
      _previewCache.remove(item.id);
      _previewCache[item.id] = cached;
      return _notifierFor(item.id, cached);
    }
    if (_brokenPreviews.contains(item.id)) {
      return _notifierFor(item.id, const MarketPreviewEntry.broken());
    }
    final notifier = _notifierFor(item.id, const MarketPreviewEntry.idle());
    if (!_offline) {
      _enqueuePreview(item);
    }
    return notifier;
  }

  void requestDetailPreview(MarketItemDto item) {
    if (needsAppUpdate(item)) return;
    final cached = _previewCache[item.id];
    if (cached != null && cached.contentHash == item.contentHash) {
      _previewCache.remove(item.id);
      _previewCache[item.id] = cached;
      return;
    }
    _priorityIds.add(item.id);
    _enqueuePreview(item, front: true);
  }

  void releasePreview(String itemId) {
    final remaining = (_previewWatchers[itemId] ?? 0) - 1;
    if (remaining > 0) {
      _previewWatchers[itemId] = remaining;
      return;
    }
    _previewWatchers.remove(itemId);
    _previewQueue.removeWhere((item) => item.id == itemId);
    if (!_previewCache.containsKey(itemId) &&
        !_inFlightPreviews.contains(itemId) &&
        !_priorityIds.contains(itemId)) {
      _previewNotifiers.remove(itemId)?.dispose();
    }
  }

  ValueNotifier<MarketPreviewEntry> _notifierFor(
    String itemId,
    MarketPreviewEntry initial,
  ) {
    final existing = _previewNotifiers[itemId];
    if (existing != null) {
      if (existing.value.status != initial.status &&
          initial.status != MarketPreviewStatus.idle) {
        existing.value = initial;
      }
      return existing;
    }
    return _previewNotifiers[itemId] = ValueNotifier<MarketPreviewEntry>(
      initial,
    );
  }

  void _enqueuePreview(MarketItemDto item, {bool front = false}) {
    if (_inFlightPreviews.contains(item.id)) return;
    if (_previewQueue.any((queued) => queued.id == item.id)) {
      if (front) {
        _previewQueue.removeWhere((queued) => queued.id == item.id);
        _previewQueue.insert(0, item);
      }
      return;
    }
    if (front) {
      _previewQueue.insert(0, item);
    } else {
      _previewQueue.add(item);
    }
    if (!_pumpScheduled) {
      _pumpScheduled = true;
      Future.microtask(_pumpPreviews);
    }
  }

  void _pumpPreviews() {
    _pumpScheduled = false;
    if (_disposed) return;
    while (_inFlightPreviews.length < maxConcurrentPreviews &&
        _previewQueue.isNotEmpty) {
      final item = _previewQueue.removeAt(0);
      if (!_hasWatchers(item.id) && !_priorityIds.contains(item.id)) {
        continue;
      }
      if (needsAppUpdate(item) || _inFlightPreviews.contains(item.id)) {
        continue;
      }
      final cached = _previewCache[item.id];
      if (cached != null && cached.contentHash == item.contentHash) {
        _setPreview(item.id, cached);
        continue;
      }
      _inFlightPreviews.add(item.id);
      if (_inFlightPreviews.length > _peakConcurrentPreviews) {
        _peakConcurrentPreviews = _inFlightPreviews.length;
      }
      _setPreview(item.id, const MarketPreviewEntry.loading());
      unawaited(_loadOnePreview(item));
    }
  }

  Future<void> _loadOnePreview(MarketItemDto item) async {
    try {
      final loaded = await market.marketLoad(item: item);
      if (_disposed) return;
      final entry = _parseLoadedPreview(item, loaded);
      if (entry == null) {
        _brokenPreviews.add(item.id);
        _setPreview(item.id, const MarketPreviewEntry.broken());
      } else {
        _putPreviewCache(item.id, entry);
        _setPreview(item.id, entry);
      }
    } catch (failure) {
      if (_disposed) return;
      if (failure is MarketErrorDto &&
          failure.code == MarketErrorCodeDto.needsAppUpdate) {
        _setPreview(item.id, const MarketPreviewEntry.needsUpdate());
      } else if (_isOfflineError(failure)) {
        _setPreview(item.id, const MarketPreviewEntry.idle());
      } else {
        _brokenPreviews.add(item.id);
        _setPreview(item.id, const MarketPreviewEntry.broken());
      }
    } finally {
      _inFlightPreviews.remove(item.id);
      _priorityIds.remove(item.id);
      if (!_disposed && _previewQueue.isNotEmpty) {
        _pumpPreviews();
      }
    }
  }

  MarketPreviewEntry? _parseLoadedPreview(
    MarketItemDto item,
    MarketLoadedItemDto loaded,
  ) {
    try {
      if (item.kind == MarketKindDto.theme) {
        final light = decodePreviewTheme(loaded.lightPreviewJson);
        final dark = decodePreviewTheme(loaded.darkPreviewJson);
        if (light == null || dark == null) return null;
        if (light['mobile'] is! Map ||
            light['panel'] is! Map ||
            dark['mobile'] is! Map ||
            dark['panel'] is! Map) {
          return null;
        }
        return MarketPreviewEntry(
          status: MarketPreviewStatus.ready,
          themeLooks: (light: light, dark: dark),
          contentHash: loaded.contentHash,
        );
      }
      final kb = loaded.keyboardPreview;
      if (kb == null || kb.previewLayoutJson.isEmpty) return null;
      final parsed = jsonDecode(kb.previewLayoutJson);
      if (parsed is! Map<String, dynamic>) return null;
      return MarketPreviewEntry(
        status: MarketPreviewStatus.ready,
        keyboardPreview: kb,
        contentHash: loaded.contentHash,
      );
    } catch (_) {
      return null;
    }
  }

  void _putPreviewCache(String itemId, MarketPreviewEntry entry) {
    _previewCache.remove(itemId);
    while (_previewCache.length >= maxCachedPreviews) {
      String? victim;
      for (final key in _previewCache.keys) {
        if (!_hasWatchers(key)) {
          victim = key;
          break;
        }
      }
      victim ??= _previewCache.keys.first;
      _previewCache.remove(victim);
      if (!_hasWatchers(victim) && !_inFlightPreviews.contains(victim)) {
        _previewNotifiers.remove(victim)?.dispose();
      }
    }
    _previewCache[itemId] = entry;
  }

  void _setPreview(String itemId, MarketPreviewEntry entry) {
    final notifier = _previewNotifiers[itemId];
    if (notifier != null) {
      notifier.value = entry;
    }
  }

  // ---------- Download, Use, Report, Block ----------

  bool _isLibraryReady(MarketKindDto kind) => kind == MarketKindDto.theme
      ? controller.canSaveTheme
      : !controller.busy;

  /// Waits for [controller]'s theme/keyboard library to become idle before
  /// saving or applying, so pressing 「使用」 never throws `StateError('操作中')`.
  Future<bool> _waitForLibraryReady(MarketKindDto kind) async {
    if (_disposed) return false;
    if (_isLibraryReady(kind)) return true;
    final ready = Completer<bool>();
    void check() {
      if (ready.isCompleted) return;
      if (_disposed) {
        ready.complete(false);
      } else if (_isLibraryReady(kind)) {
        ready.complete(true);
      }
    }

    controller.addListener(check);
    addListener(check);
    try {
      check();
      return await ready.future;
    } finally {
      controller.removeListener(check);
      removeListener(check);
    }
  }

  Future<MarketInstallResultDto?> download(MarketItemDto item) async {
    if (needsAppUpdate(item) || _downloads.containsKey(item.id) || _offline) {
      return null;
    }
    _downloadErrors.remove(item.id);
    _downloads[item.id] = null;
    _notify();
    try {
      final result = await market.marketInstall(item: item);
      if (_disposed) return result;
      // Keep the button in the downloading state until the local theme or
      // keyboard library has finished refreshing and can accept 「使用」.
      if (result.disposition != 'alreadyInstalled') {
        if (item.kind == MarketKindDto.theme) {
          if (await _waitForLibraryReady(MarketKindDto.theme)) {
            try {
              await controller.themeLibraryAction(
                () async {},
                libraryChanged: true,
              );
            } catch (_) {}
          }
        } else {
          await _refreshKeyboardsQuietly();
        }
      } else if (item.kind == MarketKindDto.keyboard &&
          !controller.keyboards.any((k) => k.id == result.localId)) {
        await _refreshKeyboardsQuietly();
      }
      if (_disposed) return result;
      _installed[item.id] = InstalledMarketItemDto(
        kind: item.kind,
        localId: result.localId,
        contentHash: result.contentHash,
      );
      _downloads.remove(item.id);
      _notify();
      return result;
    } catch (failure) {
      if (_disposed) rethrow;
      _downloads.remove(item.id);
      if (_isOfflineError(failure)) _offline = true;
      _downloadErrors[item.id] = classifyMarketError(failure).message;
      _notify();
      rethrow;
    }
  }

  Future<void> _refreshKeyboardsQuietly() async {
    try {
      while (!_disposed) {
        if (!await _waitForLibraryReady(MarketKindDto.keyboard)) return;
        final ran = await controller.run(() async {
          try {
            controller.keyboards = await core.getKeyboardLibrary();
          } catch (_) {}
        });
        if (ran || !controller.busy) return;
      }
    } catch (_) {}
  }

  /// Applies an already-downloaded market item through the exact same path as
  /// 皮肤与键盘 (`controller.themeLibraryAction` + `core.applyTheme`) and
  /// 键盘方案 (`controller.applyKeyboardProfile`).
  Future<bool> useItem(MarketItemDto item) async {
    final rec = _installed[item.id];
    if (rec == null || _applyingId != null) return false;
    _applyingId = item.id;
    _notify();
    try {
      if (item.kind == MarketKindDto.theme) {
        while (!_disposed) {
          if (!await _waitForLibraryReady(MarketKindDto.theme)) return false;
          if (!controller.canSaveTheme) continue;
          await controller.themeLibraryAction(
            () => core.applyTheme(id: rec.localId),
            refresh: true,
            appliedThemeId: rec.localId,
          );
          _cachedActiveThemeId = rec.localId;
          return true;
        }
        return false;
      } else {
        while (!_disposed) {
          if (!await _waitForLibraryReady(MarketKindDto.keyboard)) return false;
          final ok = await controller.applyKeyboardProfile(rec.localId);
          if (ok) return true;
          if (_disposed) return false;
          if (controller.error != null) {
            throw StateError(controller.error!);
          }
          if (controller.busy) continue;
          throw StateError('切换键盘失败');
        }
        return false;
      }
    } catch (_) {
      // If the local copy was deleted outside the market, re-sync so the card
      // reverts to 未安装 / 下载.
      unawaited(syncLocalState());
      rethrow;
    } finally {
      _applyingId = null;
      _notify();
    }
  }

  Future<void> report(
    String itemId, {
    required MarketReportReasonDto reason,
    String? detail,
  }) => market.marketReport(
    id: itemId,
    reason: reason,
    detail: detail == null || detail.trim().isEmpty ? null : detail.trim(),
  );

  Future<void> blockAuthor(String authorId, {String? name}) async {
    await market.marketBlockAuthor(authorId: authorId);
    if (_disposed) return;
    if (name != null && name.isNotEmpty) {
      _authorNames[authorId] = name;
    }
    _blockedAuthors.add(authorId);
    _notify();
  }

  Future<void> unblockAuthor(String authorId) async {
    await market.marketUnblockAuthor(authorId: authorId);
    if (_disposed) return;
    _blockedAuthors.remove(authorId);
    _notify();
    if (_initialized && !_offline && !_loading) {
      unawaited(_fetchFirstPage(showSkeleton: false));
    }
  }

  /// Test-only helper for deterministic screenshot states (loading, offline,
  /// progress, failed download, blocked authors).
  @visibleForTesting
  void debugSetState({
    MarketKindDto? kind,
    String? query,
    List<MarketItemDto>? items,
    String? nextCursor,
    bool clearNextCursor = false,
    bool? loading,
    bool? offline,
    Map<String, double?>? downloads,
    Map<String, String>? downloadErrors,
    Set<String>? blockedAuthors,
    Map<String, String>? authorNames,
  }) {
    _initialized = true;
    _hasLoaded = true;
    _listSeq++;
    if (kind != null) _kind = kind;
    if (query != null) {
      _query = query;
      _submittedQuery = query;
    }
    if (items != null) {
      _items = List<MarketItemDto>.of(items);
      for (final item in items) {
        _authorNames[item.author.id] = item.author.name;
      }
    }
    if (clearNextCursor) {
      _nextCursor = null;
    } else if (nextCursor != null) {
      _nextCursor = nextCursor;
    }
    if (loading != null) _loading = loading;
    if (offline != null) _offline = offline;
    if (downloads != null) {
      _downloads
        ..clear()
        ..addAll(downloads);
    }
    if (downloadErrors != null) {
      _downloadErrors
        ..clear()
        ..addAll(downloadErrors);
    }
    if (authorNames != null) _authorNames.addAll(authorNames);
    if (blockedAuthors != null) {
      _blockedAuthors = Set<String>.of(blockedAuthors);
    }
    _notify();
  }
}
