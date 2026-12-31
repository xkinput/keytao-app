import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../cloud_sync_format.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import '../account/login.dart';
import '../ai/plans.dart';
import '../search/search_reveal.dart' show SearchReveal;
import 'cloud_items_sheet.dart';
import 'cloud_transfer.dart';
import 'rime_sync_dialog.dart';

/// 账号与同步: the account, the settings that follow it and the schemes it
/// keeps in the cloud.
class AccountCard extends StatefulWidget {
  const AccountCard({super.key, required this.controller});
  final AppController controller;

  @override
  State<AccountCard> createState() => _AccountCardState();
}

class _AccountCardState extends State<AccountCard> {
  final GlobalKey _schemesKey = GlobalKey();

  AppController get c => widget.controller;
  bool get _idle => !c.busyOutsideDeployment;

  void _openInputMemoryCard() {
    unawaited(
      goToPage(c, AppPage.ai).then((left) {
        if (!left) return;
        SearchReveal.of(
          c,
        ).request(page: AppPage.ai.heading, label: '输入记忆词条');
      }),
    );
  }

  void _scrollToSchemes() {
    final target = _schemesKey.currentContext;
    if (target == null || !target.mounted) return;
    unawaited(
      Scrollable.ensureVisible(
        target,
        alignment: 0.1,
        duration: AppMotion.of(target, AppMotion.mid),
        curve: AppMotion.ease,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = c.accountUser;
    final usage = c.cloudUsage;
    final showLimits = !c.cloudUsageUnsupported;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        _withNotices(
          SettingGroup(
            title: '账号与同步',
            children: [
              if (user == null)
                _signedOut(context)
              else ...[
                _account(context, user),
                _follow(),
                _memoryRow(),
                if (showLimits) ...[
                  _quotaRow(
                    context,
                    rowKey: const ValueKey('account-cloud-themes-row'),
                    label: '我的主题',
                    count: usage?.themes,
                    onPress: () => unawaited(
                      showCloudItemsDialog(context, c, kind: 'theme'),
                    ),
                  ),
                  _quotaRow(
                    context,
                    rowKey: const ValueKey('account-cloud-keyboards-row'),
                    label: '我的键盘',
                    count: usage?.keyboards,
                    onPress: () => unawaited(
                      showCloudItemsDialog(context, c, kind: 'keyboard'),
                    ),
                  ),
                  _quotaRow(
                    context,
                    rowKey: const ValueKey('account-cloud-schemes-row'),
                    label: '我的方案',
                    count: usage?.schemes,
                    onPress: _scrollToSchemes,
                  ),
                ],
                _profile(context),
              ],
              if (!c.isMobile && c.info.platform != BridgePlatform.macOs)
                SettingTile.action(
                  key: const ValueKey('rime-sync-button'),
                  icon: AppIcons.refresh,
                  label: AppStrings.rimeSync(Localizations.localeOf(context)),
                  onPress: _idle ? () => showRimeSyncDialog(context, c) : null,
                ),
            ],
          ),
          [
            if (user != null) ...[
              if (c.schemeSyncBusy) const AppProgress(label: '同步中'),
              if (c.accountMessage case final message?)
                NoticeBanner(tone: Tone.neutral, title: message),
              if (c.accountError case final error?)
                NoticeBanner(tone: Tone.error, title: error),
            ],
            if (c.schemeSyncError case final error?)
              NoticeBanner(tone: Tone.error, title: error),
          ],
        ),
        if (user != null)
          KeyedSubtree(key: _schemesKey, child: _schemes(context)),
      ],
    );
  }

