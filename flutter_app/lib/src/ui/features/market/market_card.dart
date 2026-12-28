import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../keyboard/keyboard_pictures.dart';
import '../skin/theme_thumbnail.dart';
import 'market_state.dart';

/// Shared action button for a market item card or detail view:
/// 下载 -> progress -> 使用 -> 使用中, 需要更新 App, failed with 重试.
class MarketItemAction extends StatelessWidget {
  const MarketItemAction({
    super.key,
    required this.item,
    required this.state,
    required this.onDownload,
    required this.onUse,
    this.inDetail = false,
    this.block,
    this.compact = false,
  });

  final MarketItemDto item;
  final MarketState state;
  final VoidCallback onDownload;
  final VoidCallback onUse;
  final bool inDetail;
  final bool? block;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final block = this.block ?? !inDetail;

    if (MarketState.needsAppUpdate(item)) {
      return AppButton(
        '需要更新 App',
        rank: ButtonRank.secondary,
        block: block,
        onPress: null,
      );
    }

    if (state.isDownloading(item.id)) {
      final progress = state.downloadProgress(item.id);
      if (inDetail) {
        final label = progress == null
            ? '下载中'
            : '下载中 ${(progress * 100).round()}%';
        return AppButton(
          label,
          rank: ButtonRank.secondary,
          busy: true,
          onPress: null,
        );
      }
      return SizedBox(
        height: density.control,
        child: Center(
          child: AppProgress(label: '下载中', value: progress, gap: AppSpace.s4),
        ),
      );
    }

    if (state.downloadError(item.id) != null) {
      if (inDetail) {
        return AppButton(
          '重试下载',
          icon: AppIcons.refresh,
          rank: ButtonRank.primary,
          onPress: onDownload,
        );
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s4,
        children: [
          Text(
            '下载失败',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.caption.copyWith(color: palette.error),
          ),
          AppButton(
            '重试',
            icon: compact ? null : AppIcons.refresh,
            rank: ButtonRank.secondary,
            block: true,
            onPress: onDownload,
          ),
        ],
      );
    }

    if (state.isActive(item)) {
      return _UsingButton(block: block);
    }

    if (state.isInstalled(item)) {
      return AppButton(
        '使用',
        rank: inDetail ? ButtonRank.primary : ButtonRank.secondary,
        block: block,
        busy: state.applyingId == item.id,
        onPress: state.canUseItem(item) ? onUse : null,
      );
    }

    return AppButton(
      '下载',
      icon: compact && !inDetail ? null : AppIcons.download,
      rank: inDetail ? ButtonRank.primary : ButtonRank.secondary,
      block: block,
      onPress: state.offline ? null : onDownload,
    );
  }
}

