import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../rime_sync_dialog.dart';
import '../../widgets.dart';
import '../account/login.dart';
import 'cloud_transfer.dart';

String cloudSyncDate(String? value) {
  if (value == null) return '—';
  return DateTime.tryParse(value)?.toLocal().toString().split('.').first ??
      value;
}

class AccountCard extends StatelessWidget {
  const AccountCard({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Semantics(
      label: '数据管理',
      child: Section(
        title: '账号与同步',
        icon: AppIcons.database,
        trailing: ActionButton(
          c.accountUser == null ? AppStrings.login : '我的',
          onPress: () => showAccountDialog(context, c),
        ),
        children: [
          if (!c.isMobile && c.info.platform != BridgePlatform.macOs)
            ActionRow(
              children: [
                ActionButton(
                  AppStrings.rimeSync(Localizations.localeOf(context)),
                  key: const ValueKey('rime-sync-button'),
                  onPress: c.busyOutsideDeployment
                      ? null
                      : () => showRimeSyncDialog(context, c),
                ),
              ],
            ),
          if (c.accountUser case final user?) ...[
            if (AccountBadges.hasAny(user))
              ValueRow(
                user.nickname == null ? '账号' : '昵称',
                c.accountName ?? '未设置',
                trailing: AccountBadges(user: user),
              ),
            if (c.accountMessage case final message?) StatusMessage(message),
            if (c.accountError case final error?) ErrorMessage(error),
            ActionRow(
              children: [
                ActionButton(
                  '上传配置',
                  onPress: c.busyOutsideDeployment ? null : c.uploadSchemeProfile,
                ),
                ActionButton(
                  '从云端下载',
                  onPress: c.busyOutsideDeployment ? null : c.fetchCloudProfile,
                ),
              ],
            ),
            SwitchSetting(
              '跟随账号同步',
              value: c.followAccountSync,
              onChanged: c.busyOutsideDeployment ? null : c.setFollowAccountSync,
            ),
            ValueRow('上次同步', cloudSyncDate(c.lastSchemeSyncAt)),
            SettingRow(
              '云端方案',
              child: FTooltip(
                tipBuilder: (_, _) => const Text('刷新云端方案'),
                child: FButton.icon(
                  variant: FButtonVariant.ghost,
                  onPress: c.busyOutsideDeployment ? null : c.refreshCloudPackages,
                  child: Icon(
                    AppIcons.refresh,
                    size: context.platformVariant.touch ? 18 : 16,
                    semanticLabel: '刷新云端方案',
                  ),
                ),
              ),
            ),
            for (final package in c.cloudPackages)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('${package['name']}'),
                  Text(
                    '${package['version'] ?? '—'} · '
                    '${formatLogBytes(BigInt.from((package['size'] as num?)?.toInt() ?? 0))} · '
                    '${cloudSyncDate(package['createAt'] as String?)}',
                    style: context.theme.typography.body.xs,
                  ),
                  const SizedBox(height: 8),
                  ActionRow(
                    children: [
                      ActionButton(
                        '下载',
                        onPress: c.busy
                            ? null
                            : () => showCloudPackageTransfer(
                                context,
                                c,
                                schemeKey: package['schemeKey'] as String,
                                packageId: package['id'] as String,
                                totalBytes:
                                    (package['size'] as num?)?.toInt() ?? 0,
                              ),
                      ),
                      ActionButton(
                        '删除',
                        onPress: c.busyOutsideDeployment
                            ? null
                            : () =>
                                  c.deleteCloudPackage(package['id'] as String),
                      ),
                    ],
                  ),
                ],
              ),
            if (c.schemeSyncBusy) const FProgress(),
          ],
          if (c.schemeSyncError case final error?) ErrorMessage(error),
        ],
      ),
    );
  }
}