  Widget _withNotices(Widget group, List<Widget> notices) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s12,
    children: [group, ...notices],
  );

  Widget _signedOut(BuildContext context) => SettingTile(
    icon: AppIcons.cloud,
    label: '未登录',
    description: '注册登录体验 AI 功能与云端同步',
    control: AppButton(
      AppStrings.login,
      onPress: () => showAccountDialog(context, c),
    ),
  );

  Widget _account(BuildContext context, AccountUserDto user) {
    final name = c.accountName ?? '';
    return LayoutBuilder(
      builder: (context, box) {
        final scale = MediaQuery.textScalerOf(context);
        // Beside the picture and four characters of the name.
        final room = box.maxWidth - 92 - scale.scale(4 * 16);
        return SettingTile(
          leading: name.isEmpty
              ? const IconTile.icon(AppIcons.user)
              : IconTile.text(name.characters.first.toUpperCase()),
          label: name.isEmpty ? '未设置' : name,
          description: user.nickname == null ? '账号' : '昵称',
          control: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.max(scale.scale(64), room),
            ),
            child: ActionBar(
              alignment: WrapAlignment.end,
              children: [
                if (AccountBadges.hasAny(user))
                  AccountBadges(user: user, iconSize: AppIconSize.normal),
                AppButton('我的', onPress: () => showAccountDialog(context, c)),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _follow() => SettingTile(
    label: '跟随账号同步',
    description: '上次同步 ${formatCloudSyncTime(c.lastSchemeSyncAt) ?? '—'}',
    enabled: _idle,
    control: AppSwitch(
      label: '跟随账号同步',
      value: c.followAccountSync,
      onChanged: _idle ? c.setFollowAccountSync : null,
    ),
  );

  Widget _memoryRow() {
    final state = c.inputMemoryState;
    final localCount = state?.localCount;
    final countText = localCount == null
        ? '—'
        : '${formatCommaInt(localCount)} 条';
    return _CloudSummaryRow(
      key: const ValueKey('account-cloud-memory-row'),
      label: '输入记忆词条',
      semanticsValue: localCount == null ? '未统计' : countText,
      trailing: Builder(
        builder: (context) {
          final palette = AppPalette.of(context);
          return Text(
            countText,
            style: (localCount == null ? AppType.body : AppType.strong)
                .merge(AppType.tabular)
                .copyWith(color: localCount == null ? palette.muted : palette.ink),
          );
        },
      ),
      onPress: _openInputMemoryCard,
    );
  }

  Widget _quotaRow(
    BuildContext context, {
    required Key rowKey,
    required String label,
    required CloudUsageCountDto? count,
    required VoidCallback onPress,
  }) {
    final full = count != null && count.limit > 0 && count.used >= count.limit;
    final showUpgrade = full && !c.isHighestCloudPlan;
    final semanticsValue = count == null
        ? '加载中'
        : '${count.used} / ${count.limit}';
    return _CloudSummaryRow(
      key: rowKey,
      label: label,
      description: full ? '已存满，新加的只留在本机' : null,
      semanticsValue: semanticsValue,
      trailing: Builder(
        builder: (context) {
          final palette = AppPalette.of(context);
          if (count == null) {
            return Text(
              '—',
              style: AppType.body
                  .merge(AppType.tabular)
                  .copyWith(color: palette.muted),
            );
          }
          return Text.rich(
            TextSpan(
              style: AppType.body.merge(AppType.tabular),
              children: [
                TextSpan(
                  text: '${count.used}',
                  style: AppType.strong.copyWith(color: palette.ink),
                ),
                TextSpan(
                  text: ' / ${count.limit}',
                  style: TextStyle(color: palette.muted),
                ),
              ],
            ),
            maxLines: 1,
            softWrap: false,
          );
        },
      ),
      action: showUpgrade
          ? AppButton(
              '升级',
              key: ValueKey('account-cloud-upgrade-$label'),
              onPress: () => unawaited(showAiSubscriptionDialog(context, c)),
            )
          : null,
      onPress: onPress,
    );
  }

  Widget _profile(BuildContext context) {
    final buttons = [
      AppButton(
        '上传配置',
        icon: AppIcons.upload,
        block: true,
        onPress: _idle ? c.uploadSchemeProfile : null,
      ),
      AppButton(
        '从云端下载',
        icon: AppIcons.download,
        block: true,
        onPress: _idle ? c.fetchCloudProfile : null,
      ),
    ];
    return SettingTile.stacked(
      below: LayoutBuilder(
        builder: (context, box) =>
            box.maxWidth < MediaQuery.textScalerOf(context).scale(290)
            ? Column(spacing: AppSpace.s8, children: buttons)
            : Row(
                spacing: AppSpace.s8,
                children: [for (final b in buttons) Expanded(child: b)],
              ),
      ),
    );
  }

  Widget _schemes(BuildContext context) => SettingGroup(
    title: '云端方案',
    trailing: [
      AppIconButton(
        AppIcons.refresh,
        label: '刷新云端方案',
        onPress: _idle ? c.refreshCloudPackages : null,
      ),
    ],
    children: [
      if (c.cloudPackages.isEmpty)
        const EmptyState(icon: AppIcons.cloud, title: '暂无云端方案'),
      for (final package in c.cloudPackages) _scheme(context, package),
    ],
  );

  Widget _scheme(BuildContext context, Map<String, dynamic> package) {
    final name = '${package['name']}';
    final size = (package['size'] as num?)?.toInt() ?? 0;
    return SettingTile(
      label: name,
      description: [
        package['version'] ?? '—',
        formatLogBytes(BigInt.from(size)),
        formatCloudSyncTime(package['createAt'] as String?) ?? '—',
      ].join(' · '),
      control: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s8,
        children: [
          Flexible(
            child: AppButton(
              '下载',
              semanticsLabel: '下载云端方案 $name',
              onPress: c.busy
                  ? null
                  : () => showCloudPackageTransfer(
                      context,
                      c,
                      schemeKey: package['schemeKey'] as String,
                      packageId: package['id'] as String,
                      totalBytes: size,
                    ),
            ),
          ),
          AppIconButton(
            AppIcons.trash,
            label: '删除云端方案 $name',
            onPress: _idle
                ? () => unawaited(_delete(context, name, package))
                : null,
          ),
        ],
      ),
    );
  }

  Future<void> _delete(
    BuildContext context,
    String name,
    Map<String, dynamic> package,
  ) async {
    final delete = await confirm(
      context,
      title: '删除云端方案「$name」？',
      text: '本机方案不受影响。',
      ok: '删除',
      danger: true,
    );
    if (delete) await c.deleteCloudPackage(package['id'] as String);
  }
}

/// Interactive summary row inside `账号与同步` with a bold/muted count and
/// an optional inline upgrade button that wraps cleanly at high text scales.
class _CloudSummaryRow extends StatelessWidget {
  const _CloudSummaryRow({
    super.key,
    required this.label,
    this.description,
    required this.semanticsValue,
    required this.trailing,
    this.action,
    required this.onPress,
  });

  final String label;
  final String? description;
  final String semanticsValue;
  final Widget trailing;
  final Widget? action;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final palette = AppPalette.of(context);
    final tall = description != null;
    return Pressable(
      label: [label, ?description, semanticsValue].join('，'),
      radius: AppRadius.lg,
      ringInside: true,
      bounce: false,
      onPress: onPress,
      builder: (context, state) => ColoredBox(
        color: switch (state) {
          PressState.hovered => palette.hover,
          PressState.pressed => palette.control,
          _ => const Color(0x00000000),
        },
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: tall ? density.rowTall : density.row,
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: AppSpace.s16,
              vertical: tall ? AppSpace.s8 : AppSpace.s4,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
                final stackAction =
                    action != null && constraints.maxWidth / scale < 280;
                final labelText = Text(
                  label,
                  style: density.labelStyle.copyWith(
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                  ),
                );
                final descriptionText = description == null
                    ? null
                    : Text(
                        description!,
                        style: AppType.caption.copyWith(
                          color: palette.mutedControl,
                        ),
                      );
                if (!stackAction) {
                  return Row(
                    spacing: AppSpace.s12,
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [labelText, ?descriptionText],
                        ),
                      ),
                      trailing,
                      ?action,
                      Icon(
                        AppIcons.chevronRight,
                        size: AppIconSize.small,
                        color: palette.mutedControl,
                      ),
                    ],
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s8,
                  children: [
                    Row(
                      spacing: AppSpace.s12,
                      children: [
                        Expanded(child: labelText),
                        trailing,
                        Icon(
                          AppIcons.chevronRight,
                          size: AppIconSize.small,
                          color: palette.mutedControl,
                        ),
                      ],
                    ),
                    ?descriptionText,
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: action!,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
