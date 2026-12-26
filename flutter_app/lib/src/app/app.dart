import 'dart:async';

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../rust/api/types.dart';
import '../ui/color_picker.dart' show parseAccentColor;
import '../ui/dictionary_editor.dart';
import '../ui/menus.dart';
import '../ui/onboarding.dart';
import '../ui/package_schema_selection.dart';
import '../ui/shell.dart';
import '../ui/theme.dart';
import '../ui/user_words.dart';
import 'controller.dart';
import 'options.dart';

class ActiveSkinTheme extends StatefulWidget {
  const ActiveSkinTheme({
    super.key,
    required this.controller,
    required this.home,
  });
  final AppController controller;
  final Widget home;

  @override
  State<ActiveSkinTheme> createState() => _ActiveSkinThemeState();
}

class _ActiveSkinThemeState extends State<ActiveSkinTheme> {
  (ImeUiSettingsDto?, int)? _selection;
  Future<Map<String, dynamic>?>? _snapshot;

  Future<Map<String, dynamic>?> _readSkin(AppController controller) async {
    try {
      return await controller.getThemeEditor();
    } catch (error) {
      debugPrint('Could not read active skin: $error');
      return null;
    }
  }

  void _refresh() {
    final c = widget.controller;
    final selection = (c.uiSettings, c.skinRevision);
    if (selection == _selection) return;
    _selection = selection;
    setState(() {
      _snapshot = c.uiSettings == null ? null : _readSkin(c);
    });
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_refresh);
    _refresh();
  }

  @override
  void didUpdateWidget(ActiveSkinTheme oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller == oldWidget.controller) return;
    oldWidget.controller.removeListener(_refresh);
    widget.controller.addListener(_refresh);
    _selection = null;
    _refresh();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_refresh);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, dynamic>?>(
    future: _snapshot,
    builder: (context, snapshot) => KeyTaoTheme(
      platform: widget.controller.info.platform,
      home: widget.home,
      skin: _snapshot == null ? null : snapshot.data,
      accent: switch (widget.controller.uiSettings?.accentColor) {
        final color? => parseAccentColor(color),
        null => ChromeAccent.defaultColor,
      },
      scheme:
          widget.controller.uiSettings?.colorScheme ?? UiColorSchemeDto.auto,
    ),
  );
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

class _KeyTaoAppState extends State<KeyTaoApp> {
  late bool? _completed = widget.initialOnboarding?.completed;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onStartupChanged);
    _lifecycle = AppLifecycleListener(
      onResume: widget.controller.onResume,
      onHide: widget.controller.onPause,
      onPause: widget.controller.onPause,
      onDetach: widget.controller.onPause,
    );
  }

  void _onStartupChanged() {
    final c = widget.controller;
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
      setState(
        () => _completed = !androidSetupMissing && c.initialOnboardingCompleted!,
      );
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onStartupChanged);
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
    child: ActiveSkinTheme(
      controller: widget.controller,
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
                    ? AppShell(controller: widget.controller)
                    : OnboardingPage(
                        controller: widget.controller,
                        onFinished: () {
                          final c = widget.controller;
                          if (c.isMobile) c.selectPage(AppPage.input);
                          setState(() => _completed = true);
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
  const _AppActionPresenter({
    required this.controller,
    required this.child,
  });

  final AppController controller;
  final Widget child;

  @override
  State<_AppActionPresenter> createState() => _AppActionPresenterState();
}

class _AppActionPresenterState extends State<_AppActionPresenter> {
  static const _toastDuration = Duration(seconds: 4);
  bool _luaActionDialogOpen = false;
  final Set<Timer> _toastTimers = {};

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
    for (final timer in _toastTimers) {
      timer.cancel();
    }
    _toastTimers.clear();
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
        final toaster = FToaster.of(context);
        if (toaster.mounted) {
          var dismissed = false;
          Timer? fallbackTimer;
          late final FToasterEntry entry;
          entry = toaster.show(
            duration: _toastDuration,
            onDismiss: () {
              dismissed = true;
              fallbackTimer?.cancel();
              _toastTimers.remove(fallbackTimer);
            },
            builder: (_, toastEntry) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                if (!dismissed) toastEntry.dismiss();
              },
              child: FToast(title: Text(message)),
            ),
          );
          if (MediaQuery.accessibleNavigationOf(context) ||
              WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
                  .accessibleNavigation) {
            fallbackTimer = Timer(_toastDuration, () {
              _toastTimers.remove(fallbackTimer);
              if (mounted && !dismissed) entry.dismiss();
            });
            _toastTimers.add(fallbackTimer);
          }
        }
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
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
