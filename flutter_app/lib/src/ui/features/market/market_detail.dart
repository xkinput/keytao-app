import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../mobile_keyboard_preview.dart';
import '../../shell_frame.dart' show openSubPage;
import '../account/login.dart' show showAccountDialog;
import '../input/schema_selection.dart' show showPackageSchemaSelection;
import '../keyboard/keyboard_pictures.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/theme_thumbnail.dart' show ThemeThumbnail;
import 'market_card.dart';
import 'market_share_support.dart';
import 'market_state.dart';

/// Opens item detail as a sub-page for schemes (and on narrow windows < 600 px)
/// and as a large dialog for themes/keyboards on tablets and desktops, matching
/// the approved mockups.
Future<void> openMarketDetail(
  BuildContext context,
  AppController controller,
  MarketItemDto item, {
  bool? initialDark,
}) {
  if (item.kind == MarketKindDto.scheme ||
      WidthClass.of(context) == WidthClass.compact) {
    return openSubPage(
      context,
      controller,
      (_) => MarketDetailPage(
        controller: controller,
        item: item,
        initialDark: initialDark,
      ),
    );
  }
  return showAppDialog<void>(
    context,
    large: true,
    builder: (_) => _MarketDetailDialog(
      controller: controller,
      item: item,
      initialDark: initialDark,
    ),
  );
}

/// Opens the 举报 dialog for [item].
Future<void> showMarketReportDialog(
  BuildContext context,
  AppController controller,
  MarketItemDto item,
) => showAppDialog<void>(
  context,
  builder: (_) => _MarketReportDialog(
    state: MarketState.of(controller),
    item: item,
  ),
);

/// Opens the 「已屏蔽的作者」 dialog listing each blocked author with 「取消屏蔽」.
Future<void> showBlockedAuthorsDialog(
  BuildContext context,
  AppController controller,
) => showAppDialog<void>(
  context,
  builder: (_) => _BlockedAuthorsDialog(state: MarketState.of(controller)),
);

Future<void> downloadMarketItem(
  BuildContext context,
  MarketState state,
  MarketItemDto item,
) async {
  try {
    final result = await state.download(item);
    if (result != null && context.mounted) {
      final label = result.localName.isNotEmpty ? result.localName : item.name;
      showToast(
        context,
        result.disposition == 'alreadyInstalled'
            ? '已在本机「$label」'
            : '已下载「$label」',
      );
    }
  } catch (failure) {
    if (context.mounted) {
      showToast(context, classifyMarketError(failure).message);
    }
  }
}

Future<void> useMarketItem(
  BuildContext context,
  MarketState state,
  MarketItemDto item,
) async {
  try {
    final ok = await state.useItem(item);
    if (ok && context.mounted) {
      showToast(context, '已切换为「${item.name}」');
    }
  } catch (failure) {
    if (context.mounted) {
      showToast(context, classifyMarketError(failure).message);
    }
  }
}

Future<void> toggleMarketLike(
  BuildContext context,
  AppController controller,
  MarketState state,
  MarketItemDto item,
) async {
  if (controller.accountUser == null) {
    await showAccountDialog(
      context,
      controller,
      onSignedIn: () {
        if (!context.mounted) return;
        unawaited(_likeAfterSignIn(context, state, item));
      },
    );
    return;
  }
  state.toggleLike(
    item,
    onError: (failure) {
      if (context.mounted) {
        showToast(context, classifyMarketError(failure).message);
      }
    },
  );
}

Future<void> _likeAfterSignIn(
  BuildContext context,
  MarketState state,
  MarketItemDto item,
) async {
  await state.syncAccountMarketState();
  if (!context.mounted || !state.canLike(item) || state.isLiked(item)) return;
  state.toggleLike(
    item,
    onError: (failure) {
      if (context.mounted) {
        showToast(context, classifyMarketError(failure).message);
      }
    },
  );
}

Future<void> _blockAuthor(
  BuildContext context,
  MarketState state,
  MarketItemDto item, {
  required VoidCallback onBlocked,
}) async {
  final ok = await confirm(
    context,
    title: '屏蔽作者「${item.author.name}」？',
    text: '屏蔽后将不再显示该作者发布的内容。',
    ok: '屏蔽',
    danger: true,
  );
  if (!ok || !context.mounted) return;
  try {
    await state.blockAuthor(item.author.id, name: item.author.name);
    if (!context.mounted) return;
    showToast(
      context,
      '已屏蔽作者「${item.author.name}」',
      actionLabel: '撤销',
      onAction: () => unawaited(state.unblockAuthor(item.author.id)),
    );
    onBlocked();
  } catch (failure) {
    if (context.mounted) {
      showToast(context, classifyMarketError(failure).message);
    }
  }
}

