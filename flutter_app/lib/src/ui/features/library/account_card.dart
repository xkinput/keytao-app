import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../account/login.dart';
import 'cloud_transfer.dart';
import 'rime_sync_dialog.dart';

String cloudSyncDate(String? value) {
  if (value == null) return '—';
  return DateTime.tryParse(value)?.toLocal().toString().split('.').first ??
      value;
}

/// 账号与同步: the account, the settings that follow it and the schemes it
/// keeps in the cloud.
class AccountCard extends StatelessWidget {
  const AccountCard({super.key, required this.controller});
  final AppController controller;

  AppController get c => controller;
  bool get _idle => !c.busyOutsideDeployment;

  @override
  Widget build(BuildContext context) {
    final user = c.accountUser;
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
        if (user != null) _schemes(context),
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
    description: '上次同步 ${cloudSyncDate(c.lastSchemeSyncAt)}',
    enabled: _idle,
    control: AppSwitch(
      label: '跟随账号同步',
      value: c.followAccountSync,
      onChanged: _idle ? c.setFollowAccountSync : null,
    ),
  );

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
        // The day is enough to tell them apart.
        cloudSyncDate(package['createAt'] as String?).split(' ').first,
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
