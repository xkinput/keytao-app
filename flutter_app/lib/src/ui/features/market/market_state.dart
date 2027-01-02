import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart' show keyboardBaseId;
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' as market;
import '../../../rust/api/market.dart'
    show
        InstalledMarketItemDto,
        MarketErrorCodeDto,
        MarketErrorDto,
        MarketInstallResultDto,
        MarketItemDto,
        MarketItemStatsDto,
        MarketKindDto,
        MarketLoadedItemDto,
        MarketReportReasonDto,
        MarketSchemeInfoDto,
        MarketSortDto;
import '../../../rust/api/types.dart';
import '../input/scheme_view.dart' show conversionJob;
import '../skin/theme_thumbnail.dart' show ThemeLooks;
import 'market_share_support.dart'
    show
        classifyMarketError,
        decodePreviewTheme,
        marketCatalogRevision,
        marketItemHasValidPictures;

/// Loading status of a single market item's rendered preview.
enum MarketPreviewStatus { idle, loading, ready, broken, offline, needsUpdate }

@immutable
class MarketPreviewEntry {
  const MarketPreviewEntry({
    required this.status,
    this.themeLooks,
    this.keyboardPreview,
    this.schemeInfo,
    this.contentHash,
    this.previewPictureDir,
    this.fullPictureDir,
    this.pictureRevision = 0,
  });

  const MarketPreviewEntry.idle() : this(status: MarketPreviewStatus.idle);
  const MarketPreviewEntry.loading()
    : this(status: MarketPreviewStatus.loading);
  const MarketPreviewEntry.broken() : this(status: MarketPreviewStatus.broken);
  const MarketPreviewEntry.offline()
    : this(status: MarketPreviewStatus.offline);
  const MarketPreviewEntry.needsUpdate()
    : this(status: MarketPreviewStatus.needsUpdate);

  final MarketPreviewStatus status;
  final ThemeLooks? themeLooks;
  final KeyboardImportPreviewDto? keyboardPreview;
  final MarketSchemeInfoDto? schemeInfo;
  final String? contentHash;
  final String? previewPictureDir;
  final String? fullPictureDir;
  final int pictureRevision;

  List<String> get cardPictureDirs => [
    if (previewPictureDir != null && previewPictureDir!.isNotEmpty)
      previewPictureDir!,
    if (fullPictureDir != null && fullPictureDir!.isNotEmpty) fullPictureDir!,
  ];

  List<String> get detailPictureDirs => [
    if (fullPictureDir != null && fullPictureDir!.isNotEmpty) fullPictureDir!,
    if (previewPictureDir != null && previewPictureDir!.isNotEmpty)
      previewPictureDir!,
  ];

  MarketPreviewEntry withPictures({
    String? previewDir,
    String? fullDir,
  }) => MarketPreviewEntry(
    status: status,
    themeLooks: themeLooks,
    keyboardPreview: keyboardPreview,
    schemeInfo: schemeInfo,
    contentHash: contentHash,
    previewPictureDir: previewDir ?? previewPictureDir,
    fullPictureDir: fullDir ?? fullPictureDir,
    pictureRevision: pictureRevision + 1,
  );
}

/// Shared state for the online market browse slice: list, paging, debounced
/// race-safe search, bounded lazy preview cache, installed items, and blocked
/// authors. One instance per [AppController].
class MarketState extends ChangeNotifier {
  MarketState._(this.controller) {
    _lastThemeRevision = controller.themeLibraryRevision;
    _lastKeyboards = controller.keyboards;
    _lastInstalledPackages = controller.installedPackages;
    _cachedActiveThemeId = controller.activeThemeId;
    _lastAccountId = controller.accountUser?.id;
    controller.addListener(_onControllerChanged);
    controller.progressListenable.addListener(_onProgressChanged);
    _catalogRevision = marketCatalogRevision(controller);
    _catalogRevision.addListener(_onCatalogChanged);
  }

  static final _all = Expando<MarketState>();

  /// Returns the single [MarketState] associated with [controller].
  static MarketState of(AppController controller) =>
      _all[controller] ??= MarketState._(controller);

  /// Returns the [MarketState] for [controller] only if it was already created.
  static MarketState? maybeOf(AppController controller) => _all[controller];

  static const maxThemeFormatVersion = 3;
  static const maxSchemeFormatVersion = 1;
  static const maxKeyboardFormatVersion = 2;
  static const searchDebounce = Duration(milliseconds: 300);
  static const maxConcurrentPreviews = 4;
  static const maxConcurrentPictureLoads = 4;

  /// Maximum number of resolved theme/keyboard/scheme previews kept in memory at
  /// once. Scrolling through 200 items evicts the least-recently-used entries
  /// beyond this bound while the Rust disk cache avoids redundant fetches.
  static const maxCachedPreviews = 24;

  static bool needsAppUpdate(MarketItemDto item) => switch (item.kind) {
    MarketKindDto.theme => item.formatVersion > maxThemeFormatVersion,
    MarketKindDto.scheme => item.formatVersion > maxSchemeFormatVersion,
    MarketKindDto.keyboard => item.formatVersion > maxKeyboardFormatVersion,
  };

  final AppController controller;
  late final ValueNotifier<int> _catalogRevision;
  bool _catalogDirty = false;

