import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../theme.dart' show appFontFallback;

/// 更新内容 of 键道6. The controller has it only while 键道6 is the selected
/// scheme, else it is loaded here and the selection stays.
void showChangelog(BuildContext context, AppController c) {
  final known = c.changelogBody == null ? null : c.latestRelease;
  showAppDialog<void>(context, builder: (_) => _Changelog(known: known));
}

class _Changelog extends StatefulWidget {
  const _Changelog({required this.known});
  final ReleaseInfoDto? known;

  @override
  State<_Changelog> createState() => _ChangelogState();
}

class _ChangelogState extends State<_Changelog> {
  late Future<ReleaseInfoDto>? _loading = widget.known == null ? _load() : null;

  Future<ReleaseInfoDto> _load() async => core.fetchLatestRelease();

  @override
  Widget build(BuildContext context) => FutureBuilder<ReleaseInfoDto>(
    future: _loading,
    initialData: widget.known,
    builder: (context, result) {
      final release = result.data;
      return DialogPane(
        title: release == null
            ? AppStrings.changelog
            : AppStrings.changelogTitle(
                release.name.isEmpty ? release.version : release.name,
              ),
        actions: [
          AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
        ],
        child: _content(result),
      );
    },
  );

  Widget _content(AsyncSnapshot<ReleaseInfoDto> result) {
    if (result.connectionState == ConnectionState.waiting) {
      return const Skeleton(lines: 5);
    }
    if (result.error case final error?) {
      return NoticeBanner(
        tone: Tone.error,
        title: '${AppStrings.releaseFailure}${errorText(error)}',
        actions: [
          AppButton(
            '重试',
            icon: AppIcons.refresh,
            // As a body: setState refuses a callback that returns a Future.
            onPress: () => setState(() {
              _loading = _load();
            }),
          ),
        ],
      );
    }
    final body = result.requireData.body;
    if (body.isEmpty) {
      return const EmptyState(icon: AppIcons.fileDescription, title: '暂无更新内容');
    }
    return SelectionArea(
      child: Text(
        body,
        style: AppType.caption.copyWith(
          height: 20 / 12,
          fontFamily: 'Menlo',
          fontFamilyFallback: [
            'Consolas',
            'monospace',
            ...appFontFallback(context),
          ],
        ),
        strutStyle: const StrutStyle(
          fontSize: 12,
          height: 20 / 12,
          leadingDistribution: TextLeadingDistribution.even,
          forceStrutHeight: true,
        ),
      ),
    );
  }
}
