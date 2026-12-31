import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show SynchronousFuture, ValueListenable;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FBuildContext, FTooltip;
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'cloud_sync_format.dart';
import 'components/components.dart';
import 'features/about/logs_page.dart';
import 'features/account/login.dart';
import 'features/search/app_search.dart' show showAppSearch;
import 'features/search/search_reveal.dart' show SearchHost, SearchReveal;
import 'menus.dart';
import 'shell_cover.dart';
import 'theme.dart' show AppSystemBars;

extension PageIcon on AppPage {
  String get heading => switch (this) {
    AppPage.input => '输入工作台',
    AppPage.skin => '皮肤与键盘',
    AppPage.ai => 'AI 智能服务',
    AppPage.about => '关于 KeyTao',
    _ => title,
  };

  /// Below an icon there is room for two characters.
  String get short => switch (this) {
    AppPage.market => '市场',
    AppPage.library => '词库',
    AppPage.ai => 'AI',
    AppPage.settings => '设置',
    _ => title,
  };

  IconData get icon => switch (this) {
    AppPage.input => AppIcons.keyboard,
    AppPage.scheme => AppIcons.download,
    AppPage.settings => AppIcons.settings,
    AppPage.skin => AppIcons.palette,
    AppPage.market => AppIcons.buildingStore,
    AppPage.library => AppIcons.books,
    AppPage.ai => AppIcons.sparkles,
    AppPage.about => AppIcons.infoCircle,
  };
}

/// Shows [page], also from a page that lies above the main ones. False when the
/// user stays there because of unsaved work, see [LeaveGuard].
Future<bool> goToPage(AppController controller, AppPage page) =>
    closeSubPages(controller).then((left) {
      if (left) controller.selectPage(page);
      return left;
    });

/// Opens a page above the main ones: 日志, 全部开源许可 and on a phone 关于.
/// [builder] returns a page with a back button.
/// Pass [listenable] to restrict rebuilds of the sub-page to a narrow slice
/// (or [const AlwaysStoppedAnimation(null)] when the sub-page manages its own
/// listener). When null, falls back to [controller].
Future<void> openSubPage(
  BuildContext context,
  AppController controller,
  WidgetBuilder builder, {
  Listenable? listenable,
}) => Navigator.of(
  context,
).push(_SubPageRoute(controller, builder, listenable: listenable));

/// Takes away what [openSubPage] opened, and nothing else: a dialog above
/// stays. Pages with unsaved work ask first, from the top one down, and one
/// "no" keeps all of them. Where there is none, they are gone at once.
Future<bool> closeSubPages(AppController controller) {
  if (controller.cloudProfileBlocking) return SynchronousFuture(false);
  final unsaved = _unsaved(controller);
  if (unsaved.isEmpty) {
    _removeSubPages(controller);
    return SynchronousFuture(true);
  }
  return _ask(unsaved).then((leave) {
    if (leave) _removeSubPages(controller);
    return leave;
  });
}

/// Whether the window may close. Cancels an active setup download and asks
/// about unsaved work.
Future<bool> mayCloseWindow(AppController controller) async {
  if (controller.setupInstalling && controller.canCancelDownload) {
    await controller.cancelDownload();
  }
  return _unsaved(controller).isEmpty ? true : closeSubPages(controller);
}