  MarketKindDto _kind = MarketKindDto.theme;
  MarketSortDto _sort = MarketSortDto.downloads;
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
  final Map<String, String> _activationErrors = {};
  String? _applyingId;
  String? _cachedActiveThemeId;
  int _lastThemeRevision = -1;
  List<KeyboardSummaryDto> _lastKeyboards = const [];
  List<InstalledPackageDto> _lastInstalledPackages = const [];
  int? _lastAccountId;

  bool _listStatsSupported = true;
  bool _marksUnsupported = false;
  final Map<String, MarketItemStatsDto> _statsOverrides = {};
  final Map<String, bool> _marks = {};
  final Set<String> _ownItemIds = {};
  String? _ownAuthorId;
  int _authSeq = 0;
  int _syncedAccountSeq = -1;
  Future<void>? _accountSyncFuture;
  final Map<String, bool> _optimisticLike = {};
  final Map<String, bool> _desiredLike = {};
  final Set<String> _likeActive = {};
  final Map<String, Future<void>> _pendingDownloadReports = {};
  Future<void>? _pendingReportsFlush;

  // Bounded LRU preview cache keyed by '$itemId:$contentHash'.
  final LinkedHashMap<String, MarketPreviewEntry> _previewCache =
      LinkedHashMap<String, MarketPreviewEntry>();
  final Set<String> _brokenPreviews = {};
  final Map<String, ValueNotifier<MarketPreviewEntry>> _previewNotifiers = {};
  final Map<String, int> _previewWatchers = {};
  final Map<String, int> _detailWatchers = {};
  final Set<String> _priorityKeys = {};
  final List<MarketItemDto> _previewQueue = [];
  final List<({MarketItemDto item, bool full})> _pictureQueue = [];
  final Set<String> _inFlightPreviews = {};
  final Set<String> _inFlightPictures = {};
  bool _pumpScheduled = false;
  bool _picturePumpScheduled = false;
  int _peakConcurrentPreviews = 0;

  static String previewKeyOf(MarketItemDto item) =>
      '${item.id}:${item.contentHash}';

  bool _hasWatchers(String key) => (_previewWatchers[key] ?? 0) > 0;
  bool _hasDetailWatchers(String key) => (_detailWatchers[key] ?? 0) > 0;
  bool _hasCardWatchers(String key) =>
      (_previewWatchers[key] ?? 0) > (_detailWatchers[key] ?? 0);

  MarketKindDto get kind => _kind;
  MarketSortDto get sort => _sort;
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
  bool get statsSupported => _listStatsSupported && !_marksUnsupported;

  bool isOwnItem(MarketItemDto item) {
    if (controller.accountUser == null) return false;
    return _ownItemIds.contains(item.id) ||
        (_ownAuthorId != null && item.author.id == _ownAuthorId);
  }

  bool _isOwnItemId(String id) {
    if (controller.accountUser == null) return false;
    if (_ownItemIds.contains(id)) return true;
    if (_ownAuthorId != null) {
      for (final item in _items) {
        if (item.id == id && item.author.id == _ownAuthorId) return true;
      }
    }
    return false;
  }

  bool hasMark(String itemId) => _marks.containsKey(itemId);

  bool canLike(MarketItemDto item) {
    if (!statsSupported) return false;
    if (needsAppUpdate(item)) return false;
    if (isOwnItem(item)) return false;
    if (isDownloading(item.id) || downloadError(item.id) != null) return false;
    return isInstalled(item) || _marks.containsKey(item.id);
  }

  bool isLiked(MarketItemDto item) =>
      _optimisticLike[item.id] ?? _marks[item.id] ?? false;

  int downloadCountOf(MarketItemDto item) =>
      _statsOverrides[item.id]?.downloadCount ?? item.downloadCount;

