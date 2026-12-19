import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../platform/ime_accessibility.dart';
import '../rust/api/types.dart';
import 'ai_subscription_dialog.dart';
import 'candidate_panel_preview.dart';
import 'color_picker.dart';
import 'keyboard_library.dart';
import 'login.dart';
import 'mobile_toolbar_editor.dart';
import 'onboarding.dart' show AiSetupGuide;
import 'app_icons.dart';
import 'rime_sync_dialog.dart';
import 'system_font_picker.dart';
import 'theme.dart';
import 'theme_background_preview.dart';
import 'theme_editor.dart';
import 'theme_library.dart';
import 'theme_reveal.dart';
import 'widgets.dart';

Future<bool?> showCloudPackageTransfer(
  BuildContext context,
  AppController controller, {
  required String schemeKey,
  String? packageId,
  int totalBytes = 0,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showFDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context, _, animation) => _CloudPackageTransferDialog(
      controller: controller,
      schemeKey: schemeKey,
      packageId: packageId,
      totalBytes: totalBytes,
      animation: animation,
    ),
  );
}

class _CloudPackageTransferDialog extends StatefulWidget {
  const _CloudPackageTransferDialog({
    required this.controller,
    required this.schemeKey,
    required this.packageId,
    required this.totalBytes,
    required this.animation,
  });

  final AppController controller;
  final String schemeKey;
  final String? packageId;
  final int totalBytes;
  final Animation<double> animation;

  @override
  State<_CloudPackageTransferDialog> createState() =>
      _CloudPackageTransferDialogState();
}