/// Dismisses dialogs (the way Escape/back would) and sub-pages above the shell
/// route. Waits when a dialog refuses dismissal (`barrierDismissible` is false
/// or `maybePop` returns false). Returns false if cancelled or a sub-page
/// [LeaveGuard] declines leaving.
Future<bool> clearRoutesAboveShell(
  BuildContext context,
  AppController controller, {
  required bool Function() shouldContinue,
}) async {
  final shellRoute = ModalRoute.of(context);
  while (shouldContinue()) {
    if (!context.mounted) return false;
    final navigator = Navigator.of(context, rootNavigator: true);
    Route<dynamic>? topRoute;
    navigator.popUntil((route) {
      topRoute = route;
      return true;
    });
    final route = topRoute;
    if (route == null || route == shellRoute || route.isFirst) {
      return shouldContinue();
    }
    if (route is _SubPageRoute) {
      final left = await closeSubPages(controller);
      if (!left || !shouldContinue()) return false;
      continue;
    }
    final blockingBarrier = route is ModalRoute && !route.barrierDismissible;
    if (blockingBarrier) {
      await route.popped;
      await Future<void>.microtask(() {});
      continue;
    }
    final blocksPop =
        route is ModalRoute &&
        route.popDisposition == RoutePopDisposition.doNotPop;
    await navigator.maybePop();
    if (!shouldContinue() || !context.mounted) return false;
    Route<dynamic>? afterPop;
    navigator.popUntil((r) {
      afterPop = r;
      return true;
    });
    if (blocksPop || afterPop == route) {
      await route.popped;
      await Future<void>.microtask(() {});
    }
  }
  return false;
}

List<_LeaveGuardState> _unsaved(AppController controller) => [
  for (final route in _SubPageRoute.open.reversed)
    if (route.app == controller && route.isActive)
      for (final guard in route.guards)
        if (guard.widget.dirty()) guard,
];

Future<bool> _ask(List<_LeaveGuardState> unsaved) async {
  for (final guard in unsaved) {
    if (guard.mounted && !await guard.ask()) return false;
  }
  return true;
}

void _removeSubPages(AppController controller) {
  for (final route in _SubPageRoute.open.toList()) {
    // A route that is being popped is still open for a moment.
    if (route.app != controller || !route.isActive) continue;
    if (route.isCurrent) {
      route.navigator!.pop();
    } else {
      route.navigator!.removeRoute(route);
    }
  }
}

/// Asks before the page it lies in is left with unsaved work, whatever the way:
/// the back button and gesture, the navigation, a shortcut, the window. In a
/// dialog it asks before that closes.
class LeaveGuard extends StatefulWidget {
  const LeaveGuard({
    super.key,
    required this.dirty,
    required this.ask,
    required this.child,
  });

  /// Whether leaving loses anything now. Called at the moment of leaving, also
  /// for a page that is covered and not built any more: read the State or the
  /// controller here, not a value of the last build.
  final bool Function() dirty;

  /// Asks, saves if the user wants it, and tells whether the page may go.
  final Future<bool> Function() ask;
  final Widget child;

  @override
  State<LeaveGuard> createState() => _LeaveGuardState();
}

class _LeaveGuardState extends State<LeaveGuard> {
  late final _entry = _LeaveEntry(this);
  ModalRoute<Object?>? _route;
  Future<bool>? _asking;

  /// One question at a time, also when two ways out ask together.
  Future<bool> ask() => _asking ??= _ask().whenComplete(() => _asking = null);

  /// Work that could not be saved is still there.
  Future<bool> _ask() async {
    try {
      return await widget.ask();
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(exception: error, stack: stack),
      );
      return false;
    }
  }

  Future<void> back() async {
    final route = _route;
    if (await ask() && mounted && route != null && route.isCurrent) {
      route.navigator!.pop();
    }
  }

  void _register(ModalRoute<Object?>? route) {
    if (route == _route) return;
    _route?.unregisterPopEntry(_entry);
    if (_route case final _SubPageRoute page) page.guards.remove(this);
    _route = route?..registerPopEntry(_entry);
    if (route case final _SubPageRoute page) page.guards.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _register(ModalRoute.of(context));
  }

  @override
  void dispose() {
    _register(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// A [PopScope] takes `canPop` from the last build. A text field changes
/// without one.
class _LeaveEntry extends PopEntry<Object?> implements ValueListenable<bool> {
  _LeaveEntry(this.guard);
  final _LeaveGuardState guard;

  @override
  ValueListenable<bool> get canPopNotifier => this;
  @override
  bool get value => !guard.widget.dirty();
  // Routes read the value when they need it.
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop) guard.back();
  }
}

