import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../ai/plans.dart' show AiCurrentPlanCard;
import '../../app_icons.dart';
import '../../components/components.dart';
import 'account_badges.dart';

/// 我的: who is signed in, the AI plan, the work on the dictionary.
class AccountPane extends StatelessWidget {
  const AccountPane({super.key, required this.controller});
  final AppController controller;

  Future<void> _logout(BuildContext context) async {
    if (!await confirm(
      context,
      title: '退出登录？',
      text: '云端联想、润色与翻译将停用，本机方案与词库不受影响。',
      ok: '退出登录',
      danger: true,
    )) {
      return;
    }
    await controller.logout();
    if (context.mounted && controller.accountUser == null) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final user = c.accountUser!;
    final name = c.accountName ?? '未设置';
    final actions = [
      AppButton(
        '退出登录',
        rank: ButtonRank.danger,
        onPress: c.busyOutsideDeployment || c.loggingIn
            ? null
            : () => _logout(context),
      ),
      AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
    ];
    final sheet =
        AppDensity.of(context).isTouch &&
        WidthClass.of(context) == WidthClass.compact;
    return DialogPane(
      title: '我的',
      // A sheet gives each of them half of the width.
      actions: sheet
          ? actions
          : [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: actions,
              ),
            ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s24,
        children: [
          Row(
            spacing: AppSpace.s12,
            children: [
              IconTile.text(name.characters.take(1).toString()),
              Expanded(
                child: Semantics(
                  label: user.nickname == null ? '账号' : '昵称',
                  child: SelectionArea(child: Text(name, style: AppType.title)),
                ),
              ),
              if (AccountBadges.hasAny(user))
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 160),
                  child: AccountBadges(
                    user: user,
                    iconSize: AppIconSize.normal,
                  ),
                ),
            ],
          ),
          if (c.accountError case final error?)
            SelectionArea(
              child: NoticeBanner(tone: Tone.error, title: error),
            ),
          AiCurrentPlanCard(controller: c, showUsage: true),
          _Stats(key: ValueKey(user.id), controller: c),
        ],
      ),
    );
  }
}

class _Stats extends StatefulWidget {
  const _Stats({super.key, required this.controller});
  final AppController controller;

  @override
  State<_Stats> createState() => _StatsState();
}

class _StatsState extends State<_Stats> {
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
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s12,
    children: [
      Semantics(header: true, child: const Text('数据统计', style: AppType.title)),
      FutureBuilder<AccountStatsDto>(
        future: _stats,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
              height: 44,
              child: Skeleton(lines: 2, label: '正在加载数据统计'),
            );
          }
          final stats = snapshot.data;
          if (stats == null) {
            return NoticeBanner(
              tone: Tone.error,
              title: '统计加载失败',
              actions: [
                AppButton(
                  '重试',
                  icon: AppIcons.refresh,
                  onPress: () => setState(() {
                    _stats = _load();
                  }),
                ),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [
              for (final (label, count) in [
                ('提交批次', stats.batchesCount),
                ('修改提议', stats.pullRequestsCount),
                ('待审核批次', stats.submittedBatches),
                ('已发布批次', stats.publishedBatches),
              ])
                Expanded(child: _Count(label, '$count')),
            ],
          );
        },
      ),
    ],
  );
}

class _Count extends StatelessWidget {
  const _Count(this.label, this.count);
  final String label, count;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // A long number keeps to one line.
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(count, style: AppType.pagePhone.merge(AppType.tabular)),
        ),
        Text(
          label,
          style: AppType.caption.copyWith(color: AppPalette.of(context).muted),
        ),
      ],
    ),
  );
}
