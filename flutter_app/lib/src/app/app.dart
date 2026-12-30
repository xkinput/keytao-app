import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';

import '../platform/window_actions.dart';
import '../rust/api/types.dart';
import '../ui/components/components.dart' show showToast;
import '../ui/features/input/schema_selection.dart';
import '../ui/features/library/dictionary_page.dart';
import '../ui/features/library/quick_add.dart';
import '../ui/menus.dart';
import '../ui/features/onboarding/onboarding_page.dart';
import '../ui/shell.dart';
import '../ui/shell_frame.dart' show mayCloseWindow;
import '../ui/theme.dart';
import 'controller.dart';
import 'options.dart';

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

class _KeyTaoAppState extends State<KeyTaoApp> {
  late bool? _completed = widget.initialOnboarding?.completed;
  late UiColorSchemeDto _scheme = _currentScheme;
  late final AppLifecycleListener _lifecycle;

  bool get _onboardingBlocking =>
      widget.controller.hasOnboarding &&
      _completed != true &&
      (widget.controller.isAndroid || widget.controller.migrationError == null);

  @override
  void initState() {
    super.initState();
    widget.controller.setOnboardingBlocking(_onboardingBlocking);
    widget.controller.navigationListenable.addListener(_onStartupChanged);
    widget.controller.themeSchemeListenable.addListener(_onStartupChanged);
    _lifecycle = AppLifecycleListener(
      onResume: widget.controller.onResume,
      onHide: widget.controller.onPause,
      onPause: widget.controller.onPause,
      onDetach: widget.controller.onPause,
      onExitRequested: () async =>
          await _mayClose() ? AppExitResponse.exit : AppExitResponse.cancel,
    );
    mayCloseCurrentWindow = _mayClose;
  }

  @override
  void didUpdateWidget(covariant KeyTaoApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.navigationListenable.removeListener(
        _onStartupChanged,
      );
      oldWidget.controller.themeSchemeListenable.removeListener(
        _onStartupChanged,
      );
      oldWidget.controller.setOnboardingBlocking(false);
      widget.controller.navigationListenable.addListener(_onStartupChanged);
      widget.controller.themeSchemeListenable.addListener(_onStartupChanged);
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
    widget.controller.navigationListenable.removeListener(_onStartupChanged);
    widget.controller.themeSchemeListenable.removeListener(_onStartupChanged);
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
    widget.controller.actionsListenable.addListener(_onChanged);
    _onChanged();
  }

  @override
  void didUpdateWidget(covariant _AppActionPresenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.actionsListenable.removeListener(_onChanged);
      widget.controller.actionsListenable.addListener(_onChanged);
      _onChanged();
    }
  }

  @override
  void dispose() {
    widget.controller.actionsListenable.removeListener(_onChanged);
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
