import 'package:flutter/gestures.dart'
    show
        DragStartBehavior,
        HorizontalDragGestureRecognizer,
        PointerDeviceKind,
        computePanSlop,
        kTouchSlop;
import 'package:flutter/widgets.dart';
import 'package:flutter/semantics.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import 'about_page.dart';
import 'ai_page.dart';
import 'ai_subscription_dialog.dart';
import 'input_page.dart';
import 'keyboard_library.dart';
import 'library_page.dart';
import 'login.dart';
import 'progress.dart';
import 'app_icons.dart';
import 'skin_page.dart';
import 'theme.dart';
import 'widgets.dart';

const _mobileChromeTopExtent = 8.0;
const _mobileChromeCollapseExtent = 96.0;

extension PageIcon on AppPage {
  String get heading => switch (this) {
    AppPage.input => '输入工作台',
    AppPage.skin => '皮肤与键盘',
    AppPage.ai => 'AI 智能服务',
    AppPage.about => '关于 KeyTao',
    _ => title,
  };

  IconData get icon => switch (this) {
    AppPage.input => AppIcons.keyboard,
    AppPage.scheme => AppIcons.download,
    AppPage.settings => AppIcons.settings,
    AppPage.skin => AppIcons.palette,
    AppPage.library => AppIcons.books,
    AppPage.ai => AppIcons.infoCircle,
    AppPage.about => AppIcons.infoCircle,
  };
}

bool _showSchemeUpdateIndicator(AppPage page, AppController controller) =>
    page == AppPage.input && controller.hasSchemeUpdates;

