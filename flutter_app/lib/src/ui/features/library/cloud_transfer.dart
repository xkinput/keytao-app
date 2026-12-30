import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

/// Uploads a scheme after its files were shown, or downloads [packageId] at
/// once. True: done.
Future<bool?> showCloudPackageTransfer(
  BuildContext context,
  AppController controller, {
  required String schemeKey,
  String? packageId,
  int totalBytes = 0,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showAppDialog<bool>(
    context,
    dismissible: false,
    builder: (_) => _CloudPackageTransferDialog(
      controller: controller,
      schemeKey: schemeKey,
      packageId: packageId,
      totalBytes: totalBytes,
    ),
  );
}

class _CloudPackageTransferDialog extends StatefulWidget {
  const _CloudPackageTransferDialog({
    required this.controller,
    required this.schemeKey,
    required this.packageId,
    required this.totalBytes,
  });

  final AppController controller;
  final String schemeKey;
  final String? packageId;
  final int totalBytes;

  @override
  State<_CloudPackageTransferDialog> createState() =>
      _CloudPackageTransferDialogState();
}

class _CloudPackageTransferDialogState
    extends State<_CloudPackageTransferDialog> {
  Map<String, dynamic>? _preview;
  String? _error;
  bool _loading = true;
  bool _transferring = false;
  bool _succeeded = false;

  bool get _upload => widget.packageId == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (_upload) {
        try {
          final preview = await widget.controller.previewCloudPackage(
            widget.schemeKey,
          );
          if (!mounted) return;
          setState(() {
            _loading = false;
            _preview = preview;
            if (preview == null) {
              _error = widget.controller.cloudTransferError ?? '上传失败';
            }
          });
        } catch (failure) {
          if (mounted) {
            setState(() {
              _loading = false;
              _error = errorText(failure);
            });
          }
        }
      } else {
        await _transfer();
      }
    });
  }

  Future<void> _transfer() async {
    if (_transferring) return;
    setState(() {
      _loading = false;
      _transferring = true;
    });
    try {
      final c = widget.controller;
      final succeeded = _upload
          ? await c.uploadCloudPackage(
              widget.schemeKey,
              expectedSha256: _preview!['sha256'] as String,
            )
          : await c.downloadCloudPackage(widget.packageId!);
      if (!mounted) return;
      setState(() {
        _transferring = false;
        _succeeded = succeeded;
        if (!succeeded) {
          _error = c.cloudTransferError ?? (_upload ? '上传失败' : '下载失败');
        }
      });
      if (succeeded) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (mounted) Navigator.pop(context, true);
      }
    } catch (failure) {
      if (mounted) {
        setState(() {
          _transferring = false;
          _error = errorText(failure);
        });
      }
    }
  }

  List<({String name, int? size})>? _parseFiles(Object? raw) {
    if (raw is! List) return null;
    return [
      for (final item in raw)
        if (item is Map)
          (name: '${item['name'] ?? ''}', size: (item['size'] as num?)?.toInt())
        else if (item is String)
          (name: item, size: null),
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.controller,
      widget.controller.progressListenable,
    ]),
    builder: (context, _) {
      final palette = AppPalette.of(context);
      final progress = widget.controller.cloudTransferProgress;
      final matching =
          progress?.direction == (_upload ? 'upload' : 'download') &&
          progress?.schemeKey == widget.schemeKey;
      final total = matching
          ? progress!.totalBytes
          : BigInt.from(_preview?['archive_size'] as num? ?? widget.totalBytes);
      final sent = _succeeded
          ? total
          : matching
          ? progress!.bytesTransferred
          : BigInt.zero;
      final fraction = total > BigInt.zero
          ? (sent.toDouble() / total.toDouble()).clamp(0.0, 1.0)
          : 0.0;
      final name = widget.controller.packageDisplayName(widget.schemeKey);
      final muted = AppType.body
          .merge(AppType.tabular)
          .copyWith(color: palette.muted);
      final mono = codeStyle(
        context,
        AppType.caption.copyWith(height: 20 / 12, color: palette.ink),
      );
      final monoMuted = mono.copyWith(color: palette.muted);
      final canClose = !_loading && !_transferring && !_succeeded;
      final files = _parseFiles(_preview?['files']);
      return EditGuard(
        dirty: false,
        locked: !canClose,
        child: DialogPane(
          title: _upload ? '上传方案' : '下载方案',
          actions: [
            if (canClose && _error != null)
              AppButton('关闭', onPress: () => Navigator.pop(context, false))
            else if (canClose) ...[
              AppButton('取消', onPress: () => Navigator.pop(context, false)),
              AppButton('确认上传', rank: ButtonRank.primary, onPress: _transfer),
            ],
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              if (_loading) AppProgress(label: name),
              if (_error case final error?)
                NoticeBanner(tone: Tone.error, title: error),
              if (_succeeded)
                NoticeBanner(
                  tone: Tone.success,
                  title: _upload ? '上传成功' : '下载成功',
                ),
              if (_transferring || _succeeded)
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s8,
                  children: [
                    // Rounded down: 100% means done.
                    AppProgress(
                      label: name,
                      value: (fraction * 100).floorToDouble() / 100,
                    ),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        '${formatLogBytes(sent)} / ${formatLogBytes(total)}',
                        style: muted,
                      ),
                    ),
                  ],
                ),
              if (canClose && _error == null && files != null) ...[
                Text(
                  '${files.length} 个文件 · ${formatLogBytes(total)}',
                  style: AppType.body
                      .merge(AppType.tabular)
                      .copyWith(color: palette.ink),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(
                    child: SelectionArea(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final file in files)
                            Row(
                              spacing: AppSpace.s8,
                              children: [
                                Expanded(
                                  child: Text(
                                    file.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: mono,
                                  ),
                                ),
                                if (file.size case final size?)
                                  Text(
                                    formatLogBytes(BigInt.from(size)),
                                    style: monoMuted,
                                  ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}
