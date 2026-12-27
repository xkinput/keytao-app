import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'user_words_page.dart';

/// What a deployment cleaned up in the user words. Input and scheme page show
/// it too.
class UserWordsNotice extends StatelessWidget {
  const UserWordsNotice({
    super.key,
    required this.controller,
    this.includeScheme = false,
  });
  final AppController controller;
  final bool includeScheme;

  static bool any(AppController c) =>
      c.userWordsReport != null || c.userWordsReportError != null;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (!any(c)) return const SizedBox.shrink();
    final report = c.userWordsReport;
    final error = c.userWordsReportError;
    final scheme = c.userWordsReportScheme;
    final title = includeScheme && scheme != null && scheme.isNotEmpty
        ? '${c.packageDisplayName(scheme)} · 自造词'
        : '自造词';
    return NoticeBanner(
      tone: error == null ? Tone.accent : Tone.error,
      icon: error == null ? AppIcons.book : null,
      title: title,
      description: [
        if (report != null)
          '已移除重复 ${report.removed.length} 条，冲突 ${report.conflicts.length} 条',
        ?error,
      ].join('\n'),
      actions: [
        if (report != null)
          AppButton(
            report.conflicts.isEmpty ? '查看自造词' : '查看冲突',
            onPress: c.busyOutsideDeployment
                ? null
                : () => openUserWords(
                    context,
                    c,
                    schemeKey: scheme,
                    conflictsOnly: report.conflicts.isNotEmpty,
                  ),
          ),
      ],
      onDismiss: c.dismissUserWordsReport,
      dismissLabel: '关闭',
    );
  }
}
