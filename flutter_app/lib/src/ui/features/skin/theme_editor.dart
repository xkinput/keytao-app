import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../platform/theme_background.dart';
import '../../../rust/api/types.dart';
import 'candidate_panel_preview.dart';
import 'color_picker.dart';
import '../../mobile_keyboard_preview.dart' show themePreviewOutline;
import '../../app_icons.dart';
import 'system_font_picker.dart';
import '../../theme.dart';
import 'theme_background_preview.dart';
import 'theme_library.dart';
import '../../theme_reveal.dart';
import '../../widgets.dart';

Future<void> showThemeEditorDialog(
  BuildContext context, {
  required AppController controller,
}) => showFDialog<void>(
  context: context,
  builder: (context, _, animation) {
    final close = ActionButton('关闭', onPress: () => Navigator.pop(context));
    if (controller.isMobile) {
      return Scaffold(
        backgroundColor: AppPalette.of(context).surface,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: ThemeEditorSection(
              controller: controller,
              header: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '编辑主题',
                          style: context.theme.typography.display.lg,
                        ),
                      ),
                      close,
                    ],
                  ),
                  ThemeLibrarySection(controller: controller),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return AppDialog(
      title: '编辑主题',
      animation: animation,
      constraints: const BoxConstraints(maxWidth: 1200, maxHeight: 920),
      scrollable: false,
      actions: [close],
      child: SizedBox(
        width: 1120,
        height: (MediaQuery.sizeOf(context).height - 172).clamp(260, 800),
        child: _DesktopThemeEditorDialogBody(controller: controller),
      ),
    );
  },
);

class _DesktopThemeEditorDialogBody extends StatefulWidget {
  const _DesktopThemeEditorDialogBody({required this.controller});

  final AppController controller;

  @override
  State<_DesktopThemeEditorDialogBody> createState() =>
      _DesktopThemeEditorDialogBodyState();
}

class _DesktopThemeEditorDialogBodyState
    extends State<_DesktopThemeEditorDialogBody> {
  bool _libraryExpanded = false;
  String? _themeName;

  void _onThemeNameChanged(String? name) {
    final trimmed = name?.trim();
    final next = trimmed == null || trimmed.isEmpty ? null : trimmed;
    if (next == _themeName || !mounted) return;
    setState(() => _themeName = next);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final disabledAnimations = MediaQuery.disableAnimationsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Container(
          decoration: BoxDecoration(
            color: palette.ground,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: _libraryExpanded
                  ? Color.lerp(palette.hairline, accent, 0.35)!
                  : palette.hairline,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FTappable(
                key: const ValueKey('theme-library-toggle'),
                semanticsLabel: _libraryExpanded ? '收起主题库' : '展开主题库',
                onPress: () =>
                    setState(() => _libraryExpanded = !_libraryExpanded),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    spacing: 8,
                    children: [
                      Icon(AppIcons.palette, size: 15, color: palette.muted),
                      Text(
                        '当前主题',
                        style: context.theme.typography.body.xs.copyWith(
                          color: palette.muted,
                        ),
                      ),
                      Flexible(
                        child: Text(
                          _themeName ?? '主题库',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.theme.typography.body.sm.copyWith(
                            fontWeight: FontWeight.w600,
                            color: palette.ink,
                          ),
                        ),
                      ),
                      const Spacer(),
                      Text(
                        _libraryExpanded ? '收起主题库' : '切换主题库',
                        style: context.theme.typography.body.xs.copyWith(
                          color: palette.muted,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Icon(
                        _libraryExpanded
                            ? AppIcons.chevronUp
                            : AppIcons.chevronDown,
                        size: 15,
                        color: palette.muted,
                      ),
                    ],
                  ),
                ),
              ),
              AnimatedSize(
                duration: disabledAnimations
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _libraryExpanded
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Divider(
                            height: 1,
                            thickness: 1,
                            color: palette.hairline,
                          ),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 268),
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                10,
                                12,
                                12,
                              ),
                              child: ThemeLibrarySection(
                                controller: widget.controller,
                              ),
                            ),
                          ),
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        Expanded(
          child: ThemeEditorSection(
            controller: widget.controller,
            onThemeNameChanged: _onThemeNameChanged,
          ),
        ),
      ],
    );
  }
}

class ThemeEditorSection extends StatefulWidget {
  const ThemeEditorSection({
    super.key,
    required this.controller,
    this.header,
    this.onThemeNameChanged,
  });
  final AppController controller;
  final Widget? header;
  final ValueChanged<String?>? onThemeNameChanged;

  @override
  State<ThemeEditorSection> createState() => _ThemeEditorSectionState();
}

class _ThemeEditorSectionState extends State<ThemeEditorSection> {
  static const _commentPositions = {'inline': '词条旁', 'below': '词条下'};
  static const _mobileCommentSizePath = 'mobile.candidateBar.commentFontSize';
  static const _panelPath = 'pc.panel.';
  static const _paddingPath = '${_panelPath}padding';
  static const _verticalPadding = {'paddingTop': '上', 'paddingBottom': '下'};
  static const _horizontalPadding = {'paddingLeft': '左', 'paddingRight': '右'};
  static const _keyTypes = {
    'keyTypes.function': '功能键',
    'keyTypes.space': '空格',
    'keyTypes.enter': '回车',
    'keyClasses.accent': '强调键',
  };

  Map<String, dynamic>? _snapshot;
  Map<String, dynamic>? _draft;
  final Map<String, Map<String, dynamic>> _previews = {};
  (String, Object?)? _previewField;
  (String, Object)? _queuedPreview;
  final _queuedPaddingPreview = ValueNotifier<(String, Object)?>(null);
  Timer? _previewDebounce;
  String? _hoveredField;
  String? _activeField;
  String? _openingGroup;
  bool _previewEmbedded = false;
  ImeUiSettingsDto? _settings;
  bool _storageReady = false;
  bool _loading = false;
  bool _working = false;
  bool _pending = true;
  bool _verticalPaddingLocked = true;
  bool _horizontalPaddingLocked = true;
  bool _allPaddingLocked = false;
  late bool _mobile;
  String _target = 'light';
  String? _error;
  int _pressFxDemoNonce = 0;
  (int, int)? _focusedPreviewKey;
  final Map<String, String> _textDrafts = {};
  final Map<String, bool> _expandedGroups = {};
  final _controlKeys = {false: GlobalKey(), true: GlobalKey()};
  Future<List<SystemFontFamilyDto>>? _fontListing;

  AppController get _controller => widget.controller;
  SystemFontCatalog get _fonts => SystemFontCatalog.forController(_controller);
  bool get _ready => !_controller.isAndroid || _controller.storageReady;
  bool get _canPreview =>
      _ready && !_loading && !_working && !_controller.savingTheme;
  bool get _enabled => _canPreview && _controller.canSaveTheme;
  Map<String, dynamic> get _source =>
      _snapshot!['source'] as Map<String, dynamic>;
  Map<String, dynamic> get _resolved => _draft ?? _previews[_target]!;
  String? get _highlightPath =>
      (_draft != null ? _previewField?.$1 : null) ??
      _hoveredField ??
      _activeField;

  Set<String> get _disabledTargets {
    final light = _snapshot!['resolvedLight']['ui']['effectiveColorScheme'];
    final dark = _snapshot!['resolvedDark']['ui']['effectiveColorScheme'];
    return light == dark ? {light == 'dark' ? 'light' : 'dark'} : {};
  }