/// Soft accent disabled button matching `.m-btn-using` in the prototype.
class _UsingButton extends StatelessWidget {
  const _UsingButton({required this.block});
  final bool block;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final ink = palette.onAccentSoft;
    return Semantics(
      button: true,
      enabled: false,
      label: '使用中',
      child: ExcludeSemantics(
        child: Container(
          constraints: BoxConstraints(minHeight: density.control),
          padding: EdgeInsets.symmetric(
            horizontal: density.isTouch ? AppSpace.s16 : AppSpace.s12,
          ),
          decoration: AppDecoration(
            gradient: palette.softFill,
            radius: density.controlRadius,
          ),
          child: Row(
            mainAxisSize: block ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: AppSpace.s8,
            children: [
              Icon(AppIcons.check, size: density.icon, color: ink),
              Flexible(
                child: Text(
                  '使用中',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.strong.copyWith(color: ink),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One card in the online market grid. Lazily watches its preview while mounted
/// near the viewport and releases pending interest on unmount.
class MarketCard extends StatefulWidget {
  const MarketCard({
    super.key,
    required this.controller,
    required this.state,
    required this.item,
    required this.onOpen,
    required this.onDownload,
    required this.onUse,
  });

  final AppController controller;
  final MarketState state;
  final MarketItemDto item;
  final VoidCallback onOpen;
  final VoidCallback onDownload;
  final VoidCallback onUse;

  @override
  State<MarketCard> createState() => _MarketCardState();
}

class _MarketCardState extends State<MarketCard> {
  late ValueListenable<MarketPreviewEntry> _preview;
  MarketPreviewEntry? _lastReady;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _preview = widget.state.watchPreview(widget.item);
    if (_preview.value.status == MarketPreviewStatus.ready) {
      _lastReady = _preview.value;
    }
  }

  @override
  void didUpdateWidget(MarketCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.contentHash != widget.item.contentHash ||
        oldWidget.state != widget.state) {
      if (oldWidget.item.id != widget.item.id) {
        _lastReady = null;
      } else if (_preview.value.status == MarketPreviewStatus.ready) {
        _lastReady = _preview.value;
      }
      oldWidget.state.releasePreview(oldWidget.item);
      _preview = widget.state.watchPreview(widget.item);
      if (_preview.value.status == MarketPreviewStatus.ready) {
        _lastReady = _preview.value;
      }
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
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final compact = WidthClass.of(context) == WidthClass.compact;
    final active = widget.state.isActive(widget.item);
    final side = wide ? AppSpace.s16 : AppSpace.s12;
    const corner = Radius.circular(AppRadius.lg);
    final innerCorner = Radius.circular(AppRadius.lg - AppDecoration.borderWidth);

    final body = ClipRRect(
      borderRadius: BorderRadius.all(innerCorner),
      child: Column(
        mainAxisSize: MainAxisSize.max,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Pressable(
            key: ValueKey('market-card-open-${widget.item.id}'),
            label: '${widget.item.name}，作者 ${widget.item.author.name}',
            radius: AppRadius.lg - AppDecoration.borderWidth,
            ringInside: true,
            bounce: false,
            onPress: widget.onOpen,
            builder: (context, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(color: palette.stageFill),
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: palette.line)),
                    ),
                    child: _MarketThumbnail(
                      controller: widget.controller,
                      item: widget.item,
                      preview: _preview,
                      fallbackReady: _lastReady,
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    side,
                    AppSpace.s12,
                    side,
                    AppSpace.s8,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: AppSpace.s2,
                    children: [
                      Text(
                        widget.item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.strong.copyWith(color: palette.ink),
                      ),
                      Text(
                        widget.item.author.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(side, 0, side, AppSpace.s12),
            child: MarketItemAction(
              item: widget.item,
              state: widget.state,
              compact: compact,
              onDownload: widget.onDownload,
              onUse: widget.onUse,
            ),
          ),
        ],
      ),
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Semantics(
        container: true,
        child: Container(
          key: ValueKey('market-card-${widget.item.id}'),
          decoration: AppDecoration(
            color: palette.surfaceFill,
            gradient: active ? palette.softFill : null,
            border: active
                ? palette.accentUi
                : _hovered
                ? palette.edge
                : palette.line,
            highlight: palette.highlight,
            shadows: _hovered ? palette.shadowThumb : const [],
            radius: corner.x,
          ),
          child: active
              ? PaletteScope(palette: palette.onTint, child: body)
              : body,
        ),
      ),
    );
  }
}

class _MarketThumbnail extends StatelessWidget {
  const _MarketThumbnail({
    required this.controller,
    required this.item,
    required this.preview,
    this.fallbackReady,
  });

  final AppController controller;
  final MarketItemDto item;
  final ValueListenable<MarketPreviewEntry> preview;
  final MarketPreviewEntry? fallbackReady;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return ValueListenableBuilder<MarketPreviewEntry>(
      valueListenable: preview,
      builder: (context, rawEntry, _) {
        final entry =
            (rawEntry.status == MarketPreviewStatus.idle ||
                    rawEntry.status == MarketPreviewStatus.loading) &&
                fallbackReady != null
            ? fallbackReady!
            : rawEntry;
        final isTheme = item.kind == MarketKindDto.theme;
        final ratio = isTheme ? ThemeThumbnail.ratio : KeyboardThumb.ratio;
        if (entry.status == MarketPreviewStatus.loading) {
          return AspectRatio(
            aspectRatio: ratio,
            child: LoadingPulse(child: ColoredBox(color: palette.control)),
          );
        }
        if (isTheme) {
          // Both ready (resolved looks) and broken/needsUpdate/idle (null looks
          // -> plain summary colors) share the exact same AspectRatio(360/400)
          // and ThemeThumbnail layout so previews never jump.
          return ThemeThumbnail.resolved(
            controller: controller,
            looks: entry.status == MarketPreviewStatus.ready
                ? entry.themeLooks
                : null,
          );
        }
        final kb = entry.status == MarketPreviewStatus.ready
            ? entry.keyboardPreview
            : null;
        if (kb == null) {
          return AspectRatio(
            aspectRatio: KeyboardThumb.ratio,
            child: ExcludeSemantics(
              child: CustomPaint(
                painter: StageDots(palette.dots),
                child: Center(
                  child: Icon(
                    AppIcons.keyboard,
                    size: AppIconSize.large,
                    color: palette.muted,
                  ),
                ),
              ),
            ),
          );
        }
        final theme = keyboardPreviewTheme(context, controller);
        final schemeName = keyboardSchemeName(controller);
        return AspectRatio(
          aspectRatio: KeyboardThumb.ratio,
          child: ExcludeSemantics(
            child: CustomPaint(
              painter: StageDots(palette.dots),
              child: FittedBox(
                child: KeyboardPicture(
                  controller: controller,
                  theme: theme,
                  schemeName: schemeName,
                  layoutJson: kb.previewLayoutJson,
                  mnemonics: kb.hasMnemonics,
                  radius: 16,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Skeleton card with the exact same geometry as [MarketCard] so arriving
/// items never jump.
class MarketCardSkeleton extends StatelessWidget {
  const MarketCardSkeleton({super.key, this.kind = MarketKindDto.theme});

  final MarketKindDto kind;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final side = wide ? AppSpace.s16 : AppSpace.s12;
    final innerCorner = Radius.circular(AppRadius.lg - AppDecoration.borderWidth);
    final ratio = kind == MarketKindDto.theme
        ? ThemeThumbnail.ratio
        : KeyboardThumb.ratio;

    return ExcludeSemantics(
      child: Container(
        decoration: AppDecoration(
          color: palette.surfaceFill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.all(innerCorner),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: palette.line)),
                ),
                child: AspectRatio(
                  aspectRatio: ratio,
                  child: LoadingPulse(
                    child: ColoredBox(color: palette.control),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpace.s12,
                  AppSpace.s12,
                  AppSpace.s12,
                  AppSpace.s8,
                ),
                child: LoadingPulse(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: AppSpace.s8,
                    children: [
                      Container(
                        height: 16,
                        decoration: AppDecoration(
                          color: palette.control,
                          radius: AppRadius.xs,
                        ),
                      ),
                      FractionallySizedBox(
                        widthFactor: 0.52,
                        child: Container(
                          height: 12,
                          decoration: AppDecoration(
                            color: palette.control,
                            radius: AppRadius.xs,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(side, 0, side, AppSpace.s12),
                child: LoadingPulse(
                  child: Container(
                    height: density.control,
                    decoration: AppDecoration(
                      color: palette.control,
                      radius: density.controlRadius,
                    ),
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