Widget _navigationIcon(AppPage page, AppController controller, double size) {
  if (page == AppPage.ai) {
    final notice = controller.aiQuotaNotice;
    if (notice == null) return AiSparkleIcon(size: size);
    return Semantics(
      label: notice.title,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          AiSparkleIcon(size: size),
          Positioned(
            top: -2,
            right: -3,
            child: Container(
              key: const ValueKey('ai-quota-exhausted-indicator'),
              width: 7,
              height: 7,
              decoration: const BoxDecoration(
                color: Color(0xFFD97706),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      ),
    );
  }
  return _showSchemeUpdateIndicator(page, controller)
      ? Semantics(
          label: AppStrings.checkUpdate,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(page.icon, size: size),
              Positioned(
                top: -2,
                right: -3,
                child: Builder(
                  builder: (context) => Container(
                    key: const ValueKey('scheme-update-indicator'),
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: ChromeAccent.of(context),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ],
          ),
        )
      : Icon(page.icon, size: size);
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.controller});
  final AppController controller;
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  bool _aiDialogScheduled = false;
  bool _loginDialogScheduled = false;
  bool _cloudDialogOpen = false;
  bool _recommendedKeyboardDialogOpen = false;
  late AppPage _chromePage = widget.controller.activePage;
  final _mobileChrome = ValueNotifier(1.0);
  double? _scrollAnchor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.setWindowTitle();
    widget.controller.addListener(_controllerChanged);
    _controllerChanged();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    widget.controller.setWindowTitle();
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_controllerChanged);
      widget.controller.setWindowTitle();
      widget.controller.addListener(_controllerChanged);
      _controllerChanged();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_controllerChanged);
    _mobileChrome.dispose();
    super.dispose();
  }

  void _controllerChanged() {
    final c = widget.controller;
    final reason = _aiDialogScheduled ? null : c.takeAiSubscriptionRequest();
    if (reason != null) {
      _aiDialogScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (mounted) await showAiSubscriptionDialog(context, c, reason: reason);
        _aiDialogScheduled = false;
        if (mounted) _controllerChanged();
      });
    }
    final loginRequest =
        _loginDialogScheduled || _aiDialogScheduled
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
    }
    if (_chromePage != c.activePage) {
      _chromePage = c.activePage;
      _mobileChrome.value = 1;
      _scrollAnchor = null;
    }
    if (_aiDialogScheduled) return;
    if (c.isMobile &&
        !_recommendedKeyboardDialogOpen &&
        !_cloudDialogOpen &&
        !c.busy &&
        !c.loggingIn &&
        c.pendingRecommendedKeyboards.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted ||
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
      return;
    }
    if (_cloudDialogOpen ||
        c.busy ||
        (c.savingTheme && c.pendingCloudProfile != null) ||
        c.loggingIn ||
        (c.pendingCloudProfile == null && c.pendingCloudActiveScheme == null)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted ||
          _cloudDialogOpen ||
          c.busy ||
          (c.savingTheme && c.pendingCloudProfile != null) ||
          c.loggingIn) {
        return;
      }
      final profile = c.pendingCloudProfile;
      final active = c.pendingCloudActiveScheme;
      if (profile == null && active == null) return;
      _cloudDialogOpen = true;
      final confirmed = await showFDialog<bool>(
        context: context,
        builder: (context, _, animation) {
          final cloudScheme = profile?['active_scheme'] as String?;
          return AppDialog(
            title: profile != null
                ? '同步云端账号配置'
                : '启用${c.packageDisplayName(active!)}？',
            animation: animation,
            actions: [
              ActionButton(
                profile != null ? '暂不应用' : AppStrings.cancel,
                onPress: () => Navigator.pop(context, false),
              ),
              ActionButton(
                profile != null ? '下载并应用' : '启用',
                primary: true,
                onPress: () => Navigator.pop(context, true),
              ),
            ],
            child: profile != null
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6,
                    children: [
                      const Text('检测到账号云端保存的输入方案、外观与输入设置与当前设备不同。'),
                      if (cloudScheme != null && cloudScheme.isNotEmpty)
                        Text('云端当前方案：${c.packageDisplayName(cloudScheme)}'),
                      const Text('点击「下载并应用」将用云端配置更新本机设置；点击「暂不应用」将保留当前设备设置。'),
                    ],
                  )
                : const SizedBox.shrink(),
          );
        },
      );
      if (profile != null) {
        if (confirmed == true) await c.applyCloudProfile();
        c.dismissCloudProfileOffer();
      } else {
        c.dismissCloudActiveScheme();
        if (confirmed == true) await c.activateSchemePackage(active!);
      }
      _cloudDialogOpen = false;
      if (mounted) _controllerChanged();
    });
  }

  void _mobileScrolled(AppPage page, double offset) {
    if (!widget.controller.isMobile ||
        page != widget.controller.activePage ||
        !offset.isFinite) {
      return;
    }
    final previous = _scrollAnchor ?? offset;
    _scrollAnchor = offset;
    if (offset <= _mobileChromeTopExtent) {
      _mobileChrome.value = 1;
    } else {
      _mobileChrome.value =
          (_mobileChrome.value -
                  (offset - previous) / _mobileChromeCollapseExtent)
              .clamp(0.0, 1.0);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      final pages = c.visiblePages;
      final activeIndex = pages.indexOf(c.activePage);
      void select(AppPage page) {
        if (page == c.activePage) return;
        FocusScope.of(context).unfocus();
        c.selectPage(page);
      }

      final shell = LayoutBuilder(
        builder: (context, constraints) {
          final wide = !c.isMobile && constraints.maxWidth >= 720;
          final palette = AppPalette.of(context);
          final accent = ChromeAccent.of(context);
          final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
          final availableHeight = constraints.maxHeight - keyboardInset;
          final hideHeaderForKeyboard =
              keyboardInset > 0 && availableHeight < 160;
          final reduceMotion = MediaQuery.disableAnimationsOf(context);
          Widget heading(AppPage page) => Text(
            page.heading,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.theme.typography.display.xl2.copyWith(
              fontSize: wide ? 26 : 20,
              fontWeight: FontWeight.w700,
              color: palette.ink,
            ),
          );
          final deck = _PageDeck(
            activePage: c.activePage,
            animate: !reduceMotion,
            touchOnly: c.isMobile,
            onSelect: select,
            children: {
              AppPage.input: InputPage(controller: c),
              if (c.bridgeReady) ...{
                AppPage.skin: SkinPage(controller: c),
                AppPage.library: LibraryPage(controller: c),
                AppPage.ai: AiPage(controller: c),
                AppPage.settings: InputSettingsPage(controller: c),
                if (!c.isMobile) AppPage.about: AboutPage(controller: c),
              },
            },
            onScrollOffset: c.isMobile ? _mobileScrolled : null,
          );
          final header = Padding(
            padding: EdgeInsets.symmetric(
              horizontal: wide ? 24 : 16,
              vertical: wide ? 12 : 0,
            ),
            child: Row(
              children: [
                Expanded(child: heading(c.activePage)),
                if (c.bridgeReady)
                  _GitHubStarHint(
                    controller: c,
                    compact: constraints.maxWidth < 360,
                    mobile: !wide,
                  ),
                if (!wide) const SizedBox(width: 4),
                if (!wide) _AccountButton(controller: c),
              ],
            ),
          );
          final aiQuotaBanner =
              c.showGlobalAiQuotaBanner && c.activePage != AppPage.ai
              ? _AiQuotaNoticeBanner(
                  controller: c,
                  notice: c.aiQuotaNotice!,
                  wide: wide,
                )
              : null;
          return FScaffold(
            scaffoldStyle: FScaffoldStyleDelta.delta(
              backgroundColor: palette.ground,
              headerDecoration: const DecorationDelta.value(BoxDecoration()),
              footerDecoration: const DecorationDelta.value(BoxDecoration()),
              systemOverlayStyle: c.isAndroid
                  ? AppSystemBars.styleOf(context)
                  : null,
            ),
            childPad: false,
            header: wide || hideHeaderForKeyboard
                ? null
                : SafeArea(
                    bottom: false,
                    child: ScrollChrome(
                      fraction: _mobileChrome,
                      alignment: Alignment.bottomCenter,
                      child: header,
                    ),
                  ),
            footer: wide
                ? null
                : SafeArea(
                    top: false,
                    child: ScrollChrome(
                      fraction: _mobileChrome,
                      alignment: Alignment.topCenter,
                      child: FBottomNavigationBar(
                        safeAreaBottom: true,
                        style: FBottomNavigationBarStyleDelta.delta(
                          decoration: DecorationDelta.value(
                            BoxDecoration(
                              color: palette.surface,
                              border: Border(
                                top: BorderSide(color: palette.hairline),
                              ),
                            ),
                          ),
                          padding: const EdgeInsetsGeometryDelta.value(
                            EdgeInsets.fromLTRB(4, 1, 4, 2),
                          ),
                          itemStyle: FBottomNavigationBarItemStyleDelta.delta(
                            padding: const EdgeInsetsGeometryDelta.value(
                              EdgeInsets.symmetric(vertical: 4),
                            ),
                            iconStyle: FVariants(
                              IconThemeData(color: palette.muted, size: 20),
                              variants: {
                                [FTappableVariant.selected]: IconThemeData(
                                  color: accent,
                                  size: 20,
                                ),
                              },
                            ),
                            textStyle: FVariants(
                              context.theme.typography.body.sm.copyWith(
                                fontSize: 12,
                                height: 1.2,
                                color: palette.muted,
                              ),
                              variants: {
                                [FTappableVariant.selected]: context
                                    .theme
                                    .typography
                                    .body
                                    .sm
                                    .copyWith(
                                      fontSize: 12,
                                      height: 1.2,
                                      color: palette.ink,
                                      fontWeight: FontWeight.w600,
                                    ),
                              },
                            ),
                          ),
                        ),
                        index: activeIndex < 0 ? 0 : activeIndex,
                        onChange: (index) => select(pages[index]),
                        children: [
                          for (final page in pages)
                            FBottomNavigationBarItem(
                              key: ValueKey('nav-${page.id}'),
                              icon: _navigationIcon(page, c, 20),
                              label: Text(
                                page == AppPage.ai
                                    ? 'AI'
                                    : page == AppPage.settings
                                    ? '设置'
                                    : page == AppPage.library
                                    ? '词库'
                                    : page.title,
                                textAlign: TextAlign.center,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
            child: wide
                ? Row(
                    children: [
                      SizedBox(
                        width: 172,
                        child: _DesktopNavigation(
                          controller: c,
                          onSelect: select,
                        ),
                      ),
                      Expanded(
                        child: Column(
                          children: [
                            header,
                            if (aiQuotaBanner != null) aiQuotaBanner,
                            Expanded(child: deck),
                          ],
                        ),
                      ),
                    ],
                  )
                : aiQuotaBanner == null
                ? deck
                : Column(
                    children: [
                      aiQuotaBanner,
                      Expanded(child: deck),
                    ],
                  ),
          );
        },
      );
      return c.isAndroid ? AppSystemBars(child: shell) : shell;
    },
  );
}

class _AiQuotaNoticeBanner extends StatelessWidget {
  const _AiQuotaNoticeBanner({
    required this.controller,
    required this.notice,
    required this.wide,
  });

  final AppController controller;
  final AiQuotaNotice notice;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final dark = colors.brightness == Brightness.dark;
    const amber = Color(0xFFD97706);
    final iconColor = dark ? const Color(0xFFFBBF24) : amber;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 16,
        wide ? 0 : 8,
        wide ? 24 : 16,
        8,
      ),
      child: Container(
        key: const ValueKey('ai-quota-exhausted-banner'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: amber.withValues(alpha: dark ? .18 : .10),
          border: Border.all(
            color: amber.withValues(alpha: dark ? .45 : .32),
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          spacing: 10,
          children: [
            Icon(AppIcons.alertCircle, size: 16, color: iconColor),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                spacing: 2,
                children: [
                  Text(
                    notice.title,
                    style: typography.sm.copyWith(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    notice.detail,
                    style: typography.xs.copyWith(
                      color: colors.mutedForeground,
                    ),
                  ),
                ],
              ),
            ),
            ActionButton(
              notice.actionLabel,
              key: const ValueKey('ai-quota-banner-action'),
              primary: true,
              compact: true,
              onPress: () => showAiSubscriptionDialog(
                context,
                controller,
                reason: notice.reason,
              ),
            ),
            FButton.raw(
              key: const ValueKey('ai-quota-banner-dismiss'),
              variant: FButtonVariant.ghost,
              semanticsLabel: '关闭提示',
              onPress: controller.dismissGlobalAiQuotaBanner,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  AppIcons.x,
                  size: 14,
                  color: colors.mutedForeground,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PageDeck extends StatefulWidget {
  const _PageDeck({
    required this.activePage,
    required this.animate,
    required this.touchOnly,
    required this.onSelect,
    required this.children,
    required this.onScrollOffset,
  });

  final AppPage activePage;
  final bool animate;
  final bool touchOnly;
  final ValueChanged<AppPage> onSelect;
  final Map<AppPage, Widget> children;
  final void Function(AppPage, double)? onScrollOffset;

  @override
  State<_PageDeck> createState() => _PageDeckState();
}

enum _PageDragOwner { touch, precise }

class _PageDeckState extends State<_PageDeck>
    with SingleTickerProviderStateMixin {
  late final _slide =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 190),
        value: 1,
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed && _outgoing != null) {
          setState(() => _outgoing = null);
        }
      });
  AppPage? _outgoing;
  AppPage? _incoming;
  final _retainedConstraints = <AppPage, BoxConstraints>{};
  double _direction = 1;
  double _dragDistance = 0;
  _PageDragOwner? _dragOwner;

  @override
  void didUpdateWidget(covariant _PageDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    final switching = widget.activePage != oldWidget.activePage;
    final targetRemoved =
        _incoming != null && !widget.children.containsKey(_incoming);
    if (targetRemoved ||
        (!widget.animate && (switching || _outgoing != null))) {
      _dragOwner = null;
      _outgoing = null;
      _incoming = null;
      _slide.value = 1;
    } else if (switching) {
      final progress = _incoming == widget.activePage ? _slide.value : 0.0;
      _dragOwner = null;
      _incoming = null;
      _outgoing = oldWidget.activePage;
      final pages = widget.children.keys.toList(growable: false);
      _direction =
          pages.indexOf(widget.activePage) > pages.indexOf(oldWidget.activePage)
          ? 1
          : -1;
      _slide.value = progress;
      if (progress == 1) {
        _outgoing = null;
      } else {
        _slide.animateTo(1, curve: Curves.easeOutCubic);
      }
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  void _startDrag(_PageDragOwner owner) {
    if (_dragOwner != null && _dragOwner != owner) return;
    _dragOwner = owner;
    _dragDistance = 0;
    if (_outgoing != null || _incoming != null) {
      setState(() {
        _outgoing = null;
        _incoming = null;
      });
      _slide.value = 0;
    }
  }

  void _updateDrag(_PageDragOwner owner, DragUpdateDetails details) {
    if (_dragOwner != owner) return;
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    _dragDistance += details.primaryDelta ?? 0;
    final direction = _dragDistance < 0 ? 1 : -1;
    final pages = widget.children.keys.toList(growable: false);
    final adjacent = pages.indexOf(widget.activePage) + direction;
    final target =
        _dragDistance != 0 && adjacent >= 0 && adjacent < pages.length
        ? pages[adjacent]
        : null;
    if (_incoming != target) {
      setState(() {
        _incoming = target;
        _direction = direction.toDouble();
      });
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
      setState(() => _incoming = null);
      return;
    }
    _slide.animateBack(0, curve: Curves.easeOutCubic).then((_) {
      if (mounted) setState(() => _incoming = null);
    });
  }

  Widget _page(AppPage page, Widget child) {
    final active = page == widget.activePage;
    final entering =
        _incoming ?? (_outgoing == null ? null : widget.activePage);
    final leaving = _incoming == null ? _outgoing : widget.activePage;
    final moving = page == entering || page == leaving;
    final visible = active || moving;
    final offset = Offset(_direction, 0);
    return Positioned.fill(
      key: ValueKey(page),
      child: Visibility(
        visible: visible,
        maintainState: true,
        child: ConstraintsTransformBox(
          constraintsTransform: (constraints) {
            // Keep hidden pages from relaying out with every change in bar height.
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
                child: TickerMode(
                  enabled: visible,
                  child: SlideTransition(
                    key: ValueKey('page-slide-${page.id}'),
                    position: moving
                        ? Tween(
                            begin: page == entering ? offset : Offset.zero,
                            end: page == leaving ? -offset : Offset.zero,
                          ).animate(_slide)
                        : const AlwaysStoppedAnimation(Offset.zero),
                    child: NotificationListener<Notification>(
                      onNotification: (notification) {
                        if (!active || widget.onScrollOffset == null) {
                          return false;
                        }
                        final metrics = switch (notification) {
                          ScrollStartNotification(depth: 0, :final metrics) ||
                          ScrollUpdateNotification(
                            depth: 0,
                            :final metrics,
                          ) => metrics,
                          // Resizing can return a short page to the top without
                          // firing any scroll updates.
                          ScrollMetricsNotification(depth: 0, :final metrics)
                              when metrics.extentBefore <=
                                  _mobileChromeTopExtent =>
                            metrics,
                          _ => null,
                        };
                        if (metrics != null && metrics.axis == Axis.vertical) {
                          widget.onScrollOffset?.call(
                            page,
                            metrics.extentBefore,
                          );
                        }
                        return false;
                      },
                      child: RepaintBoundary(child: child),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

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
            for (final entry in widget.children.entries)
              _page(entry.key, entry.value),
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

class _DesktopNavigation extends StatelessWidget {
  const _DesktopNavigation({required this.controller, required this.onSelect});
  final AppController controller;
  final ValueChanged<AppPage> onSelect;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(right: BorderSide(color: palette.hairline)),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: ListView(
                  primary: false,
                  padding: const EdgeInsets.only(top: 16),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 0, 24),
                      child: Row(
                        spacing: 10,
                        children: [
                          Image.asset(logoAsset, width: 32, height: 32),
                          Flexible(
                            child: Text(
                              'KeyTao',
                              maxLines: 1,
                              style: context.theme.typography.body.md.copyWith(
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Semantics(
                      key: const ValueKey('desktop-navigation'),
                      container: true,
                      role: SemanticsRole.tabBar,
                      label: '主导航',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 4,
                        children: [
                          for (final page in controller.visiblePages)
                            FTappable(
                              key: ValueKey('nav-${page.id}'),
                              semanticsButton: false,
                              semanticsRole: SemanticsRole.tab,
                              selected: controller.activePage == page,
                              onPress: () => onSelect(page),
                              builder: (context, variants, _) {
                                final selected = controller.activePage == page;
                                return Container(
                                  constraints: const BoxConstraints(
                                    minHeight: 44,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(10),
                                    color: selected
                                        ? accent.withValues(alpha: .12)
                                        : variants.contains(
                                            FTappableVariant.hovered,
                                          )
                                        ? palette.controlSurface
                                        : null,
                                  ),
                                  child: IconTheme.merge(
                                    data: IconThemeData(
                                      color: selected ? accent : palette.muted,
                                    ),
                                    child: Row(
                                      spacing: 10,
                                      children: [
                                        _navigationIcon(page, controller, 18),
                                        Flexible(
                                          child: Text(
                                            page.heading,
                                            style: context
                                                .theme
                                                .typography
                                                .body
                                                .sm
                                                .copyWith(
                                                  color: selected
                                                      ? palette.ink
                                                      : palette.muted,
                                                  fontWeight: selected
                                                      ? FontWeight.w700
                                                      : FontWeight.w500,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              OperationLogButton(controller: controller, sidebar: true),
              _AccountButton(controller: controller, showName: true),
            ],
          ),
        ),
      ),
    );
  }
}

class _AccountButton extends StatelessWidget {
  const _AccountButton({required this.controller, this.showName = false});
  final AppController controller;
  final bool showName;

  @override
  Widget build(BuildContext context) {
    final signedOut = controller.accountUser == null;
    final label = signedOut ? '账号' : '我的';
    final tooltip = signedOut ? '注册登录体验 AI 功能与云端同步' : label;
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final isDark = context.theme.colors.brightness == Brightness.dark;
    final aiBadgeBg = Color.alphaBlend(
      accent.withValues(alpha: isDark ? 0.22 : 0.13),
      palette.surface,
    );
    final aiBadgeFg = ChromeAccent.readableOn(accent, aiBadgeBg);
    final aiBadgeBorder = accent.withValues(alpha: isDark ? 0.42 : 0.30);

    final prefixIcon = signedOut && !showName
        ? Stack(
            clipBehavior: Clip.none,
            children: [
              const Icon(AppIcons.user, size: 18),
              Positioned(
                right: -6,
                top: -5,
                child: Container(
                  key: const ValueKey('account-ai-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: aiBadgeBg,
                    border: Border.all(color: aiBadgeBorder, width: 0.8),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: AiSparkleIcon(
                    size: 9,
                    color: aiBadgeFg,
                  ),
                ),
              ),
            ],
          )
        : const Icon(AppIcons.user, size: 18);

    return FTooltip(
      tipBuilder: (_, _) => Text(tooltip),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minWidth: 44,
          minHeight: 44,
          maxWidth: 168,
        ),
        child: FButton(
          variant: FButtonVariant.ghost,
          semanticsLabel: tooltip,
          mainAxisSize: MainAxisSize.min,
          style: FButtonStyleDelta.delta(
            contentStyle: FButtonContentStyleDelta.delta(
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              padding: const EdgeInsetsGeometryDelta.value(
                EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
              textStyle: FVariants.all(
                context.theme.typography.body.sm.copyWith(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: palette.ink,
                ),
              ),
            ),
          ),
          onPress: controller.bridgeReady
              ? () => showAccountDialog(context, controller)
              : null,
          prefix: prefixIcon,
          child: showName
              ? Flexible(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 5,
                    children: [
                      Flexible(
                        child: Text(
                          controller.accountName ?? label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (signedOut)
                        Container(
                          key: const ValueKey('account-ai-badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: aiBadgeBg,
                            border: Border.all(
                              color: aiBadgeBorder,
                              width: 0.8,
                            ),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 2,
                            children: [
                              AiSparkleIcon(
                                size: 10.5,
                                color: aiBadgeFg,
                              ),
                              Text(
                                'AI',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  height: 1.1,
                                  color: aiBadgeFg,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (controller.accountUser case final user?
                          when AccountBadges.hasIcons(user))
                        AccountBadges(
                          user: user,
                          showLevel: false,
                          iconSize: 14,
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ),
    );
  }
}

class _GitHubStarHint extends StatefulWidget {
  const _GitHubStarHint({
    required this.controller,
    required this.compact,
    this.mobile = false,
  });
  final AppController controller;
  final bool compact;
  final bool mobile;

  @override
  State<_GitHubStarHint> createState() => _GitHubStarHintState();
}

class _GitHubStarHintState extends State<_GitHubStarHint> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    const openLabel = '在 GitHub 为 KeyTao App 点 Star';
    final palette = AppPalette.of(context);
    final isDark = context.theme.colors.brightness == Brightness.dark;
    final background = _hovered
        ? Color.alphaBlend(
            palette.ink.withValues(alpha: .10),
            palette.controlSurface,
          )
        : palette.controlSurface;
    final foreground = ChromeAccent.readableOn(palette.ink, background);
    final starColor = isDark
        ? const Color(0xFFFFD54A)
        : const Color(0xFFD18E00);
    final mobile = widget.mobile;
    final buttonStyle = FButtonStyleDelta.delta(
      decoration: FVariants.all(const BoxDecoration()),
      contentStyle: FButtonContentStyleDelta.delta(
        constraints: mobile
            ? BoxConstraints(minWidth: widget.compact ? 28 : 32, minHeight: 28)
            : const BoxConstraints(minWidth: 36, minHeight: 32),
        spacing: mobile ? 4 : 6,
        padding: EdgeInsetsGeometryDelta.value(
          mobile
              ? EdgeInsets.symmetric(
                  horizontal: widget.compact ? 7 : 9,
                  vertical: 4,
                )
              : const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        ),
        textStyle: FVariants.all(
          context.theme.typography.body.sm.copyWith(
            fontSize: mobile ? 12 : 12.5,
            fontWeight: FontWeight.w500,
            height: 1.1,
            color: foreground,
          ),
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        decoration: BoxDecoration(
          color: background,
          border: Border.all(color: palette.hairline),
          borderRadius: BorderRadius.circular(999),
        ),
        child: FTooltip(
          tipBuilder: (_, _) => const Text(openLabel),
          child: FButton(
            variant: FButtonVariant.ghost,
            style: buttonStyle,
            mainAxisSize: MainAxisSize.min,
            semanticsLabel: openLabel,
            onPress: () => widget.controller.open(repositoryUrl),
            prefix: Icon(
              AppIcons.star,
              size: mobile ? 13 : 15,
              color: starColor,
            ),
            child: widget.compact
                ? const SizedBox.shrink()
                : Text(
                    mobile ? 'Star' : 'GitHub Star',
                    style: TextStyle(color: foreground),
                  ),
          ),
        ),
      ),
    );
  }
}
