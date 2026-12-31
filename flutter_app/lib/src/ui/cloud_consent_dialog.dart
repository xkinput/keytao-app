import 'package:material_ui/material_ui.dart';

import 'cloud_sync_format.dart';
import 'components/components.dart';

/// Shows the one-time cloud sync consent dialog for accounts already signed in
/// (or when local input memory came from another account).
///
/// Returns `true` when the user accepts, `false` when declined, or `null` when
/// dismissed via Escape / Back / barrier (which means no answer; ask again at
/// the next start).
Future<bool?> showCloudConsentDialog(
  BuildContext context, {
  required bool otherAccount,
  required int? memoryCount,
  required int themesCount,
  required int keyboardsCount,
}) => showAppDialog<bool>(
  context,
  dismissible: true,
  builder: (context) => CloudConsentDialog(
    otherAccount: otherAccount,
    memoryCount: memoryCount,
    themesCount: themesCount,
    keyboardsCount: keyboardsCount,
  ),
);

class CloudConsentDialog extends StatelessWidget {
  const CloudConsentDialog({
    super.key,
    required this.otherAccount,
    required this.memoryCount,
    required this.themesCount,
    required this.keyboardsCount,
  });

  final bool otherAccount;
  final int? memoryCount;
  final int themesCount;
  final int keyboardsCount;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    if (otherAccount) {
      return DialogPane(
        key: const ValueKey('cloud-consent-other-account-dialog'),
        title: '这台设备上的输入记忆属于另一个账号',
        actions: [
          AppButton(
            '不合并',
            key: const ValueKey('cloud-consent-decline'),
            onPress: () => Navigator.pop(context, false),
          ),
          AppButton(
            '合并',
            key: const ValueKey('cloud-consent-accept'),
            rank: ButtonRank.primary,
            onPress: () => Navigator.pop(context, true),
          ),
        ],
        child: const Text('要合并到当前账号吗？'),
      );
    }

    return DialogPane(
      key: const ValueKey('cloud-consent-dialog'),
      title: '把这些也同步到云端？',
      actions: [
        AppButton(
          '暂不',
          key: const ValueKey('cloud-consent-decline'),
          onPress: () => Navigator.pop(context, false),
        ),
        AppButton(
          '同步',
          key: const ValueKey('cloud-consent-accept'),
          rank: ButtonRank.primary,
          onPress: () => Navigator.pop(context, true),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          SettingGroup(
            children: [
              _ConsentCountRow(
                label: '输入记忆词条',
                value: memoryCount == null
                    ? null
                    : '${formatCommaInt(memoryCount!)} 条',
              ),
              _ConsentCountRow(
                label: '我的主题',
                value: '${formatCommaInt(themesCount)} 个',
              ),
              _ConsentCountRow(
                label: '我的键盘',
                value: '${formatCommaInt(keyboardsCount)} 个',
              ),
            ],
          ),
          Text(
            '加密保存，只有你自己的账号能取回。',
            style: AppType.caption.copyWith(color: palette.muted),
          ),
        ],
      ),
    );
  }
}

class _ConsentCountRow extends StatelessWidget {
  const _ConsentCountRow({required this.label, required this.value});

  final String label;
  final String? value;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final palette = AppPalette.of(context);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: density.row),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s4,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Text(
                label,
                style: density.labelStyle.copyWith(color: palette.ink),
              ),
            ),
            if (value != null)
              Text(
                value!,
                style: AppType.strong
                    .merge(AppType.tabular)
                    .copyWith(color: palette.ink),
              ),
          ],
        ),
      ),
    );
  }
}
