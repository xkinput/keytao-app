import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../cloud_sync_format.dart';
import '../../components/components.dart';
import '../account/login.dart';

/// 输入记忆词条 card on the AI 智能服务 page.
class InputMemoryCard extends StatelessWidget {
  const InputMemoryCard({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final state = c.inputMemoryState;
    final enabled = state?.enabled ?? true;
    final localCount = state?.localCount;
    final cloudCount = state?.cloudCount;
    final signedIn = c.accountUser != null;
    final consent = state?.consent ?? 'none';
    final syncing = c.inputMemorySyncing;
    final error = c.inputMemoryError?.trim();
    final hasError = error != null && error.isNotEmpty;
    final syncOff = !c.followAccountSync || consent == 'no' || consent == 'ask';
    final editable =
        (!c.isAndroid || c.storageReady) && !c.inputMemoryMutating;
    final syncedWithCloud =
        signedIn && (consent == 'yes' || cloudCount != null);
    final canClear =
        editable &&
        (localCount == null ||
            localCount > 0 ||
            (syncedWithCloud && (cloudCount ?? 0) > 0));

    return AppCard(
      icon: AppIcons.clockHour4,
      title: '输入记忆词条',
      trailing: [
        AppSwitch(
          key: const ValueKey('ai-input-memory-switch'),
          label: '输入记忆词条',
          value: enabled,
          onChanged: editable
              ? (value) => unawaited(c.setInputMemoryEnabled(value))
              : null,
        ),
      ],
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: AppSpace.s2,
          children: [
            if (localCount != null)
              Text(
                '${formatCommaInt(localCount)} 条',
                key: const ValueKey('input-memory-count'),
                style: AppType.page.merge(AppType.tabular),
              ),
            Text(
              '记住你打过的词，下次优先推荐',
              style: AppType.body.copyWith(color: palette.muted),
            ),
          ],
        ),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (enabled)
              _CardDividerRow(
                key: const ValueKey('input-memory-cloud-row'),
                minHeight: density.rowTall,
                child: _buildCloudRow(
                  context,
                  c: c,
                  signedIn: signedIn,
                  syncing: syncing,
                  syncOff: syncOff,
                  hasError: hasError,
                  error: error,
                  cloudCount: cloudCount,
                  lastSyncedAt: state?.lastSyncedAt,
                  editable: editable,
                ),
              ),
            _CardDividerRow(
              minHeight: density.row,
              child: Row(
                spacing: AppSpace.s12,
                children: [
                  Expanded(
                    child: Text('清空记忆', style: AppType.strong),
                  ),
                  AppButton(
                    '清空',
                    key: const ValueKey('input-memory-clear-button'),
                    onPress: canClear
                        ? () => unawaited(
                            _confirmClear(
                              context,
                              c,
                              localCount: localCount,
                              cloudCount: cloudCount,
                              syncedWithCloud: syncedWithCloud,
                            ),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildCloudRow(
    BuildContext context, {
    required AppController c,
    required bool signedIn,
    required bool syncing,
    required bool syncOff,
    required bool hasError,
    required String? error,
    required int? cloudCount,
    required String? lastSyncedAt,
    required bool editable,
  }) {
    final palette = AppPalette.of(context);
    if (!signedIn) {
      return Row(
        spacing: AppSpace.s12,
        children: [
          const Expanded(child: Text('未同步', style: AppType.strong)),
          AppButton(
            '登录同步',
            key: const ValueKey('input-memory-login-button'),
            onPress: c.bridgeReady ? () => showAccountDialog(context, c) : null,
          ),
        ],
      );
    }
    if (syncing) {
      return Row(
        spacing: AppSpace.s12,
        children: [
          const Expanded(child: Text('正在同步', style: AppType.strong)),
          Spinner(size: AppIconSize.small, color: palette.muted),
        ],
      );
    }
    if (syncOff) {
      return Row(
        spacing: AppSpace.s12,
        children: [
          const Expanded(child: Text('未开启同步', style: AppType.strong)),
          AppButton(
            '开启',
            key: const ValueKey('input-memory-enable-sync-button'),
            onPress: editable
                ? () => unawaited(c.enableInputMemorySync())
                : null,
          ),
        ],
      );
    }
    if (hasError) {
      return Row(
        spacing: AppSpace.s12,
        children: [
          Expanded(
            child: Text(
              error!,
              style: AppType.body.copyWith(color: palette.error),
            ),
          ),
          AppButton(
            '重试',
            key: const ValueKey('input-memory-retry-button'),
            onPress: () => unawaited(c.syncAccountCloud(force: true)),
          ),
        ],
      );
    }
    final time = formatCloudSyncTime(lastSyncedAt);
    final hasSynced = time != null || cloudCount != null;
    if (!hasSynced) {
      return const Row(
        spacing: AppSpace.s12,
        children: [Expanded(child: Text('等待同步', style: AppType.strong))],
      );
    }
    return Row(
      spacing: AppSpace.s12,
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('云端已同步', style: AppType.strong),
              if (time != null)
                Text(
                  time,
                  style: AppType.caption
                      .merge(AppType.tabular)
                      .copyWith(color: palette.muted),
                ),
            ],
          ),
        ),
        if (cloudCount != null)
          Text(
            '${formatCommaInt(cloudCount)} 条',
            style: AppType.strong
                .merge(AppType.tabular)
                .copyWith(color: palette.ink),
          ),
      ],
    );
  }

  Future<void> _confirmClear(
    BuildContext context,
    AppController c, {
    required int? localCount,
    required int? cloudCount,
    required bool syncedWithCloud,
  }) async {
    final int? displayCount = (localCount != null && localCount > 0)
        ? localCount
        : (syncedWithCloud && cloudCount != null && cloudCount > 0
              ? cloudCount
              : localCount);
    final text = displayCount == null
        ? (syncedWithCloud
              ? '本机和云端的输入记忆都会删除，其他设备也会清空。'
              : '本机的输入记忆会删除。')
        : (syncedWithCloud
              ? '本机和云端的 ${formatCommaInt(displayCount)} 条都会删除，其他设备也会清空。'
              : '本机的 ${formatCommaInt(displayCount)} 条会删除。');
    final ok = await confirm(
      context,
      title: '清空输入记忆词条？',
      text: text,
      ok: '清空',
      danger: true,
    );
    if (ok) {
      await c.clearInputMemory();
    }
  }
}

class _CardDividerRow extends StatelessWidget {
  const _CardDividerRow({
    super.key,
    required this.minHeight,
    required this.child,
  });

  final double minHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      constraints: BoxConstraints(minHeight: minHeight),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: palette.line)),
      ),
      padding: const EdgeInsets.symmetric(vertical: AppSpace.s8),
      alignment: AlignmentDirectional.centerStart,
      child: child,
    );
  }
}