List<List<MenuEntry>> _detailMenuGroups(
  BuildContext context,
  AppController controller,
  MarketState state,
  MarketItemDto item, {
  required VoidCallback onBlocked,
}) => [
  [
    MenuEntry(
      '举报',
      icon: AppIcons.alertTriangle,
      onPress: () => unawaited(showMarketReportDialog(context, controller, item)),
    ),
  ],
  [
    MenuEntry(
      '屏蔽此作者',
      icon: AppIcons.eyeOff,
      danger: true,
      onPress: () => unawaited(
        _blockAuthor(context, state, item, onBlocked: onBlocked),
      ),
    ),
  ],
];

/// Sub-page presentation of an item detail on phones.
class MarketDetailPage extends StatefulWidget {
  const MarketDetailPage({
    super.key,
    required this.controller,
    required this.item,
    this.initialDark,
  });

  final AppController controller;
  final MarketItemDto item;
  final bool? initialDark;

  @override
  State<MarketDetailPage> createState() => _MarketDetailPageState();
}

class _MarketDetailPageState extends State<MarketDetailPage> {
  late final MarketState _state = MarketState.of(widget.controller);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _state.requestDetailPreview(widget.item);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted ||
        ModalRoute.isCurrentOf(context) != true ||
        !widget.controller.hasPendingSchemaSelectionPrompt) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
      final prompt = widget.controller.takePendingSchemaSelectionPrompt();
      if (prompt == null) return;
      unawaited(
        showPackageSchemaSelection(
          context,
          widget.controller,
          prompt.packageKey,
          activateOnConfirm: prompt.activateOnConfirm,
          convert: prompt.convert,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final isScheme = widget.item.kind == MarketKindDto.scheme;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.controller, _state]),
      builder: (context, _) => PageScaffold(
        key: ValueKey('market-detail-page-${widget.item.id}'),
        title: widget.item.name,
        form: isScheme,
        onBack: () => Navigator.maybePop(context),
        gap: AppSpace.s16,
        actions: [
          AppMenuButton(
            label: '更多操作',
            groups: _detailMenuGroups(
              context,
              widget.controller,
              _state,
              widget.item,
              onBlocked: () => Navigator.maybePop(context),
            ),
          ),
        ],
        children: [
          if (isScheme)
            _MarketSchemeDetailContent(
              controller: widget.controller,
              state: _state,
              item: widget.item,
            )
          else
            _MarketDetailContent(
              controller: widget.controller,
              state: _state,
              item: widget.item,
              inDialog: false,
              initialDark: widget.initialDark,
              onBlocked: () => Navigator.maybePop(context),
            ),
        ],
      ),
    );
  }
}

/// Dialog presentation of an item detail on tablets and desktops.
class _MarketDetailDialog extends StatefulWidget {
  const _MarketDetailDialog({
    required this.controller,
    required this.item,
    this.initialDark,
  });

  final AppController controller;
  final MarketItemDto item;
  final bool? initialDark;

  @override
  State<_MarketDetailDialog> createState() => _MarketDetailDialogState();
}

class _MarketDetailDialogState extends State<_MarketDetailDialog> {
  late final MarketState _state = MarketState.of(widget.controller);

  @override
  void initState() {
    super.initState();
    _state.requestDetailPreview(widget.item);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, _state]),
    builder: (context, _) => DialogPane(
      title: widget.item.name,
      actions: [
        AppButton('关闭', onPress: () => Navigator.pop(context)),
        MarketItemAction(
          item: widget.item,
          state: _state,
          inDetail: true,
          onDownload: () =>
              unawaited(downloadMarketItem(context, _state, widget.item)),
          onUse: () => unawaited(useMarketItem(context, _state, widget.item)),
        ),
        if (_state.canLike(widget.item))
          MarketLikeButton(
            item: widget.item,
            state: _state,
            inDetail: true,
            onPress: () => unawaited(
              toggleMarketLike(context, widget.controller, _state, widget.item),
            ),
          ),
      ],
      child: _MarketDetailContent(
        controller: widget.controller,
        state: _state,
        item: widget.item,
        inDialog: true,
        initialDark: widget.initialDark,
        onBlocked: () => Navigator.pop(context),
      ),
    ),
  );
}