  int likeCountOf(MarketItemDto item) {
    final base = _statsOverrides[item.id]?.likeCount ?? item.likeCount;
    final optimistic = _optimisticLike[item.id];
    if (optimistic == null) return base;
    final confirmed = _marks[item.id] ?? false;
    if (optimistic == confirmed) return base;
    final next = base + (optimistic ? 1 : -1);
    return next < 0 ? 0 : next;
  }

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
        !controller.keyboards.any(
          (k) => k.id == keyboardBaseId(rec.localId),
        )) {
      return false;
    }
    if (rec.kind == MarketKindDto.scheme &&
        controller.installedPackages.isNotEmpty &&
        !controller.installedPackages.any((p) => p.schemeKey == rec.localId)) {
      return false;
    }
    return true;
  }

  /// Local package/theme/keyboard id when [item] is installed on this device.
  String? installedLocalId(MarketItemDto item) =>
      isInstalled(item) ? _installed[item.id]?.localId : null;

  /// Whether pressing 「使用」 for [item] can start immediately without waiting
  /// on an unrelated library operation.
  bool canUseItem(MarketItemDto item) {
    if (_applyingId != null) return false;
    return switch (item.kind) {
      MarketKindDto.theme => controller.canSaveTheme,
      MarketKindDto.scheme => !controller.busy,
      MarketKindDto.keyboard => !controller.busy,
    };
  }

  /// Active deploy/conversion progress label when a market scheme is being
  /// activated or deployed.
  String? schemeActivationLabel(MarketItemDto item) {
    if (item.kind != MarketKindDto.scheme) return null;
    final rec = _installed[item.id];
    if (rec == null) return null;
    final key = rec.localId;
    final deployLabel = controller.hasPackageDeployProgress
        ? controller.packageDeployLabel(key)
        : controller.isDeploying && controller.deployingSchemeKey == key
        ? '部署中…'
        : null;
    if (deployLabel != null) return deployLabel;
    final conversion = conversionJob(controller, key);
    if (conversion != null) return conversion.label;
    if (_applyingId == item.id) return '正在启用…';
    return null;
  }

  /// Optional 0..1 progress when a market scheme is being converted for ime-jd.
  double? schemeActivationProgress(MarketItemDto item) {
    if (item.kind != MarketKindDto.scheme) return null;
    final rec = _installed[item.id];
    if (rec == null) return null;
    return conversionJob(controller, rec.localId)?.value;
  }

  /// Latest deployment/activation error for an installed market scheme.
  String? schemeActivationError(MarketItemDto item) {
    if (item.kind != MarketKindDto.scheme) return null;
    final rec = _installed[item.id];
    if (rec == null) return _activationErrors[item.id];
    final key = rec.localId;
    if (schemeActivationLabel(item) != null) return null;
    final deployError = controller.packageDeployError(key);
    if (deployError != null && deployError.isNotEmpty) {
      return deployError.startsWith('部署失败') ? deployError : '部署失败：$deployError';
    }
    final failedStep = controller.deploySteps
        .where(
          (step) =>
              step.state == DeployStepState.failed &&
              (step.packageKey == key || step.packageKey == 'builtin/$key'),
        )
        .firstOrNull;
    if (failedStep != null && failedStep.message.isNotEmpty) {
      return failedStep.message;
    }
    return _activationErrors[item.id];
  }

  bool isActive(MarketItemDto item) {
    final rec = _installed[item.id];
    if (rec == null) return false;
    switch (rec.kind) {
      case MarketKindDto.theme:
        final activeId = controller.activeThemeId ?? _cachedActiveThemeId;
        return activeId != null && rec.localId == activeId;
      case MarketKindDto.keyboard:
        return controller.keyboards.any(
          (k) => k.id == keyboardBaseId(rec.localId) && k.current,
        );
      case MarketKindDto.scheme:
        final key = rec.localId;
        final package = controller.installedPackageFor(key);
        if (controller.prefersLibjd) {
          return controller.isUsingLibjd && controller.activeSchemeKey == key;
        }
        final local = controller.local;
        final current =
            local?.installedScheme == null || local?.installedScheme == key;
        return package?.active == true &&
            package!.inUse &&
            current &&
            (local == null || controller.hasUsableBuild);
    }
  }

  void _onProgressChanged() {
    if (_disposed) return;
    var dirty = false;
    final transfer = controller.cloudTransferProgress;
    if (transfer != null &&
        transfer.direction == 'download' &&
        _downloads.containsKey(transfer.schemeKey)) {
      final fraction = transfer.totalBytes > BigInt.zero
          ? (transfer.bytesTransferred.toDouble() /
                    transfer.totalBytes.toDouble())
                .clamp(0.0, 1.0)
          : null;
      if (_downloads[transfer.schemeKey] != fraction) {
        _downloads[transfer.schemeKey] = fraction;
        dirty = true;
      }
    }
    if (!dirty &&
        _installed.values.any((e) => e.kind == MarketKindDto.scheme) &&
        (controller.hasPackageDeployProgress ||
            controller.isDeploying ||
            controller.isImportingLibjd)) {
      dirty = true;
    }
    if (dirty) _notify();
  }

  void _onControllerChanged() {
    if (_disposed) return;
    var dirty = false;
    if (controller.activeThemeId != null &&
        controller.activeThemeId != _cachedActiveThemeId) {
      _cachedActiveThemeId = controller.activeThemeId;
      dirty = true;
    }
    final transfer = controller.cloudTransferProgress;
    if (transfer != null &&
        transfer.direction == 'download' &&
        _downloads.containsKey(transfer.schemeKey)) {
      final fraction = transfer.totalBytes > BigInt.zero
          ? (transfer.bytesTransferred.toDouble() /
                    transfer.totalBytes.toDouble())
                .clamp(0.0, 1.0)
          : null;
      if (_downloads[transfer.schemeKey] != fraction) {
        _downloads[transfer.schemeKey] = fraction;
        dirty = true;
      }
    }
    final themesChanged = controller.themeLibraryRevision != _lastThemeRevision;
    final keyboardsChanged = !identical(controller.keyboards, _lastKeyboards);
    final packagesChanged = !identical(
      controller.installedPackages,
      _lastInstalledPackages,
    );
    if (themesChanged || keyboardsChanged || packagesChanged) {
      _lastThemeRevision = controller.themeLibraryRevision;
      _lastKeyboards = controller.keyboards;
      _lastInstalledPackages = controller.installedPackages;
      unawaited(syncLocalState());
      dirty = true;
    }
    if (_installed.values.any((e) => e.kind == MarketKindDto.scheme)) {
      dirty = true;
    }
    final nextAccountId = controller.accountUser?.id;
    if (nextAccountId != _lastAccountId) {
      _lastAccountId = nextAccountId;
      _handleAccountChanged(nextAccountId);
      dirty = true;
    }
    if (dirty) _notify();
  }

  void _handleAccountChanged(int? accountId) {
    _authSeq++;
    _syncedAccountSeq = -1;
    _accountSyncFuture = null;
    _marks.clear();
    _ownItemIds.clear();
    _ownAuthorId = null;
    _optimisticLike.clear();
    _desiredLike.clear();
    if (accountId != null) {
      unawaited(syncAccountMarketState());
    }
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
    controller.progressListenable.removeListener(_onProgressChanged);
    _catalogRevision.removeListener(_onCatalogChanged);
    for (final notifier in _previewNotifiers.values) {
      notifier.dispose();
    }
    _previewNotifiers.clear();
    _previewWatchers.clear();
    _detailWatchers.clear();
    _priorityKeys.clear();
    _previewQueue.clear();
    _pictureQueue.clear();
    super.dispose();
  }

  /// Ensures local installed/blocked state is fresh and loads the first page
  /// when opening the market page (or reloads after sharing, editing, or
  /// withdrawing).
  Future<void> ensureLoaded() async {
    unawaited(syncLocalState());
    if (controller.accountUser != null) {
      unawaited(syncAccountMarketState());
    }
    if (_initialized) {
      await refreshIfCatalogChanged();
      if (!_disposed && _hasLoaded && !_offline && _error == null) {
        unawaited(_reportPendingDownloadsInBackground());
      }
      return;
    }
    _initialized = true;
    _catalogDirty = false;
    await _fetchFirstPage(showSkeleton: true);
    if (!_disposed && _hasLoaded && !_offline && _error == null) {
      unawaited(_reportPendingDownloadsInBackground());
    }
  }

  /// Reloads the public list if the share/mine slice signaled a catalog change.
  Future<void> refreshIfCatalogChanged() async {
    if (_disposed || !_catalogDirty) return;
    _catalogDirty = false;
    if (controller.accountUser != null) {
      unawaited(syncAccountMarketState(force: true));
    }
    await _fetchFirstPage(showSkeleton: _items.isEmpty);
  }

  /// Loads the signed-in user's download/like marks and own items silently.
  Future<void> syncAccountMarketState({bool force = false}) {
    if (_disposed || controller.accountUser == null) {
      return Future<void>.value();
    }
    if (!force && _syncedAccountSeq == _authSeq) {
      return Future<void>.value();
    }
    if (!force && _accountSyncFuture != null) {
      return _accountSyncFuture!;
    }
    final seq = _authSeq;
    late final Future<void> run;
    run = () async {
      await Future.wait([
        _loadMarks(seq),
        _loadOwnItems(seq),
      ]);
      if (_disposed || seq != _authSeq) return;
      _syncedAccountSeq = seq;
      _notify();
    }().whenComplete(() {
      if (identical(_accountSyncFuture, run)) {
        _accountSyncFuture = null;
      }
    });
    _accountSyncFuture = run;
    return run;
  }

  Future<void> _loadMarks(int seq) async {
    try {
      final list = await market.marketMarks();
      if (_disposed || seq != _authSeq) return;
      _marksUnsupported = false;
      _marks
        ..clear()
        ..addEntries(list.map((m) => MapEntry(m.id, m.liked)));
    } catch (failure) {
      if (_disposed || seq != _authSeq) return;
      if (failure is MarketErrorDto) {
        if (failure.code == MarketErrorCodeDto.notFound) {
          _marksUnsupported = true;
          _marks.clear();
          _optimisticLike.clear();
          _desiredLike.clear();
        } else if (failure.code == MarketErrorCodeDto.unauthorized) {
          unawaited(controller.reloadAccountSession(checkSchemeProfile: false));
        }
      }
    }
  }

  Future<void> _loadOwnItems(int seq) async {
    try {
      final result = await market.marketMine();
      if (_disposed || seq != _authSeq) return;
      _ownItemIds
        ..clear()
        ..addAll(result.items.map((item) => item.id));
      _ownAuthorId = result.items.firstOrNull?.author.id;
    } catch (failure) {
      if (_disposed || seq != _authSeq) return;
      if (failure is MarketErrorDto &&
          failure.code == MarketErrorCodeDto.unauthorized) {
        unawaited(controller.reloadAccountSession(checkSchemeProfile: false));
      }
    }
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
    _initialized = true;
    _kind = next;
    _items = [];
    _nextCursor = null;
    _error = null;
    _loadMoreError = null;
    _loadingMore = false;
    unawaited(_fetchFirstPage(showSkeleton: true));
  }

  void setSort(MarketSortDto next) {
    if (_sort == next) return;
    _searchTimer?.cancel();
    _sort = next;
    _submittedQuery = _query.trim();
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
    _marksUnsupported = false;
    await Future.wait([
      syncLocalState(),
      if (controller.accountUser != null) syncAccountMarketState(force: true),
      _fetchFirstPage(showSkeleton: _items.isEmpty),
    ]);
  }

  Future<void> retry() async {
    _offline = false;
    _error = null;
    _loadMoreError = null;
    _marksUnsupported = false;
    _downloadErrors.clear();
    _brokenPreviews.clear();
    _notify();
    await Future.wait([
      syncLocalState(),
      if (controller.accountUser != null) syncAccountMarketState(force: true),
      _fetchFirstPage(showSkeleton: _items.isEmpty),
    ]);
    if (!_disposed && _hasLoaded && !_offline && _error == null) {
      unawaited(_reportPendingDownloadsInBackground());
    }
  }

  bool _isOfflineError(Object failure) =>
      failure is MarketErrorDto && failure.code == MarketErrorCodeDto.offline;

  Future<void> _fetchFirstPage({required bool showSkeleton}) async {
    final seq = ++_listSeq;
    final kind = _kind;
    final sort = _sort;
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
        sort: sort,
      );
      if (_disposed || seq != _listSeq) return;
      final seen = <String>{};
      final deduped = <MarketItemDto>[];
      for (final item in page.items) {
        _authorNames[item.author.id] = item.author.name;
        if (seen.add(item.id)) {
          deduped.add(item);
        }
      }
      _items = deduped;
      _nextCursor = page.nextCursor;
      if (page.items.isNotEmpty) {
        _listStatsSupported = page.statsSupported;
      }
      _statsOverrides.clear();
      _offline = false;
      _error = null;
      _hasLoaded = true;
      _catalogDirty = false;
      for (final item in visibleItems) {
        final key = previewKeyOf(item);
        if (!_hasWatchers(key) || needsAppUpdate(item)) continue;
        final full = _hasDetailWatchers(key);
        if (!_previewCache.containsKey(key)) {
          if (!_brokenPreviews.contains(key)) {
            _enqueuePreview(item, front: full);
          }
        } else if (marketItemHasValidPictures(item)) {
          _enqueuePictures(item, full: full, front: full);
        }
      }
      if (_previewQueue.isNotEmpty && !_pumpScheduled) {
        _pumpScheduled = true;
        Future.microtask(_pumpPreviews);
      }
      if (_pictureQueue.isNotEmpty && !_picturePumpScheduled) {
        _picturePumpScheduled = true;
        Future.microtask(_pumpPictures);
      }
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
    final sort = _sort;
    final q = _submittedQuery;
    _loadingMore = true;
    _loadMoreError = null;
    _notify();

    try {
      final page = await market.marketList(
        kind: kind,
        query: q.isEmpty ? null : q,
        cursor: cursor,
        sort: sort,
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
      if (page.items.isNotEmpty && !page.statsSupported) {
        _listStatsSupported = false;
      }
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

  ValueListenable<MarketPreviewEntry> watchPreview(
    MarketItemDto item, {
    bool full = false,
  }) {
    final key = previewKeyOf(item);
    _previewWatchers[key] = (_previewWatchers[key] ?? 0) + 1;
    if (full) {
      _detailWatchers[key] = (_detailWatchers[key] ?? 0) + 1;
      _pictureQueue.removeWhere(
        (queued) => !queued.full && previewKeyOf(queued.item) == key,
      );
    }
    if (needsAppUpdate(item)) {
      return _notifierFor(key, const MarketPreviewEntry.needsUpdate());
    }
    final cached = _previewCache[key];
    if (cached != null) {
      // Promote to most-recently-used.
      _previewCache.remove(key);
      _previewCache[key] = cached;
      if (marketItemHasValidPictures(item)) {
        if (full) {
          _enqueuePictures(item, full: true, front: true);
        } else if (!_hasDetailWatchers(key)) {
          _enqueuePictures(item, full: false);
        }
      }
      return _notifierFor(key, cached);
    }
    if (_brokenPreviews.contains(key)) {
      return _notifierFor(key, const MarketPreviewEntry.broken());
    }
    if (_offline) {
      return _notifierFor(key, const MarketPreviewEntry.offline());
    }
    final notifier = _notifierFor(key, const MarketPreviewEntry.idle());
    _enqueuePreview(item, front: full);
    return notifier;
  }

  void requestDetailPreview(MarketItemDto item) {
    if (needsAppUpdate(item)) return;
    final key = previewKeyOf(item);
    if (marketItemHasValidPictures(item)) {
      _pictureQueue.removeWhere(
        (queued) => !queued.full && previewKeyOf(queued.item) == key,
      );
    }
    final cached = _previewCache[key];
    if (cached != null) {
      _previewCache.remove(key);
      _previewCache[key] = cached;
      if (marketItemHasValidPictures(item)) {
        _enqueuePictures(item, full: true, front: true);
      }
      return;
    }
    _priorityKeys.add(key);
    _enqueuePreview(item, front: true);
  }

  void releasePreview(MarketItemDto item, {bool full = false}) {
    final key = previewKeyOf(item);
    if (full) {
      final remainingDetail = (_detailWatchers[key] ?? 0) - 1;
      if (remainingDetail > 0) {
        _detailWatchers[key] = remainingDetail;
      } else {
        _detailWatchers.remove(key);
        _pictureQueue.removeWhere(
          (queued) => queued.full && previewKeyOf(queued.item) == key,
        );
      }
    }
    final remaining = (_previewWatchers[key] ?? 0) - 1;
    if (remaining > 0) {
      _previewWatchers[key] = remaining;
      if (!_hasCardWatchers(key)) {
        _pictureQueue.removeWhere(
          (queued) => !queued.full && previewKeyOf(queued.item) == key,
        );
      } else if (full &&
          !_hasDetailWatchers(key) &&
          _previewCache.containsKey(key) &&
          marketItemHasValidPictures(item)) {
        _enqueuePictures(item, full: false);
      }
      return;
    }
    _previewWatchers.remove(key);
    _previewQueue.removeWhere((queued) => previewKeyOf(queued) == key);
    _pictureQueue.removeWhere((queued) => previewKeyOf(queued.item) == key);
    if (!_previewCache.containsKey(key) &&
        !_inFlightPreviews.contains(key) &&
        !_priorityKeys.contains(key)) {
      _previewNotifiers.remove(key)?.dispose();
    }
  }

  ValueNotifier<MarketPreviewEntry> _notifierFor(
    String key,
    MarketPreviewEntry initial,
  ) {
    final existing = _previewNotifiers[key];
    if (existing != null) {
      if (existing.value.status != initial.status &&
          initial.status != MarketPreviewStatus.idle) {
        existing.value = initial;
      }
      return existing;
    }
    return _previewNotifiers[key] = ValueNotifier<MarketPreviewEntry>(initial);
  }

  void _enqueuePreview(MarketItemDto item, {bool front = false}) {
    final key = previewKeyOf(item);
    if (_inFlightPreviews.contains(key)) return;
    if (_previewQueue.any((queued) => previewKeyOf(queued) == key)) {
      if (front) {
        _previewQueue.removeWhere((queued) => previewKeyOf(queued) == key);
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
      final key = previewKeyOf(item);
      if (!_hasWatchers(key) && !_priorityKeys.contains(key)) {
        continue;
      }
      if (needsAppUpdate(item) || _inFlightPreviews.contains(key)) {
        continue;
      }
      final cached = _previewCache[key];
      if (cached != null) {
        _setPreview(key, cached);
        continue;
      }
      _inFlightPreviews.add(key);
      if (_inFlightPreviews.length > _peakConcurrentPreviews) {
        _peakConcurrentPreviews = _inFlightPreviews.length;
      }
      _setPreview(key, const MarketPreviewEntry.loading());
      unawaited(_loadOnePreview(item, key));
    }
  }

  Future<void> _loadOnePreview(MarketItemDto item, String key) async {
    try {
      final MarketPreviewEntry? entry;
      if (item.kind == MarketKindDto.scheme) {
        final info = await market.marketSchemeInfo(item: item);
        if (_disposed) return;
        entry = MarketPreviewEntry(
          status: MarketPreviewStatus.ready,
          schemeInfo: info,
          contentHash: item.contentHash,
        );
      } else {
        final loaded = await market.marketLoad(item: item);
        if (_disposed) return;
        entry = _parseLoadedPreview(item, loaded);
      }
      if (entry == null) {
        _brokenPreviews.add(key);
        _setPreview(key, const MarketPreviewEntry.broken());
      } else {
        _putPreviewCache(key, entry);
        _setPreview(key, entry);
        if (marketItemHasValidPictures(item)) {
          if (_hasDetailWatchers(key)) {
            _enqueuePictures(item, full: true, front: true);
          } else if (_hasCardWatchers(key)) {
            _enqueuePictures(item, full: false);
          }
        }
      }
    } catch (failure) {
      if (_disposed) return;
      if (failure is MarketErrorDto &&
          failure.code == MarketErrorCodeDto.needsAppUpdate) {
        _setPreview(key, const MarketPreviewEntry.needsUpdate());
      } else if (_isOfflineError(failure)) {
        _setPreview(key, const MarketPreviewEntry.offline());
      } else {
        _brokenPreviews.add(key);
        _setPreview(key, const MarketPreviewEntry.broken());
      }
    } finally {
      _inFlightPreviews.remove(key);
      _priorityKeys.remove(key);
      if (!_disposed &&
          !_hasWatchers(key) &&
          !_previewCache.containsKey(key)) {
        _previewNotifiers.remove(key)?.dispose();
      }
      if (!_disposed && _previewQueue.isNotEmpty) {
        _pumpPreviews();
      }
    }
  }

  void _enqueuePictures(
    MarketItemDto item, {
    required bool full,
    bool front = false,
  }) {
    if (_disposed || _offline) return;
    final key = previewKeyOf(item);
    final flightKey = '$key:${full ? 'full' : 'preview'}';
    if (_inFlightPictures.contains(flightKey)) return;
    if (full) {
      _pictureQueue.removeWhere(
        (queued) => !queued.full && previewKeyOf(queued.item) == key,
      );
    }
    final existingIdx = _pictureQueue.indexWhere(
      (queued) => queued.full == full && previewKeyOf(queued.item) == key,
    );
    if (existingIdx != -1) {
      if (front && existingIdx != 0) {
        final existing = _pictureQueue.removeAt(existingIdx);
        _pictureQueue.insert(0, existing);
      }
      return;
    }
    final req = (item: item, full: full);
    if (front) {
      _pictureQueue.insert(0, req);
    } else {
      _pictureQueue.add(req);
    }
    if (!_picturePumpScheduled) {
      _picturePumpScheduled = true;
      Future.microtask(_pumpPictures);
    }
  }

  void _pumpPictures() {
    _picturePumpScheduled = false;
    if (_disposed || _offline) return;
    while (_inFlightPictures.length < maxConcurrentPictureLoads &&
        _pictureQueue.isNotEmpty) {
      final req = _pictureQueue.removeAt(0);
      final key = previewKeyOf(req.item);
      final flightKey = '$key:${req.full ? 'full' : 'preview'}';
      if (_inFlightPictures.contains(flightKey)) continue;
      if (req.full) {
        if (!_hasDetailWatchers(key)) continue;
      } else {
        if (!_hasCardWatchers(key) || _hasDetailWatchers(key)) continue;
      }
      _inFlightPictures.add(flightKey);
      unawaited(_fetchPictures(req.item, key, full: req.full));
    }
  }

  Future<void> _fetchPictures(
    MarketItemDto item,
    String key, {
    required bool full,
  }) async {
    final flightKey = '$key:${full ? 'full' : 'preview'}';
    try {
      final res = await market.marketLoadPictures(item: item, full: full);
      if (_disposed || res.dir.isEmpty) return;
      final current = _previewCache[key] ?? _previewNotifiers[key]?.value;
      if (current == null || current.status != MarketPreviewStatus.ready) {
        return;
      }
      final isNewDir = full
          ? current.fullPictureDir != res.dir
          : current.previewPictureDir != res.dir;
      if (!res.changed && !isNewDir) return;
      final updated = current.withPictures(
        previewDir: full ? null : res.dir,
        fullDir: full ? res.dir : null,
      );
      if (_previewCache.containsKey(key)) {
        _previewCache[key] = updated;
      }
      _setPreview(key, updated);
    } catch (_) {
      // Missing pictures keep showing the theme's background colour, never an error.
    } finally {
      _inFlightPictures.remove(flightKey);
      if (!_disposed && _pictureQueue.isNotEmpty) {
        _pumpPictures();
      }
    }
  }

  /// Retries loading a previously failed or offline preview/detail entry.
  void retryPreview(MarketItemDto item) {
    if (needsAppUpdate(item)) return;
    final key = previewKeyOf(item);
    _brokenPreviews.remove(key);
    _priorityKeys.add(key);
    _enqueuePreview(item, front: true);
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
          previewPictureDir: loaded.pictureCacheDir,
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

  void _putPreviewCache(String key, MarketPreviewEntry entry) {
    _previewCache.remove(key);
    while (_previewCache.length >= maxCachedPreviews) {
      String? victim;
      for (final candidate in _previewCache.keys) {
        if (!_hasWatchers(candidate)) {
          victim = candidate;
          break;
        }
      }
      victim ??= _previewCache.keys.first;
      _previewCache.remove(victim);
      if (!_hasWatchers(victim) && !_inFlightPreviews.contains(victim)) {
        _previewNotifiers.remove(victim)?.dispose();
      }
    }
    _previewCache[key] = entry;
  }

  void _setPreview(String key, MarketPreviewEntry entry) {
    final notifier = _previewNotifiers[key];
    if (notifier != null) {
      notifier.value = entry;
    }
  }

  /// Drops cached preview payloads that have no mounted watchers, keeping list
  /// items, search state, and active cards intact.
  void evictUnusedPreviews() {
    final stale = <String>[
      for (final key in _previewCache.keys)
        if (!_hasWatchers(key) && !_inFlightPreviews.contains(key)) key,
    ];
    for (final key in stale) {
      _previewCache.remove(key);
      _previewNotifiers.remove(key)?.dispose();
    }
    _previewQueue.removeWhere((item) => !_hasWatchers(previewKeyOf(item)));
    _pictureQueue.removeWhere(
      (req) => !_hasWatchers(previewKeyOf(req.item)),
    );
  }

  // ---------- Download, Use, Report, Block ----------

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
      switch (item.kind) {
        case MarketKindDto.theme:
          if (result.disposition != 'alreadyInstalled') {
            controller.notifyThemeLibraryChanged();
          }
        case MarketKindDto.scheme:
          if (result.disposition != 'alreadyInstalled' ||
              controller.installedPackageFor(result.localId) == null) {
            await controller.reloadInstalledPackages();
          }
        case MarketKindDto.keyboard:
          if (result.disposition != 'alreadyInstalled' ||
              !controller.keyboards.any(
                (k) => k.id == keyboardBaseId(result.localId),
              )) {
            await controller.reloadKeyboardLibrary();
          }
      }
      if (_disposed) return result;
      _installed[item.id] = InstalledMarketItemDto(
        kind: item.kind,
        localId: result.localId,
        contentHash: result.contentHash,
      );
      _activationErrors.remove(item.id);
      _downloads.remove(item.id);
      _notify();
      unawaited(_reportDownloadInBackground(item));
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

  /// Applies an already-downloaded market item through the exact same path as
  /// 皮肤与键盘 (`controller.themeLibraryAction` + `core.applyTheme`),
  /// 方案库 (`controller.activateSchemePackage`), and
  /// 键盘方案 (`controller.applyKeyboardProfile`).
  Future<bool> useItem(MarketItemDto item) async {
    final rec = _installed[item.id];
    if (rec == null || !canUseItem(item)) return false;
    _applyingId = item.id;
    _activationErrors.remove(item.id);
    _notify();
    try {
      switch (item.kind) {
        case MarketKindDto.theme:
          await controller.themeLibraryAction(
            () => core.applyTheme(id: rec.localId),
            refresh: true,
            appliedThemeId: rec.localId,
          );
          _cachedActiveThemeId = rec.localId;
          return true;
        case MarketKindDto.scheme:
          if (controller.installedPackageFor(rec.localId) == null) {
            await controller.reloadInstalledPackages();
          }
          final ok = await controller.activateSchemePackage(rec.localId);
          if (!ok) {
            if (controller.hasPendingSchemaSelectionPrompt) {
              return false;
            }
            final err =
                controller.packageDeployError(rec.localId) ??
                controller.packageError;
            if (err != null && err.isNotEmpty) {
              _activationErrors[item.id] = err;
              throw StateError(err);
            }
            return false;
          }
          return true;
        case MarketKindDto.keyboard:
          final ok = await controller.applyKeyboardProfile(rec.localId);
          if (!ok) {
            if (controller.error != null) {
              throw StateError(controller.error!);
            }
            return false;
          }
          return true;
      }
    } catch (failure) {
      if (item.kind == MarketKindDto.scheme) {
        _activationErrors[item.id] = classifyMarketError(failure).message;
      }
      // If the local copy was deleted outside the market, re-sync so the card
      // reverts to 未安装 / 下载.
      unawaited(syncLocalState());
      rethrow;
    } finally {
      _applyingId = null;
      _notify();
    }
  }

  Future<void> _reportDownloadInBackground(MarketItemDto item) {
    if (!statsSupported || _disposed) return Future<void>.value();
    final existing = _pendingDownloadReports[item.id];
    if (existing != null) return existing;
    final authSeq = _authSeq;
    final signedIn = controller.accountUser != null;
    final future = () async {
      try {
        final stats = await market.marketRecordDownload(id: item.id);
        if (_disposed) return;
        _statsOverrides[item.id] = stats;
        if (signedIn && authSeq == _authSeq && !isOwnItem(item)) {
          _marks[item.id] = stats.liked;
        }
        _notify();
      } catch (_) {
        // Silent failure: download reporting never spoils the installation.
      } finally {
        _pendingDownloadReports.remove(item.id);
      }
    }();
    _pendingDownloadReports[item.id] = future;
    return future;
  }

  Future<void> _reportPendingDownloadsInBackground() {
    if (!statsSupported || _disposed) return Future<void>.value();
    final existing = _pendingReportsFlush;
    if (existing != null) return existing;
    final authSeq = _authSeq;
    final signedIn = controller.accountUser != null;
    final future = () async {
      try {
        final updated = await market.marketReportPendingDownloads();
        if (_disposed || updated.isEmpty) return;
        for (final entry in updated.entries) {
          _statsOverrides[entry.key] = entry.value;
          if (signedIn && authSeq == _authSeq && !_isOwnItemId(entry.key)) {
            _marks[entry.key] = entry.value.liked;
          }
        }
        _notify();
      } catch (_) {
        // Silent failure: pending download reporting never shows an error.
      } finally {
        _pendingReportsFlush = null;
      }
    }();
    _pendingReportsFlush = future;
    return future;
  }

  /// Toggles like optimistically with per-item serialization: rapid taps
  /// coalesce and finish in the final requested state, with at most one
  /// network request in flight per item.
  void toggleLike(
    MarketItemDto item, {
    void Function(Object failure)? onError,
  }) {
    if (_disposed ||
        !statsSupported ||
        isOwnItem(item) ||
        controller.accountUser == null) {
      return;
    }
    final target = !isLiked(item);
    _optimisticLike[item.id] = target;
    _desiredLike[item.id] = target;
    _notify();
    unawaited(_drainLikeQueue(item, onError: onError));
  }

  Future<void> _drainLikeQueue(
    MarketItemDto item, {
    void Function(Object failure)? onError,
  }) async {
    final itemId = item.id;
    if (_likeActive.contains(itemId)) return;
    _likeActive.add(itemId);
    final authSeq = _authSeq;
    try {
      final pendingDl = _pendingDownloadReports[itemId];
      if (pendingDl != null) {
        await pendingDl;
      }
      while (!_disposed && authSeq == _authSeq) {
        final target = _desiredLike.remove(itemId);
        if (target == null) break;
        if (_marks.containsKey(itemId) && _marks[itemId] == target) {
          if (!_desiredLike.containsKey(itemId)) {
            _optimisticLike.remove(itemId);
            _notify();
          }
          continue;
        }
        final reportDownloadFirst =
            !_marks.containsKey(itemId) && isInstalled(item);
        try {
          final stats = await market.marketSetLike(
            id: itemId,
            liked: target,
            reportDownloadFirst: reportDownloadFirst,
          );
          if (_disposed || authSeq != _authSeq) return;
          _statsOverrides[itemId] = stats;
          _marks[itemId] = stats.liked;
          if (!_desiredLike.containsKey(itemId)) {
            _optimisticLike.remove(itemId);
            _notify();
          }
        } catch (failure) {
          if (_disposed || authSeq != _authSeq) return;
          if (_desiredLike.containsKey(itemId)) {
            continue;
          }
          _optimisticLike.remove(itemId);
          if (failure is MarketErrorDto) {
            if (failure.code == MarketErrorCodeDto.ownItem) {
              _ownItemIds.add(itemId);
              _ownAuthorId ??= item.author.id;
            } else if (failure.code == MarketErrorCodeDto.unauthorized) {
              unawaited(
                controller.reloadAccountSession(checkSchemeProfile: false),
              );
            }
          }
          _notify();
          onError?.call(failure);
        }
      }
    } finally {
      _likeActive.remove(itemId);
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
    MarketSortDto? sort,
    String? query,
    List<MarketItemDto>? items,
    String? nextCursor,
    bool clearNextCursor = false,
    bool? loading,
    bool? offline,
    bool? statsSupported,
    Map<String, bool>? marks,
    Set<String>? ownItemIds,
    Map<String, double?>? downloads,
    Map<String, String>? downloadErrors,
    Set<String>? blockedAuthors,
    Map<String, String>? authorNames,
  }) {
    _initialized = true;
    _hasLoaded = true;
    _listSeq++;
    if (kind != null) _kind = kind;
    if (sort != null) _sort = sort;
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
    if (statsSupported != null) {
      _listStatsSupported = statsSupported;
      _marksUnsupported = !statsSupported;
    }
    if (marks != null) {
      _marks
        ..clear()
        ..addAll(marks);
    }
    if (ownItemIds != null) {
      _ownItemIds
        ..clear()
        ..addAll(ownItemIds);
    }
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
