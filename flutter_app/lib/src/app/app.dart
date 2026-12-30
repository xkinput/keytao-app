import 'dart:async' show Timer;
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';

import '../platform/window_actions.dart';
import '../rust/api/types.dart';
import '../ui/components/components.dart' show AmbientGround, showToast;
import '../ui/features/input/schema_selection.dart';
import '../ui/features/library/dictionary_page.dart';
import '../ui/features/library/quick_add.dart';
import '../ui/features/market/market_state.dart';
import '../ui/features/skin/candidate_panel_preview.dart'
    show CandidatePanelPreviewCache;
import '../ui/features/skin/theme_thumbnail.dart' show ThemePictures;
import '../ui/menus.dart';
import '../ui/mobile_keyboard_preview.dart' show MobileKeyboardPreview;
import '../ui/features/onboarding/onboarding_page.dart';
import '../ui/shell.dart';
import '../ui/shell_frame.dart' show mayCloseWindow;
import '../ui/theme.dart';
import 'controller.dart';
import 'options.dart';

/// Bounds the Flutter decoded-image cache so high-resolution theme backgrounds
/// cannot grow GPU and heap memory toward the default 100 MB ceiling, while
/// keeping enough headroom for the built-in background presets and thumbnails.
const int appImageCacheMaxEntries = 64;
const int appImageCacheMaxBytes = 48 << 20;

void configureAppImageCache() {
  final cache = PaintingBinding.instance.imageCache;
  if (cache.maximumSize > appImageCacheMaxEntries) {
    cache.maximumSize = appImageCacheMaxEntries;
  }
  if (cache.maximumSizeBytes > appImageCacheMaxBytes) {
    cache.maximumSizeBytes = appImageCacheMaxBytes;
  }
}

/// Drops recreatable images and preview caches for [controller].
void releaseAppMemoryCaches(AppController controller) {
  AmbientGround.releaseCachedImages();
  ThemePictures.maybeOf(controller)?.evictUnused();
  MarketState.maybeOf(controller)?.evictUnusedPreviews();
  MobileKeyboardPreview.clearLayoutCache();
  controller.clearCandidatePanelPreviewCache();
  controller.clearFileExistsCache();
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.clear();
  imageCache.clearLiveImages();
}

class KeyTaoApp extends StatefulWidget {
  const KeyTaoApp({
    super.key,
    required this.controller,
    this.initialOnboarding,
  });
  final AppController controller;
  final OnboardingDto? initialOnboarding;
  @override
  State<KeyTaoApp> createState() => _KeyTaoAppState();
}

class _KeyTaoAppState extends State<KeyTaoApp> with WidgetsBindingObserver {
  late bool? _completed = widget.initialOnboarding?.completed;
  late UiColorSchemeDto _scheme = _currentScheme;
  late final AppLifecycleListener _lifecycle;
  Timer? _hideReleaseTimer;
  bool _hideReleasePending = false;

  bool get _onboardingBlocking =>
      widget.controller.hasOnboarding &&
      _completed != true &&
      (widget.controller.isAndroid || widget.controller.migrationError == null);

  @override
  void initState() {
    super.initState();
    configureAppImageCache();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.setOnboardingBlocking(_onboardingBlocking);
    widget.controller.addListener(_onStartupChanged);
    _lifecycle = AppLifecycleListener(
      onShow: _onAppShown,
      onResume: () {
        _onAppShown();
        widget.controller.onResume();
      },
      onHide: _onAppHidden,
      onPause: _onAppHidden,
      onDetach: widget.controller.onPause,
      onExitRequested: () async =>
          await _mayClose() ? AppExitResponse.exit : AppExitResponse.cancel,
    );
    mayCloseCurrentWindow = _mayClose;
  }

