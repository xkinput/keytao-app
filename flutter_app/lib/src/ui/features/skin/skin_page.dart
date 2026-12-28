import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show goToPage;
import '../../shell_page.dart';
import '../../theme_reveal.dart';
import '../keyboard/keyboard_section.dart';
import '../market/market_page.dart' show MarketEntryButton;
import 'candidate_settings.dart';
import 'pinned_columns.dart';
import 'skin_previews.dart';
import 'skin_values.dart';
import 'style_group.dart';
import 'theme_editor.dart';
import 'theme_library.dart';

/// The parts of the page. A phone has no [candidate], a desktop no [feedback].
enum SkinTab {
  theme('主题'),
  candidate('候选框'),
  keyboard('键盘'),
  feedback('声音与触感');

  const SkinTab(this.label);
  final String label;

  static List<SkinTab> of(AppController controller) => controller.isMobile
      ? const [theme, keyboard, feedback]
      : const [theme, candidate, keyboard];
}

/// The open part, kept while the App runs.
final _tabs = Expando<ValueNotifier<SkinTab>>();
ValueNotifier<SkinTab> _tab(AppController controller) =>
    _tabs[controller] ??= ValueNotifier(SkinTab.theme);

/// Goes to a part of the skin page, for links from other pages.
void openSkin(AppController controller, SkinTab tab) {
  _tab(controller).value = tab;
  goToPage(controller, AppPage.skin);
}

class SkinPage extends StatefulWidget {
  const SkinPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<SkinPage> createState() => _SkinPageState();
}

class _SkinPageState extends State<SkinPage> {
  late var _values = SkinValues(widget.controller);

  /// What the previews of a wide window show; null follows 外观.
  UiColorSchemeDto? _scheme;

  AppController get _controller => widget.controller;

  @override
  void didUpdateWidget(SkinPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    _values.dispose();
    _values = SkinValues(widget.controller);
  }

