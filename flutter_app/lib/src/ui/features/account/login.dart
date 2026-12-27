import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'account_pane.dart';

export 'account_badges.dart';

Future<void>? _activeAccountDialog;
NavigatorState? _activeAccountNavigator;
ModalRoute<dynamic>? _activeAccountRoute;

/// Closes the active login / 我的 dialog route only, leaving any route above
/// or below it untouched.
void closeAccountDialogIfOpen() {
  final navigator = _activeAccountNavigator;
  final route = _activeAccountRoute;
  if (navigator == null ||
      !navigator.mounted ||
      route == null ||
      !route.isActive) {
    return;
  }
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

/// Opens the login or, with an account, 我的. The one turns into the other.
///
/// When [onSignedIn] is provided and the user signs in, the dialog closes
/// its own route only instead of switching to 我的 and runs [onSignedIn]
/// afterwards. Closing without signing in does nothing.
Future<void> showAccountDialog(
  BuildContext context,
  AppController controller, {
  String? initialUsername,
  VoidCallback? onSignedIn,
}) async {
  await controller.reloadAccountSession(checkSchemeProfile: false);
  if (!context.mounted) return;
  if (controller.accountUser != null) {
    unawaited(controller.refreshAiEntitlement());
    if (onSignedIn != null) {
      onSignedIn();
      return;
    }
  }
  if (_activeAccountDialog case final active?
      when _activeAccountNavigator?.mounted == true &&
          (_activeAccountRoute?.isActive ?? true)) {
    return active;
  }
  controller.accountError = null;
  FocusManager.instance.primaryFocus?.unfocus();
  final navigator = Navigator.of(context);
  var signedIn = false;
  ModalRoute<dynamic>? ownRoute;
  final result = showAppDialog<void>(
    context,
    builder: (dialogContext) => ListenableBuilder(
      listenable: controller,
      builder: (_, _) {
        final route = ModalRoute.of(dialogContext);
        if (route != null) {
          ownRoute = route;
          if (identical(_activeAccountNavigator, navigator)) {
            _activeAccountRoute = route;
          }
        }
        if (controller.accountUser != null) {
          if (onSignedIn != null) {
            if (!signedIn && route != null && route.isActive) {
              signedIn = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!navigator.mounted || !route.isActive) return;
                if (route.isCurrent) {
                  navigator.pop();
                } else {
                  navigator.removeRoute(route);
                }
              });
            }
            return const SizedBox.shrink();
          }
          return AccountPane(controller: controller);
        }
        return _LoginPane(
          controller: controller,
          initialUsername: initialUsername ?? '',
        );
      },
    ),
  );
  _activeAccountDialog = result;
  _activeAccountNavigator = navigator;
  _activeAccountRoute = ownRoute;
  try {
    await result;
  } finally {
    if (identical(_activeAccountDialog, result)) {
      _activeAccountDialog = null;
      _activeAccountNavigator = null;
      _activeAccountRoute = null;
    }
  }
  if (signedIn && controller.accountUser != null) {
    onSignedIn?.call();
  }
}

class _LoginPane extends StatefulWidget {
  const _LoginPane({required this.controller, required this.initialUsername});
  final AppController controller;
  final String initialUsername;

  @override
  State<_LoginPane> createState() => _LoginPaneState();
}

class _LoginPaneState extends State<_LoginPane> {
  late final _name = TextEditingController(text: widget.initialUsername);
  final _password = TextEditingController();
  final _nameFocus = FocusNode();
  final _error = GlobalKey();
  late bool _form = widget.initialUsername.isNotEmpty;
  bool _visible = false;

