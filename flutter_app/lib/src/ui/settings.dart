import 'dart:async';
import 'dart:ui' as ui;

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/types.dart';
import 'candidate_panel_preview.dart';
import 'color_picker.dart';
import 'features/keyboard/keyboard_section.dart';
import 'mobile_toolbar_editor.dart';
import 'app_icons.dart';
import 'system_font_picker.dart';
import 'theme.dart';
import 'theme_background_preview.dart';
import 'theme_editor.dart';
import 'theme_library.dart';
import 'theme_reveal.dart';
import 'widgets.dart';

export 'features/input/schema_switches.dart';
export 'features/library/account_card.dart';
export 'features/library/cloud_transfer.dart';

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
  String _skinCategory = 'all';
  String _mobileSettingsCategory = 'all';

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

  Widget _categoryFilterBar({
    required Key key,
    required String value,
    required Map<String, String> options,
    required ValueChanged<String> onChanged,
  }) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        controller.isMobile ? 12 : 16,
        10,
        controller.isMobile ? 12 : 16,
        6,
      ),
      child: SingleChildScrollView(
        key: key,
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: 8,
          children: [
            for (final entry in options.entries)
              FTappable(
                key: ValueKey('filter-${entry.key}'),
                onPress: value == entry.key ? null : () => onChanged(entry.key),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: value == entry.key
                        ? accent.withValues(alpha: 0.16)
                        : palette.surface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: value == entry.key
                          ? accent.withValues(alpha: 0.55)
                          : palette.hairline,
                    ),
                  ),
                  child: Text(
                    entry.value,
                    style: context.theme.typography.body.xs.copyWith(
                      fontWeight: value == entry.key
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: value == entry.key ? accent : palette.muted,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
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
    final mobileFilter = c.isMobile ? _mobileSettingsCategory : 'all';
    final showSystemCells =
        !c.isMobile || mobileFilter == 'all' || mobileFilter == 'system';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!c.isMobile &&
            c.info.platform != BridgePlatform.macOs &&
            preview != null)
          preview,
        if (c.isMobile)
          _categoryFilterBar(
            key: const ValueKey('mobile-settings-category-bar'),
            value: _mobileSettingsCategory,
            options: const {
              'all': '全部',
              'input': '输入与手势',
              'layout': '尺寸与布局',
              'tools': '工具与扩展',
              'sound': '音效与触感',
              'system': '系统与应用',
            },
            onChanged: (next) => setState(() => _mobileSettingsCategory = next),
          ),
        HairlineGridSection(
          children: [
            if (!c.isMobile && c.info.platform != BridgePlatform.macOs)
              _candidateSettings(),
            if (c.isMobile) ..._mobile(context, category: mobileFilter),
            if (showSystemCells) ...widget.inputCells,
          ],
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
        _categoryFilterBar(
          key: const ValueKey('skin-category-bar'),
          value: _skinCategory,
          options: c.isMobile
              ? const {
                  'all': '全部',
                  'theme': '主题皮肤',
                  'keyboard': '键盘布局',
                  'sound': '音效与触感',
                }
              : const {
                  'all': '全部',
                  'theme': '主题皮肤',
                  'keyboard': '键盘布局',
                },
          onChanged: (next) => setState(() => _skinCategory = next),
        ),
        HairlineGridSection(
          minCellWidth: 420,
          children: [
            if ((_skinCategory == 'all' || _skinCategory == 'theme') &&
                isMacOs &&
                !inlineMacControls)
              _candidateSettings(),
            if (_skinCategory == 'all' || _skinCategory == 'keyboard') ...[
              KeyboardSection(controller: c),
            ],
            if (c.isMobile && _skinCategory == 'sound')
              FeedbackSection(controller: c),
            if (_skinCategory == 'all' || _skinCategory == 'theme') ...[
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

  List<Widget> _mobile(BuildContext context, {String category = 'all'}) {
    final c = controller;
    final showInput = category == 'all' || category == 'input';
    final showLayout = category == 'all' || category == 'layout';
    final showTools = category == 'all' || category == 'tools';
    final showSound = category == 'all' || category == 'sound';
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
      if (showLayout) KeyboardSwitches(controller: c),
      if (showSound) FeedbackSection(controller: c),
      if (showInput)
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
      if (showTools) ...[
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
      ],
      if (showLayout)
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
