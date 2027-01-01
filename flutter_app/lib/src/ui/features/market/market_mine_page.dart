import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart' as market;
import '../../../rust/api/market.dart'
    show
        MarketItemDto,
        MarketItemStatusDto,
        MarketKindDto,
        MarketLoadedItemDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../../shell_frame.dart' show openSubPage;
import '../account/login.dart';
import '../keyboard/keyboard_pictures.dart' show KeyboardThumb;
import '../skin/theme_thumbnail.dart' show ThemeThumbnail;
import 'market_share_page.dart';
import 'market_share_support.dart';

/// Opens 「我的分享」 as a sub-page.
Future<void> openMarketMine(BuildContext context, AppController controller) =>
    openSubPage(
      context,
      controller,
      (_) => MarketMinePage(controller: controller),
    );

/// The signed-in user's shared themes and keyboards.
class MarketMinePage extends StatefulWidget {
  const MarketMinePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<MarketMinePage> createState() => _MarketMinePageState();
}

class _MarketMinePageState extends State<MarketMinePage> {
  static const _maxPreviewConcurrency = 4;
  static const _maxPictureConcurrency = 4;

  List<MarketItemDto> _items = const [];
  final _loadedPreviews = <String, MarketLoadedItemDto>{};
  final _fallbackPreviews = <String, MarketLoadedItemDto>{};
  final _previewPictureDirs = <String, String>{};
  final _pictureRevisions = <String, int>{};
  final _loadingPreviews = <String>{};
  final _failedPreviews = <String>{};
  final _visibleWatchers = <String, int>{};
  final _previewQueue = <MarketItemDto>[];
  final _pictureQueue = <MarketItemDto>[];
  final _inFlightPictures = <String>{};
  bool _previewPumpScheduled = false;
  bool _picturePumpScheduled = false;
  int _activePreviewLoads = 0;

  bool _loading = false;
  bool _loaded = false;
  bool _offline = false;
  bool _authRequired = false;
  String? _error;
  String? _withdrawingId;