  void _accept(Map<String, dynamic> snapshot) {
    _cancelPreview();
    _snapshot = snapshot;
    for (final target in ['light', 'dark']) {
      _previews[target] = _controller.resolveThemeEditorPreview(
        source: _source,
        dark: target == 'dark',
      );
    }
    if (_disabledTargets.contains(_target)) {
      _target = _target == 'dark' ? 'light' : 'dark';
    }
    _draft = null;
    _textDrafts.clear();
    _loadFontWeights();
    final meta = _source['meta'];
    final name = meta is Map ? meta['name'] as String? : null;
    if (widget.onThemeNameChanged case final onThemeNameChanged?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) onThemeNameChanged(name);
      });
    }
  }

  void _loadFontWeights() {
    final family = _resolved['font']['effectiveFamily'] as String?;
    if (family == null || family.isEmpty || _fontListing != null) return;
    _fontListing = _fonts.list();
    unawaited(
      _fontListing!.then((_) {
        if (mounted) setState(() {});
      }, onError: (Object _) => _fontListing = null),
    );
  }

  @override
  void initState() {
    super.initState();
    _mobile = _controller.isMobile;
    _settings = _controller.uiSettings;
    _previewEmbedded = _settings?.effectiveEmbeddedComposition ?? false;
    _storageReady = _ready;
    _target = _settings?.effectiveColorScheme == EffectiveColorSchemeDto.dark
        ? 'dark'
        : 'light';
    _controller.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _cancelPreview();
    _queuedPaddingPreview.dispose();
    _controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!identical(_settings, _controller.uiSettings) ||
        _storageReady != _ready) {
      _settings = _controller.uiSettings;
      if (_settings != null) {
        _previewEmbedded = _settings!.effectiveEmbeddedComposition;
      }
      _storageReady = _ready;
      _pending = true;
    }
    if (_pending && !_working && !_loading && !_controller.savingTheme) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    if (!mounted ||
        !_ready ||
        _loading ||
        _working ||
        _controller.savingTheme) {
      return;
    }
    _pending = false;
    setState(() => _loading = true);
    try {
      final snapshot = await _controller.getThemeEditor();
      if (mounted) {
        setState(() {
          _accept(snapshot);
          _error = null;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (_pending) unawaited(_load());
      }
    }
  }

  Future<void> _save(String path, Object? value) async {
    if (!_enabled) {
      _cancelPreview();
      if (_draft != null) setState(() => _draft = null);
      return;
    }
    final linked = _linkedPadding(path, value);
    _preview(path, value);
    await _perform(
      () => _controller.updateThemeEditor(
        target: _target,
        path: linked == null ? path : _paddingPath,
        value: linked ?? value,
      ),
    );
  }

  Future<void> _perform(Future<Map<String, dynamic>> Function() action) async {
    if (!_enabled) return;
    _cancelPreview();
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final snapshot = await action();
      if (mounted) {
        setState(() {
          _accept(snapshot);
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _draft = null;
        });
        if (_pending) unawaited(_load());
      }
    }
  }

  Object? _at(Object? value, String path) {
    for (final part in path.split('.')) {
      value = value is Map ? value[part] : null;
    }
    return value;
  }

  Map<String, Object?>? _linkedPadding(String path, Object? value) {
    if (!path.startsWith(_paddingPath)) return null;
    final side = path.substring(_panelPath.length);
    final vertical = _verticalPadding.containsKey(side);
    if (!vertical && !_horizontalPadding.containsKey(side)) return null;
    if (_allPaddingLocked) {
      return {
        for (final side in _verticalPadding.keys) side: value,
        for (final side in _horizontalPadding.keys) side: value,
      };
    }
    if (!(vertical ? _verticalPaddingLocked : _horizontalPaddingLocked)) {
      return null;
    }
    return {
      for (final side
          in (vertical ? _verticalPadding : _horizontalPadding).keys)
        side: value,
    };
  }

  Object? _pendingValue(String path, (String, Object?)? edit) {
    if (edit == null) return null;
    if (edit.$1 == path) return edit.$2;
    if (!path.startsWith(_paddingPath)) return null;
    return _linkedPadding(edit.$1, edit.$2)?[path.substring(_panelPath.length)];
  }

  Object? _value(String path, {bool colorControl = false}) {
    if (_draft != null) {
      if (_pendingValue(path, _previewField) case final value?) return value;
    }
    final raw =
        _snapshot![_target == 'dark' ? 'resolvedDark' : 'resolvedLight'];
    // The input color retains its local alpha. Rendering applies the keyboard-wide multiplier.
    final palette = colorControl && _mobile ? raw : _resolved;
    final resolvedPath = path.startsWith('pc.') ? path.substring(3) : path;
    if (path.startsWith('common.')) {
      return switch (path) {
        'common.accentColor' =>
          _at(raw, 'ui.accentColor') is Map
              ? _at(_resolved, 'ui.accentColor')
              : _at(raw, 'ui.accentColor'),
        'common.backgroundColor' =>
          _at(_source, '$_target.$path') ??
              _at(_source, path) ??
              _at(
                palette,
                _mobile ? 'mobile.keyboard.background' : 'panel.background',
              ),
        'common.cornerRadius' =>
          _at(_source, '$_target.$path') ??
              _at(_source, path) ??
              _at(_resolved, 'panel.cornerRadius'),
        _ => _at(raw, path.replaceFirst('common.', '')),
      };
    }
    final rawValue = _at(raw, resolvedPath);
    if (path == 'pc.modeHint.textOutlineColor') {
      return _at(_resolved, resolvedPath) ?? rawValue;
    }
    final value = rawValue is Map ? _at(palette, resolvedPath) : rawValue;
    if (value == null && path == 'mobile.keyboard.backgroundOpacity') {
      return 1.0;
    }
    if (value == null && path == _mobileCommentSizePath) {
      return 12 * (_at(_resolved, 'mobile.candidateBar.fontScale') as num);
    }
    if (value != null || !path.startsWith('mobile.keyboard.key')) return value;
    final field = path.split('.').last;
    if (path.startsWith('mobile.keyboard.keyTypes.space.') ||
        path.startsWith('mobile.keyboard.keyTypes.enter.') ||
        path.startsWith('mobile.keyboard.keyTypes.backspace.')) {
      return _at(palette, 'mobile.keyboard.keyTypes.function.$field') ??
          _at(palette, 'mobile.keyboard.key.$field');
    }
    if (path.startsWith('mobile.keyboard.keyTypes.shift.')) {
      return _at(palette, 'mobile.keyboard.keyTypes.character.$field') ??
          _at(palette, 'mobile.keyboard.key.$field');
    }
    return _at(palette, 'mobile.keyboard.key.$field');
  }

  bool _supported(String path) =>
      _mobile != _controller.isMobile ||
      (_snapshot!['capabilities']['supportedFields'] as List).contains(path);

  Element? _findElement(Element? root, Key key) {
    if (root == null || root.widget.key == key) return root;
    Element? match;
    root.visitChildren((child) => match ??= _findElement(child, key));
    return match;
  }

  bool _isPressFxField(String path) =>
      path.startsWith('mobile.keyboard.key.press') ||
      path.startsWith('mobile.keyboard.motion.');

  Future<void> _applyMotionPreset(
    double pressDuration,
    double keyPressDuration,
    double panelTransitionDuration,
    double tabSwitchDuration,
    double popupEnterDuration,
  ) async {
    if (!_enabled) return;
    await _save('mobile.keyboard.key.pressDuration', pressDuration);
    if (!mounted) return;
    await _save('mobile.keyboard.motion.keyPressDuration', keyPressDuration);
    if (!mounted) return;
    await _save(
      'mobile.keyboard.motion.panelTransitionDuration',
      panelTransitionDuration,
    );
    if (!mounted) return;
    await _save('mobile.keyboard.motion.tabSwitchDuration', tabSwitchDuration);
    if (!mounted) return;
    await _save(
      'mobile.keyboard.motion.popupEnterDuration',
      popupEnterDuration,
    );
    if (mounted && pressDuration > 0) _triggerPressFxDemo();
  }

  String _fieldCategory(String path) {
    if (_isPressFxField(path)) return 'mobile.keyboard.key.press';
    if (path.startsWith('mobile.keyboard.key.') ||
        path.startsWith('mobile.keyboard.keyStates.selected.')) {
      return 'mobile.keyboard.key';
    }
    for (final prefix in const [
      'mobile.keyboard.keyTypes.space.',
      'mobile.keyboard.keyTypes.enter.',
      'mobile.keyboard.keyTypes.backspace.',
      'mobile.keyboard.keyTypes.shift.',
      'mobile.keyboard.keyTypes.function.',
      'mobile.keyboard.keyClasses.accent.',
      'mobile.keyboard.keyStates.shiftOn.',
      'mobile.keyboard.toolbar.',
      'mobile.candidateBar.',
    ]) {
      if (path.startsWith(prefix)) return prefix;
    }
    return path;
  }

  void _onFocusPreviewKey(int row, int col) {
    if (!mounted) return;
    if (_focusedPreviewKey != (row, col)) {
      setState(() => _focusedPreviewKey = (row, col));
    }
  }

  void _ensureVisibleVertically(BuildContext target) {
    final renderObject = target.findRenderObject();
    if (renderObject == null) return;
    ScrollableState? scrollable = Scrollable.maybeOf(target);
    while (scrollable != null && scrollable.position.axis != Axis.vertical) {
      scrollable = Scrollable.maybeOf(scrollable.context);
    }
    if (scrollable == null) return;
    scrollable.position.ensureVisible(
      renderObject,
      alignment: 0.15,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  void _triggerPressFxDemo() {
    if (!mounted) return;
    setState(() => _pressFxDemoNonce++);
  }

  void _focusPreviewField(String path) {
    if (!_canPreview || !_supported(path)) return;
    // When actively viewing or tuning keyboard press FX, let tapping preview keys
    // replay press effects freely without yanking scroll focus back to key colors.
    final editingPressFx =
        _expandedGroups['mobile.keyEffects'] == true ||
        (_activeField != null && _isPressFxField(_activeField!));
    if (editingPressFx && path.startsWith('mobile.keyboard.key')) {
      return;
    }
    // Tapping another key of the same type only updates the focused preview key
    // (already recorded by _onFocusPreviewKey) without force-scrolling or jumping fields.
    if (_activeField != null && _fieldCategory(_activeField!) == _fieldCategory(path)) {
      return;
    }
    final tab = _mobile;
    Element? findField() => _findElement(
      _controlKeys[tab]!.currentContext as Element?,
      ValueKey(('theme-control', path)),
    );
    final field = findField();
    if (field == null) return;
    final key = field.findAncestorWidgetOfExactType<FAccordion>()?.key;
    final group = key is ValueKey<(String, String)> ? key.value.$2 : null;
    setState(() {
      _cancelPreview();
      _draft = null;
      _hoveredField = null;
      _activeField = path;
      _openingGroup = group;
      if (group != null) _expandedGroups[group] = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _mobile != tab || _activeField != path) return;
      final target = findField();
      final focus = _findElement(target, const ValueKey('theme-field-focus'));
      if (focus == null) return;
      Focus.of(focus, createDependency: false).requestFocus();
      _ensureVisibleVertically(focus);
    });
  }

  void _cancelPreview() {
    _previewDebounce?.cancel();
    _previewDebounce = null;
    _queuedPreview = null;
    _queuedPaddingPreview.value = null;
  }

  void _schedulePreview(String path, Object value) {
    _previewDebounce?.cancel();
    _queuedPreview = (path, value);
    _queuedPaddingPreview.value = _linkedPadding(path, value) == null
        ? null
        : _queuedPreview;
    _previewDebounce = Timer(const Duration(milliseconds: 80), () {
      if (_enabled) {
        _preview(path, value);
      } else {
        _cancelPreview();
      }
    });
  }

  void _preview(String path, Object? value) {
    _cancelPreview();
    if (_draft != null && _previewField == (path, value)) return;
    final source = jsonDecode(jsonEncode(_source)) as Map<String, dynamic>;
    final linked = _linkedPadding(path, value);
    final fields = linked == null
        ? {path: value}
        : {
            for (final entry in linked.entries)
              '$_panelPath${entry.key}': entry.value,
          };
    for (final field in fields.entries) {
      final parts = field.key.split('.');
      var layer =
          (source[_target] ??= <String, dynamic>{}) as Map<String, dynamic>;
      Map<String, dynamic>? base = source;
      for (final part in parts.take(parts.length - 1)) {
        layer = (layer[part] ??= <String, dynamic>{}) as Map<String, dynamic>;
        base = base?[part] as Map<String, dynamic>?;
      }
      if (field.value == null) {
        layer.remove(parts.last);
        base?.remove(parts.last);
      } else {
        layer[parts.last] = field.value;
      }
    }
    try {
      final preview = _controller.resolveThemeEditorPreview(
        source: source,
        dark: _target == 'dark',
      );
      setState(() {
        _draft = preview;
        _previewField = (path, value);
        _activeField = path;
        if (_isPressFxField(path)) _pressFxDemoNonce++;
      });
      _loadFontWeights();
    } catch (failure) {
      setState(() => _error = errorText(failure));
    }
  }

  Widget _row(String label, Widget child, {Widget? trailing}) => ConstrainedBox(
    constraints: BoxConstraints(
      minHeight: context.platformVariant.touch ? 44 : 36,
    ),
    child: Row(
      spacing: 8,
      children: [
        SizedBox(width: 88, child: Text(label)),
        Expanded(child: child),
        ?trailing,
      ],
    ),
  );

  Widget _reset(String label, VoidCallback? onPress) => FTooltip(
    tipBuilder: (_, _) => const Text('恢复默认'),
    child: FButton.icon(
      variant: FButtonVariant.ghost,
      onPress: onPress,
      child: Icon(
        AppIcons.arrowBackUp,
        size: 14,
        semanticLabel: '$label：恢复默认',
      ),
    ),
  );

  Widget _field(
    String label,
    String path,
    Widget child, {
    bool swatch = false,
    bool compact = false,
  }) {
    final supported = _supported(path);
    void activate() {
      if (supported && _activeField != path) {
        setState(() => _activeField = path);
      }
    }

    final linked = _linkedPadding(path, null);
    final resetPaths = linked == null
        ? [path]
        : linked.keys.map((side) => '$_panelPath$side');
    final reset = _reset(
      label,
      _enabled &&
              supported &&
              resetPaths.any(
                (path) =>
                    _at(_source, '$_target.$path') != null ||
                    _at(_source, path) != null,
              )
          ? () => _save(path, null)
          : null,
    );
    final control = Semantics(
      label: label,
      enabled: _enabled && supported,
      child: child,
    );
    final row = compact
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: Text(label)),
                  reset,
                ],
              ),
              control,
            ],
          )
        : swatch
        ? Row(
            spacing: 4,
            children: [
              Expanded(child: Text(label)),
              control,
              reset,
            ],
          )
        : _row(label, control, trailing: reset);
    final rowPadding = EdgeInsets.symmetric(
      horizontal: compact ? 6 : 10,
      vertical: compact ? 4 : 6,
    );
    return KeyedSubtree(
      key: ValueKey(('theme-control', path)),
      child: supported
          ? MouseRegion(
              onEnter: (_) => setState(() => _hoveredField = path),
              onExit: (_) {
                if (_hoveredField == path) {
                  setState(() => _hoveredField = null);
                }
              },
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (_) => activate(),
                child: Focus(
                  skipTraversal: true,
                  onFocusChange: (focused) {
                    if (focused) activate();
                  },
                  child: Builder(
                    key: const ValueKey('theme-field-focus'),
                    builder: (context) {
                      final highlighted = _highlightPath == path;
                      final accent = ChromeAccent.of(context);
                      return AnimatedContainer(
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : const Duration(milliseconds: 120),
                        curve: Curves.easeOut,
                        padding: rowPadding,
                        decoration: BoxDecoration(
                          color: highlighted
                              ? accent.withValues(alpha: 0.08)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: highlighted
                                ? accent.withValues(alpha: 0.36)
                                : Colors.transparent,
                          ),
                        ),
                        child: row,
                      );
                    },
                  ),
                ),
              ),
            )
          : FTooltip(
              tipBuilder: (_, _) => const Text('本平台不支持'),
              child: Padding(padding: rowPadding, child: row),
            ),
    );
  }

  Widget _slider(
    String label,
    String path,
    double min,
    double max,
    int divisions, {
    bool scale = false,
    bool compact = false,
    bool colorAlpha = false,
    num fallback = 0,
    bool enabled = true,
    String? unit,
    bool zeroMeansOff = false,
  }) {
    final pending = _pendingValue(path, _queuedPreview);
    final color = colorAlpha ? (pending as String? ?? _colorValue(path)) : null;
    final selected = colorAlpha
        ? parseAccentColor(color!).a
        : pending ?? _value(path) ?? fallback;
    var value = (selected as num).toDouble() * (scale ? 100 : 1);
    final active = enabled && _enabled && _supported(path);
    Object fieldValue(double value) {
      final scaled = value.clamp(min, max) / (scale ? 100 : 1);
      return color == null ? scaled : themeColorWithOpacity(color, scaled);
    }

    double number(double fraction) =>
        min + (fraction * divisions).round() / divisions * (max - min);
    String display(double value) {
      if (zeroMeansOff && value <= 0) return '关闭';
      final numText = value == value.roundToDouble()
          ? '${value.toInt()}'
          : value.toStringAsFixed(1);
      if (scale) return '$numText%';
      if (unit != null) return '$numText $unit';
      return numText;
    }
    final slider = StatefulBuilder(
      builder: (context, setLocalState) => Row(
        spacing: 8,
        children: [
          Expanded(
            child: FSlider(
              enabled: active,
              // A disabled thumb can leave a queued tooltip layout; use the value tooltip.
              tooltipControls: const FSliderTooltipControls.disabled(),
              control: FSliderControl.liftedContinuous(
                value: FSliderValue(
                  max: ((value - min) / (max - min)).clamp(0.0, 1.0),
                ),
                stepPercentage: 1 / divisions,
                onChange: (selection) {
                  setLocalState(() => value = number(selection.max));
                  _schedulePreview(path, fieldValue(value));
                },
              ),
              onEnd: active ? (_) => _save(path, fieldValue(value)) : null,
              semanticValueFormatterCallback: (value) =>
                  '$label ${display(number(value))}',
            ),
          ),
          FTooltip(
            tipBuilder: (_, _) => Text('$label ${display(value)}'),
            child: SizedBox(
              width: compact
                  ? 24
                  : (unit != null || zeroMeansOff ? 52 : 40),
              child: Text(
                display(value),
                textAlign: TextAlign.right,
                style: context.theme.typography.body.xs,
              ),
            ),
          ),
        ],
      ),
    );
    return colorAlpha
        ? Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: _row(label, slider),
          )
        : _field(label, path, slider, compact: compact);
  }

  Widget _paddingLock(
    String id,
    String label,
    bool locked,
    VoidCallback? toggle,
  ) {
    return FTooltip(
      tipBuilder: (_, _) => Text(locked ? '解除$label' : '开启$label'),
      child: Semantics(
        label: label,
        toggled: locked,
        child: FButton.icon(
          key: ValueKey('theme-padding-lock-$id'),
          variant: FButtonVariant.ghost,
          onPress: toggle == null
              ? null
              : () => setState(() {
                  _cancelPreview();
                  _draft = null;
                  toggle();
                }),
          child: Icon(
            locked ? AppIcons.lock : AppIcons.lockOpen,
            size: 15,
            color: locked && toggle != null ? ChromeAccent.of(context) : null,
          ),
        ),
      ),
    );
  }

  Widget _panelPadding() {
    Widget axis(Map<String, String> sides, Widget lock, int limit) => Row(
      spacing: 8,
      children: [
        for (final side in sides.entries) ...[
          if (side.key != sides.keys.first) lock,
          Expanded(
            child: _slider(
              side.value,
              '$_panelPath${side.key}',
              0,
              limit.toDouble(),
              limit,
              compact: true,
            ),
          ),
        ],
      ],
    );
    final vertical = axis(
      _verticalPadding,
      _paddingLock(
        'vertical',
        '上下联动',
        _verticalPaddingLocked,
        _canPreview && !_allPaddingLocked
            ? () => _verticalPaddingLocked = !_verticalPaddingLocked
            : null,
      ),
      28,
    );
    final horizontal = axis(
      _horizontalPadding,
      _paddingLock(
        'horizontal',
        '左右联动',
        _horizontalPaddingLocked,
        _canPreview && !_allPaddingLocked
            ? () => _horizontalPaddingLocked = !_horizontalPaddingLocked
            : null,
      ),
      _allPaddingLocked ? 28 : 32,
    );
    final all = _paddingLock(
      'all',
      '四边联动',
      _allPaddingLocked,
      _canPreview ? () => _allPaddingLocked = !_allPaddingLocked : null,
    );
    return Semantics(
      label: '面板内边距',
      child: LayoutBuilder(
        builder: (_, constraints) => constraints.maxWidth >= 560
            ? Row(
                spacing: 8,
                children: [
                  Expanded(child: vertical),
                  all,
                  Expanded(child: horizontal),
                ],
              )
            : Column(children: [vertical, all, horizontal]),
      ),
    );
  }

  Widget _select<T>(
    String label,
    T value,
    Map<T, String> options,
    ValueChanged<T>? onChanged,
  ) => Semantics(
    label: label,
    child: FSelect<T>(
      size: FTextFieldSizeVariant.sm,
      enabled: onChanged != null,
      control: FSelectControl.lifted(
        value: value,
        onChange: (value) {
          if (value != null) onChanged?.call(value);
        },
      ),
      items: {for (final entry in options.entries) entry.value: entry.key},
    ),
  );

  Widget _choice(String label, String path, Map<String, String> options) =>
      _field(
        label,
        path,
        _select(
          label,
          (_value(path) as String?) ?? options.keys.first,
          options,
          _enabled && _supported(path) ? (value) => _save(path, value) : null,
        ),
      );

  Widget _backgroundImage(String path) {
    final current = _value(path) as String? ?? '';
    final enabled = _enabled && _supported(path);
    final options = {
      '': '无',
      ...themeBackgroundPresets,
      if (current.isNotEmpty && !themeBackgroundPresets.containsKey(current))
        current: '自选图片',
    };
    return LayoutBuilder(
      builder: (context, constraints) => _field(
        '背景图',
        path,
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: _select(
                '背景图',
                current,
                options,
                enabled ? (id) => _save(path, id) : null,
              ),
            ),
            FButton(
              variant: FButtonVariant.outline,
              size: FButtonSizeVariant.sm,
              mainAxisSize: MainAxisSize.min,
              prefix: const Icon(AppIcons.folderOpen, size: 15),
              onPress: enabled ? () => _importImage(path) : null,
              child: const Text('导入图片'),
            ),
          ],
        ),
        compact: constraints.maxWidth < 420,
      ),
    );
  }

  Future<void> _importImage(String path) {
    final target = _target;
    return _perform(() async {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(
            label: '图片',
            extensions: ['png', 'jpg', 'jpeg', 'webp'],
            mimeTypes: ['image/png', 'image/jpeg', 'image/webp'],
            uniformTypeIdentifiers: [
              'public.png',
              'public.jpeg',
              'org.webmproject.webp',
            ],
          ),
        ],
      );
      if (file == null) return _snapshot!;
      final size = await file.length();
      if (size > maxThemeBackgroundBytes) {
        throw const FormatException('请选择 24 MiB 以内的图片');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final part in file.openRead(0, size)) {
        if (part.length > maxThemeBackgroundBytes - bytes.length) {
          throw const FormatException('请选择 24 MiB 以内的图片');
        }
        bytes.add(part);
      }
      final id = await importThemeBackground(
        _controller.info.userRoot,
        bytes.takeBytes(),
      );
      return _controller.updateThemeEditor(
        target: target,
        path: path,
        value: id,
      );
    });
  }

  Widget _toggle(String label, String path) => _field(
    label,
    path,
    Align(
      alignment: Alignment.centerRight,
      child: FSwitch(
        semanticsLabel: label,
        value: _value(path) == true,
        enabled: _enabled && _supported(path),
        onChange: (value) => _save(path, value),
      ),
    ),
  );

  Widget _text(String label, String path) {
    final id = '$_target.$path';
    void save(String value) => _save(path, value);
    return _field(
      label,
      path,
      FTextField(
        key: ValueKey(('theme-field', _target, path, _snapshot)),
        size: FTextFieldSizeVariant.sm,
        enabled: _enabled && _supported(path),
        hint: label,
        control: FTextFieldControl.managed(
          initial: TextEditingValue(text: _value(path) as String? ?? ''),
          onChange: (value) {
            _textDrafts[id] = value.text;
            _preview(path, value.text);
          },
        ),
        onSubmit: save,
        suffixBuilder: (context, style, states) => FButton.icon(
          variant: FButtonVariant.ghost,
          onPress: _enabled && _supported(path)
              ? () => save(_textDrafts[id] ?? _value(path) as String? ?? '')
              : null,
          child: Icon(AppIcons.check, size: 14, semanticLabel: '保存$label'),
        ),
      ),
    );
  }

  Future<void> _pickFont() async {
    final family = await showThemeFontPicker(
      context,
      controller: _controller,
      selected: _value('common.font.family') as String? ?? '',
    );
    if (!mounted) return;
    setState(() {});
    if (family == null || !_enabled) return;
    final weight = _value('common.font.weight') as String;
    _preview('common.font.family', family);
    final supported = _fonts.supportedWeights(
      _resolved['font']['effectiveFamily'] as String? ?? '',
    );
    final nextWeight = supported == null
        ? weight
        : closestThemeFontWeight(weight, supported);
    await _perform(
      () => _controller.updateThemeEditor(
        target: _target,
        path: 'common.font',
        value: {'family': family, 'weight': nextWeight},
      ),
    );
  }

  Widget _fontFamily() {
    final family = _value('common.font.family') as String? ?? '';
    final name = _fonts.families
        ?.where((font) => font.family == family)
        .firstOrNull
        ?.displayName;
    return _field(
      '字体族',
      'common.font.family',
      FButton(
        variant: FButtonVariant.outline,
        onPress: _enabled && _supported('common.font.family')
            ? _pickFont
            : null,
        child: Text(
          family.isEmpty ? '默认' : name ?? family,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }

  Widget _fontWeight() {
    final selected = _value('common.font.weight') as String;
    final supported = _fonts.supportedWeights(
      _resolved['font']['effectiveFamily'] as String? ?? '',
    );
    return _field(
      '字重',
      'common.font.weight',
      Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final weight in themeFontWeights.entries)
            Semantics(
              label: '字重：${weight.value}',
              selected:
                  selected == weight.key &&
                  (supported == null || supported.contains(weight.key)),
              child: ActionButton(
                weight.value,
                primary:
                    selected == weight.key &&
                    (supported == null || supported.contains(weight.key)),
                tooltip: weight.value,
                onPress:
                    _enabled &&
                        _supported('common.font.weight') &&
                        (supported == null || supported.contains(weight.key))
                    ? () => _save('common.font.weight', weight.key)
                    : null,
              ),
            ),
        ],
      ),
    );
  }

  String _colorValue(String path) {
    final color = _value(path, colorControl: true);
    if (color is String) {
      return color == 'transparent' || color.startsWith('#') ? color : '';
    }
    if (color is! Map<String, dynamic>) return '';
    return '#${['red', 'green', 'blue', 'alpha'].map((part) => (color[part] as int).toRadixString(16).padLeft(2, '0')).join().toUpperCase()}';
  }

  Widget _color(String label, String path, {required bool showValue}) {
    final value = _colorValue(path);
    final compactChipSize = context.platformVariant.touch ? 44.0 : 34.0;
    Widget trigger(VoidCallback? open) => FTooltip(
      tipBuilder: (_, _) => Text('$label $value'),
      child: FButton(
        variant: FButtonVariant.outline,
        size: FButtonSizeVariant.sm,
        mainAxisSize: MainAxisSize.min,
        style: showValue
            ? const FButtonStyleDelta.delta(
                contentStyle: FButtonContentStyleDelta.delta(
                  padding: EdgeInsetsGeometryDelta.value(
                    EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                  ),
                ),
              )
            : FButtonStyleDelta.delta(
                contentStyle: FButtonContentStyleDelta.delta(
                  constraints: BoxConstraints.tightFor(
                    width: compactChipSize,
                    height: compactChipSize,
                  ),
                  padding: const EdgeInsetsGeometryDelta.value(EdgeInsets.zero),
                ),
              ),
        onPress: open,
        child: Semantics(
          label: '选择$label',
          value: value,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 7,
            children: [
              ThemeColorSwatch(value: value, size: 18),
              if (showValue)
                SizedBox(
                  width: 72,
                  child: Text(
                    value.isEmpty ? '默认' : value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.theme.typography.body.xs,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    return _field(
      label,
      path,
      _enabled && _supported(path)
          ? ThemeColorPicker(
              initial: value,
              title: label,
              builder: trigger,
              onPreview: (value) => _schedulePreview(path, value),
              onApply: (value) => _save(path, value),
              onCancel: () {
                if (_queuedPreview?.$1 == path) _cancelPreview();
                if (_previewField?.$1 == path && _draft != null) {
                  setState(() => _draft = null);
                }
              },
            )
          : trigger(null),
      swatch: true,
    );
  }

  Widget _gradient(
    String label,
    String angleLabel,
    String path, {
    bool enabled = true,
  }) {
    final gradientPath = '$path.backgroundGradient';
    final active = enabled && _enabled && _supported(gradientPath);
    // Stops come from the source layer: resolved JSON carries injected `[]` pins.
    final stops = [
      for (final stop
          in ((_draft != null
                          ? _pendingValue(gradientPath, _previewField)
                          : null) ??
                      _at(_source, '$_target.$gradientPath') ??
                      _at(_source, gradientPath))
                  as List? ??
              const [])
        stop as String,
    ];
    List<String> seeded(int count) {
      final from = stops.isNotEmpty
          ? stops
          : [
              for (final color in [
                _colorValue('$path.background'),
                _colorValue('common.accentColor'),
              ])
                if (color.isNotEmpty) color,
            ];
      return [from.first, if (count == 3) from[from.length ~/ 2], from.last];
    }

    final swatchSize = context.platformVariant.touch ? 44.0 : 34.0;
    Widget swatch(int index, VoidCallback? open) => FButton(
      variant: FButtonVariant.outline,
      size: FButtonSizeVariant.sm,
      mainAxisSize: MainAxisSize.min,
      style: FButtonStyleDelta.delta(
        contentStyle: FButtonContentStyleDelta.delta(
          constraints: BoxConstraints.tightFor(
            width: swatchSize,
            height: swatchSize,
          ),
          padding: const EdgeInsetsGeometryDelta.value(EdgeInsets.zero),
        ),
      ),
      onPress: open,
      child: Semantics(
        label: '选择$label ${index + 1}',
        value: stops[index],
        child: ThemeColorSwatch(value: stops[index], size: 18),
      ),
    );
    List<String> withStop(int index, String color) =>
        [...stops]..[index] = color;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2,
      children: [
        LayoutBuilder(
          builder: (context, constraints) => _field(
            label,
            gradientPath,
            Row(
              spacing: 4,
              children: [
                Expanded(
                  child: _select<int>(
                    label,
                    stops.length,
                    const {0: '无', 2: '双色', 3: '三色'},
                    active
                        ? (count) => _save(
                            gradientPath,
                            count == 0 ? <String>[] : seeded(count),
                          )
                        : null,
                  ),
                ),
                for (var index = 0; index < stops.length; index++)
                  active
                      ? ThemeColorPicker(
                          initial: stops[index],
                          title: '$label ${index + 1}',
                          builder: (open) => swatch(index, open),
                          onPreview: (color) => _schedulePreview(
                            gradientPath,
                            withStop(index, color),
                          ),
                          onApply: (color) =>
                              _save(gradientPath, withStop(index, color)),
                          onCancel: () {
                            if (_queuedPreview?.$1 == gradientPath) {
                              _cancelPreview();
                            }
                            if (_previewField?.$1 == gradientPath &&
                                _draft != null) {
                              setState(() => _draft = null);
                            }
                          },
                        )
                      : swatch(index, null),
              ],
            ),
            compact: constraints.maxWidth < 420,
          ),
        ),
        if (stops.isNotEmpty)
          _slider(
            angleLabel,
            '$path.backgroundGradientAngle',
            0,
            360,
            72,
            fallback: 180,
            enabled: enabled,
          ),
      ],
    );
  }

  Widget _colors(Map<String, String> fields) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth >= 300 ? 2 : 1;
      final width = (constraints.maxWidth - (columns - 1) * 8) / columns;
      return Wrap(
        spacing: 8,
        runSpacing: 2,
        children: [
          for (final entry in fields.entries)
            SizedBox(
              width: width,
              child: _color(entry.value, entry.key, showValue: width >= 268),
            ),
        ],
      );
    },
  );

  Widget _compactRows(List<Widget> children) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = !_controller.isMobile && constraints.maxWidth >= 640
          ? 2
          : 1;
      final width = (constraints.maxWidth - (columns - 1) * 8) / columns;
      return Wrap(
        spacing: 8,
        runSpacing: 2,
        children: [
          for (final child in children) SizedBox(width: width, child: child),
        ],
      );
    },
  );

  Widget _sectionCard({
    required String title,
    required List<Widget> children,
  }) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.ground,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: palette.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(14, 9, 14, 8),
            decoration: BoxDecoration(
              color: palette.surface.withValues(alpha: 0.45),
              border: Border(bottom: BorderSide(color: palette.hairline)),
            ),
            child: Text(
              title,
              style: context.theme.typography.body.xs.copyWith(
                color: palette.muted,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.3,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Divider(
                        height: 1,
                        thickness: 1,
                        color: palette.hairline.withValues(alpha: 0.55),
                      ),
                    ),
                  children[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _group(String id, String title, List<Widget> children) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.ground,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: palette.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: FAccordion(
        key: ValueKey(('theme-group', id)),
        control: FAccordionControl.lifted(
          expanded: (_) => _expandedGroups[id] ?? false,
          onChange: (_, expanded) => setState(() {
            _openingGroup = null;
            _expandedGroups[id] = expanded;
          }),
        ),
        style: FAccordionStyleDelta.delta(
          dividerStyle: const FDividerStyleDelta.delta(
            color: Colors.transparent,
          ),
          motion: _openingGroup == id
              ? const FAccordionMotionDelta.delta(expandDuration: Duration.zero)
              : null,
          titlePadding: EdgeInsetsGeometryDelta.value(
            EdgeInsets.symmetric(
              horizontal: 14,
              vertical: context.platformVariant.touch ? 12 : 10,
            ),
          ),
          childPadding: const EdgeInsetsGeometryDelta.value(
            EdgeInsets.fromLTRB(4, 0, 4, 6),
          ),
        ),
        children: [
          FAccordionItem(
            title: Text(
              title,
              style: context.theme.typography.body.sm.copyWith(
                fontWeight: FontWeight.w600,
                color: palette.ink,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(
                  height: 1,
                  thickness: 1,
                  color: palette.hairline.withValues(alpha: 0.7),
                ),
                const SizedBox(height: 4),
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Divider(
                        height: 1,
                        thickness: 1,
                        color: palette.hairline.withValues(alpha: 0.55),
                      ),
                    ),
                  children[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _switchTab(bool mobile) {
    if (_mobile == mobile) return;
    setState(() {
      _cancelPreview();
      _mobile = mobile;
      _draft = null;
      _hoveredField = null;
      _activeField = null;
      _openingGroup = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_snapshot == null) {
      return Column(
        children: [
          ?widget.header,
          if (_loading) const FProgress(),
          if (_error case final error?) ErrorMessage(error),
        ],
      );
    }
    final colorSchemeSelect = _select<UiColorSchemeDto>(
      '外观',
      UiColorSchemeDto.values.byName(_snapshot!['colorScheme'] as String),
      const {
        UiColorSchemeDto.auto: '自动',
        UiColorSchemeDto.light: '浅色',
        UiColorSchemeDto.dark: '深色',
      },
      _enabled
          ? (value) {
              final nextTarget = switch (value) {
                UiColorSchemeDto.light => 'light',
                UiColorSchemeDto.dark => 'dark',
                UiColorSchemeDto.auto => null,
              };
              if (nextTarget != null &&
                  !_disabledTargets.contains(nextTarget) &&
                  _target != nextTarget) {
                setState(() {
                  _cancelPreview();
                  _target = nextTarget;
                  _draft = null;
                });
              }
              unawaited(
                ThemeReveal.run(
                  context,
                  () => _perform(
                    () => _controller.setThemeEditorColorScheme(value),
                  ),
                ),
              );
            }
          : null,
    );
    final colorSchemeReset = _reset(
      '外观',
      _enabled
          ? () => ThemeReveal.run(
              context,
              () => _perform(
                () => _controller.setThemeEditorColorScheme(null),
              ),
            )
          : null,
    );
    final targetSelect = _select<String>(
      '编辑目标',
      _target,
      {
        for (final entry in const {'light': '浅色', 'dark': '深色'}.entries)
          if (!_disabledTargets.contains(entry.key)) entry.key: entry.value,
      },
      _canPreview
          ? (value) => setState(() {
              _cancelPreview();
              _target = value;
              _draft = null;
              _loadFontWeights();
            })
          : null,
    );
    if (_controller.isMobile) {
      return _mobileEditor([
        _row('外观', colorSchemeSelect, trailing: colorSchemeReset),
        _row('编辑目标', targetSelect),
        if (_working) const FProgress(),
      ]);
    }
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final platformToggle = Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: palette.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 2,
        children: [
          for (final (mobile, title) in const [(false, 'PC'), (true, '移动端')])
            FTappable(
              onPress: _mobile == mobile ? null : () => _switchTab(mobile),
              child: AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 120),
                curve: Curves.easeOut,
                height: 28,
                constraints: const BoxConstraints(minWidth: 74),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _mobile == mobile
                      ? Color.alphaBlend(
                          accent.withValues(alpha: 0.14),
                          palette.controlSurface,
                        )
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: _mobile == mobile
                        ? Color.lerp(palette.hairline, accent, 0.42)!
                        : Colors.transparent,
                  ),
                ),
                child: Text(
                  title,
                  style: context.theme.typography.body.sm.copyWith(
                    fontWeight: _mobile == mobile
                        ? FontWeight.w600
                        : FontWeight.w400,
                    color: _mobile == mobile ? palette.ink : palette.muted,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    final appearanceItem = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Text(
          '外观',
          style: context.theme.typography.body.xs.copyWith(
            color: palette.muted,
            fontWeight: FontWeight.w500,
          ),
        ),
        SizedBox(width: 104, child: colorSchemeSelect),
        colorSchemeReset,
      ],
    );
    final targetItem = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Text(
          '编辑目标',
          style: context.theme.typography.body.xs.copyWith(
            color: palette.muted,
            fontWeight: FontWeight.w500,
          ),
        ),
        SizedBox(width: 96, child: targetSelect),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Container(
          key: const ValueKey('theme-editor-desktop-toolbar'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: palette.ground,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.hairline),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) => constraints.maxWidth >= 600
                ? Row(
                    spacing: 12,
                    children: [
                      platformToggle,
                      Container(
                        width: 1,
                        height: 20,
                        color: palette.hairline,
                      ),
                      appearanceItem,
                      Container(
                        width: 1,
                        height: 20,
                        color: palette.hairline,
                      ),
                      targetItem,
                      const Spacer(),
                    ],
                  )
                : Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [platformToggle, appearanceItem, targetItem],
                  ),
          ),
        ),
        if (_working) const FProgress(),
        Expanded(child: _tabContent(_mobile)),
        if (_error case final error?) ErrorMessage(error),
      ],
    );
  }

  Widget _mobileEditor(List<Widget> settings) => LayoutBuilder(
    builder: (context, constraints) => CustomScrollView(
      key: const ValueKey('theme-editor-scroll'),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              ?widget.header,
              ...settings,
              Row(
                spacing: 8,
                children: [
                  for (final (mobile, title) in [(false, 'PC'), (true, '移动端')])
                    Expanded(
                      child: FButton(
                        variant: _mobile == mobile
                            ? FButtonVariant.primary
                            : FButtonVariant.outline,
                        selected: _mobile == mobile,
                        onPress: () => _switchTab(mobile),
                        child: Text(title),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        PinnedHeaderSliver(
          child: ColoredBox(
            key: const ValueKey('theme-sticky-preview'),
            color: AppPalette.of(context).surface,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * (_mobile ? .55 : .42),
                ),
                child: RepaintBoundary(child: _previewPanel(_mobile)),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: ConstrainedBox(
            // Keep the header scrollable even when all control groups are collapsed.
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 4,
              children: [
                if (_error case final error?) ErrorMessage(error),
                KeyedSubtree(
                  key: _controlKeys[_mobile],
                  child: _controls(_mobile),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _controls(bool mobile) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      if (mobile) ...[
        _sectionCard(
          title: '键盘背景与纹理',
          children: [
            _backgroundImage('mobile.keyboard.backgroundImage'),
            _slider(
              '背景不透明度',
              'mobile.keyboard.backgroundOpacity',
              0,
              100,
              100,
              scale: true,
            ),
            _color('键盘背景', 'mobile.keyboard.background', showValue: true),
            _gradient(
              '键盘渐变',
              '键盘渐变方向',
              'mobile.keyboard',
              enabled:
                  (_value('mobile.keyboard.backgroundImage') as String? ?? '')
                      .isEmpty,
            ),
            if ((_value('mobile.keyboard.backgroundImage') as String? ?? '')
                .isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 10, right: 10, bottom: 4),
                child: Text(
                  '已设置键盘背景图片，移除背景图片后可调整渐变色。',
                  style: context.theme.typography.body.xs.copyWith(
                    color: AppPalette.of(context).muted,
                  ),
                ),
              ),
            _choice('键盘纹理', 'mobile.keyboard.backgroundTexture', const {
              'none': '无',
              'grain': '颗粒',
              'dots': '点阵',
              'grid': '方格',
              'scanlines': '横纹',
            }),
            if ((_value('mobile.keyboard.backgroundTexture') as String?)
                case final texture? when texture != 'none') ...[
              _color(
                '纹理颜色',
                'mobile.keyboard.backgroundTextureColor',
                showValue: true,
              ),
              _slider(
                '纹理缩放',
                'mobile.keyboard.backgroundTextureScale',
                50,
                200,
                15,
                scale: true,
                fallback: 1,
              ),
            ],
          ],
        ),
        _sectionCard(
          title: '全局与按键基础',
          children: [
            _colors(const {
              'common.accentColor': '强调色',
              'common.backgroundColor': '应用背景色',
            }),
            _slider('圆角', 'common.cornerRadius', 0, 28, 28),
            _colors(const {
              'mobile.keyboard.key.background': '按键底色',
              'mobile.keyboard.key.foreground': '按键字色',
              'mobile.keyboard.key.hintForeground': '提示字色',
            }),
            _compactRows([
              _slider('按键圆角', 'mobile.keyboard.key.cornerRadius', 0, 24, 24),
              _slider(
                '按键字号',
                'mobile.keyboard.key.fontScale',
                80,
                130,
                50,
                scale: true,
              ),
            ]),
          ],
        ),
      ] else ...[
        _sectionCard(
          title: '背景与材质',
          children: [
            _choice('背景材质', 'pc.panel.material', const {
              'flat': '普通',
              'frosted': '磨砂玻璃',
              'liquid': '液态玻璃',
            }),
            _backgroundImage('pc.panel.backgroundImage'),
            _color('面板背景', 'pc.panel.background', showValue: true),
            _slider(
              '背景不透明度',
              'pc.panel.background',
              0,
              100,
              100,
              scale: true,
              colorAlpha: true,
            ),
          ],
        ),
        _sectionCard(
          title: '全局与布局',
          children: [
            _colors(const {
              'common.accentColor': '强调色',
              'common.backgroundColor': '应用背景色',
            }),
            _slider('圆角', 'common.cornerRadius', 0, 28, 28),
            _choice('方向', 'pc.panel.orientation', const {
              'horizontal': '横排',
              'vertical': '竖排',
            }),
          ],
        ),
      ],
      _group(mobile ? 'mobile.font' : 'pc.font', '字体', [
        _fontFamily(),
        _fontWeight(),
        if (!mobile)
          _compactRows([
            _slider(AppStrings.candidateFontSize, 'pc.font.size', 10, 36, 26),
            for (final entry in const {
              'labelSize': '序号字号',
              'preeditSize': '编码字号',
            }.entries)
              _slider(entry.value, 'pc.font.${entry.key}', 9, 28, 19),
          ]),
      ]),
      if (!mobile) ...[
        _group('pc.panel', '面板', [
          _colors(const {'pc.panel.borderColor': '面板边框'}),
          _compactRows([
            _slider('边框宽度', 'pc.panel.borderWidth', 0, 4, 8),
            _slider('面板圆角', 'pc.panel.cornerRadius', 0, 28, 28),
          ]),
          ListenableBuilder(
            listenable: _queuedPaddingPreview,
            builder: (_, _) => _panelPadding(),
          ),
          _compactRows([
            _slider('候选间距', 'pc.panel.gap', 0, 24, 24),
            _slider('编码间距', 'pc.panel.preeditGap', 0, 48, 48),
            _toggle('面板阴影', 'pc.panel.shadow'),
          ]),
        ]),
        _group('pc.candidate', '候选', [
          _choice('注释位置', 'pc.candidate.commentPosition', _commentPositions),
          _slider('注释字号', 'pc.font.commentSize', 9, 28, 19),
          _colors({
            for (final entry in const {
              'background': '候选底色',
              'borderColor': '候选边框',
              'selectedBackground': '高亮底色',
              'selectedBorderColor': '高亮边框',
              'foreground': '候选字色',
              'selectedForeground': '高亮字色',
              'labelColor': '序号字色',
              'selectedLabelColor': '高亮序号',
              'commentColor': '注释字色',
              'selectedCommentColor': '高亮注释',
              'hoverBackground': '悬停底色',
              'separatorColor': '分隔线颜色',
            }.entries)
              'pc.candidate.${entry.key}': entry.value,
          }),
          _compactRows([
            _slider('边框宽度', 'pc.candidate.borderWidth', 0, 3, 6),
            _slider('高亮圆角', 'pc.candidate.cornerRadius', 0, 24, 24),
            _slider('候选左右内间距', 'pc.candidate.paddingX', 0, 28, 28),
            _slider('候选上下内间距', 'pc.candidate.paddingY', 0, 24, 24),
            _toggle('竖排高亮等宽', 'pc.candidate.verticalFullWidth'),
            _toggle('显示候选分隔线', 'pc.candidate.separatorVisible'),
          ]),
          _text('序号后缀', 'pc.candidate.labelSuffix'),
        ]),
        _group('pc.navigation', '翻页按钮', [
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '竖排关闭内嵌时显示在编码右侧，开启内嵌时显示在底部',
                    style: context.theme.typography.body.xs.copyWith(
                      color: AppPalette.of(context).muted,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 132,
                  child: _select<bool>(
                    '翻页预览模式',
                    _previewEmbedded,
                    const {false: '非内嵌', true: '内嵌'},
                    (value) {
                      setState(() => _previewEmbedded = value);
                      if (!_controller.isMobile &&
                          _controller.canSaveTheme &&
                          !(_controller.uiSettings?.hideCandidatePanel ??
                              false) &&
                          _controller.uiSettings?.embeddedComposition != value) {
                        unawaited(_controller.saveEmbedded(value));
                      }
                    },
                  ),
                ),
              ],
            ),
          ),
          _compactRows([
            _toggle('横排（非内嵌）隐藏', 'pc.navigation.hideHorizontal'),
            _toggle('横排（内嵌）隐藏', 'pc.navigation.hideHorizontalEmbedded'),
            _toggle('竖排（非内嵌）隐藏', 'pc.navigation.hideVertical'),
            _toggle('竖排（内嵌）隐藏', 'pc.navigation.hideVerticalEmbedded'),
          ]),
        ]),
        _group('pc.modeHint', '模式提示', [
          _colors(const {
            'pc.modeHint.background': '背景',
            'pc.modeHint.borderColor': '边框',
            'pc.modeHint.foreground': '字色',
            'pc.modeHint.textOutlineColor': '文字描边颜色',
          }),
          _compactRows([
            _slider('边框宽度', 'pc.modeHint.borderWidth', 0, 4, 8),
            _slider('字号', 'pc.modeHint.fontSize', 10, 42, 32),
            _slider('宽度', 'pc.modeHint.width', 28, 180, 152),
            _slider('高度', 'pc.modeHint.height', 22, 140, 118),
            _slider('圆角', 'pc.modeHint.cornerRadius', 0, 32, 32),
            _toggle('阴影', 'pc.modeHint.shadow'),
          ]),
        ]),
      ] else ...[
        _group('mobile.keyTypes', '功能键', [
          _colors({
            for (final entry in _keyTypes.entries) ...{
              'mobile.keyboard.${entry.key}.background': '${entry.value}底色',
              'mobile.keyboard.${entry.key}.borderColor': '${entry.value}边框',
            },
            for (final entry in _keyTypes.entries)
              'mobile.keyboard.${entry.key}.foreground': '${entry.value}字色',
            'mobile.keyboard.keyTypes.backspace.background': '退格键底色',
            'mobile.keyboard.keyTypes.shift.background': 'Shift 键底色',
            'mobile.keyboard.keyStates.shiftOn.background': 'Shift 开启底色',
          }),
          _compactRows([
            for (final entry in _keyTypes.entries)
              _slider(
                '${entry.value}边框宽度',
                'mobile.keyboard.${entry.key}.borderWidth',
                0,
                2,
                4,
              ),
          ]),
        ]),
        _group('mobile.key', '按键细节', [
          _colors(const {
            'mobile.keyboard.key.borderColor': '边框',
            'mobile.keyboard.key.shadowColor': '阴影',
            'mobile.keyboard.key.pressedBackground': '按下底色',
            'mobile.keyboard.keyStates.selected.background': '选中底色',
            'mobile.keyboard.key.pressedShadowColor': '按下阴影',
            'mobile.keyboard.key.highlightColor': '高光',
          }),
          _gradient('按键渐变', '按键渐变方向', 'mobile.keyboard.key'),
          _compactRows([
            _slider('边框宽度', 'mobile.keyboard.key.borderWidth', 0, 2, 4),
            _slider('阴影偏移', 'mobile.keyboard.key.shadowOffsetY', 0, 4, 8),
            _slider('阴影横移', 'mobile.keyboard.key.shadowOffsetX', -4, 4, 16),
            _slider('阴影模糊', 'mobile.keyboard.key.shadowBlur', 0, 8, 16),
            _slider('高光横移', 'mobile.keyboard.key.highlightOffsetX', -4, 4, 16),
            _slider('高光纵移', 'mobile.keyboard.key.highlightOffsetY', -4, 4, 16),
            _slider('高光模糊', 'mobile.keyboard.key.highlightBlur', 0, 8, 16),
            _slider(
              '提示字号',
              'mobile.keyboard.key.hintFontScale',
              80,
              130,
              50,
              scale: true,
            ),
          ]),
        ]),
        _group('mobile.keyEffects', '动效与按键特效', [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: Text(
                  '默认采用非线性缓动曲线，点击上方预览键盘任意按键或点右侧试看动效',
                  style: context.theme.typography.body.xs.copyWith(
                    color: AppPalette.of(context).muted,
                  ),
                ),
              ),
              ActionButton(
                '试按预览',
                key: const ValueKey('theme-preview-press-fx-demo'),
                icon: AppIcons.playerPlay,
                onPress: _canPreview ? _triggerPressFxDemo : null,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '节奏预设',
                  style: context.theme.typography.body.xs.copyWith(
                    color: AppPalette.of(context).muted,
                  ),
                ),
                for (final preset in const [
                  ('关闭', 0.0, 0.0, 0.0, 0.0, 0.0),
                  ('利落', 60.0, 65.0, 140.0, 115.0, 90.0),
                  ('默认', 80.0, 95.0, 220.0, 180.0, 140.0),
                  ('舒缓', 150.0, 130.0, 300.0, 240.0, 190.0),
                ])
                  FButton(
                    variant: FButtonVariant.outline,
                    onPress: _enabled
                        ? () => _applyMotionPreset(
                            preset.$2,
                            preset.$3,
                            preset.$4,
                            preset.$5,
                            preset.$6,
                          )
                        : null,
                    child: Text(preset.$1),
                  ),
              ],
            ),
          ),
          _choice('键帽特效', 'mobile.keyboard.key.pressEffect', const {
            'sink': '下沉',
            'none': '无',
            'scale': '缩放',
            'bounce': '回弹',
            'jelly': '果冻',
            'lift': '上浮',
            'glow': '光晕',
            'flash': '闪光',
            'ripple': '涟漪',
            'outline': '描边',
            'labelPop': '字符弹出',
            'colorCycle': '变色',
          }),
          _choice('叠加特效', 'mobile.keyboard.key.pressOverlay', const {
            'none': '无',
            'ring': '光环',
            'sparkle': '火花',
            'confetti': '彩纸',
            'stars': '星星',
            'bubble': '气泡',
            'wave': '波纹',
            'ink': '墨迹',
            'charFly': '飞字',
          }),
          _choice('邻键特效', 'mobile.keyboard.key.pressNeighbors', const {
            'none': '无',
            'avoid': '避让',
            'shrink': '收缩',
            'domino': '多米诺',
            'shake': '晃动',
          }),
          _slider(
            '特效时长',
            'mobile.keyboard.key.pressDuration',
            0,
            200,
            40,
            fallback: 80,
            unit: 'ms',
            zeroMeansOff: true,
          ),
          _colors(const {'mobile.keyboard.key.pressEffectColor': '特效色'}),
          _slider(
            '按键过渡',
            'mobile.keyboard.motion.keyPressDuration',
            0,
            250,
            50,
            fallback: 95,
            unit: 'ms',
            zeroMeansOff: true,
          ),
          _slider(
            '面板切换',
            'mobile.keyboard.motion.panelTransitionDuration',
            0,
            500,
            50,
            fallback: 220,
            unit: 'ms',
            zeroMeansOff: true,
          ),
          _slider(
            '标签切换',
            'mobile.keyboard.motion.tabSwitchDuration',
            0,
            400,
            40,
            fallback: 180,
            unit: 'ms',
            zeroMeansOff: true,
          ),
          _slider(
            '弹窗入场',
            'mobile.keyboard.motion.popupEnterDuration',
            0,
            350,
            35,
            fallback: 140,
            unit: 'ms',
            zeroMeansOff: true,
          ),
        ]),
        _group('mobile.candidateBar', '候选栏', [
          _choice(
            '注释位置',
            'mobile.candidateBar.commentPosition',
            _commentPositions,
          ),
          _slider('注释字号', _mobileCommentSizePath, 9, 24, 15),
          _colors({
            for (final entry in const {
              'itemBackground': '候选底色',
              'borderColor': '候选边框',
              'selectedBackground': '高亮底色',
              'selectedBorderColor': '高亮边框',
              'foreground': '候选字色',
              'selectedForeground': '高亮字色',
              'labelColor': '序号字色',
              'selectedLabelColor': '高亮序号',
              'commentColor': '注释字色',
              'selectedCommentColor': '高亮注释',
              'background': '栏背景',
              'expandedBackground': '展开背景',
            }.entries)
              'mobile.candidateBar.${entry.key}': entry.value,
          }),
          _compactRows([
            _slider('边框宽度', 'mobile.candidateBar.borderWidth', 0, 2, 4),
            _slider(
              '高亮边框宽度',
              'mobile.candidateBar.selectedBorderWidth',
              0,
              3,
              6,
            ),
            _slider('圆角', 'mobile.candidateBar.cornerRadius', 0, 24, 24),
            _slider('横向内边距', 'mobile.candidateBar.paddingX', 0, 28, 28),
            _slider('文字间距', 'mobile.candidateBar.inlineGap', 0, 18, 18),
            _slider(
              '字号缩放',
              'mobile.candidateBar.fontScale',
              80,
              130,
              50,
              scale: true,
            ),
            _toggle('显示注释', 'mobile.candidateBar.showComment'),
          ]),
        ]),
        _group('mobile.toolbar', '工具栏', [
          _colors({
            for (final entry in const {
              'background': '栏背景',
              'foreground': '图标字色',
              'buttonBackground': '按钮底色',
              'buttonBorderColor': '按钮边框',
              'activeBackground': '强调底色',
              'activeBorderColor': '强调边框',
              'selectedBackground': '选中底色',
              'selectedForeground': '选中字色',
              'pressedBackground': '按下底色',
            }.entries)
              'mobile.keyboard.toolbar.${entry.key}': entry.value,
          }),
          _compactRows([
            _slider(
              '边框宽度',
              'mobile.keyboard.toolbar.buttonBorderWidth',
              0,
              2,
              4,
            ),
            _slider(
              '按钮圆角',
              'mobile.keyboard.toolbar.buttonCornerRadius',
              0,
              24,
              24,
            ),
          ]),
        ]),
      ],
    ],
  );

  Widget _previewPanel(bool mobile) => FittedBox(
    fit: BoxFit.scaleDown,
    alignment: Alignment.topCenter,
    child: SizedBox(
      width: 360,
      child: mobile
          ? CandidatePanelPreview(
              userRoot: _controller.info.userRoot,
              editorPreview: true,
              highlightPath: _highlightPath,
              onEditField: _focusPreviewField,
              pressFxDemoNonce: _pressFxDemoNonce,
              focusedPreviewKey: _focusedPreviewKey,
              onFocusPreviewKey: _onFocusPreviewKey,
              theme: _resolved,
              fontCatalog: _fonts,
              keyboard: true,
              keyboardSettings: _controller.androidSettings,
              spaceVoiceAvailable: _controller.previewSpaceVoiceAvailable,
              showPreedit: false,
              keyboardSchemeName:
                  _controller.currentSchemaName ??
                  _controller
                      .installedPackageFor(_controller.activeSchemeKey)
                      ?.displayName ??
                  schemeDisplayName(_controller.activeSchemeKey),
              candidates: _controller.candidatePreviewCandidates,
              keyboardLogo: SchemaLogo(controller: _controller, size: 28),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 12,
              children: [
                CandidatePanelPreview(
                  userRoot: _controller.info.userRoot,
                  editorPreview: true,
                  highlightPath: _highlightPath,
                  onEditField: _focusPreviewField,
                  theme: _resolved,
                  fontCatalog: _fonts,
                  showPreedit: !_previewEmbedded,
                  preedit: _controller.candidatePreviewPreedit,
                  candidateCount: 3,
                  candidates: _controller.candidatePreviewCandidates,
                ),
                _modeHintPreview(),
              ],
            ),
    ),
  );

  Widget _tabContent(bool mobile) => LayoutBuilder(
    builder: (context, constraints) {
      final preview = _previewPanel(mobile);
      final height = (MediaQuery.sizeOf(context).height * .30)
          .clamp(0, constraints.maxHeight * .55)
          .toDouble();
      final stableControls = KeyedSubtree(
        key: _controlKeys[mobile],
        child: SingleChildScrollView(
          key: PageStorageKey(('theme-controls', mobile)),
          padding: const EdgeInsets.only(right: 4, bottom: 8),
          child: _controls(mobile),
        ),
      );
      final palette = AppPalette.of(context);
      final sideBySide = constraints.maxWidth >= 760;
      final previewWidth = constraints.maxWidth >= 920 ? 360.0 : 300.0;
      return sideBySide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Expanded(child: stableControls),
                Container(
                  width: previewWidth,
                  decoration: BoxDecoration(
                    color: palette.ground,
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: palette.hairline),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(
                        padding: const EdgeInsets.fromLTRB(14, 9, 14, 8),
                        decoration: BoxDecoration(
                          color: palette.surface.withValues(alpha: 0.45),
                          border: Border(
                            bottom: BorderSide(color: palette.hairline),
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '实时预览',
                                style: context.theme.typography.body.xs
                                    .copyWith(
                                      color: palette.muted,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: 0.3,
                                    ),
                              ),
                            ),
                            if (mobile)
                              FTappable(
                                onPress: _canPreview
                                    ? _triggerPressFxDemo
                                    : null,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: 4,
                                  children: [
                                    Icon(
                                      AppIcons.playerPlay,
                                      size: 12,
                                      color: ChromeAccent.of(context),
                                    ),
                                    Text(
                                      '试按',
                                      style: context.theme.typography.body.xs
                                          .copyWith(
                                            color: ChromeAccent.of(context),
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: RepaintBoundary(child: preview),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                SizedBox(
                  height: height,
                  child: RepaintBoundary(child: preview),
                ),
                Expanded(child: stableControls),
              ],
            );
    },
  );

  Widget _modeHintPreview() => Semantics(
    label: '模式提示预览',
    child: themePreviewOutline(
      themePreviewEditTarget(
        ModeHintBadge(
          theme: _resolved,
          userRoot: _controller.info.userRoot,
          fontCatalog: _fonts,
          onEditField: _focusPreviewField,
        ),
        'pc.modeHint.background',
        _focusPreviewField,
      ),
      _highlightPath?.startsWith('pc.modeHint.') ?? false,
    ),
  );
}