  @override
  void dispose() {
    _values.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_controller, _values, _tab(_controller)]),
    builder: (context, _) => _page(context),
  );

  Widget _page(BuildContext context) {
    final c = _controller;
    final storage = !c.isAndroid || c.storageReady;
    if (c.uiSettings == null && storage) return _settingsMissing();
    if (c.usesIbusSystemPanel) return _systemPanel();

    final tabs = SkinTab.of(c);
    final chosen = _tab(c).value;
    final tab = tabs.contains(chosen) ? chosen : SkinTab.theme;
    final loading = c.startupStatus != null;
    final pane = [
      Segmented<SkinTab>(
        key: const ValueKey('skin-tabs'),
        label: '皮肤与键盘',
        full: true,
        options: {for (final tab in tabs) tab: tab.label},
        value: tab,
        onChanged: (tab) => _tab(c).value = tab,
      ),
      switch (tab) {
        SkinTab.theme => ThemeLibrarySection(
          controller: c,
          quickSwitch: true,
          onEdit: loading
              ? null
              : () => showThemeEditorDialog(context, controller: c),
        ),
        SkinTab.candidate => CandidateSettings(values: _values),
        SkinTab.keyboard => KeyboardSection(controller: c),
        SkinTab.feedback => FeedbackSection(controller: c),
      },
    ];
    final style = [
      if (!loading && c.uiSettings != null && storage)
        SkinStyleGroup(values: _values),
      if (!c.isMobile && c.uiSettings?.themePath != null) _themeFile(),
      _appGroup(),
    ];

    final wide = WidthClass.of(context) >= WidthClass.expanded;
    final narrowEntry =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(440);
    final headerActions = [
      if (!narrowEntry) MarketEntryButton(controller: c),
    ];
    final entryRow = narrowEntry
        ? MarketEntryButton(controller: c, fullRow: true)
        : null;
    if (!wide) {
      return ShellPage(
        controller: c,
        page: AppPage.skin,
        actions: headerActions,
        top: entryRow,
        sticky: c.isMobile
            ? _phoneStage(loading)
            : SkinSwitchedStage(
                values: _values,
                loading: loading,
                bubble: _bubble,
              ),
        children: [
          _stack([...pane, if (tab == SkinTab.theme) ...style]),
        ],
      );
    }
    return ShellPage(
      controller: c,
      page: AppPage.skin,
      actions: headerActions,
      top: entryRow,
      sliver: PinnedColumns(
        columns: [
          (
            flex: 7,
            pinned: c.isMobile
                ? _phoneStage(loading)
                : PreviewStage.candidate(
                    label: '桌面候选框',
                    loading: loading,
                    child: loading
                        ? null
                        : SkinCandidates(values: _values, scheme: _scheme),
                  ),
            body: _stack(pane),
          ),
          (
            flex: 5,
            pinned: c.isMobile ? null : _keyboardStage(loading),
            body: _stack(style),
          ),
        ],
      ),
    );
  }

  static Widget _stack(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: children,
  );

  /// The switch of the bubble is on the tab of the keyboard.
  bool get _bubble => _tab(_controller).value == SkinTab.keyboard;

  Widget _phoneStage(bool loading) => PreviewStage.keyboard(
    loading: loading,
    child: loading ? null : SkinKeyboard(values: _values, bubble: _bubble),
  );

  Widget _keyboardStage(bool loading) {
    final shown = _scheme ?? _values.colorScheme;
    final dark = shown == UiColorSchemeDto.auto
        ? MediaQuery.platformBrightnessOf(context) == Brightness.dark
        : shown == UiColorSchemeDto.dark;
    return PreviewStage.keyboard(
      label: '移动端键盘',
      loading: loading,
      controls: [
        AppIconButton(
          dark ? AppIcons.sun : AppIcons.moon,
          label: dark ? '预览浅色' : '预览深色',
          onPress: () => setState(
            () =>
                _scheme = dark ? UiColorSchemeDto.light : UiColorSchemeDto.dark,
          ),
        ),
      ],
      child: loading
          ? null
          : SkinKeyboard(values: _values, scheme: _scheme, bubble: _bubble),
    );
  }

  /// The look of the App. Input themes only take light or dark from it.
  Widget _appGroup() {
    final c = _controller;
    const options = {
      UiColorSchemeDto.auto: '自动',
      UiColorSchemeDto.light: '浅色',
      UiColorSchemeDto.dark: '深色',
    };
    final onChanged = c.canSaveTheme && c.uiSettings != null
        ? (UiColorSchemeDto scheme) {
            // The previews show what was chosen.
            _scheme = null;
            ThemeReveal.run(
              context,
              () => _values.save(SkinValue.colorScheme, scheme),
            );
          }
        : null;
    return SettingGroup(
      title: 'KeyTao 应用',
      children: [
        LayoutBuilder(
          key: const ValueKey('skin-appearance'),
          builder: (context, box) {
            final beside = SettingTile.hasRoom(
              context,
              box.maxWidth,
              '外观',
              options.values,
            );
            final control = Segmented<UiColorSchemeDto>(
              label: '外观',
              full: !beside,
              options: options,
              value: _values.colorScheme,
              onChanged: onChanged,
            );
            return beside
                ? SettingTile(
                    label: '外观',
                    enabled: onChanged != null,
                    control: control,
                  )
                : SettingTile.stacked(label: '外观', below: control);
          },
        ),
      ],
    );
  }

  Widget _themeFile() {
    final c = _controller;
    return SettingGroup(
      children: [
        // The path can be selected and copied.
        SelectionArea(
          child: SettingTile(
            key: const ValueKey('skin-theme-path'),
            label: '主题文件',
            description: c.uiSettings!.themePath,
            control: AppIconButton(
              AppIcons.folderOpen,
              label: AppStrings.openTheme,
              onPress: c.canOpenTheme ? c.openTheme : null,
            ),
          ),
        ),
      ],
    );
  }

  /// Without the settings there is nothing to preview or to adjust.
  Widget _settingsMissing() {
    final c = _controller, busy = c.busyOutsideDeployment;
    return ShellPage(
      controller: c,
      page: AppPage.skin,
      form: true,
      children: [
        _stack([
          NoticeBanner(
            tone: busy ? Tone.accent : Tone.error,
            title: busy ? AppStrings.checking : '主题设置读取失败',
            description: busy ? null : (c.imeUiError ?? c.error),
            actions: [
              AppButton(
                AppStrings.recheck,
                icon: AppIcons.refresh,
                busy: busy,
                onPress: busy ? null : c.refreshWorkspace,
              ),
            ],
          ),
          KeyboardSection(controller: c, boardsOnly: true),
          _appGroup(),
        ]),
      ],
    );
  }

  /// IBus draws the candidates itself: only what it follows can be set.
  Widget _systemPanel() => ShellPage(
    controller: _controller,
    page: AppPage.skin,
    form: true,
    children: [
      _stack([
        const NoticeBanner(title: AppStrings.ibusThemeUnsupported),
        CandidateSettings(values: _values),
        KeyboardSection(controller: _controller, boardsOnly: true),
        _appGroup(),
      ]),
    ],
  );
}