class _CloudPackageTransferDialogState
    extends State<_CloudPackageTransferDialog> {
  Map<String, dynamic>? _preview;
  String? _error;
  bool _loading = true;
  bool _transferring = false;
  bool _succeeded = false;

  bool get _upload => widget.packageId == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (_upload) {
        try {
          final preview = await widget.controller.previewCloudPackage(
            widget.schemeKey,
          );
          if (!mounted) return;
          setState(() {
            _loading = false;
            _preview = preview;
            if (preview == null) {
              _error = widget.controller.cloudTransferError ?? '上传失败';
            }
          });
        } catch (failure) {
          if (mounted) {
            setState(() {
              _loading = false;
              _error = errorText(failure);
            });
          }
        }
      } else {
        await _transfer();
      }
    });
  }

  Future<void> _transfer() async {
    if (_transferring) return;
    setState(() {
      _loading = false;
      _transferring = true;
    });
    try {
      final c = widget.controller;
      final succeeded = _upload
          ? await c.uploadCloudPackage(
              widget.schemeKey,
              expectedSha256: _preview!['sha256'] as String,
            )
          : await c.downloadCloudPackage(widget.packageId!);
      if (!mounted) return;
      setState(() {
        _transferring = false;
        _succeeded = succeeded;
        if (!succeeded) {
          _error = c.cloudTransferError ?? (_upload ? '上传失败' : '下载失败');
        }
      });
      if (succeeded) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (mounted) Navigator.pop(context, true);
      }
    } catch (failure) {
      if (mounted) {
        setState(() {
          _transferring = false;
          _error = errorText(failure);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final progress = widget.controller.cloudTransferProgress;
      final matching =
          progress?.direction == (_upload ? 'upload' : 'download') &&
          progress?.schemeKey == widget.schemeKey;
      final total = matching
          ? progress!.totalBytes
          : BigInt.from(_preview?['archive_size'] as num? ?? widget.totalBytes);
      final sent = _succeeded
          ? total
          : matching
          ? progress!.bytesTransferred
          : BigInt.zero;
      final fraction = total > BigInt.zero
          ? (sent.toDouble() / total.toDouble()).clamp(0.0, 1.0)
          : 0.0;
      final canClose = !_loading && !_transferring && !_succeeded;
      return PopScope(
        canPop: canClose,
        child: AppDialog(
          title: _upload ? '上传方案' : '下载方案',
          animation: widget.animation,
          actions: [
            if (canClose && _error != null)
              ActionButton('关闭', onPress: () => Navigator.pop(context, false))
            else if (canClose) ...[
              ActionButton('取消', onPress: () => Navigator.pop(context, false)),
              ActionButton('确认上传', primary: true, onPress: _transfer),
            ],
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading) const FProgress(),
              if (_error case final error?) ErrorMessage(error),
              if (_succeeded)
                StatusMessage(
                  _upload ? '上传成功' : '下载成功',
                  icon: AppIcons.circleCheck,
                  color: successColor(context),
                ),
              if (_transferring || _succeeded) ...[
                FDeterminateProgress(value: fraction),
                const SizedBox(height: 8),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '${formatLogBytes(sent)} / ${formatLogBytes(total)} · '
                    '${(fraction * 100).floor()}%',
                  ),
                ),
              ],
              if (canClose && _error == null && _preview != null) ...[
                Text(
                  '${(_preview!['files'] as List).length} 个文件 · '
                  '${(total.toDouble() / (1024 * 1024)).toStringAsFixed(2)} MB',
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      (_preview!['files'] as List).cast<String>().join('\n'),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

String cloudSyncDate(String? value) {
  if (value == null) return '—';
  return DateTime.tryParse(value)?.toLocal().toString().split('.').first ??
      value;
}

class SettingsCard extends StatefulWidget {
  const SettingsCard({
    super.key,
    required this.controller,
    this.hero,
    this.inputCells = const [],
  }) : appearance = false;

  const SettingsCard.skin({super.key, required this.controller})
    : appearance = true,
      hero = null,
      inputCells = const [];

  final AppController controller;
  final Widget? hero;
  final List<Widget> inputCells;
  final bool appearance;

  @override
  State<SettingsCard> createState() => _SettingsCardState();
}

class _SettingsCardState extends State<SettingsCard> {
  AppController get controller => widget.controller;
  int _themeLibraryRevision = 0;
  Timer? _previewTimer;
  ImeUiSettingsDto? _previewSource;
  UiColorSchemeDto? _previewScheme;
  PanelOrientationDto? _previewOrientation;
  String? _previewAccent;
  String? _previewBackground;
  double? _previewRadius;
  bool _resetRadius = false;
  double? _previewFontSize;
  double? _previewMaxWidth;
  bool _resetMaxWidth = false;
  String _desktopSkinPreview = 'desktop';

  @override
  void dispose() {
    _previewTimer?.cancel();
    super.dispose();
  }

  void _schedulePreview(VoidCallback update, {bool immediate = false}) {
    if (!mounted) return;
    _previewTimer?.cancel();
    if (immediate) {
      setState(update);
    } else {
      _previewTimer = Timer(const Duration(milliseconds: 80), () {
        setState(update);
      });
    }
  }

  void _resetPreview() {
    _previewTimer?.cancel();
    _previewScheme = null;
    _previewOrientation = null;
    _previewAccent = null;
    _previewBackground = null;
    _previewRadius = null;
    _resetRadius = false;
    _previewFontSize = null;
    _previewMaxWidth = null;
    _resetMaxWidth = false;
  }

  Future<void> _savePreview({
    UiColorSchemeDto? colorScheme,
    PanelOrientationDto? orientation,
    bool? hideCandidatePanel,
    String? accentColor,
    String? backgroundColor,
    double? fontSize,
    double? cornerRadius,
    bool resetCornerRadius = false,
  }) async {
    if (!mounted) return;
    _previewTimer?.cancel();
    setState(() {
      _previewScheme = colorScheme ?? _previewScheme;
      _previewOrientation = orientation ?? _previewOrientation;
      _previewAccent = accentColor ?? _previewAccent;
      _previewBackground = backgroundColor ?? _previewBackground;
      _previewFontSize = fontSize ?? _previewFontSize;
      _previewRadius = resetCornerRadius
          ? null
          : cornerRadius ?? _previewRadius;
      if (cornerRadius != null || resetCornerRadius) {
        _resetRadius = resetCornerRadius;
      }
    });
    final saved = await controller.saveUi(
      colorScheme: colorScheme,
      orientation: orientation,
      hideCandidatePanel: hideCandidatePanel,
      accentColor: accentColor,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      cornerRadius: cornerRadius,
      resetCornerRadius: resetCornerRadius,
    );
    if (!saved && mounted) setState(_resetPreview);
  }

  @override
  Widget build(BuildContext context) {
    final settings = controller.uiSettings;
    if (!identical(settings, _previewSource)) {
      _previewSource = settings;
      _resetPreview();
    }
    return widget.appearance ? _skin(context) : _input(context);
  }

  Widget _candidatePageSize() {
    final c = controller;
    final enabled = !c.busy && (!c.isAndroid || c.storageReady);
    return LayoutBuilder(
      builder: (context, constraints) => SettingRow(
        '候选个数',
        keepInline: constraints.maxWidth >= 240,
        controlMaxWidth: 160,
        child: Semantics(
          label: '候选个数',
          enabled: enabled,
          child: SizedBox(
            width: constraints.maxWidth.clamp(0.0, 160.0),
            child: FSelect<int>(
              size: context.platformVariant.touch
                  ? FTextFieldSizeVariant.sm
                  : FTextFieldSizeVariant.md,
              enabled: enabled,
              control: FSelectControl.lifted(
                value: c.candidatePageSize ?? 0,
                onChange: (value) =>
                    c.saveCandidatePageSize(value == 0 ? null : value),
              ),
              items: {
                '跟随方案': 0,
                for (var size = 1; size <= 10; size++) '$size': size,
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _candidateSettings() {
    final c = controller;
    final s = c.uiSettings;
    if (s == null) {
      return HairlineGridCell(
        child: SettingRow(
          AppStrings.checking,
          child: ActionButton(
            AppStrings.recheck,
            onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
          ),
        ),
      );
    }
    return _settingsCell('候选', [
      BigTextRadioGroup<PanelOrientationDto?>(
        label: '候选模式',
        value: s.hideCandidatePanel ? null : s.orientation,
        options: const {...orientations, null: '隐藏'},
        onChanged: c.canSaveTheme
            ? (value) => value == null
                  ? c.saveHideCandidatePanel(true)
                  : _savePreview(orientation: value, hideCandidatePanel: false)
            : null,
      ),
      _candidatePageSize(),
      if (c.usesIbusSystemPanel)
        SettingRow(
          AppStrings.candidatePanelMaxWidth,
          child: Text(
            AppStrings.ibusUnsupported,
            style: context.theme.typography.body.sm.copyWith(
              color: AppPalette.of(context).muted,
            ),
          ),
        )
      else
        _candidatePanelMaxWidth(),
      if (c.showsEmbeddedComposition)
        _separated(
          SwitchSetting(
            AppStrings.embedded,
            value: s.effectiveEmbeddedComposition,
            onChanged: c.canSaveTheme && !s.hideCandidatePanel
                ? c.saveEmbedded
                : null,
          ),
        ),
      if (c.isWindows)
        _separated(
          SwitchSetting(
            '托盘显示中英状态',
            value: s.showTrayModeIndicator,
            onChanged: c.canSaveTheme ? c.saveShowTrayModeIndicator : null,
          ),
        ),
    ]);
  }

  Widget _input(BuildContext context) {
    final c = controller;
    final s = c.uiSettings;
    final preview = c.isMobile
        ? c.isAndroid && !c.storageReady
              ? null
              : _preview(context, keyboard: true)
        : !c.usesIbusSystemPanel && s != null && !s.hideCandidatePanel
        ? _preview(context)
        : null;
    if (widget.hero case final hero?) {
      final palette = AppPalette.of(context);
      const radius = BorderRadius.all(Radius.circular(16));
      final panel = BoxDecoration(
        color: palette.surface,
        border: Border.all(color: palette.hairline),
        borderRadius: radius,
      );
      final accent = ChromeAccent.of(context);
      final darkCard = Theme.of(context).brightness == Brightness.dark;
      final backgroundImageId = ChromeAccent.backgroundImageIdOf(context);
      final background = themeBackgroundImage(c.info.userRoot, backgroundImageId);
      DecoratedBox schemeCard(Widget child) => DecoratedBox(
        key: const ValueKey('workbench-current-card'),
        decoration: panel.copyWith(
          border: Border.all(
            color: Color.lerp(palette.hairline, accent, .35)!,
          ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              palette.surface,
              Color.lerp(palette.controlSurface, accent, .10)!,
            ],
          ),
        ),
        child: background == null
            ? child
            : Stack(
                fit: StackFit.passthrough,
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ClipRRect(
                        borderRadius: radius,
                        child: ShaderMask(
                          blendMode: BlendMode.dstIn,
                          shaderCallback: (bounds) => LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: darkCard
                                ? const [
                                    Colors.transparent,
                                    Color(0x30FFFFFF),
                                    Color(0x68FFFFFF),
                                  ]
                                : const [
                                    Colors.transparent,
                                    Color(0x45FFFFFF),
                                    Color(0x90FFFFFF),
                                  ],
                            stops: const [.35, .62, .92],
                          ).createShader(bounds),
                          child: Image(
                            image: background,
                            fit: BoxFit.cover,
                            alignment: Alignment.bottomRight,
                            excludeFromSemantics: true,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                  ),
                  child,
                ],
              ),
      );
      DecoratedBox trialCard(Widget child) => DecoratedBox(
        key: const ValueKey('workbench-trial-card'),
        decoration: panel,
        child: child,
      );
      final trial = Padding(
        padding: const EdgeInsets.all(16),
        child: Section(
          title: '输入试打',
          icon: AppIcons.keyboard,
          children: [
            const FTextField(
              key: ValueKey('workbench-trial-input'),
              hint: AppStrings.testInput,
              maxLines: 3,
            ),
            if (preview != null) ...[
              EyebrowLabel(c.isMobile ? '键盘预览' : '候选框预览'),
              preview,
            ],
          ],
        ),
      );
      return Padding(
        padding: MediaQuery.sizeOf(context).width >= 720
            ? const EdgeInsets.fromLTRB(20, 4, 20, 20)
            : const EdgeInsets.only(top: 4, bottom: 16),
        child: LayoutBuilder(
          builder: (context, bounds) {
            if (bounds.maxWidth < 700) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [schemeCard(hero), trialCard(trial)],
              );
            }
            return Table(
              defaultVerticalAlignment: TableCellVerticalAlignment.intrinsicHeight,
              columnWidths: const {1: FixedColumnWidth(16)},
              children: [
                TableRow(
                  children: [
                    schemeCard(hero),
                    const SizedBox.shrink(),
                    trialCard(trial),
                  ],
                ),
              ],
            );
          },
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!c.isMobile &&
            c.info.platform != BridgePlatform.macOs &&
            preview != null)
          preview,
        HairlineGridSection(
          children: [
            if (!c.isMobile && c.info.platform != BridgePlatform.macOs)
              _candidateSettings(),
            if (c.isMobile) ..._mobile(context),
            ...widget.inputCells,
            if (c.info.platform == BridgePlatform.macOs || c.isMobile)
              HairlineGridCell(child: _cloudPrediction(context)),
          ],
        ),
      ],
    );
  }

  Widget _cloudPrediction(BuildContext context) {
    const title = '云端联想';
    final c = controller;
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final dark = colors.brightness == Brightness.dark;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final settings = c.cloudPredictionSettings;
    final editable = settings != null && c.accountUser != null && !c.busy;
    final reason =
        c.aiEntitlement?.exhaustionReason ?? AiSubscriptionEntryReason.general;
    final exhaustion = switch (reason) {
      AiSubscriptionEntryReason.trialExhausted => '体验用量已用完',
      AiSubscriptionEntryReason.trialExpired => '3 天免费体验已结束',
      AiSubscriptionEntryReason.dailyQuotaExceeded => '今日 AI 用量已用完',
      AiSubscriptionEntryReason.monthlyQuotaExceeded => '本月 AI 用量已用完',
      _ => null,
    };
    const amber = Color(0xFFD97706);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        const EyebrowLabel('KeyTao AI 智能服务'),
        AiCurrentPlanCard(controller: c, showUsage: true),
        if (exhaustion != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: amber.withValues(alpha: dark ? .18 : .10),
              border: Border.all(
                color: amber.withValues(alpha: dark ? .45 : .32),
              ),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    Icon(
                      AppIcons.alertCircle,
                      size: 16,
                      color: dark ? const Color(0xFFFBBF24) : amber,
                    ),
                    Text(
                      exhaustion,
                      style: typography.sm.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                ActionButton(
                  c.aiEntitlement!.trial || c.aiEntitlement!.expired
                      ? '继续订阅使用'
                      : '升级额度',
                  primary: true,
                  compact: true,
                  onPress: () =>
                      showAiSubscriptionDialog(context, c, reason: reason),
                ),
              ],
            ),
          ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.card,
            border: Border.all(color: colors.border),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: EdgeInsets.all(c.isMobile ? 14 : 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                SwitchSetting(
                  title,
                  value: settings?.enabled ?? false,
                  onChanged: editable
                      ? (value) => c.saveCloudPrediction(enabled: value)
                      : null,
                ),
                Text(
                  '开启后，最近上屏的文字（以及开启输入中联想时的编码与本地候选）会发送到 KeyTao 服务器生成联想。',
                  style: typography.xs.copyWith(color: colors.mutedForeground),
                ),
                if (c.accountUser == null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: colors.secondary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          '请先登录 KeyTao 账号以开启云端联想',
                          style: typography.xs.copyWith(
                            color: colors.mutedForeground,
                          ),
                        ),
                        ActionButton(
                          '前往登录',
                          compact: true,
                          onPress: c.bridgeReady
                              ? () => showAccountDialog(context, c)
                              : null,
                        ),
                      ],
                    ),
                  ),
                if (settings != null && settings.enabled) ...[
                  Divider(height: 1, color: colors.border),
                  SwitchSetting(
                    '输入中也联想',
                    value: settings.composing,
                    onChanged: editable
                        ? (value) => c.saveCloudPrediction(composing: value)
                        : null,
                  ),
                  ChoiceSetting<CloudPredictionTriggerDto>(
                    label: '触发方式',
                    value: settings.trigger,
                    options: const {
                      CloudPredictionTriggerDto.auto: '自动',
                      CloudPredictionTriggerDto.space: '空格',
                    },
                    onChanged: editable
                        ? (value) => c.saveCloudPrediction(trigger: value)
                        : null,
                  ),
                  SliderSetting(
                    label: '延迟',
                    value: settings.delayMs.toDouble(),
                    min: 200,
                    max: 1000,
                    divisions: 16,
                    unit: ' ms',
                    onChanged: editable
                        ? (value) =>
                              c.saveCloudPrediction(delayMs: value.round())
                        : null,
                  ),
                ],
              ],
            ),
          ),
        ),
        if (c.isMobile || isMacOs)
          AiSetupGuide(
            controller: c,
            enablePrediction: editable
                ? () => c.saveCloudPrediction(enabled: true)
                : null,
            accessibilityBuilder: isMacOs
                ? (onEffectiveChanged) => _ImeAccessibilityCard(
                    onEffectiveChanged: onEffectiveChanged,
                  )
                : null,
            onOpenPlan: () => c.accountUser == null && c.bridgeReady
                ? showAccountDialog(context, c)
                : showAiSubscriptionDialog(context, c, reason: reason),
          ),
      ],
    );
  }

  Widget _framedMobilePreview(
    BuildContext context, {
    UiColorSchemeDto? appearance,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (appearance != null) ...[
        Center(child: EyebrowLabel(colorSchemes[appearance]!)),
        const SizedBox(height: 8),
      ],
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 390, maxHeight: 360),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 390,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: AppPalette.of(context).hairline),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: _preview(
                    context,
                    keyboard: true,
                    appearance: appearance,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );

  Widget _floatingPreviewSwitcher(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    return Container(
      key: const ValueKey('desktop-skin-preview-mode'),
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: palette.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.hairline),
        boxShadow: const [
          BoxShadow(
            color: Color(0x18000000),
            blurRadius: 10,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2,
        children: [
          for (final entry in const {
            'desktop': '桌面候选框',
            'mobile': '移动端键盘',
            'both': '双端预览',
          }.entries)
            FTappable(
              onPress: _desktopSkinPreview == entry.key
                  ? null
                  : () => setState(() => _desktopSkinPreview = entry.key),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: _desktopSkinPreview == entry.key
                      ? accent.withValues(alpha: 0.16)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: _desktopSkinPreview == entry.key
                        ? accent.withValues(alpha: 0.55)
                        : Colors.transparent,
                  ),
                ),
                child: Text(
                  entry.value,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: _desktopSkinPreview == entry.key
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: _desktopSkinPreview == entry.key
                        ? accent
                        : palette.muted,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _withFloatingPreviewSwitcher(
    BuildContext context,
    Widget child, {
    required bool show,
    bool padTop = false,
  }) {
    if (!show) return child;
    return Stack(
      children: [
        if (padTop)
          Padding(padding: const EdgeInsets.only(top: 40), child: child)
        else
          child,
        Positioned(
          top: 10,
          right: 12,
          child: _floatingPreviewSwitcher(context),
        ),
      ],
    );
  }

  Widget _skin(BuildContext context) {
    final c = controller;
    final settings = c.uiSettings;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final showPanel =
        !c.usesIbusSystemPanel &&
        (c.isMobile || settings?.hideCandidatePanel == false);
    final showDesktopSwitcher = !c.isMobile && !c.usesIbusSystemPanel;
    final showMobilePreview =
        !c.isMobile &&
        !c.usesIbusSystemPanel &&
        (_desktopSkinPreview == 'mobile' || _desktopSkinPreview == 'both');
    final showDesktopPreview =
        showPanel &&
        (c.isMobile ||
            _desktopSkinPreview == 'desktop' ||
            _desktopSkinPreview == 'both');
    final inlineMacControls =
        isMacOs && _desktopSkinPreview == 'desktop';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (inlineMacControls)
          LayoutBuilder(
            builder: (context, constraints) {
              final controls = _candidateSettings();
              if (!showPanel) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showDesktopSwitcher)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: _floatingPreviewSwitcher(context),
                        ),
                      ),
                    controls,
                  ],
                );
              }
              final preview = _withFloatingPreviewSwitcher(
                context,
                _preview(context),
                show: showDesktopSwitcher,
              );
              return constraints.maxWidth >= 660
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: controls),
                        Expanded(child: preview),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [preview, controls],
                    );
            },
          )
        else if (showMobilePreview && showDesktopPreview)
          _withFloatingPreviewSwitcher(
            context,
            LayoutBuilder(
              builder: (context, constraints) {
                final desktopPreview = _preview(context);
                final mobilePreview = Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: _framedMobilePreview(context),
                );
                return constraints.maxWidth >= 900
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(child: desktopPreview),
                          Expanded(child: mobilePreview),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [desktopPreview, mobilePreview],
                      );
              },
            ),
            show: showDesktopSwitcher,
            padTop: true,
          )
        else if (showMobilePreview)
          _withFloatingPreviewSwitcher(
            context,
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth >= 860) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 16,
                      children: [
                        for (final scheme in const [
                          UiColorSchemeDto.light,
                          UiColorSchemeDto.dark,
                        ])
                          Expanded(
                            child: _framedMobilePreview(
                              context,
                              appearance: scheme,
                            ),
                          ),
                      ],
                    );
                  }
                  return _framedMobilePreview(context);
                },
              ),
            ),
            show: showDesktopSwitcher,
            padTop: true,
          )
        else if (showDesktopPreview)
          _withFloatingPreviewSwitcher(
            context,
            LayoutBuilder(
              builder: (context, constraints) {
                if (!c.isMobile && constraints.maxWidth >= 800) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final scheme in const [
                        UiColorSchemeDto.light,
                        UiColorSchemeDto.dark,
                      ])
                        Expanded(child: _preview(context, appearance: scheme)),
                    ],
                  );
                }
                return _preview(context, keyboard: c.isMobile);
              },
            ),
            show: showDesktopSwitcher,
          )
        else if (showDesktopSwitcher)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Align(
              alignment: Alignment.centerRight,
              child: _floatingPreviewSwitcher(context),
            ),
          ),
        HairlineGridSection(
          minCellWidth: 420,
          children: [
            if (isMacOs && !inlineMacControls) _candidateSettings(),
            _keyboardLibrary(context),
            if (c.isMobile) _mobileKeyboardControls(),
            if (c.usesIbusSystemPanel)
              const HairlineGridCell(
                child: StatusMessage(AppStrings.ibusThemeUnsupported),
              )
            else if (settings == null) ...[
              if (!isMacOs) _candidateSettings(),
            ] else ...[
              _settingsCell('配色', [
                BigTextRadioGroup<UiColorSchemeDto>(
                  label: '配色方案',
                  value: settings.colorScheme,
                  options: colorSchemes,
                  onChanged: c.canSaveTheme
                      ? (value) => ThemeReveal.run(
                          context,
                          () => _savePreview(colorScheme: value),
                        )
                      : null,
                ),
              ]),
              HairlineGridCell(
                child: ThemeLibrarySection(
                  key: ValueKey(_themeLibraryRevision),
                  controller: c,
                  quickSwitch: true,
                  onEdit: _editTheme,
                ),
              ),
              if (showPanel) ...[
                _settingsCell('颜色', [_accentPicker(), _backgroundPicker()]),
                _settingsCell('候选窗', [
                  if (!c.isMobile)
                    SliderSetting(
                      label: AppStrings.candidateFontSize,
                      value: settings.fontSize,
                      min: candidateFontMin,
                      max: candidateFontMax,
                      divisions: candidateFontDivisions,
                      onPreview: (value) =>
                          _schedulePreview(() => _previewFontSize = value),
                      onChanged: c.canSaveTheme
                          ? (value) => _savePreview(fontSize: value)
                          : null,
                    ),
                  _cornerRadius(),
                ]),
              ],
            ],
          ],
        ),
      ],
    );
  }

  Widget _settingsCell(String label, List<Widget> children) => HairlineGridCell(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [EyebrowLabel(label), ...children],
    ),
  );

  Widget _separated(Widget child) => Container(
    padding: const EdgeInsets.only(top: 14),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: AppPalette.of(context).hairline)),
    ),
    child: child,
  );

  Future<void> _editTheme() async {
    await showThemeEditorDialog(context, controller: controller);
    if (mounted) setState(() => _themeLibraryRevision++);
  }

  Widget _accentPicker() => AccentPicker(
    controller: controller,
    onPreview: (value) => _schedulePreview(
      () => _previewAccent = value,
      immediate: value == controller.uiSettings?.accentColor,
    ),
    onChanged: (value) => _savePreview(accentColor: value),
  );

  Widget _backgroundPicker() => BackgroundPicker(
    controller: controller,
    onPreview: (value) => _schedulePreview(
      () => _previewBackground = value,
      immediate: value == controller.uiSettings?.backgroundColor,
    ),
    onChanged: (value) => _savePreview(backgroundColor: value),
  );

  Widget _candidatePanelMaxWidth() {
    final c = controller;
    final s = c.uiSettings!;
    final configured = _resetMaxWidth
        ? null
        : _previewMaxWidth ?? s.candidatePanelMaxWidth;
    final enabled = c.canSaveTheme && !s.hideCandidatePanel;
    return SliderSetting(
      key: const ValueKey('pc-candidate-panel-max-width'),
      label: AppStrings.candidatePanelMaxWidth,
      value: configured ?? candidatePanelMaxWidthDefault,
      min: candidatePanelMaxWidthMin,
      max: candidatePanelMaxWidthMax,
      divisions: candidatePanelMaxWidthDivisions,
      unit: 'px',
      onPreview: (value) => _schedulePreview(() {
        _previewMaxWidth = value;
        _resetMaxWidth = false;
      }),
      onChanged: enabled
          ? (value) async {
              final saved = await c.saveCandidatePanelMaxWidth(value);
              if (!saved && mounted) setState(_resetPreview);
            }
          : null,
      valueAction: configured == null
          ? null
          : FButton.icon(
              variant: FButtonVariant.ghost,
              size: context.platformVariant.touch
                  ? FButtonSizeVariant.md
                  : FButtonSizeVariant.xs,
              onPress: enabled
                  ? () async {
                      setState(() {
                        _previewMaxWidth = null;
                        _resetMaxWidth = true;
                      });
                      final saved = await c.saveCandidatePanelMaxWidth(null);
                      if (!saved && mounted) setState(_resetPreview);
                    }
                  : null,
              child: const Icon(
                AppIcons.arrowBackUp,
                size: 14,
                semanticLabel: '候选条最大宽度：恢复默认',
              ),
            ),
    );
  }

  Widget _cornerRadius() {
    final radius = controller.uiSettings!.cornerRadius;
    return SliderSetting(
      label: '圆角',
      value: radius ?? 16,
      min: 0,
      max: 28,
      divisions: 28,
      onPreview: (value) => _schedulePreview(() {
        _previewRadius = value;
        _resetRadius = false;
      }),
      onChanged: controller.canSaveTheme
          ? (value) => _savePreview(cornerRadius: value)
          : null,
      valueAction: radius == null
          ? null
          : FButton.icon(
              variant: FButtonVariant.ghost,
              size: context.platformVariant.touch
                  ? FButtonSizeVariant.md
                  : FButtonSizeVariant.xs,
              onPress: controller.canSaveTheme
                  ? () => _savePreview(resetCornerRadius: true)
                  : null,
              child: const Icon(
                AppIcons.arrowBackUp,
                size: 14,
                semanticLabel: '圆角：恢复默认',
              ),
            ),
    );
  }

  Widget _preview(
    BuildContext context, {
    bool keyboard = false,
    UiColorSchemeDto? appearance,
  }) {
    final c = controller;
    if (c.startupStatus != null || c.startupError != null) return const SizedBox.shrink();
    final s = c.uiSettings;
    final accent =
        _previewAccent ??
        s?.accentColor ??
        '#${(ChromeAccent.of(context).toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
    final orientation = keyboard
        ? PanelOrientationDto.horizontal
        : _previewOrientation ?? s!.orientation;
    final fontSize = _previewFontSize ?? s?.fontSize ?? 18;
    final cornerRadius = _resetRadius
        ? null
        : _previewRadius ?? s?.cornerRadius;
    final backgroundColor = _previewBackground ?? s?.backgroundColor ?? '';
    final colorScheme =
        appearance ?? _previewScheme ?? s?.colorScheme ?? UiColorSchemeDto.auto;
    final preview = CandidatePanelPreview(
      userRoot: c.info.userRoot,
      fontCatalog: SystemFontCatalog.forController(c),
      key: ValueKey((colorScheme, orientation)),
      theme: c.cachedCandidatePanelPreview(
        colorScheme: colorScheme,
        accentColor: accent,
        cornerRadius: cornerRadius,
        backgroundColor: backgroundColor,
        fontSize: fontSize,
        systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
      ),
      orientation: orientation,
      maxPanelWidth: keyboard
          ? null
          : _resetMaxWidth
          ? candidatePanelMaxWidthDefault
          : _previewMaxWidth ??
                s?.candidatePanelMaxWidth ??
                candidatePanelMaxWidthDefault,
      showPreedit: !keyboard && !s!.effectiveEmbeddedComposition,
      preedit: c.candidatePreviewPreedit,
      candidateCount: c.candidatePageSize ?? c.candidatePreviewPageSize ?? 6,
      candidates: c.candidatePreviewCandidates,
      keyboard: keyboard,
      showKeyboardCandidates: keyboard && (widget.appearance || widget.hero != null),
      editorPreview: keyboard && (widget.appearance || widget.hero != null),
      keyboardSettings: keyboard ? c.androidSettings : null,
      keyboardLayoutJsonOverride: keyboard && !c.isMobile
          ? (c.keyboards.where((k) => k.current).firstOrNull ??
                    c.keyboards.firstOrNull)
                ?.previewLayoutJson
          : null,
      keyboardMnemonicHintsOverride: keyboard && !c.isMobile
          ? ((c.keyboards.where((k) => k.current).firstOrNull ??
                        c.keyboards.firstOrNull)
                    ?.hasMnemonics ==
                true)
          : null,
      spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
      keyboardSchemeName:
          c.currentSchemaName ??
          c.installedPackageFor(c.activeSchemeKey)?.displayName ??
          schemeDisplayName(c.activeSchemeKey),
      keyboardLogo: SchemaLogo(controller: c, size: 28),
    );
    if (keyboard) return preview;
    return RepaintBoundary(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (appearance != null) ...[
            Center(child: EyebrowLabel(colorSchemes[appearance]!)),
            const SizedBox(height: 8),
          ],
          CustomPaint(
            key: const ValueKey('candidate-preview-stage'),
            isComplex: true,
            willChange: false,
            painter: _PreviewDots(AppPalette.of(context).hairline),
            child: Container(
              constraints: BoxConstraints(
                minHeight: widget.appearance ? 240 : 128,
              ),
              alignment: Alignment.center,
              padding: EdgeInsets.symmetric(
                horizontal: MediaQuery.sizeOf(context).width >= 720 ? 24 : 0,
                vertical: 14,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: [
                  AnimatedSwitcher(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 160),
                    layoutBuilder: (current, _) =>
                        current ?? const SizedBox.shrink(),
                    child: preview,
                  ),
                  if (widget.hero != null)
                    Align(
                      alignment: Alignment.bottomRight,
                      child: ModeHintPreview(
                        theme: preview.theme,
                        userRoot: c.info.userRoot,
                        fontCatalog: preview.fontCatalog,
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (!widget.appearance) ...[
            const SizedBox(height: 8),
            Text(
              '${orientations[orientation]} · ${c.candidatePageSize == null ? '跟随方案' : '${c.candidatePageSize} 个'} · ${fontSize.round()} 号',
              textAlign: TextAlign.center,
              style: context.theme.typography.body.xs.copyWith(
                color: AppPalette.of(context).muted,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _keyboardLibrary(BuildContext context) {
    final c = controller;
    final previewUi = c.uiSettings;
    final previewAccent =
        _previewAccent ??
        previewUi?.accentColor ??
        '#${(ChromeAccent.of(context).toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
    final keyboardPreviewTheme = c.cachedCandidatePanelPreview(
      colorScheme:
          _previewScheme ?? previewUi?.colorScheme ?? UiColorSchemeDto.auto,
      accentColor: previewAccent,
      cornerRadius: _resetRadius
          ? null
          : _previewRadius ?? previewUi?.cornerRadius,
      backgroundColor: _previewBackground ?? previewUi?.backgroundColor ?? '',
      fontSize: _previewFontSize ?? previewUi?.fontSize ?? 18,
      systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
    );
    final keyboardSchemeName =
        c.currentSchemaName ??
        c.installedPackageFor(c.activeSchemeKey)?.displayName ??
        schemeDisplayName(c.activeSchemeKey);
    return HairlineGridCell(
      child: KeyboardLibrarySection(
        controller: c,
        previewTheme: keyboardPreviewTheme,
        schemeName: keyboardSchemeName,
      ),
    );
  }

  List<Widget> _mobile(BuildContext context) {
    final c = controller;
    final s = c.androidSettings;
    final enabled = !c.busyOutsideDeployment && s != null;
    final clipboardEnabled = s?.clipboardHistoryEnabled ?? true;
    final portraitLabel = c.isIos
        ? AppStrings.oneHandedPortrait
        : AppStrings.floatingPortrait;
    final landscapeLabel = c.isIos
        ? AppStrings.splitLandscape
        : AppStrings.floatingLandscape;
    void save(String field, Object value) => c.saveAndroid({field: value});
    Widget slider(
      String label,
      String field,
      num value,
      double min,
      double max,
      int divisions,
      String unit, {
      bool available = true,
      String? semanticLabel,
    }) => SliderSetting(
      key: ValueKey('mobile-slider-$field'),
      label: label,
      value: value.toDouble(),
      min: min,
      max: max,
      divisions: divisions,
      unit: unit,
      semanticLabel: semanticLabel,
      onChanged: enabled && available ? (value) => save(field, value) : null,
    );
    Widget toggle(
      String label,
      String field,
      bool value, {
      String? hint,
      bool available = true,
    }) => SwitchSetting(
      label,
      key: ValueKey('mobile-toggle-$field'),
      value: value,
      hint: hint,
      onChanged: enabled && available ? (value) => save(field, value) : null,
    );
    Widget choice(
      String label,
      String field,
      String value,
      Map<String, String> options,
    ) => ChoiceSetting<String>(
      key: ValueKey('mobile-choice-$field'),
      label: label,
      value: value,
      options: options,
      onChanged: enabled ? (value) => save(field, value) : null,
    );
    return [
      _mobileKeyboardControls(),
      _mobileKeySoundSection(context),
      HairlineGridCell(
        child: Semantics(
          label: AppStrings.mobileKeyboard,
          child: Section(
            title: '候选与键盘',
            children: [
              Text(AppStrings.englishMode),
              BigTextRadioGroup<String>(
                label: AppStrings.englishMode,
                value: c.englishReady ? (s?.englishMode ?? 'schema') : 'ascii',
                options: const {
                  'ascii': 'ASCII',
                  'schema': AppStrings.englishSchema,
                },
                semanticLabels: c.androidEnglishModes,
                disabled: c.disabledAndroidEnglishModes,
                onChanged: enabled
                    ? (value) => save('englishMode', value)
                    : null,
              ),
              if (c.englishModeHint case final hint?)
                Text(hint, style: context.theme.typography.body.xs),
              _candidatePageSize(),
              slider(
                AppStrings.longPressDelay,
                'longPressDelayMs',
                s?.longPressDelayMs ?? 300,
                100,
                700,
                60,
                'ms',
              ),
              slider(
                AppStrings.keyboardHeight,
                'keyboardHeightScale',
                s?.keyboardHeightScale ?? 100,
                85,
                130,
                9,
                '%',
              ),
              choice(
                AppStrings.deleteSpeed,
                'deleteSpeed',
                s?.deleteSpeed ?? 'standard',
                const {
                  'slow': AppStrings.slow,
                  'standard': AppStrings.standard,
                  'fast': AppStrings.fast,
                },
              ),
              choice(
                AppStrings.backspaceGesture,
                'backspaceGestureMode',
                s?.backspaceGestureMode ?? 'immediate',
                const {
                  'immediate': AppStrings.immediateDelete,
                  'selectThenDelete': AppStrings.selectThenDelete,
                },
              ),
              toggle(
                AppStrings.flickKeys,
                'flickKeysEnabled',
                s?.flickKeysEnabled ?? true,
                hint: AppStrings.flickKeysHint,
              ),
              toggle(
                AppStrings.doubleSpacePeriod,
                'doubleSpacePeriodEnabled',
                s?.doubleSpacePeriodEnabled ?? true,
                hint: AppStrings.doubleSpaceHint,
              ),
              toggle(
                AppStrings.symbolAutoReturn,
                'symbolAutoReturn',
                s?.symbolAutoReturn ?? false,
              ),
              slider(
                AppStrings.swipeThreshold,
                'swipeThresholdDp',
                s?.swipeThresholdDp ?? 34,
                12,
                96,
                84,
                'dp',
              ),
            ],
          ),
        ),
      ),
      HairlineGridCell(child: _voiceInputSection(context)),
      HairlineGridCell(
        child: Section(
          title: '候选工具栏',
          children: [
            ValueRow(
              '当前按钮',
              mobileToolbarSummary(c.mobileToolbarButtons),
            ),
            Text(
              '全局生效，切换任意键盘布局都保持一致。可自由添加撤销、重做、向后删、粘贴等常用动作并调整顺序。',
              style: context.theme.typography.body.xs.copyWith(
                color: context.theme.colors.mutedForeground,
              ),
            ),
            ActionRow(
              children: [
                ActionButton(
                  '自定义工具栏',
                  key: const ValueKey('mobile-toolbar-editor-button'),
                  icon: AppIcons.gridDots,
                  onPress: enabled
                      ? () {
                          final previewUi = c.uiSettings;
                          final previewAccent =
                              _previewAccent ??
                              previewUi?.accentColor ??
                              '#${(ChromeAccent.of(context).toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
                          final previewTheme = c.cachedCandidatePanelPreview(
                            colorScheme:
                                _previewScheme ??
                                previewUi?.colorScheme ??
                                UiColorSchemeDto.auto,
                            accentColor: previewAccent,
                            cornerRadius: _resetRadius
                                ? null
                                : _previewRadius ?? previewUi?.cornerRadius,
                            backgroundColor:
                                _previewBackground ??
                                previewUi?.backgroundColor ??
                                '',
                            fontSize:
                                _previewFontSize ?? previewUi?.fontSize ?? 18,
                            systemDark:
                                MediaQuery.platformBrightnessOf(context) ==
                                Brightness.dark,
                          );
                          final schemeName =
                              c.currentSchemaName ??
                              c
                                  .installedPackageFor(c.activeSchemeKey)
                                  ?.displayName ??
                              schemeDisplayName(c.activeSchemeKey);
                          showMobileToolbarEditor(
                            context,
                            controller: c,
                            previewTheme: previewTheme,
                            schemeName: schemeName,
                          );
                        }
                      : null,
                ),
              ],
            ),
          ],
        ),
      ),
      HairlineGridCell(
        child: Section(
          title: AppStrings.clipboard,
          children: [
            toggle(
              AppStrings.clipboardHistoryEnabled,
              'clipboardHistoryEnabled',
              clipboardEnabled,
            ),
            slider(
              AppStrings.clipboardHistoryLimit,
              'clipboardHistoryLimit',
              s?.clipboardHistoryLimit ?? 50,
              10,
              200,
              190,
              '条',
              available: clipboardEnabled,
            ),
            toggle(
              AppStrings.clipboardSuggestionEnabled,
              'clipboardSuggestionEnabled',
              s?.clipboardSuggestionEnabled ?? true,
              available: clipboardEnabled,
            ),
            slider(
              AppStrings.clipboardSuggestionTimeoutSec,
              'clipboardSuggestionTimeoutSec',
              s?.clipboardSuggestionTimeoutSec ?? 30,
              5,
              120,
              115,
              '秒',
              available:
                  clipboardEnabled && (s?.clipboardSuggestionEnabled ?? true),
            ),
            toggle(
              AppStrings.clipboardReturnAfterPaste,
              'clipboardReturnAfterPaste',
              s?.clipboardReturnAfterPaste ?? true,
              available: clipboardEnabled,
            ),
            toggle(
              AppStrings.clipboardHideSensitive,
              'clipboardHideSensitive',
              s?.clipboardHideSensitive ?? true,
              available: clipboardEnabled,
            ),
          ],
        ),
      ),
      HairlineGridCell(
        child: Section(
          title: AppStrings.layout,
          children: [
            if (c.isAndroid)
              SwitchSetting(
                AppStrings.keyboardFlushBottom,
                hint: AppStrings.keyboardFlushBottomHint,
                value: c.ime?['keyboardFlushBottom'] == true,
                onChanged: c.busyOutsideDeployment || c.ime == null
                    ? null
                    : c.setKeyboardFlushBottom,
              ),
            toggle(
              portraitLabel,
              'floatingPortraitEnabled',
              s?.floatingPortraitEnabled ?? false,
            ),
            slider(
              AppStrings.scale,
              'floatingPortraitScale',
              s?.floatingPortraitScale ?? 88,
              70,
              100,
              30,
              '%',
              available: s?.floatingPortraitEnabled ?? false,
              semanticLabel: AppStrings.floatingScale(portraitLabel),
            ),
            toggle(
              landscapeLabel,
              'floatingLandscapeEnabled',
              s?.floatingLandscapeEnabled ?? true,
            ),
            slider(
              AppStrings.scale,
              'floatingLandscapeScale',
              s?.floatingLandscapeScale ?? 72,
              45,
              100,
              55,
              '%',
              available: s?.floatingLandscapeEnabled ?? true,
              semanticLabel: AppStrings.floatingScale(landscapeLabel),
            ),
            choice(
              AppStrings.enterKey,
              'enterKeyBehavior',
              s?.enterKeyBehavior ?? 'system',
              const {
                'system': AppStrings.smartEnter,
                'newline': AppStrings.newline,
              },
            ),
            if (s?.configPath?.isNotEmpty == true)
              ValueRow(AppStrings.config, s!.configPath!),
          ],
        ),
      ),
    ];
  }

  Widget _mobileKeyboardControls() {
    final c = controller;
    final settings = c.androidSettings;
    final enabled = settings != null && !c.busyOutsideDeployment;
    Widget toggle(String label, String field, bool value) => SwitchSetting(
      label,
      key: ValueKey('mobile-toggle-$field'),
      value: value,
      onChanged: enabled ? (value) => c.saveAndroid({field: value}) : null,
    );
    return HairlineGridCell(
      child: Section(
        title: '键盘开关',
        children: [
          toggle('键角提示', 'keyHintVisible', settings?.keyHintVisible ?? true),
          if (c.currentKeyboardHasMnemonics)
            toggle(
              '开启键盘助记',
              'mnemonicHintsEnabled',
              settings?.mnemonicHintsEnabled ?? false,
            ),
          toggle(
            '常驻数字行',
            'numberRowEnabled',
            settings?.numberRowEnabled ?? false,
          ),
          toggle('震动', 'hapticsEnabled', settings?.hapticsEnabled ?? true),
          toggle(
            '按键预览气泡',
            'keyPreviewEnabled',
            settings?.keyPreviewEnabled ?? true,
          ),
          ActionRow(
            children: [
              ActionButton(
                AppStrings.resetMobileKeyboard,
                icon: AppIcons.refresh,
                onPress: enabled ? c.resetAndroidSettings : null,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _mobileKeySoundSection(BuildContext context) {
    final c = controller;
    final sounds = c.mobileKeySounds;
    final enabled = !c.busyOutsideDeployment && !c.mobileKeySoundBusy;
    final soundOn = sounds?.enabled ?? c.androidSettings?.keySoundEnabled ?? false;
    final volume = sounds?.volume ?? c.androidSettings?.keySoundVolume ?? 100;
    final profile = sounds?.profile ?? 'system';
    final library = sounds?.library_ ?? const <KeySoundLibraryItemDto>[];
    final hasAnySlotOverride = (sounds?.customStandard?.isNotEmpty ?? false) ||
        (sounds?.customDelete?.isNotEmpty ?? false) ||
        (sounds?.customSpace?.isNotEmpty ?? false) ||
        (sounds?.customReturn?.isNotEmpty ?? false);

    const builtinLabels = <String, String>{
      'mechanical_blue': '机械青轴',
      'mechanical_brown': '机械茶轴',
      'mahjong_thock': '麻将石子音',
      'typewriter': '复古打字机',
      'waterdrop': '清脆水滴',
    };
    const slotLabels = <String, String>{
      'standard': '常规按键',
      'delete': '退格键',
      'space': '空格键',
      'return': '回车键',
    };

    String selectionDisplayName(String? raw, String slot) {
      final value = raw?.trim() ?? '';
      if (value.isEmpty) {
        final mainName =
            builtinLabels[profile] ?? (profile == 'custom' ? '自定义' : '系统默认');
        return '跟随主方案（$mainName）';
      }
      if (value == 'system') return '系统默认';
      if (value.startsWith('builtin:')) {
        final parts = value.substring('builtin:'.length).split(':');
        final profName = builtinLabels[parts.first] ?? parts.first;
        if (parts.length >= 2 && parts[1] != slot) {
          final srcLabel = slotLabels[parts[1]] ?? parts[1];
          return '$profName · $srcLabel';
        }
        return '内置：$profName';
      }
      for (final item in library) {
        if (item.filename == value) return '自定义：${item.name}';
      }
      return '自定义：$value';
    }

    String formatAudioSize(BigInt bytes) {
      final n = bytes.toInt();
      if (n >= 1024 * 1024) {
        return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
      }
      return '${(n / 1024).clamp(1, 9999).round()} KB';
    }

    Future<void> openSlotPicker(
      String title,
      String slot,
      String? currentValue,
    ) async {
      final current = currentValue?.trim() ?? '';
      final picked = await showFDialog<String>(
        context: context,
        builder: (dialogContext, _, animation) {
          FTile option(String label, String value, {String? subtitle}) {
            final checked = current == value;
            return FTile(
              title: Text(label),
              subtitle: subtitle != null ? Text(subtitle) : null,
              selected: checked,
              suffix: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FButton.icon(
                    variant: FButtonVariant.ghost,
                    onPress: () => c.previewMobileKeySound(
                      value.isEmpty ? 'slot:$slot' : value,
                      slot: slot,
                    ),
                    child: const Icon(AppIcons.playerPlay, size: 16),
                  ),
                  if (checked) const Icon(AppIcons.check, size: 16),
                ],
              ),
              onPress: () => Navigator.pop(dialogContext, value),
            );
          }

          return AppDialog(
            title: '选择$title',
            animation: animation,
            actions: [
              ActionButton(
                '取消',
                onPress: () => Navigator.pop(dialogContext),
              ),
            ],
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                FTileGroup(
                  label: const Text('基础选项'),
                  children: [
                    option('跟随主方案', '', subtitle: '自动随上方主音效方案切换'),
                    option('系统默认', 'system', subtitle: '使用系统原生按键声'),
                  ],
                ),
                FTileGroup(
                  label: const Text('内置音色'),
                  children: [
                    for (final entry in builtinLabels.entries)
                      option(
                        '${entry.value}（${slotLabels[slot]}）',
                        'builtin:${entry.key}:$slot',
                      ),
                    if (slot != 'return')
                      option('复古打字机 · 回车铃', 'builtin:typewriter:return'),
                  ],
                ),
                if (library.isNotEmpty)
                  FTileGroup(
                    label: Text('我的自定义音频（${library.length}）'),
                    children: [
                      for (final item in library)
                        option(
                          item.name,
                          item.filename,
                          subtitle: formatAudioSize(item.sizeBytes),
                        ),
                    ],
                  ),
              ],
            ),
          );
        },
      );
      if (picked != null && context.mounted) {
        await c.setMobileKeySoundSlot(slot, picked);
      }
    }

    Widget slotRow(String title, String slot, String? currentValue) {
      return SettingRow(
        title,
        description: selectionDisplayName(currentValue, slot),
        child: ActionRow(
          children: [
            ActionButton(
              '试听',
              key: ValueKey('mobile-sound-preview-$slot'),
              icon: AppIcons.playerPlay,
              onPress: enabled
                  ? () => c.previewMobileKeySound('slot:$slot', slot: slot)
                  : null,
            ),
            ActionButton(
              '选择声音',
              key: ValueKey('mobile-sound-pick-$slot'),
              onPress: enabled
                  ? () => openSlotPicker(title, slot, currentValue)
                  : null,
            ),
          ],
        ),
      );
    }

    return HairlineGridCell(
      child: Section(
        title: '按键音效与自定义音频',
        children: [
          SwitchSetting(
            '启用按键音',
            key: const ValueKey('mobile-sound-enabled'),
            value: soundOn,
            hint: c.isIos
                ? '自定义音频需开启键盘“完全访问”，关闭时使用系统按键音'
                : !c.isMobile
                ? '配置并试听移动端按键音效（5 套内置音色与自定义音频库）'
                : '支持 5 套内置音色与自定义音频库，各按键可从列表自由选择',
            onChanged: enabled
                ? (v) => c.saveMobileKeySounds(
                    enabled: v,
                    volume: volume,
                    profile: profile,
                    preview: v,
                  )
                : null,
          ),
          SliderSetting(
            key: const ValueKey('mobile-sound-volume'),
            label: '按键音量',
            value: volume.toDouble(),
            min: 0,
            max: 100,
            divisions: 100,
            unit: '%',
            onChanged: enabled && soundOn
                ? (v) => c.saveMobileKeySounds(
                    enabled: soundOn,
                    volume: v.round(),
                    profile: profile,
                    preview: v.round() > 0,
                  )
                : null,
          ),
          ChoiceSetting<String>(
            key: const ValueKey('mobile-sound-profile'),
            label: '主音效方案',
            value: profile,
            options: const {
              'system': '系统默认',
              'mechanical_blue': '机械青轴',
              'mechanical_brown': '机械茶轴',
              'mahjong_thock': '麻将石子音',
              'typewriter': '复古打字机',
              'waterdrop': '清脆水滴',
              'custom': '自定义音频',
            },
            onChanged: enabled
                ? (v) => c.saveMobileKeySounds(
                    enabled: v == 'system' ? soundOn : true,
                    volume: volume,
                    profile: v,
                    preview: true,
                  )
                : null,
          ),
          SettingRow(
            '自定义音频库（${library.length}）',
            description: '统一上传 .wav / .mp3 / .m4a / .caf / .ogg（≤ 2 MB），上传后下方各按键可直接从列表选用',
            child: ActionButton(
              '上传音频',
              key: const ValueKey('mobile-sound-upload-library'),
              primary: true,
              icon: AppIcons.upload,
              onPress: enabled ? c.uploadCustomKeySoundToLibrary : null,
            ),
          ),
          if (library.isNotEmpty)
            FTileGroup(
              children: [
                for (final item in library)
                  FTile(
                    title: Text(item.name),
                    subtitle: Text(formatAudioSize(item.sizeBytes)),
                    suffix: ActionRow(
                      children: [
                        ActionButton(
                          '试听',
                          icon: AppIcons.playerPlay,
                          onPress: enabled
                              ? () => c.previewMobileKeySound(item.filename)
                              : null,
                        ),
                        ActionButton(
                          '删除',
                          icon: AppIcons.trash,
                          onPress: enabled
                              ? () => c.deleteCustomKeySoundFromLibrary(
                                  item.filename,
                                )
                              : null,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          slotRow('常规按键音效', 'standard', sounds?.customStandard),
          slotRow('退格键音效', 'delete', sounds?.customDelete),
          slotRow('空格键音效', 'space', sounds?.customSpace),
          slotRow('回车键音效', 'return', sounds?.customReturn),
          if (hasAnySlotOverride)
            ActionRow(
              children: [
                ActionButton(
                  '全部按键恢复跟随主方案',
                  key: const ValueKey('mobile-sound-reset-slots'),
                  icon: AppIcons.refresh,
                  onPress: enabled
                      ? () => c.setMobileKeySoundSlot('all', '')
                      : null,
                ),
              ],
            ),
        ],
      ),
    );
  }

  Future<void> _chooseVoiceEngine(
    BuildContext context,
    Map<String, dynamic> status,
  ) async {
    final preferred = status['preferredEngineComponent'] as String?;
    final selected = await showFDialog<String>(
      context: context,
      builder: (context, _, animation) {
        FTile option(String label, String component) {
          final checked = component == (preferred ?? '');
          return FTile(
            title: Text(label),
            subtitle: component.isEmpty ? null : Text(component),
            selected: checked,
            suffix: checked ? const Icon(AppIcons.check) : null,
            onPress: () => Navigator.pop(context, component),
          );
        }

        return AppDialog(
          title: AppStrings.voiceChooseEngine,
          animation: animation,
          actions: [
            ActionButton(
              AppStrings.cancel,
              onPress: () => Navigator.pop(context),
            ),
          ],
          child: FTileGroup(
            children: [
              option(AppStrings.voiceFollowSystem, ''),
              for (final engine in (status['engines'] as List? ?? const []))
                if (engine case {
                  'label': String label,
                  'component': String component,
                })
                  option(label, component),
            ],
          ),
        );
      },
    );
    if (selected != null && context.mounted) {
      await controller.setVoiceEngine(selected.isEmpty ? null : selected);
    }
  }

  Widget _voiceInputSection(BuildContext context) {
    final c = controller;
    if (c.isIos) {
      return Section(
        title: AppStrings.voiceInput,
        icon: AppIcons.microphone,
        children: [
          Text(
            AppStrings.voiceIosHint,
            style: context.theme.typography.body.sm.copyWith(
              color: AppPalette.of(context).muted,
            ),
          ),
        ],
      );
    }
    final status = c.voiceInput;
    final busy = c.voiceInputBusy;
    final enabled = status?['enabled'] != false;
    final engineInstalled = status?['engineInstalled'] == true;
    final engineSelected = status?['engineSelected'] == true;
    final usesSystemDefault = status?['usesSystemDefault'] == true;
    final selectionInvalid = status?['selectionInvalid'] == true;
    final hasModelSettings = status?['hasModelSettings'] == true;
    final selectedEngineName = status?['selectedEngineName'] as String?;
    final permissionGranted = status?['permissionGranted'] == true;
    final permissionDenied = status?['permissionPermanentlyDenied'] == true;
    final ready = status?['ready'] == true;

    final engineValue = status == null
        ? AppStrings.checking
        : !engineInstalled
        ? '未安装'
        : selectionInvalid
        ? '已失效（请重新选择）'
        : !engineSelected
        ? '未选择'
        : selectedEngineName?.isNotEmpty == true
        ? selectedEngineName!
        : usesSystemDefault
        ? AppStrings.voiceEngineSystemDefault
        : '已选择';

    final permissionValue = status == null
        ? AppStrings.checking
        : permissionGranted
        ? AppStrings.voicePermissionGranted
        : AppStrings.voicePermissionMissing;

    String? guidance;
    if (status != null && enabled) {
      if (!engineInstalled) {
        guidance = AppStrings.voiceEngineNotInstalled;
      } else if (selectionInvalid) {
        guidance = AppStrings.voiceEngineSelectionInvalid;
      } else if (!engineSelected) {
        guidance = AppStrings.voiceEngineNotSelected;
      } else if (!permissionGranted) {
        guidance = permissionDenied
            ? AppStrings.voicePermissionDeniedHint
            : '请先开启录音权限，长按空格键即可进行语音输入。';
      }
    }

    return Section(
      title: AppStrings.voiceInput,
      icon: AppIcons.microphone,
      trailing: status == null
          ? null
          : StatusPill(
              !enabled
                  ? AppStrings.off
                  : ready
                  ? AppStrings.ready
                  : AppStrings.needsSetup,
              color: !enabled
                  ? AppPalette.of(context).muted
                  : ready
                  ? successColor(context)
                  : warningColor(context),
            ),
      children: [
        SwitchSetting(
          AppStrings.voiceInputEnabled,
          key: const ValueKey('mobile-toggle-voiceInputEnabled'),
          value: enabled,
          hint: AppStrings.voiceInputEnabledHint,
          onChanged: busy ? null : c.setVoiceInputEnabled,
        ),
        ValueRow(AppStrings.voiceEngine, engineValue),
        ValueRow(AppStrings.voicePermission, permissionValue),
        if (guidance != null)
          StatusMessage(
            guidance,
            icon: AppIcons.alertTriangle,
            color: warningColor(context),
          )
        else if (status != null && enabled && ready)
          StatusMessage(
            '长按键盘空格键即可开始语音输入。',
            icon: AppIcons.circleCheck,
            color: successColor(context),
          ),
        ActionRow(
          children: [
            if (!permissionGranted)
              ActionButton(
                permissionDenied
                    ? AppStrings.voiceOpenPermissionSettings
                    : AppStrings.voiceRequestPermission,
                primary: engineInstalled && engineSelected,
                onPress: busy ? null : c.requestVoicePermission,
              ),
            ActionButton(
              AppStrings.voiceChooseEngine,
              primary: !engineSelected,
              onPress: busy || status == null
                  ? null
                  : () => _chooseVoiceEngine(context, status),
            ),
            if (engineInstalled)
              ActionButton(
                AppStrings.voiceChooseModel,
                onPress: busy || !hasModelSettings
                    ? null
                    : c.openVoiceModelSettings,
              ),
            ActionButton(
              AppStrings.recheck,
              onPress: busy ? null : c.refreshVoiceInputStatus,
            ),
          ],
        ),
        if (engineSelected && !hasModelSettings)
          Text(
            AppStrings.voiceModelSettingsUnavailable,
            style: context.theme.typography.body.sm.copyWith(
              color: AppPalette.of(context).muted,
            ),
          ),
      ],
    );
  }
}

class _ImeAccessibilityCard extends StatefulWidget {
  const _ImeAccessibilityCard({this.onEffectiveChanged});

  final ValueChanged<bool>? onEffectiveChanged;

  @override
  State<_ImeAccessibilityCard> createState() => _ImeAccessibilityCardState();
}

class _ImeAccessibilityCardState extends State<_ImeAccessibilityCard>
    with WidgetsBindingObserver {
  ImeAccessibilityState? _status;
  bool _busy = false;
  bool _failed = false;
  bool _lastReportedEffective = false;
  bool _refreshPending = false;
  Timer? _restartCheck;

  void _reportEffective(bool effective) {
    if (_lastReportedEffective == effective) return;
    _lastReportedEffective = effective;
    widget.onEffectiveChanged?.call(effective);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _restartCheck?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh({int remainingChecks = 3}) async {
    if (_busy) {
      _refreshPending = true;
      return;
    }
    await _run(ImeAccessibility.check);
    if (mounted &&
        !_busy &&
        !_failed &&
        _status == ImeAccessibilityState.needsRestart &&
        remainingChecks > 0) {
      _restartCheck = Timer(
        const Duration(seconds: 1),
        () => unawaited(_refresh(remainingChecks: remainingChecks - 1)),
      );
    }
  }

  Future<void> _run(Future<ImeAccessibilityState> Function() action) async {
    _restartCheck?.cancel();
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final status = await action();
      if (mounted) {
        setState(() => _status = status);
        _reportEffective(status == ImeAccessibilityState.effective);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _failed = true);
        _reportEffective(false);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_refreshPending) {
          _refreshPending = false;
          unawaited(_refresh());
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final status = _failed ? null : _status;
    final (label, description, color) = switch (status) {
      ImeAccessibilityState.effective => (
        '已生效',
        '已在浏览器、Electron 等应用中启用 Tab 一键纠错',
        palette.success,
      ),
      ImeAccessibilityState.needsRestart => (
        '已授权，等待输入法重启生效',
        null,
        Colors.amber.shade700,
      ),
      ImeAccessibilityState.denied => (
        '未授权',
        '用于在浏览器、Electron 等富文本应用中按 Tab 原地纠错',
        Colors.amber.shade700,
      ),
      ImeAccessibilityState.notInstalled => (
        '未安装 KeyTao 输入法',
        null,
        palette.muted,
      ),
      null => (_failed ? '无法获取权限状态' : '正在检查…', null, palette.muted),
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.ground,
        border: Border.all(color: palette.hairline),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  '跨应用一键纠错权限（辅助功能）',
                  style: context.theme.typography.body.sm.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                StatusPill(label, color: color),
              ],
            ),
            if (description != null)
              Text(
                description,
                style: context.theme.typography.body.xs.copyWith(
                  color: palette.muted,
                ),
              ),
            ActionRow(
              children: [
                if (status == ImeAccessibilityState.denied)
                  ActionButton(
                    '前往授权',
                    compact: true,
                    onPress: _busy
                        ? null
                        : () => _run(() async {
                            await ImeAccessibility.request();
                            return ImeAccessibility.check();
                          }),
                  ),
                if (status == ImeAccessibilityState.needsRestart)
                  ActionButton(
                    '立即重启输入法',
                    compact: true,
                    onPress: _busy
                        ? null
                        : () => _run(ImeAccessibility.restart),
                  ),
                ActionButton(
                  '检查状态',
                  compact: true,
                  icon: AppIcons.refresh,
                  iconOnly:
                      status == ImeAccessibilityState.effective ||
                      status == ImeAccessibilityState.needsRestart,
                  tooltip: '检查状态',
                  onPress: _busy ? null : _refresh,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewDots extends CustomPainter {
  const _PreviewDots(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final points = <Offset>[];
    for (var y = 7.0; y < size.height; y += 14) {
      for (var x = 7.0; x < size.width; x += 14) {
        points.add(Offset(x, y));
      }
    }
    if (points.isNotEmpty) {
      canvas.drawPoints(ui.PointMode.points, points, paint);
    }
  }

  @override
  bool shouldRepaint(_PreviewDots oldDelegate) => color != oldDelegate.color;
}

class AccountCard extends StatelessWidget {
  const AccountCard({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Semantics(
      label: '数据管理',
      child: Section(
        title: '账号与同步',
        icon: AppIcons.database,
        trailing: ActionButton(
          c.accountUser == null ? AppStrings.login : '我的',
          onPress: () => showAccountDialog(context, c),
        ),
        children: [
          if (!c.isMobile && c.info.platform != BridgePlatform.macOs)
            ActionRow(
              children: [
                ActionButton(
                  AppStrings.rimeSync(Localizations.localeOf(context)),
                  key: const ValueKey('rime-sync-button'),
                  onPress: c.busyOutsideDeployment
                      ? null
                      : () => showRimeSyncDialog(context, c),
                ),
              ],
            ),
          if (c.accountUser case final user?) ...[
            if (AccountBadges.hasAny(user))
              ValueRow(
                user.nickname == null ? '账号' : '昵称',
                c.accountName ?? '未设置',
                trailing: AccountBadges(user: user),
              ),
            if (c.accountMessage case final message?) StatusMessage(message),
            if (c.accountError case final error?) ErrorMessage(error),
            ActionRow(
              children: [
                ActionButton(
                  '上传配置',
                  onPress: c.busyOutsideDeployment ? null : c.uploadSchemeProfile,
                ),
                ActionButton(
                  '从云端下载',
                  onPress: c.busyOutsideDeployment ? null : c.fetchCloudProfile,
                ),
              ],
            ),
            SwitchSetting(
              '跟随账号同步',
              value: c.followAccountSync,
              onChanged: c.busyOutsideDeployment ? null : c.setFollowAccountSync,
            ),
            ValueRow('上次同步', cloudSyncDate(c.lastSchemeSyncAt)),
            SettingRow(
              '云端方案',
              child: FTooltip(
                tipBuilder: (_, _) => const Text('刷新云端方案'),
                child: FButton.icon(
                  variant: FButtonVariant.ghost,
                  onPress: c.busyOutsideDeployment ? null : c.refreshCloudPackages,
                  child: Icon(
                    AppIcons.refresh,
                    size: context.platformVariant.touch ? 18 : 16,
                    semanticLabel: '刷新云端方案',
                  ),
                ),
              ),
            ),
            for (final package in c.cloudPackages)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('${package['name']}'),
                  Text(
                    '${package['version'] ?? '—'} · '
                    '${formatLogBytes(BigInt.from((package['size'] as num?)?.toInt() ?? 0))} · '
                    '${cloudSyncDate(package['createAt'] as String?)}',
                    style: context.theme.typography.body.xs,
                  ),
                  const SizedBox(height: 8),
                  ActionRow(
                    children: [
                      ActionButton(
                        '下载',
                        onPress: c.busy
                            ? null
                            : () => showCloudPackageTransfer(
                                context,
                                c,
                                schemeKey: package['schemeKey'] as String,
                                packageId: package['id'] as String,
                                totalBytes:
                                    (package['size'] as num?)?.toInt() ?? 0,
                              ),
                      ),
                      ActionButton(
                        '删除',
                        onPress: c.busyOutsideDeployment
                            ? null
                            : () =>
                                  c.deleteCloudPackage(package['id'] as String),
                      ),
                    ],
                  ),
                ],
              ),
            if (c.schemeSyncBusy) const FProgress(),
          ],
          if (c.schemeSyncError case final error?) ErrorMessage(error),
        ],
      ),
    );
  }
}

/// The deployed scheme's own switches.
class SchemaSwitchesSection extends StatelessWidget {
  const SchemaSwitchesSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.usesLibjd(c.activeSchemeKey)) return const SizedBox.shrink();
    if (c.schemaSwitchError case final error?) {
      return Section(
        title: '方案开关',
        icon: AppIcons.adjustmentsHorizontal,
        children: [
          ErrorMessage(error),
          ActionRow(
            children: [
              ActionButton(
                '重试',
                onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
              ),
            ],
          ),
        ],
      );
    }
    final switches = [
      for (final entry in c.schemaSwitches)
        if (entry.options.isEmpty)
          SwitchSetting(
            entry.states[1],
            compact: true,
            value: entry.value == 1,
            onChanged: c.busy
                ? null
                : (value) => c.saveSchemaSwitch(entry, value ? 1 : 0),
          )
        else
          ChoiceSetting<int>(
            label: entry.states.join(' / '),
            value: entry.value,
            options: {
              for (var index = 0; index < entry.states.length; index++)
                index: entry.states[index],
            },
            onChanged: c.busy
                ? null
                : (value) => c.saveSchemaSwitch(entry, value),
          ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final columnInset = ((constraints.maxWidth - 240) / 16).clamp(
          0.0,
          c.isMobile ? 8.0 : 16.0,
        );
        return Section(
          title: '方案开关',
          icon: AppIcons.adjustmentsHorizontal,
          children: [
            for (var index = 0; index < switches.length; index += 2)
              Table(
                border: index + 1 < switches.length
                    ? TableBorder(
                        verticalInside: BorderSide(
                          color: AppPalette.of(context).hairline,
                        ),
                      )
                    : null,
                children: [
                  TableRow(
                    children: [
                      HairlineGridCell(
                        padding: EdgeInsets.only(right: columnInset),
                        child: switches[index],
                      ),
                      if (index + 1 < switches.length)
                        HairlineGridCell(
                          padding: EdgeInsets.only(left: columnInset),
                          child: switches[index + 1],
                        )
                      else
                        const SizedBox.shrink(),
                    ],
                  ),
                ],
              ),
          ],
        );
      },
    );
  }
}
