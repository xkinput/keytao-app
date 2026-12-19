import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart' show keytaoWordPlatformUrl;
import '../app/strings.dart';
import '../rust/api/core.dart' as core;
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'ai_subscription_dialog.dart';
import 'theme.dart';
import 'widgets.dart';

Future<void>? _activeAccountDialog;

Future<void> showAccountDialog(
  BuildContext context,
  AppController controller, {
  String? initialUsername,
}) async {
  await controller.reloadAccountSession(checkSchemeProfile: false);
  if (!context.mounted) return;
  if (_activeAccountDialog case final active?) return active;
  controller.accountError = null;
  FocusManager.instance.primaryFocus?.unfocus();
  final result = showFDialog<void>(
    context: context,
    builder: (_, _, animation) => _LoginDialog(
      controller: controller,
      animation: animation,
      initialUsername: initialUsername,
    ),
  );
  _activeAccountDialog = result;
  try {
    return await result;
  } finally {
    _activeAccountDialog = null;
  }
}

class _LoginDialog extends StatefulWidget {
  const _LoginDialog({
    required this.controller,
    required this.animation,
    this.initialUsername,
  });
  final AppController controller;
  final Animation<double> animation;
  final String? initialUsername;

  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  late final _name = TextEditingController(text: widget.initialUsername ?? '');
  final _password = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (widget.controller.loggingIn) return;
    final success = await widget.controller.login(_name.text, _password.text);
    if (mounted && success) {
      _password.clear();
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _register() {
    if (widget.controller.loggingIn) return;
    Navigator.pop(context);
    unawaited(widget.controller.open('$keytaoWordPlatformUrl/register?from=app'));
  }

  Future<void> _logout() async {
    await widget.controller.logout();
    if (mounted && widget.controller.accountUser == null) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      if (c.accountUser case final user?) {
        return AppDialog(
          title: '我的',
          animation: widget.animation,
          actions: [
            ActionButton(
              '退出登录',
              onPress: c.busyOutsideDeployment || c.loggingIn ? null : _logout,
            ),
            ActionButton(
              AppStrings.close,
              onPress: () => Navigator.pop(context),
            ),
          ],
          child: SizedBox(
            width: 360,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 14,
              children: [
                ValueRow(
                  user.nickname == null ? '账号' : '昵称',
                  c.accountName ?? '未设置',
                  trailing: AccountBadges.hasAny(user)
                      ? AccountBadges(user: user)
                      : null,
                ),
                AiCurrentPlanCard(controller: c),
                _AccountStats(key: ValueKey(user.id), controller: c),
              ],
            ),
          ),
        );
      }
      final palette = AppPalette.of(context);
      final accent = ChromeAccent.of(context);
      final isDark = context.theme.colors.brightness == Brightness.dark;
      final promptBg = Color.alphaBlend(
        accent.withValues(alpha: isDark ? 0.14 : 0.08),
        palette.surface,
      );
      final promptIconBg = Color.alphaBlend(
        accent.withValues(alpha: isDark ? 0.24 : 0.14),
        palette.surface,
      );
      final promptAccent = ChromeAccent.readableOn(accent, promptBg);
      final promptBorder = accent.withValues(alpha: isDark ? 0.34 : 0.24);
      return PopScope(
        canPop: !c.loggingIn,
        child: AppDialog(
          title: AppStrings.login,
          animation: widget.animation,
          actions: [
            ActionButton(
              '注册',
              key: const ValueKey('login-register-button'),
              onPress: c.loggingIn ? null : _register,
            ),
            ActionButton(
              AppStrings.cancel,
              onPress: c.loggingIn ? null : () => Navigator.pop(context),
            ),
            ActionButton(
              c.loggingIn ? AppStrings.loggingIn : AppStrings.login,
              primary: true,
              onPress: c.loggingIn ? null : _submit,
            ),
          ],
          child: SizedBox(
            width: 360,
            child: AutofillGroup(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14,
                children: [
                  Container(
                    key: const ValueKey('login-ai-prompt'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: promptBg,
                      border: Border.all(color: promptBorder),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 10,
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: promptIconBg,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Center(
                            child: AiSparkleIcon(
                              size: 16,
                              color: promptAccent,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 3,
                            children: [
                              Text(
                                '注册登录体验 AI 功能',
                                style: context.theme.typography.body.sm
                                    .copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: palette.ink,
                                    ),
                              ),
                              Text(
                                '解锁云端智能联想、上下文纠错、文本润色翻译，以及多端词库与方案同步；新账号登录可免费试用。',
                                style: context.theme.typography.body.xs
                                    .copyWith(
                                      color: palette.muted,
                                      height: 1.45,
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  FTextField(
                    label: const Text(AppStrings.username),
                    control: FTextFieldControl.managed(controller: _name),
                    enabled: !c.loggingIn,
                    autofocus: (widget.initialUsername ?? '').isEmpty,
                    autofillHints: const [AutofillHints.username],
                    textInputAction: TextInputAction.done,
                    onSubmit: (_) => _submit(),
                  ),
                  FTextField.password(
                    label: const Text(AppStrings.password),
                    control: FTextFieldControl.managed(controller: _password),
                    enabled: !c.loggingIn,
                    autofocus: (widget.initialUsername ?? '').isNotEmpty,
                    autofillHints: const [AutofillHints.password],
                    textInputAction: TextInputAction.done,
                    onSubmit: (_) => _submit(),
                  ),
                  if (c.loggingIn) const FProgress(),
                  if (c.accountError case final error?) ErrorMessage(error),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _AccountStats extends StatefulWidget {
  const _AccountStats({super.key, required this.controller});

  final AppController controller;

  @override
  State<_AccountStats> createState() => _AccountStatsState();
}

class _AccountStatsState extends State<_AccountStats> {
  late Future<AccountStatsDto> _stats = _load();

  Future<AccountStatsDto> _load() async {
    unawaited(widget.controller.refreshAccountProfile());
    try {
      return await core.getAccountStats();
    } catch (_) {
      if (mounted) {
        await widget.controller.reloadAccountSession(checkSchemeProfile: false);
      }
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<AccountStatsDto>(
    future: _stats,
    builder: (context, snapshot) {
      final stats = snapshot.data;
      return Section(
        title: '数据统计',
        children: [
          if (snapshot.connectionState != ConnectionState.done)
            Semantics(label: '正在加载数据统计', child: const FProgress())
          else if (stats == null)
            Row(
              children: [
                const Expanded(child: ErrorMessage('统计加载失败')),
                ActionButton(
                  '重试',
                  onPress: () => setState(() => _stats = _load()),
                ),
              ],
            )
          else ...[
            ValueRow('提交批次', '${stats.batchesCount}'),
            ValueRow('修改提议', '${stats.pullRequestsCount}'),
            ValueRow('待审核批次', '${stats.submittedBatches}'),
            ValueRow('已发布批次', '${stats.publishedBatches}'),
          ],
        ],
      );
    },
  );
}

class AiSparkleIcon extends StatelessWidget {
  const AiSparkleIcon({super.key, this.size = 14, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final resolved =
        color ?? IconTheme.of(context).color ?? AppPalette.of(context).ink;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _AiSparklePainter(resolved)),
    );
  }
}

class _AiSparklePainter extends CustomPainter {
  const _AiSparklePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    void drawStar(Offset center, double radius) {
      final path = Path()
        ..moveTo(center.dx, center.dy - radius)
        ..quadraticBezierTo(
          center.dx,
          center.dy,
          center.dx + radius,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx,
          center.dy,
          center.dx,
          center.dy + radius,
        )
        ..quadraticBezierTo(
          center.dx,
          center.dy,
          center.dx - radius,
          center.dy,
        )
        ..quadraticBezierTo(
          center.dx,
          center.dy,
          center.dx,
          center.dy - radius,
        )
        ..close();
      canvas.drawPath(path, paint);
    }

    drawStar(Offset(size.width * 0.42, size.height * 0.56), size.width * 0.40);
    drawStar(Offset(size.width * 0.78, size.height * 0.24), size.width * 0.20);
  }

  @override
  bool shouldRepaint(_AiSparklePainter oldDelegate) =>
      oldDelegate.color != color;
}

class AccountBadges extends StatelessWidget {
  const AccountBadges({
    super.key,
    required this.user,
    this.showLevel = true,
    this.iconSize = 15,
  });

  static const sponsorHeartColor = Color(0xFFF472B6);

  final AccountUserDto user;
  final bool showLevel;
  final double iconSize;

  static bool isKnownBadge(AccountBadgeDto badge) =>
      badge.key == 'sponsor' || badge.key == 'admin';

  static bool hasIcons(AccountUserDto user) => user.badges.any(isKnownBadge);

  static bool hasAny(AccountUserDto user) =>
      user.level != null || hasIcons(user);

  @override
  Widget build(BuildContext context) {
    final level = showLevel ? user.level : null;
    final icons = user.badges.where(isKnownBadge).toList(growable: false);
    if (level == null && icons.isEmpty) return const SizedBox.shrink();

    final palette = AppPalette.of(context);
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (level != null)
          DecoratedBox(
            decoration: BoxDecoration(
              color: palette.surface,
              border: Border.all(color: palette.hairline),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              child: Text(
                'Lv${level.value} ${level.name}',
                style: context.theme.typography.body.xs.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: palette.ink,
                ),
              ),
            ),
          ),
        for (final badge in icons)
          FTooltip(
            tipBuilder: (_, _) => Text(badge.name),
            child: Icon(
              badge.key == 'sponsor'
                  ? AppIcons.heartFilled
                  : AppIcons.shieldCheck,
              size: iconSize,
              color: badge.key == 'sponsor' ? sponsorHeartColor : palette.ink,
              semanticLabel: badge.name,
            ),
          ),
      ],
    );
  }
}
