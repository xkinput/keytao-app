import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'submission.dart';
import 'user_words_page.dart';

/// The part of the account in the public dictionary: whether drafts are made
/// without asking, and those that wait for a review.
class DictionaryDrafts extends ChangeNotifier {
  DictionaryDrafts(this.controller) : account = controller.accountUser;
  final AppController controller;
  AccountUserDto? account;

  /// Counts the changes of [account].
  int revision = 0;
  bool enabled = false;
  bool busy = false;
  List<Map<String, dynamic>> drafts = [];
  String? error;

  /// Drops what belongs to another account. True after a change.
  bool followAccount() {
    if (account?.id == controller.accountUser?.id) return false;
    revision++;
    account = controller.accountUser;
    enabled = false;
    drafts = [];
    error = null;
    notifyListeners();
    return true;
  }

  Future<void> load() async {
    final account = this.account;
    if (account == null) return;
    try {
      final enabled = await core.contributionEnabled();
      final drafts = (jsonDecode(
        await core.dictionaryContributionDrafts(),
      ) as List).cast<Map<String, dynamic>>();
      if (this.account?.id != account.id) return;
      this.enabled = enabled;
      this.drafts = drafts;
      error = null;
    } catch (failure) {
      if (this.account?.id != account.id) return;
      error = errorText(failure);
    }
    notifyListeners();
  }

  Future<void> _run(Future<void> Function() work) async {
    busy = true;
    notifyListeners();
    String? failed;
    try {
      await work();
    } catch (failure) {
      failed = errorText(failure);
    }
    await load();
    error = failed ?? error;
    busy = false;
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    final account = this.account;
    if (account == null) return;
    await _run(
      () => core.setContributionEnabled(
        expectedAccountId: account.id,
        enabled: value,
      ),
    );
  }

  Future<void> review(BuildContext context, Map<String, dynamic> draft) =>
      _run(() async {
        if (await reviewDictionaryDraft(context, draft)) {
          controller.showToast('已提交审核');
        }
      });
}

/// 同步与草稿.
Future<void> showDictionarySync(
  BuildContext context,
  DictionaryDrafts drafts, {
  required VoidCallback onSynced,
}) => showAppDialog<void>(
  context,
  builder: (_) => ListenableBuilder(
    listenable: Listenable.merge([drafts, drafts.controller]),
    builder: (context, _) => _SyncPane(drafts: drafts, onSynced: onSynced),
  ),
);

class _SyncPane extends StatelessWidget {
  const _SyncPane({required this.drafts, required this.onSynced});
  final DictionaryDrafts drafts;
  final VoidCallback onSynced;

  Future<void> _sync() async {
    await drafts.controller.syncUserDictionary();
    onSynced();
  }

  @override
  Widget build(BuildContext context) {
    final c = drafts.controller;
    final syncing = c.syncingDictionary;
    final error = drafts.error ?? c.accountError;
    return DialogPane(
      title: '同步与草稿',
      actions: [
        AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          SettingGroup(
            children: [
              SettingTile(
                label: '自动创建公共词库草稿',
                description: '符合规则的新词和同码调序会传到加词平台，确认后提交审核。',
                control: AppSwitch(
                  label: '自动创建公共词库草稿',
                  value: drafts.enabled,
                  onChanged: drafts.busy || drafts.account == null
                      ? null
                      : drafts.setEnabled,
                ),
              ),
            ],
          ),
          ActionBar(
            children: [
              AppButton(
                syncing ? '正在同步个人词库…' : '同步个人词库',
                icon: AppIcons.refresh,
                busy: syncing,
                onPress: drafts.busy || c.busy ? null : _sync,
              ),
              if (c.pendingDictionarySync != null)
                AppButton(
                  '查看待确认的删除',
                  rank: ButtonRank.danger,
                  onPress: () {
                    final navigator = Navigator.of(context);
                    navigator.pop();
                    unawaited(
                      openUserWords(navigator.context, c, schemeKey: 'keytao'),
                    );
                  },
                ),
            ],
          ),
          if (error != null)
            NoticeBanner(tone: Tone.error, title: error)
          else if (c.accountMessage case final message?)
            Text(
              message,
              style: AppType.body.copyWith(color: AppPalette.of(context).muted),
            ),
          if (drafts.drafts.isNotEmpty)
            SettingGroup(
              children: [
                for (final draft in drafts.drafts)
                  SettingTile.action(
                    icon: AppIcons.fileDescription,
                    label: '审核草稿 · ${(draft['items'] as List).length} 条',
                    description: (draft['items'] as List)
                        .map((item) => item['word'])
                        .take(6)
                        .join('、'),
                    onPress: drafts.busy
                        ? null
                        : () => drafts.review(context, draft),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