class _SubPageRoute extends PageRoute<void>
    with MaterialRouteTransitionMixin<void> {
  _SubPageRoute(this.app, this.builder, {this.listenable});
  final AppController app;
  final WidgetBuilder builder;
  final Listenable? listenable;

  /// From the bottom to the top.
  static final open = <_SubPageRoute>[];

  final guards = <_LeaveGuardState>[];

  @override
  void install() {
    super.install();
    open.add(this);
  }

  @override
  void dispose() {
    open.remove(this);
    super.dispose();
  }

  /// A phone moves the page in. Next to a sidebar only its content changes,
  /// so nothing may move.
  bool get _moves =>
      !AppMotion.reduced(navigator!.context) &&
      WidthClass.of(navigator!.context) == WidthClass.compact;

  @override
  Duration get transitionDuration =>
      _moves ? super.transitionDuration : Duration.zero;
  @override
  Duration get reverseTransitionDuration =>
      _moves ? super.reverseTransitionDuration : Duration.zero;

  @override
  bool get maintainState => true;

  @override
  Widget buildContent(BuildContext context) {
    final target = listenable;
    final body = target == null
        ? ListenableBuilder(
            listenable: app,
            builder: (context, _) => builder(context),
          )
        : ListenableBuilder(
            listenable: target,
            builder: (context, _) => builder(context),
          );
    final page = CoveredPage(
      child: ShellFrame(controller: app, child: body),
    );
    // The shortcuts of the main pages end at their route. The macOS menu bar
    // belongs to the App.
    return app.info.platform == BridgePlatform.macOs
        ? page
        : AppMenus(platform: app.info.platform, controller: app, child: page);
  }
}

/// What surrounds a page: the light ground and the navigation, as a sidebar,
/// a rail or a floating bar after the width of the window.
class ShellFrame extends StatelessWidget {
  const ShellFrame({
    super.key,
    required this.controller,
    this.collapse,
    this.collapseMap,
    required this.child,
  });
  final AppController controller;

  /// Moves the bottom bar away while a phone page scrolls down. Null above
  /// the main pages: a phone shows no bar there.
  final ValueNotifier<double>? collapse;

  /// Per-page collapse map for main pages so switching pages does not rebuild
  /// the whole [ShellFrame].
  final Map<AppPage, ValueNotifier<double>>? collapseMap;
  final Widget child;

  static const _bar = 64.0, _barGap = AppSpace.s12;