  AppController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    openMarketMineCount++;
    _controller.addListener(_controllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_controller.accountUser == null) {
        setState(() => _authRequired = true);
        unawaited(_promptLogin());
      } else {
        unawaited(_load());
      }
    });
  }

  @override
  void dispose() {
    openMarketMineCount = openMarketMineCount > 0 ? openMarketMineCount - 1 : 0;
    _controller.removeListener(_controllerChanged);
    super.dispose();
  }

  void _controllerChanged() {
    if (!mounted) return;
    if (_authRequired && _controller.accountUser != null && !_loading) {
      setState(() {
        _authRequired = false;
        _error = null;
      });
      unawaited(_load());
    }
  }

  Future<void> _promptLogin() async {
    await showAccountDialog(
      context,
      _controller,
      onSignedIn: () {
        if (mounted) {
          setState(() {
            _authRequired = false;
            _error = null;
          });
          unawaited(_load());
        }
      },
    );
  }

  Future<void> _load() async {
    if (!mounted || _loading) return;
    if (_controller.accountUser == null) {
      setState(() => _authRequired = true);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _offline = false;
      _authRequired = false;
    });
    try {
      final result = await market.marketMine();
      if (!mounted) return;
      setState(() {
        _items = result.items;
        _loading = false;
        _loaded = true;
      });
    } catch (failure) {
      if (!mounted) return;
      final classified = classifyMarketError(failure);
      if (classified.isUnauthorized) {
        await _controller.reloadAccountSession(checkSchemeProfile: false);
        if (!mounted) return;
      }
      setState(() {
        _loading = false;
        _error = classified.message;
        _offline = classified.isOffline;
        _authRequired = classified.isUnauthorized;
      });
    }
  }

  String _previewKey(MarketItemDto item) => '${item.id}:${item.contentHash}';

  bool _isVisible(String key) => (_visibleWatchers[key] ?? 0) > 0;

  void _watchItem(MarketItemDto item) {
    if (item.kind == MarketKindDto.scheme) return;
    final key = _previewKey(item);
    _visibleWatchers[key] = (_visibleWatchers[key] ?? 0) + 1;
    if (_loadedPreviews.containsKey(key)) {
      if (marketItemHasValidPictures(item)) {
        _enqueuePictures(item);
      }
      return;
    }
    if (_loadingPreviews.contains(key) ||
        _failedPreviews.contains(key) ||
        _previewQueue.any((queued) => _previewKey(queued) == key)) {
      return;
    }
    _previewQueue.add(item);
    if (!_previewPumpScheduled) {
      _previewPumpScheduled = true;
      Future.microtask(_pumpPreviewQueue);
    }
  }

  void _releaseItem(MarketItemDto item) {
    if (item.kind == MarketKindDto.scheme) return;
    final key = _previewKey(item);
    final remaining = (_visibleWatchers[key] ?? 0) - 1;
    if (remaining > 0) {
      _visibleWatchers[key] = remaining;
      return;
    }
    _visibleWatchers.remove(key);
    _previewQueue.removeWhere((queued) => _previewKey(queued) == key);
    _pictureQueue.removeWhere((queued) => _previewKey(queued) == key);
  }

  void _pumpPreviewQueue() {
    _previewPumpScheduled = false;
    while (mounted &&
        _activePreviewLoads < _maxPreviewConcurrency &&
        _previewQueue.isNotEmpty) {
      final item = _previewQueue.removeAt(0);
      final key = _previewKey(item);
      if (!_isVisible(key) ||
          _loadedPreviews.containsKey(key) ||
          _loadingPreviews.contains(key)) {
        continue;
      }
      _activePreviewLoads++;
      _loadingPreviews.add(key);
      unawaited(_loadOnePreview(item, key));
    }
  }

  Future<void> _loadOnePreview(MarketItemDto item, String key) async {
    try {
      final loaded = await market.marketLoad(item: item);
      if (!mounted) return;
      setState(() {
        _loadedPreviews[key] = loaded;
        _fallbackPreviews[item.id] = loaded;
        if (loaded.pictureCacheDir case final dir? when dir.isNotEmpty) {
          _previewPictureDirs[key] = dir;
        }
        _loadingPreviews.remove(key);
      });
      if (marketItemHasValidPictures(item) && _isVisible(key)) {
        _enqueuePictures(item);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failedPreviews.add(key);
        _loadingPreviews.remove(key);
      });
    } finally {
      _activePreviewLoads--;
      if (mounted) _pumpPreviewQueue();
    }
  }

  void _enqueuePictures(MarketItemDto item) {
    final key = _previewKey(item);
    if (_inFlightPictures.contains(key) ||
        _pictureQueue.any((queued) => _previewKey(queued) == key)) {
      return;
    }
    _pictureQueue.add(item);
    if (!_picturePumpScheduled) {
      _picturePumpScheduled = true;
      Future.microtask(_pumpPictureQueue);
    }
  }

  void _pumpPictureQueue() {
    _picturePumpScheduled = false;
    while (mounted &&
        _inFlightPictures.length < _maxPictureConcurrency &&
        _pictureQueue.isNotEmpty) {
      final item = _pictureQueue.removeAt(0);
      final key = _previewKey(item);
      if (!_isVisible(key) || _inFlightPictures.contains(key)) {
        continue;
      }
      _inFlightPictures.add(key);
      unawaited(_loadOnePreviewPictures(item, key));
    }
  }

  Future<void> _loadOnePreviewPictures(MarketItemDto item, String key) async {
    try {
      final res = await market.marketLoadPictures(item: item, full: false);
      if (!mounted || res.dir.isEmpty) return;
      final isNewDir = _previewPictureDirs[key] != res.dir;
      if (!res.changed && !isNewDir) return;
      setState(() {
        _previewPictureDirs[key] = res.dir;
        _pictureRevisions[key] = (_pictureRevisions[key] ?? 0) + 1;
      });
    } catch (_) {
    } finally {
      _inFlightPictures.remove(key);
      if (mounted && _pictureQueue.isNotEmpty) {
        _pumpPictureQueue();
      }
    }
  }

  Future<void> _openShare() async {
    await openMarketShare(context, _controller);
    if (mounted && _controller.accountUser != null) {
      await _load();
    }
  }

  Future<void> _editItem(MarketItemDto item) async {
    final updated = await showAppDialog<MarketItemDto>(
      context,
      builder: (_) => _EditMineDialog(controller: _controller, item: item),
    );
    if (updated == null || !mounted) return;
    final newKey = _previewKey(updated);
    setState(() {
      _items = [
        for (final entry in _items)
          if (entry.id == updated.id) updated else entry,
      ];
      _failedPreviews.remove(newKey);
    });
    notifyMarketCatalogChanged(_controller);
    showToast(context, '已更新');
  }

  Future<void> _withdrawItem(MarketItemDto item) async {
    if (_withdrawingId != null) return;
    final confirmed = await confirm(
      context,
      title: '撤下「${item.name}」？',
      text: '撤下后其他用户将无法在在线市场中看到此项，本机文件不受影响。',
      ok: '撤下',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _withdrawingId = item.id;
      _error = null;
      _offline = false;
    });
    try {
      await market.marketWithdraw(id: item.id);
      if (!mounted) return;
      setState(() {
        _items = [
          for (final entry in _items)
            if (entry.id != item.id) entry,
        ];
        _withdrawingId = null;
      });
      notifyMarketCatalogChanged(_controller);
      showToast(context, '已撤下「${item.name}」');
    } catch (failure) {
      if (!mounted) return;
      final classified = classifyMarketError(failure);
      if (classified.isUnauthorized) {
        await _controller.reloadAccountSession(checkSchemeProfile: false);
        if (!mounted) return;
      }
      setState(() {
        _withdrawingId = null;
        _error = classified.message;
        _offline = classified.isOffline;
        _authRequired = classified.isUnauthorized;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final itemsSliver = _items.isEmpty
        ? null
        : SliverList.separated(
            key: const ValueKey('market-mine-list'),
            itemCount: _items.length,
            separatorBuilder: (_, _) => const SizedBox(height: AppSpace.s12),
            itemBuilder: (context, index) {
              final item = _items[index];
              final key = _previewKey(item);
              return _MineCard(
                key: ValueKey('market-mine-card-${item.id}'),
                controller: _controller,
                item: item,
                loaded: _loadedPreviews[key] ?? _fallbackPreviews[item.id],
                pictureCacheDir: _previewPictureDirs[key],
                pictureRevision: _pictureRevisions[key] ?? 0,
                loadingPreview: _loadingPreviews.contains(key),
                withdrawing: _withdrawingId == item.id,
                busy: _withdrawingId != null,
                onWatch: _watchItem,
                onRelease: _releaseItem,
                onEdit: () => _editItem(item),
                onWithdraw: () => _withdrawItem(item),
              );
            },
          );

    return PageScaffold(
      key: const ValueKey('market-mine-page'),
      title: '我的分享',
      onBack: () => Navigator.maybePop(context),
      gap: AppSpace.s16,
      actions: [
        AppButton(
          '分享',
          key: const ValueKey('market-mine-share-button'),
          rank: ButtonRank.primary,
          icon: AppIcons.upload,
          onPress: _openShare,
        ),
      ],
      sliver: itemsSliver,
      children: _buildBody(context),
    );
  }

  List<Widget> _buildBody(BuildContext context) {
    final children = <Widget>[];

    if (_error case final error?) {
      children.add(
        NoticeBanner(
          key: const ValueKey('market-mine-error-banner'),
          tone: _offline ? Tone.warning : Tone.error,
          icon: _offline ? AppIcons.cloud : null,
          title: error,
          actions: [
            if (_authRequired)
              AppButton(
                '登录',
                key: const ValueKey('market-mine-login-button'),
                rank: ButtonRank.primary,
                onPress: _promptLogin,
              )
            else
              AppButton(
                '重试',
                key: const ValueKey('market-mine-retry-button'),
                icon: AppIcons.refresh,
                onPress: _loading ? null : _load,
              ),
          ],
        ),
      );
    }

    if (_authRequired && !_loaded) {
      children.add(
        AppCard(
          children: [
            EmptyState(
              icon: AppIcons.user,
              title: '请先登录 KeyTao 账号',
              actions: [
                AppButton(
                  '登录',
                  key: const ValueKey('market-mine-empty-login'),
                  rank: ButtonRank.primary,
                  onPress: _promptLogin,
                ),
              ],
            ),
          ],
        ),
      );
      return children;
    }

    if (_loading && !_loaded) {
      children.add(
        Column(
          key: const ValueKey('market-mine-loading'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: const [
            _MineCardSkeleton(),
            _MineCardSkeleton(),
            _MineCardSkeleton(),
          ],
        ),
      );
      return children;
    }

    if (_loaded && _items.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('market-mine-empty'),
          children: [
            EmptyState(
              icon: AppIcons.upload,
              title: '还没有分享过内容',
              actions: [
                AppButton(
                  '分享',
                  icon: AppIcons.upload,
                  rank: ButtonRank.primary,
                  onPress: _openShare,
                ),
              ],
            ),
          ],
        ),
      );
      return children;
    }

    return children;
  }
}

