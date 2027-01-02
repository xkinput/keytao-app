import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart'
    show
        DragStartBehavior,
        HorizontalDragGestureRecognizer,
        PointerDeviceKind,
        computePanSlop,
        kTouchSlop;
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/market.dart' as market;
import '../rust/api/market.dart' show MarketErrorCodeDto, MarketErrorDto;
import 'features/ai/ai_page.dart';
import 'features/ai/plans.dart';
import 'components/components.dart';
import 'features/about/about_page.dart';
import 'features/input/input_page.dart';
import 'features/keyboard/recommended_keyboard_dialog.dart';
import 'features/library/library_page.dart';
import 'features/market/market_detail.dart' show openMarketDetail;
import 'features/market/market_page.dart';
import 'features/market/market_share_support.dart' show classifyMarketError;
import 'features/market/market_state.dart' show MarketState;
import 'features/search/search_reveal.dart' show SearchReveal;
import 'features/settings/settings_page.dart';
import 'features/settings/tools_page.dart';
import 'features/skin/skin_page.dart';
import 'features/account/login.dart';
import 'cloud_consent_dialog.dart';
import 'shell_cover.dart';
import 'shell_frame.dart';
import 'shell_page.dart';

export 'shell_frame.dart' show PageIcon;

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.controller,
    this.onboardingReady = true,
  });
  final AppController controller;
  final bool onboardingReady;
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  bool _aiDialogScheduled = false;
  bool _loginDialogScheduled = false;
  bool _routeDrainInFlight = false;
  int _marketLinkSeq = 0;
  int _marketLinkInFlight = 0;
  bool _cloudDialogOpen = false;
  bool _recommendedKeyboardDialogOpen = false;
  bool _consentDialogOpen = false;
  late AppPage _shown = widget.controller.activePage;
  late bool _builtBridgeReady = widget.controller.bridgeReady;

  /// How far each page has moved its header and the bottom bar away.
  final _collapse = {
    for (final page in AppPage.values) page: ValueNotifier(0.0),
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.attachRouteConsumer();
    widget.controller.setWindowTitle();
    widget.controller.addListener(_controllerChanged);
    widget.controller.activePageChanges.addListener(_controllerChanged);
    floatingLayersListenable.addListener(_controllerChanged);
    _controllerChanged();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    widget.controller.setWindowTitle();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.controller.refreshHandwritingModelStatus());
    }
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.detachRouteConsumer();
      oldWidget.controller.removeListener(_controllerChanged);
      oldWidget.controller.activePageChanges.removeListener(
        _controllerChanged,
      );
      widget.controller.attachRouteConsumer();
      widget.controller.setWindowTitle();
      widget.controller.addListener(_controllerChanged);
      widget.controller.activePageChanges.addListener(_controllerChanged);
      _marketLinkSeq++;
      _shown = widget.controller.activePage;
      _builtBridgeReady = widget.controller.bridgeReady;
      _controllerChanged();
    } else if (oldWidget.onboardingReady != widget.onboardingReady) {
      _controllerChanged();
    }
  }

  @override
  void dispose() {
    _marketLinkSeq++;
    if (_cloudDialogOpen) {
      widget.controller.setCloudProfileDialogOpen(false, notify: false);
    }
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.detachRouteConsumer();
    widget.controller.removeListener(_controllerChanged);
    widget.controller.activePageChanges.removeListener(_controllerChanged);
    floatingLayersListenable.removeListener(_controllerChanged);
    for (final collapse in _collapse.values) {
      collapse.dispose();
    }
    super.dispose();
  }

  void _controllerChanged() {
    final c = widget.controller;
    var needsRebuild = false;
    if (_shown != c.activePage) {
      _collapse[_shown]!.value = 0;
      _shown = c.activePage;
      _collapse[_shown]!.value = 0;
      closeSubPages(c);
      if (!c.bridgeReady) needsRebuild = true;
    }
    if (_builtBridgeReady != c.bridgeReady) {
      _builtBridgeReady = c.bridgeReady;
      needsRebuild = true;
    }
    if (needsRebuild && mounted) {
      setState(() {});
    }
    _schedulePendingRoute();
    final reason =
        _aiDialogScheduled ||
            _cloudDialogOpen ||
            _routeDrainInFlight ||
            c.hasPendingRoute ||
            c.applyingCloudProfile
        ? null
        : c.takeAiSubscriptionRequest();
    if (reason != null) {
      _aiDialogScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (mounted) await showAiSubscriptionDialog(context, c, reason: reason);
        _aiDialogScheduled = false;
        if (mounted) _controllerChanged();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    final loginRequest =
        _loginDialogScheduled ||
            _aiDialogScheduled ||
            _cloudDialogOpen ||
            _routeDrainInFlight ||
            c.hasPendingRoute ||
            c.applyingCloudProfile
        ? null
        : c.takeAccountLoginRequest();
    if (loginRequest != null) {
      _loginDialogScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (mounted) {
          await showAccountDialog(
            context,
            c,
            initialUsername: loginRequest.username,
          );
        }
        _loginDialogScheduled = false;
        if (mounted) _controllerChanged();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    if (_aiDialogScheduled) return;
    if (c.isMobile &&
        widget.onboardingReady &&
        !_recommendedKeyboardDialogOpen &&
        !_cloudDialogOpen &&
        !c.busy &&
        !c.loggingIn &&
        c.pendingRecommendedKeyboards.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted ||
            !widget.onboardingReady ||
            _recommendedKeyboardDialogOpen ||
            _cloudDialogOpen ||
            c.busy ||
            c.loggingIn) {
          return;
        }
        final recommended = c.pendingRecommendedKeyboards;
        if (recommended.isEmpty) return;
        _recommendedKeyboardDialogOpen = true;
        final selected = await showRecommendedKeyboardDialog(
          context,
          c,
          recommended,
        );
        _recommendedKeyboardDialogOpen = false;
        if (selected != null) {
          await c.applyKeyboardProfile(selected);
        } else {
          c.dismissRecommendedKeyboard();
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    if (!widget.onboardingReady ||
        _cloudDialogOpen ||
        c.busy ||
        c.applyingCloudProfile ||
        c.mobileKeySoundBusy ||
        c.schemeSyncBusy ||
        (c.savingTheme && c.pendingCloudProfile != null) ||
        c.loggingIn) {
      return;
    }
    if (c.pendingCloudProfile != null || c.pendingCloudActiveScheme != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted ||
            !widget.onboardingReady ||
            _cloudDialogOpen ||
            c.busy ||
            c.applyingCloudProfile ||
            c.mobileKeySoundBusy ||
            c.schemeSyncBusy ||
            (c.savingTheme && c.pendingCloudProfile != null) ||
            c.loggingIn) {
          return;
        }
        final profile = c.pendingCloudProfile;
        final active = c.pendingCloudActiveScheme;
        if (profile == null && active == null) return;
        _cloudDialogOpen = true;
        if (profile != null) {
          c.setCloudProfileDialogOpen(true);
          try {
            await showAppDialog<void>(
              context,
              dismissible: false,
              builder: (context) => _CloudProfileDialog(controller: c),
            );
          } finally {
            _cloudDialogOpen = false;
            c.setCloudProfileDialogOpen(false);
          }
        } else {
          try {
            final confirmed = await showAppDialog<bool>(
              context,
              builder: (context) => DialogPane(
                title: '启用${c.packageDisplayName(active!)}？',
                actions: [
                  AppButton(
                    AppStrings.cancel,
                    onPress: () => Navigator.pop(context, false),
                  ),
                  AppButton(
                    '启用',
                    rank: ButtonRank.primary,
                    onPress: () => Navigator.pop(context, true),
                  ),
                ],
                child: const SizedBox.shrink(),
              ),
            );
            c.dismissCloudActiveScheme();
            if (confirmed == true) await c.activateSchemePackage(active!);
          } finally {
            _cloudDialogOpen = false;
          }
        }
        if (mounted) _controllerChanged();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    if (!_canShowCloudConsent(c)) return;
    _consentDialogOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _presentCloudConsent(c);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _canShowCloudConsent(AppController c) =>
      mounted &&
      c.shouldAskCloudConsent &&
      widget.onboardingReady &&
      !_consentDialogOpen &&
      !_aiDialogScheduled &&
      !_loginDialogScheduled &&
      !_routeDrainInFlight &&
      _marketLinkInFlight == 0 &&
      !_cloudDialogOpen &&
      !_recommendedKeyboardDialogOpen &&
      !hasFloatingLayer &&
      !c.busy &&
      !c.loggingIn &&
      !c.inputMemoryMutating &&
      !c.applyingCloudProfile &&
      !c.schemeSyncBusy &&
      !c.appUpdateBusy &&
      !c.hasPendingRoute &&
      !c.hasPendingSchemaSelectionPrompt &&
      !c.hasPendingLuaAction &&
      c.pendingCloudProfile == null &&
      c.pendingCloudActiveScheme == null &&
      c.pendingRecommendedKeyboards.isEmpty;

  Future<void> _presentCloudConsent(AppController c) async {
    try {
      bool readyToShow() =>
          mounted &&
          widget.onboardingReady &&
          !_aiDialogScheduled &&
          !_loginDialogScheduled &&
          !_routeDrainInFlight &&
          _marketLinkInFlight == 0 &&
          !_cloudDialogOpen &&
          !_recommendedKeyboardDialogOpen &&
          !hasFloatingLayer &&
          (ModalRoute.of(context)?.isCurrent ?? true) &&
          !c.busy &&
          !c.loggingIn &&
          !c.inputMemoryMutating &&
          !c.applyingCloudProfile &&
          !c.schemeSyncBusy &&
          !c.appUpdateBusy &&
          !c.hasPendingRoute &&
          !c.hasPendingSchemaSelectionPrompt &&
          !c.hasPendingLuaAction &&
          c.pendingCloudProfile == null &&
          c.pendingCloudActiveScheme == null &&
          c.pendingRecommendedKeyboards.isEmpty &&
          c.shouldAskCloudConsent;

      if (!readyToShow()) return;
      final state = c.inputMemoryState!;
      var themes = 0;
      var keyboards = 0;
      if (!state.otherAccount) {
        final counts = await c.loadLocalCloudItemCounts();
        themes = counts.themes;
        keyboards = counts.keyboards;
      }
      if (!mounted || !readyToShow()) return;
      final latest = c.inputMemoryState!;
      final answer = await showCloudConsentDialog(
        context,
        otherAccount: latest.otherAccount,
        memoryCount: latest.localCount,
        themesCount: themes,
        keyboardsCount: keyboards,
      );
      if (!mounted) return;
      if (answer == null) {
        c.deferCloudConsentForSession();
      } else {
        await c.answerCloudConsent(answer);
      }
    } finally {
      _consentDialogOpen = false;
      if (mounted) _controllerChanged();
    }
  }

  void _schedulePendingRoute() {
    final c = widget.controller;
    if (c.hasPendingRoute) {
      _marketLinkSeq++;
    }
    if (_routeDrainInFlight ||
        _cloudDialogOpen ||
        c.applyingCloudProfile ||
        !widget.onboardingReady ||
        !c.bridgeReady ||
        !c.hasPendingRoute) {
      return;
    }
    _routeDrainInFlight = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_drainPendingRoute());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _drainPendingRoute() async {
    final c = widget.controller;
    try {
      final ready = await clearRoutesAboveShell(
        context,
        c,
        shouldContinue: () =>
            mounted &&
            widget.onboardingReady &&
            c.bridgeReady &&
            c.hasPendingRoute,
      );
      if (!mounted || !widget.onboardingReady || !c.bridgeReady) return;
      if (!ready) {
        // The user stays with unsaved work. Kept, the link would ask forever.
        c.takePendingRoute();
        return;
      }
      final route = c.takePendingRoute();
      if (route == null) return;
      switch (route.kind) {
        case PendingAppRouteKind.voiceSettings:
          c.selectPage(AppPage.settings);
          if (c.isMobile) {
            unawaited(
              openSubPage(context, c, (_) => ToolsPage(controller: c)),
            );
            SearchReveal.of(c).request(
              page: ToolsPage.title,
              targetId: 'voice-section',
            );
          } else if (c.supportsDesktopVoice) {
            SearchReveal.of(c).request(
              page: AppPage.settings.heading,
              targetId: 'voice-card',
            );
          }
        case PendingAppRouteKind.handwritingModel:
          openSkin(c, SkinTab.keyboard);
          unawaited(c.openHandwritingModelDownload());
        case PendingAppRouteKind.market:
          c.selectPage(AppPage.market);
          if (route.marketItemId case final itemId?) {
            final seq = ++_marketLinkSeq;
            unawaited(_openMarketLinkItem(c, itemId, seq: seq));
          } else if (route.marketKind case final kind?) {
            MarketState.of(c).setKind(kind);
          }
        case PendingAppRouteKind.page:
          c.selectPage(route.page);
      }
    } finally {
      _routeDrainInFlight = false;
      if (mounted) _controllerChanged();
    }
  }

  bool _marketLinkActive(AppController c, int seq) =>
      mounted &&
      identical(widget.controller, c) &&
      seq == _marketLinkSeq &&
      widget.onboardingReady &&
      c.bridgeReady &&
      !c.hasPendingRoute &&
      !_cloudDialogOpen &&
      !c.applyingCloudProfile &&
      c.activePage == AppPage.market;

  Future<void> _openMarketLinkItem(
    AppController c,
    String itemId, {
    required int seq,
  }) async {
    _marketLinkInFlight++;
    try {
      final state = MarketState.of(c);
      final localSync = state.syncLocalState();
      final item = await market.marketGetItem(id: itemId);
      await localSync;
      if (!mounted || !_marketLinkActive(c, seq)) return;
      if (state.blockedAuthors.contains(item.author.id)) {
        showToast(context, '已屏蔽该作者');
        return;
      }
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      state.setKind(item.kind);
      unawaited(openMarketDetail(context, c, item));
    } catch (failure) {
      if (!mounted || !_marketLinkActive(c, seq)) return;
      final message =
          failure is MarketErrorDto && failure.code == MarketErrorCodeDto.notFound
          ? '这个作品已下架'
          : classifyMarketError(failure).message;
      showToast(context, message);
    } finally {
      _marketLinkInFlight--;
      if (mounted && _marketLinkInFlight == 0) _controllerChanged();
    }
  }

  @override
  Widget build(BuildContext context) => CoveredPage(
    child: _build(context),
  );

  Widget _build(BuildContext context) {
    final c = widget.controller;
    final builders = <AppPage, Widget Function()>{
      AppPage.input: () => InputPage(controller: c),
      if (c.bridgeReady) ...{
        AppPage.skin: () => SkinPage(controller: c),
        AppPage.market: () => MarketPage(controller: c),
        AppPage.library: () => LibraryPage(controller: c),
        AppPage.ai: () => AiPage(controller: c),
        AppPage.settings: () => InputSettingsPage(controller: c),
        if (!c.isMobile) AppPage.about: () => AboutPage(controller: c),
      } else if (c.activePage != AppPage.input)
        // Its heading only, the frame tells what is wrong.
        c.activePage: () => ShellPage(controller: c, page: c.activePage),
    };
    return ShellFrame(
      controller: c,
      collapseMap: _collapse,
      child: _PageDeck(
        activePageListenable: c.activePageChanges,
        animate: !AppMotion.reduced(context),
        touchOnly: c.isMobile,
        collapse: _collapse,
        onSelect: (page) {
          if (page == c.activePage) return;
          FocusScope.of(context).unfocus();
          c.selectPage(page);
        },
        builders: builders,
      ),
    );
  }
}

class _PageDeck extends StatefulWidget {
  const _PageDeck({
    required this.activePageListenable,
    required this.animate,
    required this.touchOnly,
    required this.collapse,
    required this.onSelect,
    required this.builders,
  });

  final ValueListenable<AppPage> activePageListenable;
  final bool animate;
  final bool touchOnly;
  final Map<AppPage, ValueNotifier<double>> collapse;
  final ValueChanged<AppPage> onSelect;
  final Map<AppPage, Widget Function()> builders;

  @override
  State<_PageDeck> createState() => _PageDeckState();
}

enum _PageDragOwner { touch, precise }

typedef _DeckSlotState = ({
  bool active,
  bool entering,
  bool leaving,
  bool settled,
  double direction,
});

class _PageDeckState extends State<_PageDeck>
    with SingleTickerProviderStateMixin {
  late final _slide =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 190),
        value: 1,
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed && _outgoing != null) {
          _outgoing = null;
          _syncVisibility();
        }
      });
  late AppPage _activePage = widget.activePageListenable.value;
  AppPage? _outgoing;
  AppPage? _incoming;
  final _retainedConstraints = <AppPage, BoxConstraints>{};
  final _mountedPages = <AppPage, Widget>{};
  final _visibility = {
    for (final page in AppPage.values) page: ValueNotifier<bool>(false),
  };
  final _settled = {
    for (final page in AppPage.values) page: ValueNotifier<bool>(false),
  };
  final _slotState = {
    for (final page in AppPage.values)
      page: ValueNotifier<_DeckSlotState>((
        active: false,
        entering: false,
        leaving: false,
        settled: false,
        direction: 1,
      )),
  };
  double _direction = 1;
  double _dragDistance = 0;
  _PageDragOwner? _dragOwner;

  bool _warmUpScheduled = false;
  int _warmUpDelayFrames = 2;

  @override
  void initState() {
    super.initState();
    widget.activePageListenable.addListener(_onActivePageChanged);
    _ensureMounted(_activePage);
    _syncVisibility();
    _scheduleWarmUp();
  }

  void _onActivePageChanged() {
    final next = widget.activePageListenable.value;
    if (next == _activePage || !mounted) return;
    final previous = _activePage;
    _activePage = next;
    if (!widget.animate) {
      _dragOwner = null;
      _outgoing = null;
      _incoming = null;
      _slide.value = 1;
    } else {
      final progress = _incoming == _activePage ? _slide.value : 0.0;
      _dragOwner = null;
      _incoming = null;
      _outgoing = previous;
      final pages = widget.builders.keys.toList(growable: false);
      _direction = pages.indexOf(_activePage) > pages.indexOf(previous)
          ? 1
          : -1;
      _slide.value = progress;
      if (progress == 1) {
        _outgoing = null;
      } else {
        _slide.animateTo(1, curve: Curves.easeOutCubic);
      }
    }
    final mountedBefore = _mountedPages.length;
    _ensureMounted(_activePage);
    _ensureMounted(_outgoing);
    _ensureMounted(_incoming);
    _syncVisibility();
    if (_mountedPages.length != mountedBefore) {
      setState(() {});
    }
    _scheduleWarmUp();
  }

  /// Mounts remaining pages offstage one per frame after startup frames settle
  /// so Frame 1 pays only for the active page while keeping hidden pages ready
  /// for instant swipes and offstage layout retention.
  void _scheduleWarmUp() {
    if (_warmUpScheduled) return;
    if (_mountedPages.length >= widget.builders.length) return;
    _warmUpScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _warmUpScheduled = false;
      if (!mounted) return;
      if (_warmUpDelayFrames > 0) {
        _warmUpDelayFrames--;
        _scheduleWarmUp();
        WidgetsBinding.instance.scheduleFrame();
        return;
      }
      for (final page in widget.builders.keys) {
        if (!_mountedPages.containsKey(page)) {
          setState(() {
            _ensureMounted(page);
            _syncVisibility();
          });
          _scheduleWarmUp();
          return;
        }
      }
    });
  }

  void _ensureMounted(AppPage? page) {
    if (page == null) return;
    final builder = widget.builders[page];
    if (builder == null) return;
    _mountedPages.putIfAbsent(page, builder);
  }

  void _syncVisibility() {
    final entering = _incoming ?? (_outgoing == null ? null : _activePage);
    final leaving = _incoming == null ? _outgoing : _activePage;
    final settledPage = _outgoing == null && _incoming == null
        ? _activePage
        : null;
    for (final page in AppPage.values) {
      final active = page == _activePage;
      final isEntering = page == entering;
      final isLeaving = page == leaving;
      final visible = active || isEntering || isLeaving;
      final isSettled = page == settledPage;
      final nextSlot = (
        active: active,
        entering: isEntering,
        leaving: isLeaving,
        settled: isSettled,
        direction: isEntering || isLeaving ? _direction : 1.0,
      );
      final slot = _slotState[page]!;
      if (slot.value != nextSlot) slot.value = nextSlot;
      final notifier = _visibility[page]!;
      if (notifier.value != visible) notifier.value = visible;
      final settledNotifier = _settled[page]!;
      if (settledNotifier.value != isSettled) settledNotifier.value = isSettled;
    }
  }

  @override
  void didUpdateWidget(covariant _PageDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.activePageListenable,
      widget.activePageListenable,
    )) {
      oldWidget.activePageListenable.removeListener(_onActivePageChanged);
      widget.activePageListenable.addListener(_onActivePageChanged);
    }
    final nextPage = widget.activePageListenable.value;
    final previousPage = _activePage;
    _activePage = nextPage;
    // Drop cached pages if the set of available pages changed (e.g. bridgeReady
    // transitioned from false -> true, replacing placeholder ShellPage).
    if (oldWidget.builders.length != widget.builders.length) {
      _mountedPages.clear();
    } else {
      _mountedPages.removeWhere(
        (page, _) => !widget.builders.containsKey(page),
      );
    }
    final switching = _activePage != previousPage;
    final targetRemoved =
        _incoming != null && !widget.builders.containsKey(_incoming);
    if (targetRemoved ||
        (!widget.animate && (switching || _outgoing != null))) {
      _dragCancelGeneration++;
      _dragOwner = null;
      _outgoing = null;
      _incoming = null;
      _slide.value = 1;
    } else if (switching) {
      final progress = _incoming == _activePage ? _slide.value : 0.0;
      _dragCancelGeneration++;
      _dragOwner = null;
      _incoming = null;
      _outgoing = previousPage;
      final pages = widget.builders.keys.toList(growable: false);
      _direction = pages.indexOf(_activePage) > pages.indexOf(previousPage)
          ? 1
          : -1;
      _slide.value = progress;
      if (progress == 1) {
        _outgoing = null;
      } else {
        _slide.animateTo(1, curve: Curves.easeOutCubic);
      }
    }
    _ensureMounted(_activePage);
    _ensureMounted(_outgoing);
    _ensureMounted(_incoming);
    _syncVisibility();
    _scheduleWarmUp();
  }

  @override
  void dispose() {
    widget.activePageListenable.removeListener(_onActivePageChanged);
    _slide.dispose();
    for (final notifier in _visibility.values) {
      notifier.dispose();
    }
    for (final notifier in _settled.values) {
      notifier.dispose();
    }
    for (final notifier in _slotState.values) {
      notifier.dispose();
    }
    super.dispose();
  }

  int _dragCancelGeneration = 0;

  void _startDrag(_PageDragOwner owner) {
    if (_dragOwner != null && _dragOwner != owner) return;
    _dragCancelGeneration++;
    _dragOwner = owner;
    _dragDistance = 0;
    if (_outgoing != null || _incoming != null) {
      _outgoing = null;
      _incoming = null;
      _syncVisibility();
      _slide.value = 0;
    }
  }

  void _updateDrag(_PageDragOwner owner, DragUpdateDetails details) {
    if (_dragOwner != owner) return;
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    _dragDistance += details.primaryDelta ?? 0;
    final direction = _dragDistance < 0 ? 1 : -1;
    final pages = widget.builders.keys.toList(growable: false);
    final adjacent = pages.indexOf(_activePage) + direction;
    final target =
        _dragDistance != 0 && adjacent >= 0 && adjacent < pages.length
        ? pages[adjacent]
        : null;
    if (_incoming != target) {
      final mountedBefore = _mountedPages.length;
      _incoming = target;
      _direction = direction.toDouble();
      _ensureMounted(target);
      _syncVisibility();
      if (_mountedPages.length != mountedBefore) setState(() {});
    }
    _slide.value = target == null
        ? 0
        : (_dragDistance.abs() / width).clamp(0.0, 1.0);
  }

  void _endDrag(_PageDragOwner owner, DragEndDetails details) {
    if (_dragOwner != owner) return;
    final target = _incoming;
    final velocity = -(details.primaryVelocity ?? 0) * _direction;
    if (target != null &&
        (_slide.value >= .35 || (velocity > 500 && _slide.value > .06))) {
      _dragOwner = null;
      widget.onSelect(target);
    } else {
      _cancelDrag(owner);
    }
  }

  void _cancelDrag(_PageDragOwner owner) {
    if (_dragOwner != owner) return;
    _dragOwner = null;
    if (_incoming == null) return;
    if (!widget.animate || _slide.value == 0) {
      _incoming = null;
      _syncVisibility();
      return;
    }
    final generation = ++_dragCancelGeneration;
    _slide.animateBack(0, curve: Curves.easeOutCubic).then((_) {
      if (mounted &&
          generation == _dragCancelGeneration &&
          _dragOwner == null &&
          _outgoing == null) {
        _incoming = null;
        _syncVisibility();
      }
    });
  }

  Widget _page(AppPage page, Widget child) => Positioned.fill(
    key: ValueKey(page),
    child: PageVisibilityScope(
      visible: _visibility[page]!,
      settled: _settled[page]!,
      child: PageChrome(
        collapse: widget.collapse[page]!,
        child: ValueListenableBuilder<_DeckSlotState>(
          valueListenable: _slotState[page]!,
          child: RepaintBoundary(child: child),
          builder: (context, slot, cachedChild) {
            final active = slot.active;
            final moving = slot.entering || slot.leaving;
            final visible = active || moving;
            final offset = Offset(slot.direction, 0);
            return Visibility(
              visible: visible,
              maintainState: true,
              child: ConstraintsTransformBox(
                constraintsTransform: (constraints) {
                  // Keep hidden pages from relaying out with every change in height.
                  final previous = _retainedConstraints[page];
                  if (visible || previous == null) {
                    return _retainedConstraints[page] = constraints;
                  }
                  if (previous.minWidth == constraints.minWidth &&
                      previous.maxWidth == constraints.maxWidth) {
                    return previous;
                  }
                  return _retainedConstraints[page] = previous.copyWith(
                    minWidth: constraints.minWidth,
                    maxWidth: constraints.maxWidth,
                  );
                },
                child: ExcludeSemantics(
                  excluding: !active,
                  child: ExcludeFocus(
                    excluding: !active,
                    child: IgnorePointer(
                      ignoring: !active,
                      child: SlideTransition(
                        key: ValueKey('page-slide-${page.id}'),
                        position: moving
                            ? Tween(
                                begin: slot.entering ? offset : Offset.zero,
                                end: slot.leaving ? -offset : Offset.zero,
                              ).animate(_slide)
                            : const AlwaysStoppedAnimation(Offset.zero),
                        child: !visible && MediaQuery.viewInsetsOf(context).bottom > 0
                            ? MediaQuery.removeViewInsets(
                                context: context,
                                removeBottom: true,
                                child: cachedChild!,
                              )
                            : cachedChild!,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final deck = GestureDetector(
      behavior: HitTestBehavior.opaque,
      supportedDevices: const {PointerDeviceKind.touch},
      dragStartBehavior: DragStartBehavior.down,
      onHorizontalDragStart: (_) => _startDrag(_PageDragOwner.touch),
      onHorizontalDragUpdate: (details) =>
          _updateDrag(_PageDragOwner.touch, details),
      onHorizontalDragEnd: (details) => _endDrag(_PageDragOwner.touch, details),
      onHorizontalDragCancel: () => _cancelDrag(_PageDragOwner.touch),
      child: ClipRect(
        child: Stack(
          children: [
            for (final page in widget.builders.keys)
              if (_mountedPages[page] case final child?) _page(page, child),
          ],
        ),
      ),
    );
    if (widget.touchOnly) return deck;
    return RawGestureDetector(
      excludeFromSemantics: true,
      gestures: {
        _PageDeckPreciseDragRecognizer:
            GestureRecognizerFactoryWithHandlers<
              _PageDeckPreciseDragRecognizer
            >(() => _PageDeckPreciseDragRecognizer(debugOwner: this), (
              recognizer,
            ) {
              recognizer
                ..onlyAcceptDragOnThreshold = true
                ..dragStartBehavior = DragStartBehavior.down
                ..gestureSettings = MediaQuery.maybeGestureSettingsOf(context)
                ..multitouchDragStrategy = ScrollConfiguration.of(context)
                    .getMultitouchDragStrategy(context);
              recognizer.onStart = (_) => _startDrag(_PageDragOwner.precise);
              recognizer.onUpdate = (details) =>
                  _updateDrag(_PageDragOwner.precise, details);
              recognizer.onEnd = (details) =>
                  _endDrag(_PageDragOwner.precise, details);
              recognizer.onCancel = () => _cancelDrag(_PageDragOwner.precise);
            }),
      },
      child: deck,
    );
  }
}

class _PageDeckPreciseDragRecognizer extends HorizontalDragGestureRecognizer {
  _PageDeckPreciseDragRecognizer({super.debugOwner})
    : super(
        supportedDevices: const {
          PointerDeviceKind.mouse,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
        },
      );

  // Give text selection, clicks, and scrollbar thumbs time to claim the drag.
  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    // A stylus needs kPanSlop before text selection starts.
    final panSlop = computePanSlop(pointerDeviceKind, gestureSettings);
    return globalDistanceMoved.abs() >
        (panSlop > kTouchSlop ? panSlop : kTouchSlop);
  }
}

class _CloudProfileDialog extends StatefulWidget {
  const _CloudProfileDialog({required this.controller});
  final AppController controller;

  @override
  State<_CloudProfileDialog> createState() => _CloudProfileDialogState();
}

class _CloudProfileDialogState extends State<_CloudProfileDialog> {
  late final Object? _accountId = widget.controller.accountUser?.id;
  bool _applying = false;
  bool _closed = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_controllerChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_controllerChanged);
    super.dispose();
  }

  bool get _accountChanged => widget.controller.accountUser?.id != _accountId;

  void _close() {
    if (_closed || !mounted) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    _closed = true;
    final nav = route.navigator ?? Navigator.of(context);
    if (route.isCurrent) {
      nav.pop();
    } else {
      nav.removeRoute(route);
    }
  }

  void _controllerChanged() {
    if (_closed || !mounted) return;
    if (_accountChanged ||
        (!_applying && widget.controller.pendingCloudProfile == null)) {
      _close();
    }
  }

  Future<void> _apply() async {
    if (_closed || _applying) return;
    setState(() {
      _applying = true;
      _error = null;
    });
    final applied = await widget.controller.applyCloudProfile();
    if (_closed || !mounted) return;
    if (applied ||
        _accountChanged ||
        widget.controller.pendingCloudProfile == null) {
      _close();
      return;
    }
    setState(() {
      _applying = false;
      _error = widget.controller.schemeSyncError ?? '应用云端配置失败';
    });
  }

  void _refuse() {
    if (_closed || _applying) return;
    widget.controller.dismissCloudProfileOffer();
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final cloudScheme = c.pendingCloudProfile?['active_scheme'] as String?;
    return PopScope(
      canPop: false,
      child: _applying
          ? DialogPane(
              title: '同步云端账号配置',
              child: Semantics(
                container: true,
                liveRegion: true,
                label: '正在应用…',
                child: const ExcludeSemantics(
                  child: AppProgress(label: '正在应用…'),
                ),
              ),
            )
          : _error != null
          ? DialogPane(
              title: '同步云端账号配置',
              actions: [
                AppButton('暂不应用', onPress: _refuse),
                AppButton('重试', rank: ButtonRank.primary, onPress: _apply),
              ],
              child: NoticeBanner(tone: Tone.error, title: _error!),
            )
          : DialogPane(
              title: '同步云端账号配置',
              actions: [
                AppButton('暂不应用', onPress: _refuse),
                AppButton('下载并应用', rank: ButtonRank.primary, onPress: _apply),
              ],
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s16,
                children: [
                  const Text('检测到账号云端保存的输入方案、外观与输入设置与当前设备不同。'),
                  if (cloudScheme != null && cloudScheme.isNotEmpty)
                    Text(
                      '云端当前方案：${c.packageDisplayName(cloudScheme)}',
                      style: AppType.strong,
                    ),
                  const Text(
                    '点击「下载并应用」将用云端配置更新本机设置；点击「暂不应用」将保留当前设备设置。',
                  ),
                ],
              ),
            ),
    );
  }
}