  void _onAppHidden() {
    AmbientGround.setSuspended(true);
    widget.controller.onPause();
    widget.controller.setAppHidden(true);
    _hideReleasePending = true;
    _hideReleaseTimer?.cancel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _flushHideMemoryRelease();
    });
    // Lifecycle state `hidden`/`paused` disables normal frame scheduling;
    // force one cleanup frame so hidden pages actually unmount and dispose.
    WidgetsBinding.instance.scheduleForcedFrame();
    _hideReleaseTimer = Timer(
      const Duration(milliseconds: 100),
      _flushHideMemoryRelease,
    );
  }

  void _flushHideMemoryRelease() {
    _hideReleaseTimer?.cancel();
    _hideReleaseTimer = null;
    if (!_hideReleasePending || !mounted || !widget.controller.appHidden) return;
    _hideReleasePending = false;
    releaseAppMemoryCaches(widget.controller);
  }

  void _onAppShown() {
    AmbientGround.setSuspended(false);
    _hideReleasePending = false;
    _hideReleaseTimer?.cancel();
    _hideReleaseTimer = null;
    widget.controller.setAppHidden(false);
  }

  @override
  void didHaveMemoryPressure() {
    releaseAppMemoryCaches(widget.controller);
  }

  @override
  void didUpdateWidget(covariant KeyTaoApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onStartupChanged);
      oldWidget.controller.setOnboardingBlocking(false);
      widget.controller.addListener(_onStartupChanged);
    }
    widget.controller.setOnboardingBlocking(_onboardingBlocking);
  }

  Future<bool> _mayClose() => mayCloseWindow(widget.controller);

  UiColorSchemeDto get _currentScheme =>
      widget.controller.uiSettings?.colorScheme ?? UiColorSchemeDto.auto;

  void _onStartupChanged() {
    final c = widget.controller;
    if (_currentScheme != _scheme) setState(() => _scheme = _currentScheme);
    if (_completed == null &&
        c.startupStatus == null &&
        c.startupError == null &&
        (c.isAndroid || c.migrationError == null) &&
        !c.busy &&
        c.initialOnboardingCompleted != null) {
      final androidSetupMissing =
          c.isAndroid &&
          c.ime?['enabled'] == false &&
          c.storage?['granted'] == false;
      final completed = !androidSetupMissing && c.initialOnboardingCompleted!;
      setState(() {
        _completed = completed;
        c.setOnboardingBlocking(_onboardingBlocking);
      });
    } else if (c.onboardingBlocking != _onboardingBlocking) {
      setState(() => c.setOnboardingBlocking(_onboardingBlocking));
    }
  }

  @override
  void dispose() {
    _hideReleaseTimer?.cancel();
    AmbientGround.setSuspended(false);
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onStartupChanged);
    widget.controller.setOnboardingBlocking(false);
    if (mayCloseCurrentWindow == _mayClose) mayCloseCurrentWindow = null;
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.controller.reduceMotionChanges,
    builder: (context, reduceMotion, child) {
      final media = MediaQuery.of(context);
      return MediaQuery(
        data: media.copyWith(
          disableAnimations: media.disableAnimations || reduceMotion,
        ),
        child: child!,
      );
    },
    child: KeyTaoTheme(
      platform: widget.controller.info.platform,
      scheme: _scheme,
      home: AppMenus(
        platform: widget.controller.info.platform,
        controller: widget.controller,
        child: AppErrorPresenter(
          controller: widget.controller,
          child: _AppActionPresenter(
            controller: widget.controller,
            child: Builder(
              builder: (context) => AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 240),
                child: _completed != false || !widget.controller.hasOnboarding
                    ? AppShell(
                        controller: widget.controller,
                        onboardingReady: !_onboardingBlocking,
                      )
                    : OnboardingPage(
                        controller: widget.controller,
                        onFinished: () {
                          final c = widget.controller;
                          if (c.isMobile && !c.hasPendingRoute) {
                            c.selectPage(AppPage.input);
                          }
                          setState(() {
                            _completed = true;
                            c.setOnboardingBlocking(false);
                          });
                        },
                      ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _AppActionPresenter extends StatefulWidget {
  const _AppActionPresenter({required this.controller, required this.child});

  final AppController controller;
  final Widget child;

  @override
  State<_AppActionPresenter> createState() => _AppActionPresenterState();
}

class _AppActionPresenterState extends State<_AppActionPresenter> {
  bool _luaActionDialogOpen = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
    _onChanged();
  }

  @override
  void didUpdateWidget(covariant _AppActionPresenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onChanged);
      widget.controller.addListener(_onChanged);
      _onChanged();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final c = widget.controller;
    if (!c.hasPendingToast &&
        !c.hasPendingSchemaSelectionPrompt &&
        !c.hasPendingLuaAction) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (c.takePendingToast() case final message?) {
        showToast(context, message);
      }
      if (c.takePendingSchemaSelectionPrompt() case final prompt?) {
        await showPackageSchemaSelection(
          context,
          c,
          prompt.packageKey,
          activateOnConfirm: prompt.activateOnConfirm,
          convert: prompt.convert,
        );
        if (!mounted) return;
      }
      if (!_luaActionDialogOpen && c.hasPendingLuaAction) {
        _luaActionDialogOpen = true;
        try {
          while (c.hasPendingLuaAction) {
            final action = c.takePendingLuaAction()!;
            final package = await c.resolveLuaActionPackage(action);
            if (!mounted) return;
            if (package == null) continue;
            final quickAction = CandidateQuickAction.fromWire(action.action);
            if (action.action == 'edit_code_order' ||
                action.action == 'insert_code_word' ||
                quickAction != null) {
              await showShortcutWordEditor(
                context,
                c,
                schema: action.schema,
                package: package,
                code: action.code,
                word: action.word,
                insertAtCandidate: action.action == 'insert_code_word',
                quickAction: quickAction,
              );
            } else if (action.action == 'add_user_word') {
              await showQuickAddUserWordDialog(
                context,
                c,
                schemaId: action.schema,
                packageKey: package,
                initialWord: action.word,
                initialCode: action.code,
              );
            }
            if (!mounted) return;
          }
        } finally {
          _luaActionDialogOpen = false;
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
