import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';

/// 从 Git 添加方案. With [existing] it starts from that source; when the scheme
/// is installed it changes where it comes from.
void showGitSchemeDialog(
  BuildContext context,
  AppController controller, {
  InstalledPackageDto? existing,
}) {
  showAppDialog<void>(
    context,
    builder: (_) => ListenableBuilder(
      listenable: controller,
      builder: (_, _) => _GitScheme(controller: controller, existing: existing),
    ),
  );
}

class _GitScheme extends StatefulWidget {
  const _GitScheme({required this.controller, this.existing});
  final AppController controller;
  final InstalledPackageDto? existing;

  @override
  State<_GitScheme> createState() => _GitSchemeState();
}

class _GitSchemeState extends State<_GitScheme> {
  late final _url = TextEditingController(
    text: widget.existing?.git?.repoUrl ?? '',
  );
  late final _branch = TextEditingController(
    text: widget.existing?.git?.branch ?? '',
  );
  late final _asset = TextEditingController(
    text: widget.existing?.git?.assetName ?? '',
  );
  late final _name = TextEditingController(
    text: widget.existing?.displayName ?? '',
  );
  late String _mode = widget.existing?.git?.mode == 'branch'
      ? 'branch'
      : 'release';
  bool _submitting = false;
  String? _error;

  bool get _isInstalled =>
      widget.controller.installedPackageFor(widget.existing?.schemeKey ?? '') !=
      null;

  @override
  void initState() {
    super.initState();
    _url.addListener(_onUrlChanged);
  }

  @override
  void dispose() {
    for (final text in [_url, _branch, _asset, _name]) {
      text.dispose();
    }
    super.dispose();
  }

  /// A pasted branch or release link also fills the other fields.
  void _onUrlChanged() {
    final uri = Uri.tryParse(_url.text.trim());
    setState(() {
      if (uri == null ||
          (uri.host != 'github.com' && uri.host != 'gitee.com') ||
          uri.pathSegments.length < 4) {
        return;
      }
      switch (uri.pathSegments.sublist(2)) {
        case ['tree', ...final branch] when _branch.text.trim().isEmpty:
          _mode = 'branch';
          _branch.text = branch.join('/');
        case ['releases', 'latest', 'download', final asset]
            when _asset.text.trim().isEmpty:
          _mode = 'release';
          _asset.text = asset;
      }
    });
  }

  Future<void> _submit() async {
    final c = widget.controller;
    final repoUrl = _url.text.trim();
    if (c.busy || _submitting) return;
    if (repoUrl.isEmpty) {
      setState(() => _error = '请输入 Git 仓库链接');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final ok = await c.importGitScheme(
      repoUrl: repoUrl,
      mode: _mode,
      branch: _mode == 'branch' ? _branch.text.trim() : null,
      assetName: _mode == 'release' ? _asset.text.trim() : null,
      displayName: _name.text.trim(),
      schemeKey: _isInstalled ? widget.existing?.schemeKey : null,
    );
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        _submitting = false;
        _error = c.packageError;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final busy = c.busy || _submitting;
    return DialogPane(
      title: _isInstalled ? '配置 Git 方案' : '从 Git 添加方案',
      actions: [
        AppButton(
          AppStrings.cancel,
          onPress: _submitting && c.canCancelDownload
              ? c.cancelDownload
              : busy
              ? null
              : () => Navigator.pop(context),
        ),
        AppButton(
          _isInstalled ? '保存并同步' : '下载并添加',
          key: const ValueKey('git-scheme-submit'),
          rank: ButtonRank.primary,
          busy: _submitting,
          onPress: !busy && _url.text.trim().isNotEmpty ? _submit : null,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          _field(
            'git-scheme-url',
            _url,
            'Git 链接',
            'https://github.com/owner/repo 或 Gitee 链接',
            keyboardType: TextInputType.url,
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s4,
            children: [
              ExcludeSemantics(
                child: Text(
                  '下载方式',
                  style: AppType.label.copyWith(
                    color: AppPalette.of(context).mutedControl,
                  ),
                ),
              ),
              Segmented<String>(
                key: const ValueKey('git-scheme-mode'),
                label: '下载方式',
                full: true,
                options: const {
                  'release': 'Release 发布包',
                  'branch': '仓库分支 Archive',
                },
                value: _mode,
                onChanged: busy
                    ? null
                    : (value) => setState(() => _mode = value),
              ),
            ],
          ),
          if (_mode == 'release')
            _field(
              'git-scheme-asset',
              _asset,
              '固定文件名（可选）',
              null,
              note: '留空自动选择发布包，或填写文件名，如 full.zip、full.7z',
            )
          else
            _field(
              'git-scheme-branch',
              _branch,
              '分支名称（可选）',
              null,
              note: '留空使用默认分支（如 main / master）',
            ),
          _field('git-scheme-name', _name, '方案名称（可选）', '留空自动识别方案名称'),
          if (_submitting && (c.isInstalling || c.isDeploying))
            ListenableBuilder(
              listenable: c.progressListenable,
              builder: (context, _) {
                if (c.installProgress != null || c.installFraction != null) {
                  return AppProgress(
                    label: c.installProgress?.message ?? c.progress,
                    value: switch (c.installProgress) {
                      final progress? => progress.percent.clamp(0, 100) / 100,
                      null => c.installFraction,
                    },
                  );
                }
                if (c.progress.isNotEmpty) {
                  return AppProgress(label: c.progress);
                }
                return const SizedBox.shrink();
              },
            ),
          if (_error case final error? when error.isNotEmpty)
            NoticeBanner(tone: Tone.error, title: error),
        ],
      ),
    );
  }

  Widget _field(
    String key,
    TextEditingController controller,
    String label,
    String? placeholder, {
    String? note,
    TextInputType? keyboardType,
  }) => AppTextField(
    key: ValueKey(key),
    label: label,
    controller: controller,
    placeholder: placeholder,
    note: note,
    keyboardType: keyboardType,
    enabled: !widget.controller.busy && !_submitting,
    onSubmitted: (_) => _submit(),
  );
}