class _MarketSchemeDetailContent extends StatefulWidget {
  const _MarketSchemeDetailContent({
    required this.controller,
    required this.state,
    required this.item,
  });

  final AppController controller;
  final MarketState state;
  final MarketItemDto item;

  @override
  State<_MarketSchemeDetailContent> createState() =>
      _MarketSchemeDetailContentState();
}

class _MarketSchemeDetailContentState
    extends State<_MarketSchemeDetailContent> {
  late ValueListenable<MarketPreviewEntry> _preview;

  @override
  void initState() {
    super.initState();
    _preview = widget.state.watchPreview(widget.item);
  }

  @override
  void didUpdateWidget(_MarketSchemeDetailContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.contentHash != widget.item.contentHash ||
        oldWidget.state != widget.state) {
      oldWidget.state.releasePreview(oldWidget.item);
      _preview = widget.state.watchPreview(widget.item);
    }
  }

  @override
  void dispose() {
    widget.state.releasePreview(widget.item);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final item = widget.item;
    final date = formatMarketDate(item.publishedAt);
    final source = item.source?.trim() ?? '';
    final activationError = widget.state.schemeActivationError(item);
    final downloadLabel = item.contentBytes > BigInt.zero
        ? '下载 ${formatMarketBytes(item.contentBytes)}'
        : '下载';

    Widget actionControls({required bool fullWidth}) {
      final canLike = widget.state.canLike(item);
      final mainBtn = MarketItemAction(
        item: item,
        state: widget.state,
        inDetail: true,
        block: fullWidth,
        downloadLabel: downloadLabel,
        onDownload: () =>
            unawaited(downloadMarketItem(context, widget.state, item)),
        onUse: () => unawaited(useMarketItem(context, widget.state, item)),
      );
      if (!canLike) return mainBtn;
      if (fullWidth) {
        return LayoutBuilder(
          builder: (context, box) {
            final density = AppDensity.of(context);
            final scaler = MediaQuery.textScalerOf(context);
            final stackLike =
                (box.maxWidth - density.control - AppSpace.s8) <
                scaler.scale(72) + 32;
            if (stackLike) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s8,
                children: [
                  mainBtn,
                  MarketLikeButton(
                    item: item,
                    state: widget.state,
                    inDetail: true,
                    block: true,
                    onPress: () => unawaited(
                      toggleMarketLike(
                        context,
                        widget.controller,
                        widget.state,
                        item,
                      ),
                    ),
                  ),
                ],
              );
            }
            return Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(child: mainBtn),
                MarketLikeButton(
                  item: item,
                  state: widget.state,
                  inDetail: true,
                  onPress: () => unawaited(
                    toggleMarketLike(
                      context,
                      widget.controller,
                      widget.state,
                      item,
                    ),
                  ),
                ),
              ],
            );
          },
        );
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s8,
        children: [
          mainBtn,
          MarketLikeButton(
            item: item,
            state: widget.state,
            inDetail: true,
            onPress: () => unawaited(
              toggleMarketLike(context, widget.controller, widget.state, item),
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        AppCard(
          children: [
            LayoutBuilder(
              builder: (context, box) {
                final scaler = MediaQuery.textScalerOf(context);
                final inlineButton =
                    WidthClass.of(context) != WidthClass.compact &&
                    box.maxWidth >= scaler.scale(340) + 120;
                final leadInfo = Row(
                  spacing: AppSpace.s12,
                  children: [
                    buildMarketSchemeTile(
                      widget.controller,
                      item.name,
                      size: 56,
                    ),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: AppSpace.s2,
                        children: [
                          Text(
                            item.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.title.copyWith(color: palette.ink),
                          ),
                          Text(
                            '${item.author.name} · $date',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.caption
                                .merge(AppType.tabular)
                                .copyWith(color: palette.muted),
                          ),
                          if (widget.state.statsSupported)
                            Padding(
                              padding: const EdgeInsets.only(top: AppSpace.s2),
                              child: Wrap(
                                spacing: AppSpace.s12,
                                runSpacing: AppSpace.s4,
                                children: [
                                  MarketStatCount(
                                    key: ValueKey(
                                      'market-detail-downloads-${item.id}',
                                    ),
                                    icon: AppIcons.download,
                                    count: widget.state.downloadCountOf(item),
                                  ),
                                  MarketStatCount(
                                    key: ValueKey(
                                      'market-detail-likes-${item.id}',
                                    ),
                                    icon: AppIcons.heart,
                                    count: widget.state.likeCountOf(item),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                );
                if (inlineButton) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    spacing: AppSpace.s12,
                    children: [
                      Expanded(child: leadInfo),
                      actionControls(fullWidth: false),
                    ],
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s12,
                  children: [leadInfo, actionControls(fullWidth: true)],
                );
              },
            ),
          ],
        ),
        if (activationError case final err?)
          NoticeBanner(tone: Tone.error, title: err),
        if (item.description.isNotEmpty || source.isNotEmpty)
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s4,
            children: [
              if (item.description.isNotEmpty)
                Text(
                  item.description,
                  style: AppType.body.copyWith(color: palette.ink),
                ),
              if (source.isNotEmpty) _buildSourceLine(context, source),
            ],
          ),
        Semantics(
          header: true,
          child: Text(
            '方案信息',
            style: AppType.strong.copyWith(color: palette.muted),
          ),
        ),
        ValueListenableBuilder<MarketPreviewEntry>(
          valueListenable: _preview,
          builder: (context, entry, _) => _buildInfoBox(context, entry),
        ),
        Text(
          marketSchemeCopyrightDetail,
          key: const ValueKey('market-scheme-detail-copyright'),
          style: AppType.caption.copyWith(color: palette.muted),
        ),
      ],
    );
  }

  Widget _buildSourceLine(BuildContext context, String source) {
    final palette = AppPalette.of(context);
    final isLink = isMarketHttpUrl(source);
    if (!isLink) {
      return Text(
        '来源：$source',
        key: const ValueKey('market-scheme-detail-source'),
        style: AppType.caption.copyWith(color: palette.muted),
      );
    }
    return Wrap(
      key: const ValueKey('market-scheme-detail-source'),
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text('来源：', style: AppType.caption.copyWith(color: palette.muted)),
        Semantics(
          link: true,
          label: '打开来源 $source',
          child: Pressable(
            key: const ValueKey('market-scheme-detail-source-link'),
            label: '打开来源 $source',
            radius: AppRadius.xs,
            bounce: false,
            onPress: () => unawaited(widget.controller.open(source)),
            builder: (context, state) => Text(
              source,
              style: AppType.caption.copyWith(
                color: palette.accentText,
                decoration: state == PressState.hovered
                    ? TextDecoration.underline
                    : TextDecoration.none,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInfoBox(BuildContext context, MarketPreviewEntry entry) {
    if (entry.status == MarketPreviewStatus.needsUpdate) {
      return const NoticeBanner(
        tone: Tone.warning,
        title: '需要更新 App 后才能查看此方案的详细信息',
      );
    }
    if (entry.status == MarketPreviewStatus.offline ||
        (entry.status == MarketPreviewStatus.idle && widget.state.offline)) {
      return NoticeBanner(
        key: const ValueKey('market-scheme-detail-offline'),
        tone: Tone.warning,
        icon: AppIcons.cloudOff,
        title: '当前离线，无法加载方案信息',
        actions: [
          AppButton(
            '重试',
            key: const ValueKey('market-scheme-detail-retry'),
            icon: AppIcons.refresh,
            onPress: () => widget.state.retryPreview(widget.item),
          ),
        ],
      );
    }
    if (entry.status == MarketPreviewStatus.idle ||
        entry.status == MarketPreviewStatus.loading) {
      return const AppCard(
        children: [Skeleton(lines: 5, label: '正在加载方案信息…')],
      );
    }
    final info = entry.schemeInfo;
    if (entry.status == MarketPreviewStatus.broken || info == null) {
      return NoticeBanner(
        tone: Tone.error,
        title: '方案信息加载失败，请重试',
        actions: [
          AppButton(
            '重试',
            icon: AppIcons.refresh,
            onPress: () => widget.state.retryPreview(widget.item),
          ),
        ],
      );
    }

    final palette = AppPalette.of(context);
    final authors = <String>[];
    final seenAuthors = <String>{};
    String? version;
    final switches = <String>[];
    final seenSwitches = <String>{};
    final reverseLookup = <String>[];
    final seenReverse = <String>{};
    int? pageSize;

    for (final schema in info.schemas) {
      for (final author in schema.authors) {
        final trimmed = author.trim();
        if (trimmed.isNotEmpty && seenAuthors.add(trimmed)) {
          authors.add(trimmed);
        }
      }
      version ??= formatSchemeVersion(schema.version);
      for (final sw in schema.switches) {
        final label = sw.map((e) => e.trim()).where((e) => e.isNotEmpty).join(' / ');
        if (label.isNotEmpty && seenSwitches.add(label)) {
          switches.add(label);
        }
      }
      for (final rev in schema.reverseLookup) {
        final trimmed = rev.trim();
        if (trimmed.isNotEmpty && seenReverse.add(trimmed)) {
          reverseLookup.add(trimmed);
        }
      }
      if (pageSize == null && schema.pageSize != null && schema.pageSize! > 0) {
        pageSize = schema.pageSize;
      }
    }
    if (authors.isEmpty) {
      final fallbackAuthor = widget.item.scheme?.author?.trim() ?? '';
      if (fallbackAuthor.isNotEmpty) authors.add(fallbackAuthor);
    }
    version ??= formatSchemeVersion(widget.item.scheme?.version);

    final recommendedKeyboards = resolveRecommendedKeyboardNames(
      widget.controller.keyboards,
      info.schemas,
    );
    final hasScripts = info.hasScripts || widget.item.scheme?.hasScripts == true;
    final fileSizeBytes = info.totalBytes > BigInt.zero
        ? info.totalBytes
        : widget.item.contentBytes;

    final rows = <Widget>[
      if (authors.isNotEmpty)
        _SchemeInfoRow(
          label: '作者',
          child: Text(
            authors.join('\n'),
            style: AppType.body.copyWith(color: palette.ink),
          ),
        ),
      if (version != null)
        _SchemeInfoRow(
          label: '版本',
          child: Text(
            version,
            style: AppType.body
                .merge(AppType.tabular)
                .copyWith(color: palette.ink),
          ),
        ),
      if (info.schemas.isNotEmpty)
        _SchemeInfoRow(
          label: '包含方案',
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final s in info.schemas)
                MarketSchemeChip(s.name.trim().isNotEmpty ? s.name : s.id),
            ],
          ),
        ),
      if (switches.isNotEmpty)
        _SchemeInfoRow(
          label: '开关',
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [for (final sw in switches) MarketSchemeChip(sw)],
          ),
        ),
      if (info.entryCount > BigInt.zero)
        _SchemeInfoRow(
          label: '词条',
          child: Text(
            formatMarketCount(info.entryCount.toInt()),
            style: AppType.body
                .merge(AppType.tabular)
                .copyWith(color: palette.ink),
          ),
        ),
      if (reverseLookup.isNotEmpty)
        _SchemeInfoRow(
          label: '反查',
          child: Text(
            reverseLookup.join('、'),
            style: AppType.body.copyWith(color: palette.ink),
          ),
        ),
      if (pageSize != null)
        _SchemeInfoRow(
          label: '每页候选',
          child: Text(
            '$pageSize 个',
            style: AppType.body
                .merge(AppType.tabular)
                .copyWith(color: palette.ink),
          ),
        ),
      if (recommendedKeyboards.isNotEmpty)
        _SchemeInfoRow(
          key: const ValueKey('market-scheme-detail-recommended-keyboards'),
          label: '推荐键盘',
          child: Text(
            recommendedKeyboards.join('、'),
            style: AppType.body.copyWith(color: palette.ink),
          ),
        ),
      if (hasScripts)
        _SchemeInfoRow(
          key: const ValueKey('market-scheme-detail-scripts'),
          label: '脚本',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s4,
            children: [
              Icon(AppIcons.code, size: 15, color: palette.warningText),
              Flexible(
                child: Text(
                  '含 Lua 脚本',
                  style: AppType.body.copyWith(color: palette.warningText),
                ),
              ),
            ],
          ),
        ),
      if (info.fileCount > 0)
        _SchemeInfoRow(
          key: const ValueKey('market-scheme-detail-files'),
          label: '文件',
          onPress: () => unawaited(showMarketSchemeFilesDialog(context, info)),
          child: Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: Text(
                  '${info.fileCount} 个，${formatMarketBytes(fileSizeBytes)}',
                  style: AppType.body
                      .merge(AppType.tabular)
                      .copyWith(color: palette.ink),
                ),
              ),
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.small,
                color: palette.mutedControl,
              ),
            ],
          ),
        ),
    ];

    if (rows.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      key: const ValueKey('market-scheme-info-box'),
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) Container(height: 1, color: palette.line),
            rows[i],
          ],
        ],
      ),
    );
  }
}

