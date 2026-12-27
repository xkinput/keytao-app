import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

typedef WordKey = (String word, String code, bool remove);

WordKey wordKey(String word, String code, [bool remove = false]) =>
    (word, code, remove);

List<Map<String, dynamic>> submissionObjects(Object? value) =>
    (value as List<dynamic>).cast<Map<String, dynamic>>();

/// Words, conflicts and warnings before they go to the word platform.
Future<bool> confirmSubmission(
  BuildContext context,
  Map<String, dynamic> preview,
) async {
  final items = submissionObjects(preview['items']);
  final conflicts = submissionObjects(preview['conflicts']);
  final warnings = submissionObjects(preview['warnings']);
  final weights = preview['order_weights'] as Map<String, dynamic>? ?? const {};
  return await showAppDialog<bool>(
        context,
        builder: (context) => DialogPane(
          title: '提交到加词平台',
          actions: [
            AppButton(
              AppStrings.cancel,
              onPress: () => Navigator.pop(context, false),
            ),
            AppButton(
              '确认提交',
              rank: ButtonRank.primary,
              onPress: conflicts.isEmpty
                  ? () => Navigator.pop(context, true)
                  : null,
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s24,
            children: [
              if (items.isNotEmpty)
                SettingGroup(
                  children: [
                    for (final item in items)
                      _word(
                        context,
                        '${item['word']}',
                        '${item['code']}'
                            '${weights.containsKey(item['word']) ? ' → 权重 ${weights[item['word']]}' : ''}',
                      ),
                  ],
                ),
              if (conflicts.isNotEmpty)
                SettingGroup(
                  title: '冲突 ${conflicts.length}',
                  children: conflicts.map(_detail).toList(),
                ),
              if (warnings.isNotEmpty)
                SettingGroup(
                  title: '警告 ${warnings.length}',
                  children: warnings.map(_detail).toList(),
                ),
            ],
          ),
        ),
      ) ??
      false;
}

/// [code] at the end of the line, or below [word] in large text.
Widget _word(BuildContext context, String word, String code) =>
    largeText(context)
    ? SettingTile(label: word, description: code)
    : SettingTile(label: word, value: code);

Widget _detail(Map<String, dynamic> detail) {
  final current = detail['currentPhrase'] as Map<String, dynamic>?;
  final word = detail['word'] as String? ?? current?['word'] as String?;
  final code = detail['code'] as String?;
  final messages = <String>{
    if (detail['message'] case final String message) message,
    if (detail['impact'] case final String impact) impact,
    if (detail['suggestions'] case final List<dynamic> suggestions)
      for (final suggestion in suggestions.cast<Map<String, dynamic>>())
        if (suggestion['reason'] case final String reason) reason,
  };
  final name = [?word, ?code].join(' · ');
  final text = messages.join('\n');
  return SettingTile(
    label: name.isEmpty ? text : name,
    description: name.isEmpty || text.isEmpty ? null : text,
  );
}

/// Asks about words that a sync would delete here or in the cloud.
Future<bool?> confirmSyncDeletions(
  BuildContext context,
  UserDictionarySyncDto pending,
) {
  final none =
      pending.localDeletions.isEmpty && pending.serverDeletions.isEmpty;
  Widget group(String title, List<UserDictionaryDeletionDto> entries) =>
      SettingGroup(
        title: '$title ${entries.length} 条',
        children: [
          for (final entry in entries)
            _word(
              context,
              entry.word,
              '${entry.code}${entry.remove ? ' · 已移除' : ''}',
            ),
        ],
      );
  return showAppDialog<bool>(
    context,
    builder: (context) => DialogPane(
      title: '确认同步删除',
      actions: [
        AppButton(
          AppStrings.cancel,
          onPress: () => Navigator.pop(context, false),
        ),
        AppButton(
          '确认删除并同步',
          rank: ButtonRank.danger,
          onPress: none ? null : () => Navigator.pop(context, true),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s24,
        children: [
          if (pending.localDeletions.isNotEmpty)
            group('本地删除', pending.localDeletions),
          if (pending.serverDeletions.isNotEmpty)
            group('云端删除', pending.serverDeletions),
        ],
      ),
    ),
  );
}

Future<bool> reviewDictionaryDraft(
  BuildContext context,
  Map<String, dynamic> preview,
) async {
  while (context.mounted && await confirmSubmission(context, preview)) {
    final result = jsonDecode(
      await core.accountSubmitWords(previewJson: jsonEncode(preview)),
    ) as Map<String, dynamic>;
    if (result['confirmation'] case final Map<String, dynamic> next) {
      preview = next;
      continue;
    }
    if (result['status'] != 'Submitted') {
      throw StateError('${result['status']}');
    }
    return true;
  }
  return false;
}

Future<void> draftAddedWords(
  AppController controller,
  AccountUserDto account,
  String package,
  String schema,
  List<UserWordDto> entries, {
  bool explicitConsent = false,
}) async {
  if (controller.accountUser?.id != account.id) return;
  if (!controller.canContributeDictionary(package, schema)) {
    controller.showToast('词条已保存，只有官方键道6方案可以创建公共草稿');
    return;
  }
  try {
    for (var start = 0; start < entries.length; start += 500) {
      if (controller.accountUser?.id != account.id) return;
      final rows = [
        for (final entry in entries.skip(start).take(500))
          {'word': entry.word, 'code': entry.code},
      ];
      final result = await core.draftDictionaryContribution(
        expectedAccountId: account.id,
        schema: schema,
        entriesJson: jsonEncode({
          'package': package,
          if (explicitConsent) 'explicitConsent': true,
          'entries': rows,
        }),
      );
      if (controller.accountUser?.id == account.id) {
        final outcome = jsonDecode(result) as Map<String, dynamic>;
        controller.showToast(outcome['message'] as String);
      }
    }
  } catch (failure) {
    if (controller.accountUser?.id == account.id) {
      controller.showToast('词条已保存，公共草稿未完成：${errorText(failure)}');
    }
  }
}
