import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../mobile_keyboard_preview.dart';
import '../../schema_logo.dart' show SchemaLogo;
import '../../shell_frame.dart' show openSubPage;
import '../keyboard/keyboard_pictures.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/skin_previews.dart' show previewSchemeName;
import '../skin/system_font_picker.dart' show SystemFontCatalog;
import '../skin/theme_thumbnail.dart' show ThemeThumbnailView;
import 'market_card.dart';
import 'market_state.dart';

/// Opens item detail as a sub-page on narrow windows (< 600 px) and as a
/// large dialog on tablets and desktops, matching the prototype.
Future<void> openMarketDetail(
  BuildContext context,
  AppController controller,
  MarketItemDto item, {
  bool? initialDark,
}) {
  if (WidthClass.of(context) == WidthClass.compact) {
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

Future<void> _downloadItem(
  BuildContext context,
  MarketState state,
  MarketItemDto item,
) async {
  try {
    final result = await state.download(item);
    if (result != null && context.mounted) {
      showToast(context, '已下载「${item.name}」');
    }
  } catch (_) {
    if (context.mounted) {
      showToast(context, '下载失败：${item.name}');
    }
  }
}

Future<void> _useItem(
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
      showToast(context, errorText(failure));
    }
  }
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
    text: '屏蔽后将不再显示该作者发布的主题与键盘。',
    ok: '屏蔽',
    danger: true,
  );
  if (!ok || !context.mounted) return;
  try {
    await state.blockAuthor(item.author.id);
    if (!context.mounted) return;
    onBlocked();
    showToast(context, '已屏蔽作者「${item.author.name}」');
  } catch (failure) {
    if (context.mounted) {
      showToast(context, errorText(failure));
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
    _state.requestDetailPreview(widget.item);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, _state]),
    builder: (context, _) => PageScaffold(
      key: ValueKey('market-detail-page-${widget.item.id}'),
      title: widget.item.name,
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
          onDownload: () => unawaited(_downloadItem(context, _state, widget.item)),
          onUse: () => unawaited(_useItem(context, _state, widget.item)),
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

  @override
  void initState() {
    super.initState();
    _dark = widget.initialDark;
    _preview = widget.state.watchPreview(widget.item);
  }

  @override
  void didUpdateWidget(_MarketDetailContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.state != widget.state) {
      oldWidget.state.releasePreview(oldWidget.item.id);
      _preview = widget.state.watchPreview(widget.item);
    }
  }

  @override
  void dispose() {
    widget.state.releasePreview(widget.item.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final dark = _dark ?? Theme.of(context).brightness == Brightness.dark;
    final item = widget.item;
    final date = MarketState.formatDate(item.publishedAt);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        ValueListenableBuilder<MarketPreviewEntry>(
          valueListenable: _preview,
          builder: (context, entry, _) => item.kind == MarketKindDto.theme
              ? _themeStages(context, entry, dark: dark)
              : _keyboardStage(context, entry, dark: dark),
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
          MarketItemAction(
            item: item,
            state: widget.state,
            inDetail: false,
            onDownload: () =>
                unawaited(_downloadItem(context, widget.state, item)),
            onUse: () => unawaited(_useItem(context, widget.state, item)),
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
    final keyboard =
        c.keyboards.where((k) => k.current).firstOrNull ??
        c.keyboards.firstOrNull;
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
                  width: 240,
                  child: ThemeThumbnailView(
                    controller: c,
                    looks: null,
                    centerCandidate: true,
                  ),
                )
              : Padding(
                  padding: const EdgeInsets.all(AppSpace.s8),
                  child: CandidatePanelPreview(
                    theme: look,
                    userRoot: c.info.userRoot,
                    fontCatalog: SystemFontCatalog.forController(c),
                    orientation: PanelOrientationDto.horizontal,
                    showPreedit: true,
                    preedit: c.candidatePreviewPreedit ?? 'f',
                    candidateCount: 5,
                    candidates: c.candidatePreviewCandidates,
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
                  width: 240,
                  child: ThemeThumbnailView(
                    controller: c,
                    looks: null,
                    centerCandidate: true,
                  ),
                )
              : SizedBox(
                  width: 400,
                  child: CandidatePanelPreview(
                    theme: look,
                    userRoot: c.info.userRoot,
                    fontCatalog: SystemFontCatalog.forController(c),
                    orientation: PanelOrientationDto.horizontal,
                    showPreedit: false,
                    candidateCount: 5,
                    candidates: c.candidatePreviewCandidates,
                    keyboard: true,
                    showKeyboardCandidates: true,
                    editorPreview: true,
                    keyboardSettings: c.androidSettings,
                    keyboardLayoutJsonOverride: keyboard?.previewLayoutJson,
                    spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
                    keyboardSchemeName: previewSchemeName(c),
                    keyboardLogo: SchemaLogo(controller: c, size: 28),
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
          controlSpacing: AppSpace.s8,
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
                  width: 240,
                  child: ThemeThumbnailView(
                    controller: c,
                    looks: null,
                    centerCandidate: true,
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
        _error = errorText(failure);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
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
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s4,
            children: [
              ListenableBuilder(
                listenable: _detail,
                builder: (context, _) => Row(
                  spacing: AppSpace.s8,
                  children: [
                    Expanded(
                      child: ExcludeSemantics(
                        child: Text(
                          '补充说明（可选）',
                          style: AppType.label.copyWith(
                            color: palette.mutedControl,
                          ),
                        ),
                      ),
                    ),
                    Text(
                      '${_detail.text.length}/200',
                      style: AppType.caption
                          .merge(AppType.tabular)
                          .copyWith(color: palette.muted),
                    ),
                  ],
                ),
              ),
              AppTextField(
                label: '补充说明（可选）',
                hideLabel: true,
                controller: _detail,
                placeholder: '可补充具体情况',
                lines: 3,
                enabled: !_submitting,
                error: _error,
                inputFormatters: [LengthLimitingTextInputFormatter(200)],
              ),
            ],
          ),
        ],
      ),
    );
  }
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