class _SchemeInfoRow extends StatelessWidget {
  const _SchemeInfoRow({
    super.key,
    required this.label,
    required this.child,
    this.onPress,
  });

  final String label;
  final Widget child;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final row = LayoutBuilder(
      builder: (context, box) {
        final labelWidth = scaler.scale(64);
        final stacked = box.maxWidth < labelWidth + scaler.scale(110);
        if (stacked) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.s12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s4,
              children: [
                Text(label, style: AppType.caption.copyWith(color: palette.muted)),
                child,
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s12,
            children: [
              SizedBox(
                width: labelWidth,
                child: Text(
                  label,
                  style: AppType.body.copyWith(color: palette.muted),
                ),
              ),
              Expanded(child: child),
            ],
          ),
        );
      },
    );
    if (onPress == null) return row;
    return Pressable(
      label: label,
      radius: AppRadius.sm,
      bounce: false,
      onPress: onPress,
      builder: (_, _) => row,
    );
  }
}

class _MarketDetailContent extends StatefulWidget {
  const _MarketDetailContent({
    required this.controller,
    required this.state,
    required this.item,
    required this.inDialog,
    required this.onBlocked,
    this.initialDark,
  });

  final AppController controller;
  final MarketState state;
  final MarketItemDto item;
  final bool inDialog;
  final bool? initialDark;
  final VoidCallback onBlocked;