class _MineCard extends StatefulWidget {
  const _MineCard({
    super.key,
    required this.controller,
    required this.item,
    required this.loaded,
    this.pictureCacheDir,
    this.pictureRevision = 0,
    required this.loadingPreview,
    required this.withdrawing,
    required this.busy,
    required this.onWatch,
    required this.onRelease,
    required this.onEdit,
    required this.onWithdraw,
  });

  final AppController controller;
  final MarketItemDto item;
  final MarketLoadedItemDto? loaded;
  final String? pictureCacheDir;
  final int pictureRevision;
  final bool loadingPreview;
  final bool withdrawing;
  final bool busy;
  final void Function(MarketItemDto) onWatch;
  final void Function(MarketItemDto) onRelease;
  final VoidCallback onEdit;
  final VoidCallback onWithdraw;

  @override
  State<_MineCard> createState() => _MineCardState();
}

class _MineCardState extends State<_MineCard> {
  @override
  void initState() {
    super.initState();
    widget.onWatch(widget.item);
  }

  @override
  void didUpdateWidget(_MineCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.contentHash != widget.item.contentHash) {
      oldWidget.onRelease(oldWidget.item);
      widget.onWatch(widget.item);
    }
  }

  @override
  void dispose() {
    widget.onRelease(widget.item);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final item = widget.item;
    final loaded = widget.loaded;
    final pictureCacheDir = widget.pictureCacheDir;
    final pictureRevision = widget.pictureRevision;
    final loadingPreview = widget.loadingPreview;
    final withdrawing = widget.withdrawing;
    final busy = widget.busy;
    final onEdit = widget.onEdit;
    final onWithdraw = widget.onWithdraw;
    final palette = AppPalette.of(context);
    final width = WidthClass.of(context);
    final wide = width >= WidthClass.expanded;
    final thumbWidth = width == WidthClass.compact ? 120.0 : 160.0;
    final hidden = item.status == MarketItemStatusDto.hidden;
    final note = item.note;

    final isScheme = item.kind == MarketKindDto.scheme;
    final Widget thumb;
    if (isScheme) {
      thumb = buildMarketSchemeTile(controller, item.name, size: 56);
    } else {
      final thumbChild = MarketLoadedThumb(
        controller: controller,
        kind: item.kind,
        loaded: loaded,
        loading: loadingPreview,
        backgroundFallbackDirs: [
          if (pictureCacheDir != null && pictureCacheDir.isNotEmpty)
            pictureCacheDir,
        ],
        pictureRevision: pictureRevision,
      );
      final thumbRatio = item.kind == MarketKindDto.theme
          ? ThemeThumbnail.ratio
          : KeyboardThumb.ratio;
      thumb = Container(
        width: thumbWidth,
        height: thumbWidth / thumbRatio,
        decoration: AppDecoration(
          color: palette.stageFill,
          border: palette.line,
          radius: AppRadius.sm,
        ),
        clipBehavior: Clip.antiAlias,
        child: item.kind == MarketKindDto.keyboard &&
                loaded?.keyboardPreview != null
            ? CustomPaint(painter: StageDots(palette.dots), child: thumbChild)
            : thumbChild,
      );
    }

    final source = item.source?.trim() ?? '';
    final info = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        Wrap(
          spacing: AppSpace.s8,
          runSpacing: AppSpace.s4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              item.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.title,
            ),
            StatusBadge(
              hidden ? '已下架' : '已发布',
              tone: hidden ? Tone.error : Tone.success,
            ),
          ],
        ),
        Text.rich(
          TextSpan(
            style: AppType.caption.copyWith(color: palette.muted),
            children: [
              TextSpan(text: '${marketKindLabel(item.kind)} · '),
              TextSpan(
                text: formatMarketDate(item.publishedAt),
                style: AppType.tabular,
              ),
            ],
          ),
        ),
        if (item.description.isNotEmpty)
          Text(
            item.description,
            style: AppType.body.copyWith(color: palette.muted),
          ),
        if (isScheme && source.isNotEmpty)
          Text(
            '来源：$source',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppType.caption.copyWith(color: palette.muted),
          ),
        if (hidden && note != null && note.isNotEmpty)
          Container(
            key: ValueKey('market-mine-reason-${item.id}'),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpace.s12,
              vertical: AppSpace.s8,
            ),
            decoration: AppDecoration(
              color: palette.errorSoft,
              radius: AppRadius.sm,
            ),
            child: Semantics(
              liveRegion: true,
              child: Text(
                '下架原因：$note',
                style: AppType.caption.copyWith(color: palette.error),
              ),
            ),
          ),
      ],
    );

    final top = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s12,
      children: [
        thumb,
        Expanded(child: info),
      ],
    );

    final actions = Wrap(
      spacing: AppSpace.s8,
      runSpacing: AppSpace.s8,
      alignment: WrapAlignment.end,
      children: [
        AppButton(
          isScheme ? '修改信息' : '改名称和介绍',
          key: ValueKey('market-mine-edit-${item.id}'),
          icon: AppIcons.pencil,
          onPress: busy ? null : onEdit,
        ),
        AppButton(
          '撤下',
          key: ValueKey('market-mine-withdraw-${item.id}'),
          icon: AppIcons.trash,
          rank: ButtonRank.danger,
          busy: withdrawing,
          onPress: busy ? null : onWithdraw,
        ),
      ],
    );

    return Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.all(AppSpace.s16),
        decoration: AppDecoration(
          color: palette.surfaceFill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: AppSpace.s12,
                children: [
                  Expanded(child: top),
                  actions,
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s12,
                children: [
                  top,
                  Container(
                    padding: const EdgeInsets.only(top: AppSpace.s8),
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: palette.line)),
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: actions,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _MineCardSkeleton extends StatelessWidget {
  const _MineCardSkeleton();

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final thumbWidth = WidthClass.of(context) == WidthClass.compact
        ? 120.0
        : 160.0;
    return Container(
      padding: const EdgeInsets.all(AppSpace.s16),
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: AppSpace.s12,
        children: [
          ExcludeSemantics(
            child: LoadingPulse(
              child: SizedBox(
                width: thumbWidth,
                child: AspectRatio(
                  aspectRatio: ThemeThumbnail.ratio,
                  child: DecoratedBox(
                    decoration: AppDecoration(
                      color: palette.control,
                      radius: AppRadius.sm,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const Expanded(child: Skeleton(lines: 3, label: '加载中')),
        ],
      ),
    );
  }
}

class _EditMineDialog extends StatefulWidget {
  const _EditMineDialog({required this.controller, required this.item});

  final AppController controller;
  final MarketItemDto item;

  @override
  State<_EditMineDialog> createState() => _EditMineDialogState();
}

class _EditMineDialogState extends State<_EditMineDialog> {
  late final _name = TextEditingController(text: widget.item.name);
  late final _description = TextEditingController(
    text: widget.item.description,
  );
  late final _source = TextEditingController(text: widget.item.source ?? '');
  bool _saving = false;
  bool _authEnded = false;
  String? _fieldError;
  String? _sourceError;
  String? _bannerError;

  bool get _isScheme => widget.item.kind == MarketKindDto.scheme;

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _source.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _name.text.trim();
    final desc = _description.text.trim();
    final source = _source.text.trim();
    if (name.isEmpty || marketCharCount(name) > marketNameMaxChars) {
      setState(() {
        _fieldError = '请填写 1 到 64 个字符的名称';
        _sourceError = null;
      });
      return;
    }
    if (marketCharCount(desc) > marketDescriptionMaxChars) {
      setState(() {
        _fieldError = '介绍不能超过 200 个字符';
        _sourceError = null;
      });
      return;
    }
    if (_isScheme &&
        (source.isEmpty || marketCharCount(source) > marketSourceMaxChars)) {
      setState(() {
        _fieldError = null;
        _sourceError = '请填写 1 到 300 个字符的来源';
      });
      return;
    }
    setState(() {
      _saving = true;
      _fieldError = null;
      _sourceError = null;
      _bannerError = null;
      _authEnded = false;
    });
    try {
      final updated = await market.marketUpdate(
        id: widget.item.id,
        name: name,
        description: desc,
        source: _isScheme ? source : null,
      );
      if (!mounted) return;
      Navigator.pop(context, updated);
    } catch (failure) {
      if (!mounted) return;
      final classified = classifyMarketError(failure);
      if (classified.isUnauthorized) {
        await widget.controller.reloadAccountSession(checkSchemeProfile: false);
        if (!mounted) return;
      }
      setState(() {
        _saving = false;
        if (classified.atField) {
          _fieldError = classified.message;
        } else {
          _bannerError = classified.message;
          _authEnded = classified.isUnauthorized;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: _isScheme ? '修改信息' : '改名称和介绍',
    actions: [
      AppButton(
        '取消',
        onPress: _saving ? null : () => Navigator.pop(context),
      ),
      AppButton(
        '保存',
        key: const ValueKey('market-edit-save'),
        rank: ButtonRank.primary,
        busy: _saving,
        onPress: _saving ? null : _save,
      ),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        if (_bannerError case final error?)
          NoticeBanner(
            key: const ValueKey('market-edit-error-banner'),
            tone: Tone.error,
            title: error,
            actions: [
              if (_authEnded)
                AppButton(
                  '登录',
                  rank: ButtonRank.primary,
                  onPress: _saving
                      ? null
                      : () => showAccountDialog(
                          context,
                          widget.controller,
                          onSignedIn: () {
                            if (mounted) unawaited(_save());
                          },
                        ),
                ),
            ],
          ),
        MarketCountedField(
          fieldKey: const ValueKey('market-edit-name'),
          label: '名称',
          maxChars: marketNameMaxChars,
          controller: _name,
          enabled: !_saving,
          autofocus: true,
          textInputAction: TextInputAction.next,
          onChanged: (_) {
            if (_fieldError != null) setState(() => _fieldError = null);
          },
        ),
        MarketCountedField(
          fieldKey: const ValueKey('market-edit-desc'),
          label: '介绍',
          maxChars: marketDescriptionMaxChars,
          controller: _description,
          lines: 4,
          enabled: !_saving,
          error: _fieldError,
          onChanged: (_) {
            if (_fieldError != null) setState(() => _fieldError = null);
          },
        ),
        if (_isScheme)
          MarketCountedField(
            fieldKey: const ValueKey('market-edit-source'),
            label: '来源',
            maxChars: marketSourceMaxChars,
            controller: _source,
            placeholder: '原作者或项目网址',
            enabled: !_saving,
            error: _sourceError,
            onChanged: (_) {
              if (_sourceError != null) setState(() => _sourceError = null);
            },
          ),
      ],
    ),
  );
}