  @override
  void dispose() {
    _name.dispose();
    _password.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (widget.controller.loggingIn) return;
    if (await widget.controller.login(_name.text, _password.text)) {
      FocusManager.instance.primaryFocus?.unfocus();
      return;
    }
    // The fields may fill what the keyboard leaves.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final error = _error.currentContext;
      if (error != null && error.mounted) {
        unawaited(
          Scrollable.ensureVisible(
            error,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    });
  }

  Future<void> _browserAuth({required bool register}) async {
    if (widget.controller.loggingIn) return;
    await widget.controller.startBrowserAuth(register: register);
  }

  void _toggleForm() {
    setState(() => _form = !_form);
    if (!_form) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _nameFocus.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final busy = c.loggingIn;
    return PopScope(
      canPop: !busy,
      child: DialogPane(
        title: AppStrings.login,
        actions: [
          AppButton(
            AppStrings.cancel,
            onPress: busy ? null : () => Navigator.pop(context),
          ),
          if (_form)
            AppButton(
              busy ? AppStrings.loggingIn : AppStrings.login,
              rank: ButtonRank.primary,
              busy: busy,
              onPress: busy ? null : _submit,
            ),
        ],
        child: AutofillGroup(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              const _Promise(key: ValueKey('login-ai-prompt')),
              _browser(context),
              if (c.browserAuthPending)
                _Note(
                  '已在系统浏览器中打开授权页，完成登录后点击「授权并登录 KeyTao App」即可自动切回。',
                  color: palette.accentText,
                  leading: Spinner(
                    size: AppIconSize.normal,
                    color: palette.accentText,
                  ),
                ),
              Divider(height: 1, color: palette.line),
              _passwordForm(context),
              if (busy) const AppProgress(label: AppStrings.loggingIn),
              if (c.accountError case final error?)
                _Note(
                  key: _error,
                  error,
                  color: palette.error,
                  leading: Icon(
                    AppIcons.alertCircle,
                    size: AppIconSize.normal,
                    color: palette.error,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _browser(BuildContext context) {
    final busy = widget.controller.loggingIn;
    final phone = WidthClass.of(context) == WidthClass.compact;
    return ActionBar(
      children: [
        AppButton(
          '通过浏览器登录（推荐）',
          key: const ValueKey('login-browser-button'),
          icon: AppIcons.world,
          block: phone,
          rank: _form ? ButtonRank.secondary : ButtonRank.primary,
          onPress: busy ? null : () => _browserAuth(register: false),
        ),
        AppButton(
          '浏览器注册新账号',
          key: const ValueKey('login-register-button'),
          icon: AppIcons.userPlus,
          block: phone,
          onPress: busy ? null : () => _browserAuth(register: true),
        ),
      ],
    );
  }

  Widget _passwordForm(BuildContext context) {
    final busy = widget.controller.loggingIn;
    final touch = AppDensity.of(context).isTouch;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          // The text starts where the fields do.
          child: Transform.translate(
            offset: Offset(touch ? -AppSpace.s16 : -AppSpace.s12, 0),
            child: AppButton(
              _form ? '收起账号密码直接登录' : '或使用账号密码直接登录',
              rank: ButtonRank.ghost,
              iconEnd: _form ? AppIcons.chevronUp : AppIcons.chevronDown,
              onPress: busy ? null : _toggleForm,
            ),
          ),
        ),
        if (_form) ...[
          AppTextField(
            label: AppStrings.username,
            controller: _name,
            focusNode: _nameFocus,
            enabled: !busy,
            autofillHints: const [AutofillHints.username],
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          AppTextField(
            label: AppStrings.password,
            controller: _password,
            enabled: !busy,
            obscure: !_visible,
            autofocus: widget.initialUsername.isNotEmpty,
            autofillHints: const [AutofillHints.password],
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            trailing: AppIconButton(
              _visible ? AppIcons.eyeOff : AppIcons.eye,
              label: _visible ? '隐藏密码' : '显示密码',
              onPress: () => setState(() => _visible = !_visible),
            ),
          ),
        ],
      ],
    );
  }
}

/// What an account is good for.
class _Promise extends StatelessWidget {
  const _Promise({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s12,
      children: [
        const IconTile.icon(AppIcons.sparkles),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('注册登录体验 AI 功能', style: AppType.strong),
              Text(
                '解锁云端智能联想、上下文纠错、文本润色翻译，以及多端词库与方案同步；新账号登录可免费试用。',
                style: AppType.body.copyWith(color: palette.muted),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// A line that tells what became of the login.
class _Note extends StatelessWidget {
  const _Note(
    this.text, {
    super.key,
    required this.color,
    required this.leading,
  });
  final String text;
  final Color color;
  final Widget leading;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: AppSpace.s8,
    children: [
      leading,
      Expanded(
        child: Semantics(
          liveRegion: true,
          child: SelectionArea(
            child: Text(text, style: AppType.body.copyWith(color: color)),
          ),
        ),
      ),
    ],
  );
}