  @override
  State<_MarketDetailContent> createState() => _MarketDetailContentState();
}

class _MarketDetailContentState extends State<_MarketDetailContent> {
  bool? _dark;
  String _layer = 'letters';
  late ValueListenable<MarketPreviewEntry> _preview;
  MarketPreviewEntry? _lastReady;

  @override
  void initState() {
    super.initState();
    _dark = widget.initialDark;
    _preview = widget.state.watchPreview(widget.item, full: true);
    if (_preview.value.status == MarketPreviewStatus.ready) {
      _lastReady = _preview.value;
    }
  }

  @override
  void didUpdateWidget(_MarketDetailContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.contentHash != widget.item.contentHash ||
        oldWidget.state != widget.state) {
      if (oldWidget.item.id != widget.item.id) {
        _lastReady = null;
      } else if (_preview.value.status == MarketPreviewStatus.ready) {
        _lastReady = _preview.value;
      }
      oldWidget.state.releasePreview(oldWidget.item, full: true);
      _preview = widget.state.watchPreview(widget.item, full: true);
      if (_preview.value.status == MarketPreviewStatus.ready) {
        _lastReady = _preview.value;
      }
    }
  }

  @override
  void dispose() {
    widget.state.releasePreview(widget.item, full: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final dark = _dark ?? Theme.of(context).brightness == Brightness.dark;
    final item = widget.item;
    final date = formatMarketDate(item.publishedAt);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        ValueListenableBuilder<MarketPreviewEntry>(
          valueListenable: _preview,
          builder: (context, rawEntry, _) {
            final entry =
                (rawEntry.status == MarketPreviewStatus.idle ||
                        rawEntry.status == MarketPreviewStatus.loading) &&
                    _lastReady != null
                ? _lastReady!
                : rawEntry;
            return item.kind == MarketKindDto.theme
                ? _themeStages(context, entry, dark: dark)
                : _keyboardStage(context, entry, dark: dark);
          },
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: AppSpace.s4,
                children: [
                  if (!widget.inDialog)
                    Semantics(
                      header: true,
                      child: Text(item.name, style: AppType.title),
                    ),
                  Wrap(
                    spacing: AppSpace.s12,
                    runSpacing: AppSpace.s4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        item.author.name,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                      Text(
                        date,
                        style: AppType.caption
                            .merge(AppType.tabular)
                            .copyWith(color: palette.muted),
                      ),
                      if (widget.state.statsSupported) ...[
                        MarketStatCount(
                          key: ValueKey('market-detail-downloads-${item.id}'),
                          icon: AppIcons.download,
                          count: widget.state.downloadCountOf(item),
                        ),
                        MarketStatCount(
                          key: ValueKey('market-detail-likes-${item.id}'),
                          icon: AppIcons.heart,
                          count: widget.state.likeCountOf(item),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            if (widget.inDialog)
              AppMenuButton(
                label: '更多操作',
                groups: _detailMenuGroups(
                  context,
                  widget.controller,
                  widget.state,
                  item,
                  onBlocked: widget.onBlocked,
                ),
              ),
          ],
        ),
        if (item.description.isNotEmpty)
          Text(
            item.description,
            style: AppType.body.copyWith(color: palette.ink),
          ),
        if (!widget.inDialog)
          Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: MarketItemAction(
                  item: item,
                  state: widget.state,
                  inDetail: true,
                  block: true,
                  onDownload: () =>
                      unawaited(downloadMarketItem(context, widget.state, item)),
                  onUse: () =>
                      unawaited(useMarketItem(context, widget.state, item)),
                ),
              ),
              if (widget.state.canLike(item))
                MarketLikeButton(
                  item: item,
                  state: widget.state,
                  inDetail: true,
                  onPress: () => unawaited(
                    toggleMarketLike(
                      context,
                      widget.controller,
                      widget.state,
                      item,
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _themeStages(
    BuildContext context,
    MarketPreviewEntry entry, {
    required bool dark,
  }) {
    final loading =
        entry.status == MarketPreviewStatus.idle ||
        entry.status == MarketPreviewStatus.loading;
    final look = entry.status == MarketPreviewStatus.ready
        ? (dark ? entry.themeLooks?.dark : entry.themeLooks?.light)
        : null;
    final c = widget.controller;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        PreviewStage.candidate(
          label: '桌面候选框',
          loading: loading,
          controls: [
            Segmented<bool>(
              label: '预览浅深色',
              options: const {false: '浅色', true: '深色'},
              value: dark,
              onChanged: (value) => setState(() => _dark = value),
            ),
          ],
          child: loading
              ? null
              : look == null
              ? SizedBox(
                  width: 120,
                  child: ThemeThumbnail.resolved(
                    controller: c,
                    looks: null,
                  ),
                )
              : KeyedSubtree(
                  key: ValueKey(entry.pictureRevision),
                  child: buildMarketCandidatePreview(
                    controller: c,
                    theme: look,
                    preedit: c.candidatePreviewPreedit ?? 'f',
                    backgroundFallbackDirs: entry.detailPictureDirs,
                  ),
                ),
        ),
        PreviewStage.keyboard(
          label: '移动端键盘',
          loading: loading,
          child: loading
              ? null
              : look == null
              ? SizedBox(
                  width: 180,
                  child: ThemeThumbnail.resolved(
                    controller: c,
                    looks: null,
                  ),
                )
              : SizedBox(
                  key: ValueKey(entry.pictureRevision),
                  width: 400,
                  child: buildMarketThemeKeyboardPreview(
                    controller: c,
                    theme: look,
                    backgroundFallbackDirs: entry.detailPictureDirs,
                  ),
                ),
        ),
      ],
    );
  }

  Widget _keyboardStage(
    BuildContext context,
    MarketPreviewEntry entry, {
    required bool dark,
  }) {
    final loading =
        entry.status == MarketPreviewStatus.idle ||
        entry.status == MarketPreviewStatus.loading;
    final kb = entry.status == MarketPreviewStatus.ready
        ? entry.keyboardPreview
        : null;
    final c = widget.controller;
    return LayoutBuilder(
      builder: (context, box) {
        final scaler = MediaQuery.textScalerOf(context);
        final showLabel = box.maxWidth >= scaler.scale(330);
        return PreviewStage.keyboard(
          label: '键盘布局',
          showLabel: showLabel,
          loading: loading,
          controls: [
            Segmented<String>(
              label: '键盘层',
              options: const {
                'letters': '主键盘',
                'numbers': '数字层',
                'symbols': '符号层',
              },
              value: _layer,
              onChanged: (value) => setState(() => _layer = value),
            ),
            AppIconButton(
              dark ? AppIcons.sun : AppIcons.moon,
              label: dark ? '预览浅色' : '预览深色',
              onPress: () => setState(() => _dark = !dark),
            ),
          ],
          child: loading
              ? null
              : kb == null
              ? SizedBox(
                  width: 180,
                  child: ThemeThumbnail.resolved(
                    controller: c,
                    looks: null,
                  ),
                )
              : PhoneFrame(
                  child: MobileKeyboardPreview(
                    key: ValueKey('market-kb-${widget.item.id}-$_layer-$dark'),
                    userRoot: c.info.userRoot,
                    theme: keyboardPreviewTheme(context, c, dark: dark),
                    schemeName: keyboardSchemeName(c),
                    layoutJsonOverride: kb.previewLayoutJson,
                    layerName: _layer,
                    spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
                    mnemonicHintsOverride: kb.hasMnemonics,
                    showToolbar: false,
                    fullHeight: true,
                  ),
                ),
        );
      },
    );
  }
}

const _reportReasons = <(MarketReportReasonDto, String)>[
  (MarketReportReasonDto.infringement, '侵权'),
  (MarketReportReasonDto.sexual, '色情'),
  (MarketReportReasonDto.violence, '暴力'),
  (MarketReportReasonDto.spam, '广告'),
  (MarketReportReasonDto.other, '其他'),
];

class _MarketReportDialog extends StatefulWidget {
  const _MarketReportDialog({required this.state, required this.item});

  final MarketState state;
  final MarketItemDto item;

  @override
  State<_MarketReportDialog> createState() => _MarketReportDialogState();
}

class _MarketReportDialogState extends State<_MarketReportDialog> {
  MarketReportReasonDto _reason = MarketReportReasonDto.infringement;
  final _detail = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _detail.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.state.report(
        widget.item.id,
        reason: _reason,
        detail: _detail.text,
      );
      if (!mounted) return;
      Navigator.pop(context);
      showToast(context, '已提交举报');
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = classifyMarketError(failure).message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    return DialogPane(
      title: '举报',
      actions: [
        AppButton(
          '取消',
          onPress: _submitting ? null : () => Navigator.pop(context),
        ),
        AppButton(
          '提交举报',
          rank: ButtonRank.primary,
          busy: _submitting,
          onPress: _submit,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          Semantics(
            container: true,
            explicitChildNodes: true,
            label: '举报原因',
            child: RadioGroup<MarketReportReasonDto>(
              groupValue: _reason,
              onChanged: (next) {
                if (next != null && !_submitting) {
                  setState(() => _reason = next);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (value, label) in _reportReasons)
                    _RadioOptionRow(
                      label: label,
                      selected: _reason == value,
                      enabled: !_submitting,
                      onSelect: () => setState(() => _reason = value),
                      rowHeight: density.row,
                      labelStyle: density.labelStyle,
                    ),
                ],
              ),
            ),
          ),
          MarketCountedField(
            label: '补充说明（可选）',
            maxChars: marketDescriptionMaxChars,
            controller: _detail,
            placeholder: '可补充具体情况',
            lines: 3,
            enabled: !_submitting,
            error: _error,
          ),
        ],
      ),
    );
  }
}

class _BlockedAuthorsDialog extends StatefulWidget {
  const _BlockedAuthorsDialog({required this.state});
  final MarketState state;

  @override
  State<_BlockedAuthorsDialog> createState() => _BlockedAuthorsDialogState();
}

class _BlockedAuthorsDialogState extends State<_BlockedAuthorsDialog> {
  String? _unblocking;

  Future<void> _unblock(String authorId) async {
    if (_unblocking != null) return;
    setState(() => _unblocking = authorId);
    try {
      await widget.state.unblockAuthor(authorId);
      if (!mounted) return;
      if (widget.state.blockedAuthors.isEmpty) {
        Navigator.pop(context);
      }
    } catch (failure) {
      if (mounted) showToast(context, classifyMarketError(failure).message);
    } finally {
      if (mounted) setState(() => _unblocking = null);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.state,
    builder: (context, _) {
      final blocked = widget.state.blockedAuthors;
      return DialogPane(
        title: '已屏蔽的作者',
        actions: [
          AppButton('关闭', onPress: () => Navigator.pop(context)),
        ],
        child: SettingGroup(
          children: [
            for (final id in blocked)
              SettingTile(
                key: ValueKey('market-blocked-row-$id'),
                label: widget.state.blockedAuthorName(id),
                control: AppButton(
                  '取消屏蔽',
                  key: ValueKey('market-unblock-$id'),
                  rank: ButtonRank.secondary,
                  small: true,
                  busy: _unblocking == id,
                  onPress: _unblocking == null ? () => _unblock(id) : null,
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _RadioOptionRow extends StatelessWidget {
  const _RadioOptionRow({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onSelect,
    required this.rowHeight,
    required this.labelStyle,
  });

  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onSelect;
  final double rowHeight;
  final TextStyle labelStyle;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Pressable(
      label: label,
      button: false,
      bounce: false,
      checked: selected,
      exclusive: true,
      radius: AppRadius.xs,
      onPress: enabled ? onSelect : null,
      builder: (context, state) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: rowHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
          child: Row(
            spacing: AppSpace.s12,
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                padding: EdgeInsets.zero,
                decoration: AppDecoration(
                  gradient: selected ? AppPalette.accentFill : null,
                  color: state == PressState.hovered ? palette.hover : null,
                  border: selected ? null : palette.controlBorder,
                  radius: AppRadius.full,
                ),
                child: selected
                    ? const Icon(
                        AppIcons.check,
                        size: AppIconSize.small,
                        color: AppPalette.onAccent,
                      )
                    : null,
              ),
              Expanded(
                child: Text(
                  label,
                  style: labelStyle.copyWith(
                    color: state == PressState.disabled
                        ? palette.unselected
                        : palette.ink,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