  @override
  Widget build(BuildContext context) {
    final compact = WidthClass.of(context) == WidthClass.compact;
    final media = MediaQuery.of(context);
    final safe = media.viewPadding.bottom;
    final main = collapse != null || collapseMap != null;
    final showBottom = compact && main;
    final reveal = SearchReveal.of(controller);
    if (main) reveal.attachRootContext(context);
    return SearchHost(
      reveal: reveal,
      child: _SearchShortcut(
        controller: controller,
        child: AppSystemBars(
          child: IconTheme(
            data: context.theme.style.iconStyle,
            child: AmbientGround(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Tab goes through one after the other, not line by line.
                  if (!compact)
                    FocusTraversalGroup(child: _SideNavigation(controller)),
                  Expanded(
                    key: const ValueKey('shell-page'),
                    child: FocusTraversalGroup(
                      child: Stack(
                        children: [
                          MediaQuery(
                            data: media.copyWith(
                              padding: media.padding.copyWith(
                                left: compact ? null : 0,
                                bottom:
                                    safe +
                                    (!showBottom ? 0 : _bar + _barGap),
                              ),
                            ),
                            child: _StartupFailureHost(
                              controller: controller,
                              main: main,
                              child: child,
                            ),
                          ),
                          if (showBottom && media.viewInsets.bottom == 0)
                            if (collapseMap case final map?)
                              ValueListenableBuilder<AppPage>(
                                valueListenable: controller.activePageChanges,
                                builder: (context, page, _) =>
                                    _bottom(map[page]!, safe),
                              )
                            else
                              _bottom(collapse!, safe),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _bottom(ValueNotifier<double> collapse, double safe) => Positioned(
    left: 0,
    right: 0,
    bottom: 0,
    height: 112 + safe,
    child: ValueListenableBuilder(
      valueListenable: collapse,
      builder: (context, away, bar) => Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: Opacity(
                opacity: 1 - away,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: AppPalette.of(context).fade,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: AppSpace.s16,
            right: AppSpace.s16,
            bottom: safe + _barGap - (96 + safe) * away,
            height: _bar,
            child: ExcludeSemantics(excluding: away == 1, child: bar!),
          ),
        ],
      ),
      // The keyboard focus brings the bar back.
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (inside) {
          if (inside) collapse.value = 0;
        },
        child: ToastDock(
          gap: AppSpace.s16,
          child: Builder(
            builder: (context) => GlassSurface(
              radius: AppRadius.xl,
              border: AppPalette.of(context).edge,
              raised: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.s4),
                child: _NavigationItems(controller, _NavigationLook.bar),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _StartupFailureHost extends StatefulWidget {
  const _StartupFailureHost({
    required this.controller,
    required this.main,
    required this.child,
  });

  final AppController controller;
  final bool main;
  final Widget child;

  @override
  State<_StartupFailureHost> createState() => _StartupFailureHostState();
}

class _StartupFailureHostState extends State<_StartupFailureHost> {
  String? _shownError;
  int? _shownReminder;

  String? _computeError() =>
      widget.main && widget.controller.activePage == AppPage.input
      ? null
      : widget.controller.startupError;

  int? _computeReminder() {
    final c = widget.controller;
    if (!widget.main ||
        c.accountUser != null ||
        c.onboardingBlocking ||
        c.startupError != null) {
      return null;
    }
    final step = c.inputMemoryReminder;
    return step != null && step > 0 ? step : null;
  }

  @override
  void initState() {
    super.initState();
    _shownError = _computeError();
    _shownReminder = _computeReminder();
    widget.controller.addListener(_sync);
    widget.controller.activePageChanges.addListener(_sync);
  }

  @override
  void didUpdateWidget(covariant _StartupFailureHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sync);
      oldWidget.controller.activePageChanges.removeListener(_sync);
      widget.controller.addListener(_sync);
      widget.controller.activePageChanges.addListener(_sync);
    }
    _shownError = _computeError();
    _shownReminder = _computeReminder();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    widget.controller.activePageChanges.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    final nextError = _computeError();
    final nextReminder = _computeReminder();
    if ((nextError == _shownError && nextReminder == _shownReminder) ||
        !mounted) {
      return;
    }
    setState(() {
      _shownError = nextError;
      _shownReminder = nextReminder;
    });
  }

  @override
  Widget build(BuildContext context) => _StartupFailure(
    widget.controller,
    hidden: widget.main && widget.controller.activePage == AppPage.input,
    reminderStep: _shownReminder,
    child: widget.child,
  );
}

/// Says above any page that the App did not start, or shows the signed-out
/// input memory reminder once at the top of the shell.
class _StartupFailure extends StatelessWidget {
  const _StartupFailure(
    this.controller, {
    required this.hidden,
    required this.reminderStep,
    required this.child,
  });
  final AppController controller;

  /// 输入 shows startup failure among its other states.
  final bool hidden;
  final int? reminderStep;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final error = hidden ? null : controller.startupError;
    final reminder = error == null ? reminderStep : null;
    final hasBanner = error != null || reminder != null;
    final margin = WidthClass.of(context).margin;
    return Column(
      children: [
        if (error != null)
          SafeArea(
            bottom: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(margin, AppSpace.s16, margin, 0),
              child: NoticeBanner(
                tone: Tone.error,
                title: '启动失败',
                actions: [
                  AppButton(
                    '重试启动',
                    icon: AppIcons.refresh,
                    onPress: controller.retryStartup,
                  ),
                ],
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 160),
                  child: SingleChildScrollView(
                    primary: false,
                    child: SelectionArea(
                      child: Text(error, style: AppType.body),
                    ),
                  ),
                ),
              ),
            ),
          )
        else if (reminder != null)
          SafeArea(
            bottom: false,
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: AppWidth.page + margin * 2,
                ),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(margin, AppSpace.s12, margin, 0),
                  child: _InputMemoryReminderBanner(
                    step: reminder,
                    canLogin: controller.bridgeReady,
                    onLogin: () => showAccountDialog(context, controller),
                    onDismiss: () => unawaited(
                      controller.dismissInputMemoryReminder(reminder),
                    ),
                  ),
                ),
              ),
            ),
          ),
        // The key keeps the page while the banner comes and goes.
        Expanded(
          key: const ValueKey('shell-content'),
          child: MediaQuery.removePadding(
            context: context,
            removeTop: hasBanner,
            child: child,
          ),
        ),
      ],
    );
  }
}

/// Warm shell-level reminder shown once at the top when signed out with enough
/// local input memory entries.
class _InputMemoryReminderBanner extends StatelessWidget {
  const _InputMemoryReminderBanner({
    required this.step,
    required this.canLogin,
    required this.onLogin,
    required this.onDismiss,
  });

  final int step;
  final bool canLogin;
  final VoidCallback onLogin;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final title = '输入记忆词条已有 ${formatCommaInt(step)} 条，还没有同步';
    const description = '卸载后会丢失，登录账号即可同步保存。';
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s2,
      children: [
        Text(title, style: AppType.strong),
        const Text(description, style: AppType.body),
      ],
    );
    final controls = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: AppSpace.s8,
      children: [
        AppButton(
          '登录同步',
          key: const ValueKey('input-memory-reminder-login'),
          rank: ButtonRank.primary,
          onPress: canLogin ? onLogin : null,
        ),
        AppIconButton(
          AppIcons.x,
          key: const ValueKey('input-memory-reminder-dismiss'),
          label: '关闭提示',
          color: palette.ink,
          onPress: onDismiss,
        ),
      ],
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        key: const ValueKey('input-memory-reminder-banner'),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s12,
        ),
        decoration: AppDecoration(
          color: palette.warningSoft,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: PaletteScope(
          palette: palette.onTint,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
              if (constraints.maxWidth >= 460 * scale) {
                return Row(
                  spacing: AppSpace.s16,
                  children: [
                    Expanded(child: text),
                    controls,
                  ],
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s12,
                children: [
                  text,
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: controls,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

enum _NavigationLook { bar, rail, sidebar }

class _SideNavigation extends StatelessWidget {
  const _SideNavigation(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final palette = AppPalette.of(context);
    final wide = WidthClass.of(context) >= WidthClass.expanded;
    // Only the ground lies behind it: a plain translucent fill is enough.
    return Container(
      width: (wide ? 200 : 72) + MediaQuery.paddingOf(context).left,
      decoration: BoxDecoration(
        color: palette.surfaceFill,
        border: Border(right: BorderSide(color: palette.line)),
      ),
      child: PaletteScope(
        palette: palette.onGlass,
        child: SafeArea(
          right: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: ListView(
                  primary: false,
                  padding: EdgeInsets.zero,
                  children: [
                    SizedBox(
                      height: 72,
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: wide ? AppSpace.s24 : 0,
                        ),
                        child: Row(
                          mainAxisAlignment: wide
                              ? MainAxisAlignment.start
                              : MainAxisAlignment.center,
                          spacing: AppSpace.s8,
                          children: [
                            const AppLogo(size: 32),
                            if (wide)
                              const Flexible(
                                child: Text(
                                  'KeyTao',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.title,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    _SearchEntry(controller: controller, wide: wide),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: wide ? AppSpace.s12 : AppSpace.s8,
                      ),
                      child: _NavigationItems(
                        controller,
                        wide ? _NavigationLook.sidebar : _NavigationLook.rail,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: wide ? AppSpace.s12 : AppSpace.s4,
                  vertical: AppSpace.s12,
                ),
                child: Column(
                  crossAxisAlignment: wide
                      ? CrossAxisAlignment.stretch
                      : CrossAxisAlignment.center,
                  spacing: AppSpace.s4,
                  children: [_logs(context, wide), _account(context, wide)],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _logs(BuildContext context, bool wide) {
    final label = AppStrings.operationLogCount(controller.operationLogCount);
    return _FootButton(
      key: const ValueKey('open-logs'),
      icon: AppIcons.fileDescription,
      label: label,
      text: wide ? label : null,
      onPress: () => openLogs(context, controller),
    );
  }

  Widget _account(BuildContext context, bool wide) {
    final user = controller.accountUser;
    return _FootButton(
      icon: AppIcons.user,
      label: accountLabel(controller),
      text: wide
          ? controller.accountName ?? (user == null ? '账号' : '我的')
          : null,
      badge: user != null || wide ? null : const AccountAiDot(),
      onPress: () => showAccountDialog(context, controller),
      trailing: user == null
          ? const StatusBadge(
              'AI',
              key: ValueKey('account-ai-badge'),
              tone: Tone.accent,
              icon: AppIcons.sparkles,
            )
          : AccountBadges.hasIcons(user)
          ? AccountBadges(user: user, showLevel: false, iconSize: 14)
          : null,
    );
  }
}

/// The name of every button that opens the account.
String accountLabel(AppController controller) =>
    controller.accountUser == null ? '注册登录体验 AI 功能与云端同步' : '我的';

/// Field-like search trigger under the sidebar logo, or a centered icon button
/// in the narrow rail.
class _SearchEntry extends StatelessWidget {
  const _SearchEntry({required this.controller, required this.wide});
  final AppController controller;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final shortcut = controller.info.platform == BridgePlatform.macOs
        ? '⌘K'
        : 'Ctrl K';
    final label = '搜索（$shortcut）';
    void open() => showAppSearch(context, controller);
    if (!wide) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpace.s8,
          0,
          AppSpace.s8,
          AppSpace.s8,
        ),
        child: Center(
          child: FTooltip(
            tipBuilder: (_, _) => Text(label),
            child: Pressable(
              key: const ValueKey('rail-search-button'),
              label: label,
              radius: AppRadius.sm,
              onPress: open,
              builder: (context, state) {
                final ink = state == PressState.idle
                    ? palette.muted
                    : palette.ink;
                return Container(
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: AppDecoration(
                    color: switch (state) {
                      PressState.hovered => palette.hover,
                      PressState.pressed => palette.control,
                      _ => null,
                    },
                    radius: AppRadius.sm,
                  ),
                  child: Icon(
                    AppIcons.search,
                    size: AppIconSize.normal,
                    color: ink,
                  ),
                );
              },
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.s12,
        0,
        AppSpace.s12,
        AppSpace.s12,
      ),
      child: Pressable(
        key: const ValueKey('sidebar-search-button'),
        label: label,
        radius: AppRadius.sm,
        bounce: false,
        onPress: open,
        builder: (context, state) {
          final hovered =
              state == PressState.hovered || state == PressState.pressed;
          final ink = hovered ? palette.ink : palette.muted;
          return Container(
            height: 32,
            padding: const EdgeInsets.fromLTRB(
              AppSpace.s12,
              0,
              AppSpace.s8,
              0,
            ),
            decoration: AppDecoration(
              color: hovered ? palette.surfaceFill : palette.fieldFill,
              border: hovered ? palette.controlBorder : palette.line,
              radius: AppRadius.sm,
            ),
            child: Row(
              spacing: AppSpace.s8,
              children: [
                Icon(AppIcons.search, size: AppIconSize.small, color: ink),
                Expanded(
                  child: Text(
                    '搜索',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.body.copyWith(color: ink),
                  ),
                ),
                Text(
                  shortcut,
                  style: AppType.caption.copyWith(color: palette.muted),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Global ⌘K (macOS) / Ctrl+K (Windows, Linux) shortcut for App search.
/// Inactive while a dialog/modal is above this route or while an IME composes.
class _SearchShortcut extends StatefulWidget {
  const _SearchShortcut({required this.controller, required this.child});
  final AppController controller;
  final Widget child;

  @override
  State<_SearchShortcut> createState() => _SearchShortcutState();
}

class _SearchShortcutState extends State<_SearchShortcut> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _isComposing() {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    final editable = focusContext.findAncestorStateOfType<EditableTextState>();
    return editable?.currentTextEditingValue.composing.isValid == true;
  }

  bool _onKey(KeyEvent event) {
    if (!mounted || event is! KeyDownEvent) return false;
    final platform = widget.controller.info.platform;
    if (platform == BridgePlatform.android || platform == BridgePlatform.ios) {
      return false;
    }
    if (event.logicalKey != LogicalKeyboardKey.keyK) return false;
    final kb = HardwareKeyboard.instance;
    final mac = platform == BridgePlatform.macOs;
    final rightModifier = mac
        ? kb.isMetaPressed && !kb.isControlPressed
        : kb.isControlPressed && !kb.isMetaPressed;
    if (!rightModifier || kb.isAltPressed || kb.isShiftPressed) return false;
    if (ModalRoute.isCurrentOf(context) != true) return false;
    if (_isComposing()) return false;
    showAppSearch(context, widget.controller);
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Tells people without an account what it is good for.
class AccountAiDot extends StatelessWidget {
  const AccountAiDot() : super(key: const ValueKey('account-ai-badge'));

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      width: 16,
      height: 16,
      alignment: Alignment.center,
      decoration: AppDecoration(
        gradient: palette.softFill,
        radius: AppRadius.full,
      ),
      child: Icon(AppIcons.sparkles, size: 12, color: palette.onAccentSoft),
    );
  }
}

/// 日志 and 账号 below the navigation: a line in the sidebar, an icon in the
/// rail.
class _FootButton extends StatelessWidget {
  const _FootButton({
    super.key,
    required this.icon,
    required this.label,
    required this.text,
    this.badge,
    this.trailing,
    required this.onPress,
  });
  final IconData icon;
  final String label;

  /// Null in the rail.
  final String? text;
  final Widget? badge, trailing;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final size = math.max(40.0, density.control);
    return FTooltip(
      tipBuilder: (context, _) => Text(label),
      child: Pressable(
        label: label,
        radius: density.controlRadius,
        onPress: onPress,
        builder: (context, state) {
          final ink = state == PressState.disabled
              ? palette.unselected
              : state == PressState.idle
              ? palette.muted
              : palette.ink;
          final symbol = Icon(icon, size: AppIconSize.normal, color: ink);
          return Container(
            width: text == null ? size : null,
            height: size,
            decoration: AppDecoration(
              color: switch (state) {
                PressState.hovered => palette.hover,
                PressState.pressed => palette.control,
                _ => null,
              },
              radius: density.controlRadius,
            ),
            child: text == null
                ? Stack(
                    children: [
                      Center(child: symbol),
                      if (badge case final badge?)
                        Positioned(top: 2, right: 2, child: badge),
                    ],
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpace.s12,
                    ),
                    child: Row(
                      spacing: AppSpace.s12,
                      children: [
                        symbol,
                        Expanded(
                          child: Text(
                            text!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.body.copyWith(color: ink),
                          ),
                        ),
                        ?trailing,
                      ],
                    ),
                  ),
          );
        },
      ),
    );
  }
}

/// The main pages, with one mark that travels to the chosen one.
class _NavigationItems extends StatelessWidget {
  const _NavigationItems(this.controller, this.look);
  final AppController controller;
  final _NavigationLook look;

  /// Height of an item below another one.
  double get _height => look == _NavigationLook.rail ? 56 : 40;
  double get _radius => switch (look) {
    // Parallel to the frame of the bar, 4 further in.
    _NavigationLook.bar => AppRadius.xl - AppSpace.s4,
    _NavigationLook.rail => AppRadius.md,
    _NavigationLook.sidebar => AppRadius.sm,
  };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([controller, controller.activePageChanges]),
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final pages = controller.visiblePages;
    final active = pages.indexOf(controller.activePage);
    final bar = look == _NavigationLook.bar;
    final items = [
      for (final page in pages)
        KeyedSubtree(
          key: ValueKey('nav-${page.id}'),
          child: _item(context, page),
        ),
    ];
    return Semantics(
      key: bar ? null : const ValueKey('desktop-navigation'),
      container: true,
      explicitChildNodes: true,
      role: SemanticsRole.tabBar,
      label: '主导航',
      // The bars have a fixed size: larger text would be cut off.
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.3,
        child: LayoutBuilder(
          builder: (context, box) {
            final width = box.maxWidth / pages.length;
            return Stack(
              children: [
                if (active >= 0)
                  AnimatedPositioned(
                    duration: AppMotion.of(context, AppMotion.mid),
                    curve: AppMotion.settle,
                    left: bar ? width * active : 0,
                    width: bar ? width : box.maxWidth,
                    top: bar ? AppSpace.s4 : active * (_height + AppSpace.s4),
                    bottom: bar ? AppSpace.s4 : null,
                    height: bar ? null : _height,
                    child: _mark(context),
                  ),
                if (bar)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final item in items) Expanded(child: item)],
                  )
                else
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpace.s4,
                    children: items,
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _mark(BuildContext context) {
    final palette = AppPalette.of(context);
    return DecoratedBox(
      key: const ValueKey('nav-active-mark'),
      decoration: AppDecoration(
        gradient: palette.softFill,
        highlight: palette.highlight,
        radius: _radius,
      ),
      child: look != _NavigationLook.sidebar
          ? null
          : const Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 4,
                height: 16,
                child: DecoratedBox(
                  decoration: AppDecoration(
                    gradient: AppPalette.accentFill,
                    radius: AppRadius.full,
                  ),
                ),
              ),
            ),
    );
  }

  /// What the dot on the icon of [page] stands for.
  String? _note(AppPage page) => switch (page) {
    AppPage.input when controller.hasSchemeUpdates => AppStrings.checkUpdate,
    AppPage.ai => controller.aiQuotaNotice?.title,
    _ => null,
  };

  Widget _item(BuildContext context, AppPage page) {
    final palette = AppPalette.of(context);
    final on = controller.activePage == page;
    final note = _note(page);
    final sidebar = look == _NavigationLook.sidebar;
    return Pressable(
      label: [page.heading, ?note].join('，'),
      button: false,
      role: SemanticsRole.tab,
      selected: on,
      radius: _radius,
      ringInside: true,
      bounce: false,
      onPress: () {
        FocusScope.of(context).unfocus();
        goToPage(controller, page);
      },
      builder: (context, state) {
        final hovered = !on && state != PressState.idle;
        final ink = on || hovered ? palette.ink : palette.muted;
        final color = on ? palette.accentUi : ink;
        final size = look == _NavigationLook.bar
            ? AppIconSize.large
            : AppIconSize.normal;
        final symbol = Stack(
          clipBehavior: Clip.none,
          children: [
            Icon(page.icon, size: size, color: color),
            if (note != null)
              Positioned(
                top: -2,
                right: -4,
                child: Container(
                  key: ValueKey(
                    page == AppPage.ai
                        ? 'ai-quota-exhausted-indicator'
                        : 'scheme-update-indicator',
                  ),
                  width: 8,
                  height: 8,
                  decoration: AppDecoration(
                    color: page == AppPage.ai
                        ? palette.warning
                        : palette.accentUi,
                    radius: AppRadius.full,
                  ),
                ),
              ),
          ],
        );
        final text = Text(
          sidebar ? page.heading : page.short,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: (sidebar ? AppType.body : AppType.caption).copyWith(
            color: ink,
            fontWeight: on ? FontWeight.w600 : null,
          ),
        );
        return Container(
          height: look == _NavigationLook.bar ? null : _height,
          padding: sidebar
              ? const EdgeInsets.symmetric(horizontal: AppSpace.s12)
              : null,
          decoration: AppDecoration(
            color: hovered && look != _NavigationLook.bar
                ? palette.hover
                : null,
            radius: _radius,
          ),
          child: sidebar
              ? Row(
                  spacing: AppSpace.s12,
                  children: [
                    symbol,
                    Expanded(child: text),
                  ],
                )
              : Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: AppSpace.s4,
                  children: [symbol, text],
                ),
        );
      },
    );
  }
}
