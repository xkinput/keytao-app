import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../theme.dart' show appFontFallback;
import 'choice_lines.dart';

class PackageOrphanDirectory {
  PackageOrphanDirectory(this.path);

  final String path;
  final directories = <String, PackageOrphanDirectory>{};
  final files = <PackageOrphanFileDto>[];

  Iterable<PackageOrphanFileDto> get descendantFiles sync* {
    yield* files;
    for (final directory in directories.values) {
      yield* directory.descendantFiles;
    }
  }

  BigInt get totalSize =>
      descendantFiles.fold(BigInt.zero, (total, file) => total + file.size);

  bool? selectionState(Set<String> selected) {
    var count = 0;
    var selectedCount = 0;
    for (final file in descendantFiles) {
      count++;
      if (selected.contains(file.path)) selectedCount++;
    }
    if (selectedCount == 0) return false;
    return selectedCount == count ? true : null;
  }
}

bool _isMigrationBackup(PackageOrphanFileDto file) =>
    switch (file.path.split('/')) {
      ['migrations', final name] => name.isNotEmpty,
      _ => false,
    };

PackageOrphanDirectory buildPackageOrphanTree(
  Iterable<PackageOrphanFileDto> files,
) {
  final root = PackageOrphanDirectory('');
  for (final file in files) {
    final segments = file.path.split('/');
    var directory = root;
    for (final segment in segments.take(segments.length - 1)) {
      final path = directory.path.isEmpty
          ? segment
          : '${directory.path}/$segment';
      directory = directory.directories.putIfAbsent(
        segment,
        () => PackageOrphanDirectory(path),
      );
    }
    directory.files.add(file);
  }
  return root;
}

/// 清理残留文件.
void showPackageOrphans(BuildContext context, AppController controller) {
  showAppDialog<void>(
    context,
    large: true,
    fullPage: true,
    dismissible: false,
    builder: (_) => ListenableBuilder(
      listenable: controller,
      builder: (_, _) => _PackageOrphans(controller: controller),
    ),
  );
}

class _PackageOrphans extends StatefulWidget {
  const _PackageOrphans({required this.controller});
  final AppController controller;

  @override
  State<_PackageOrphans> createState() => _PackageOrphansState();
}

class _PackageOrphansState extends State<_PackageOrphans> {
  PackageOrphanReportDto? _report;
  final Set<String> _selected = {};
  final Set<String> _selectedBackups = {};
  final Set<String> _expanded = {};
  bool _loading = true;
  bool _moving = false;
  String? _error;
  String? _notice;

  int get _selectedCount => _selected.length + _selectedBackups.length;

  int _availableCount(PackageOrphanReportDto report) =>
      report.files.where((file) => !_isMigrationBackup(file)).length +
      report.keptBackups.length;

  bool _allSelected(PackageOrphanReportDto report) {
    final total = _availableCount(report);
    return total > 0 && _selectedCount == total;
  }

  void _toggleSelectAll(PackageOrphanReportDto report) {
    if (_allSelected(report)) {
      _selected.clear();
      _selectedBackups.clear();
    } else {
      _selected
        ..clear()
        ..addAll(
          report.files.where((f) => !_isMigrationBackup(f)).map((f) => f.path),
        );
      _selectedBackups
        ..clear()
        ..addAll(report.keptBackups.map((backup) => backup.backup));
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final report = await widget.controller.packageOrphanReport();
      if (!mounted) return;
      setState(() {
        _report = report;
        _selected.retainAll(report.files.map((f) => f.path).toSet());
        _selectedBackups.retainAll(
          report.keptBackups.map((b) => b.backup).toSet(),
        );
      });
    } catch (failure) {
      if (mounted) setState(() => _error = failure.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirmMove() async {
    final confirmed = await confirm(
      context,
      title: '将选中的 $_selectedCount 项移到废纸篓？',
      ok: '移到废纸篓',
      danger: true,
    );
    if (confirmed && mounted) await _move();
  }

  Future<void> _confirmDelete(PackageOrphanFileDto file) async {
    final confirmed = await confirm(
      context,
      title: '删除迁移备份',
      text: '将下列备份目录及其内容移到废纸篓？\n${_backupPath(file)}',
      ok: '移到废纸篓',
      danger: true,
    );
    if (confirmed && mounted) await _move(migration: file);
  }

  Future<void> _move({PackageOrphanFileDto? migration}) async {
    if (_moving || _report == null) return;
    final files = migration != null
        ? [migration]
        : _report!.files
              .where((file) => _selected.contains(file.path))
              .toList();
    final backups = migration != null
        ? const <PackageKeptBackupDto>[]
        : _report!.keptBackups
              .where((backup) => _selectedBackups.contains(backup.backup))
              .toList();
    final total = files.length + backups.length;
    setState(() {
      _moving = true;
      _error = null;
      _notice = null;
    });
    final c = widget.controller;
    final migrationPath = migration == null ? null : _backupPath(migration);
    final ok = await c.trashPackageOrphans(files, backups);
    if (ok && migrationPath != null && migrationPath == c.migrationBackupDir) {
      await c.dismissMigrationBackupNotice();
    }
    if (!mounted) return;
    setState(() {
      _notice = ok ? '已移到废纸篓（$total 项）' : null;
      _error = ok ? null : widget.controller.error ?? '移动失败，请刷新后重试。';
    });
    await _load();
    if (mounted) setState(() => _moving = false);
  }

  String _backupPath(PackageOrphanFileDto file) =>
      Directory(widget.controller.info.userRoot).uri
          .resolveUri(Uri(pathSegments: file.path.split('/')))
          .toFilePath();

  @override
  Widget build(BuildContext context) {
    final report = _report;
    final hasItems = report != null && _availableCount(report) > 0;
    final migrations = report?.files.where(_isMigrationBackup).toList() ?? [];
    return PopScope(
      canPop: !_moving,
      child: DialogPane(
        title: '清理残留文件',
        actions: [
          if (hasItems)
            AppButton(
              _allSelected(report) ? '取消全选' : '全选',
              rank: ButtonRank.ghost,
              onPress: _loading || _moving
                  ? null
                  : () => setState(() => _toggleSelectAll(report)),
            ),
          AppButton(
            AppStrings.close,
            onPress: _moving ? null : () => Navigator.pop(context),
          ),
          if (hasItems)
            AppButton(
              '移到废纸篓 ($_selectedCount)',
              rank: ButtonRank.danger,
              onPress: _loading || _moving || _selectedCount == 0
                  ? null
                  : _confirmMove,
            ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s16,
          children: [
            if (_moving)
              const AppProgress(label: '正在移到废纸篓…')
            else if (_loading)
              const AppProgress(label: '正在扫描…'),
            if (_error case final error?)
              NoticeBanner(tone: Tone.error, title: error),
            if (_notice case final notice?)
              NoticeBanner(icon: AppIcons.circleCheck, title: notice),
            if (report != null) ...[
              if (!hasItems && migrations.isEmpty)
                const EmptyState(
                  icon: AppIcons.circleCheck,
                  title: '没有发现残留文件。',
                ),
              if (report.files.length > migrations.length)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ..._treeRows(
                      buildPackageOrphanTree(
                        report.files.where((f) => !_isMigrationBackup(f)),
                      ),
                    ),
                  ],
                ),
              if (report.keptBackups.isNotEmpty)
                _Titled('已保留的文件备份', [
                  for (final backup in report.keptBackups) _keptBackup(backup),
                ]),
              if (migrations.isNotEmpty)
                _Titled('迁移备份', [
                  for (final file in migrations) _migrationBackup(file),
                ]),
            ],
            ?_recentOperations(),
          ],
        ),
      ),
    );
  }

  Widget _keptBackup(PackageKeptBackupDto backup) => GroupCheckbox(
    label: backup.path,
    semanticsLabel: '选择备份 ${backup.path}',
    description: '备份：${backup.backup}',
    strong: false,
    value: _selectedBackups.contains(backup.backup),
    onChanged: _moving
        ? null
        : (value) => setState(
            () => value
                ? _selectedBackups.add(backup.backup)
                : _selectedBackups.remove(backup.backup),
          ),
  );

  TextStyle _mono(BuildContext context) => AppType.caption
      .merge(AppType.tabular)
      .copyWith(
        height: 20 / 12,
        fontFamily: 'Menlo',
        fontFamilyFallback: [
          'Consolas',
          'monospace',
          ...appFontFallback(context),
        ],
      );

  static const _monoStrut = StrutStyle(
    fontSize: 12,
    height: 20 / 12,
    leadingDistribution: TextLeadingDistribution.even,
    forceStrutHeight: true,
  );

  Widget _migrationBackup(PackageOrphanFileDto file) {
    final c = widget.controller;
    final path = _backupPath(file);
    final label = file.size > BigInt.zero
        ? '${file.path} · ${formatLogBytes(file.size)}'
        : file.path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectionArea(
          child: Text(label, style: _mono(context), strutStyle: _monoStrut),
        ),
        ActionBar(
          children: [
            if (c.isMobile)
              AppButton(
                '复制目录',
                icon: AppIcons.copy,
                onPress: _moving
                    ? null
                    : () async {
                        await Clipboard.setData(ClipboardData(text: path));
                        if (mounted) c.showToast('已复制备份目录');
                      },
              )
            else
              AppButton(
                '打开目录',
                icon: AppIcons.folderOpen,
                onPress: _moving
                    ? null
                    : () async {
                        if (!await c.open(path) && mounted) {
                          setState(() => _error = c.error ?? '无法打开备份目录。');
                        }
                      },
              ),
            AppButton(
              '删除',
              icon: AppIcons.trash,
              rank: ButtonRank.danger,
              onPress: _moving ? null : () => _confirmDelete(file),
            ),
          ],
        ),
      ],
    );
  }

  Iterable<Widget> _treeRows(
    PackageOrphanDirectory parent, [
    int depth = 0,
  ]) sync* {
    final indent = EdgeInsets.only(left: depth * AppSpace.s24);
    for (final entry in parent.directories.entries) {
      final directory = entry.value;
      final legacyBackups = directory.path == 'legacy-backup';
      final selected = directory.selectionState(_selected);
      final expanded = _expanded.contains(directory.path);
      final count = directory.descendantFiles.length;
      yield Padding(
        padding: indent,
        child: Row(
          spacing: AppSpace.s8,
          children: [
            AppIconButton(
              expanded ? AppIcons.chevronDown : AppIcons.chevronRight,
              label: '${expanded ? '收起' : '展开'} ${directory.path}/',
              expanded: expanded,
              onPress: () => setState(
                () => expanded
                    ? _expanded.remove(directory.path)
                    : _expanded.add(directory.path),
              ),
            ),
            Expanded(
              child: GroupCheckbox(
                label: legacyBackups ? '旧布局备份' : entry.key,
                semanticsLabel: '选择 ${directory.path}/',
                description: legacyBackups
                    ? '$count 份'
                    : '$count 个文件 · ${formatLogBytes(directory.totalSize)}',
                value: selected,
                onChanged: _moving
                    ? null
                    : (value) => setState(() {
                        final paths = directory.descendantFiles.map(
                          (file) => file.path,
                        );
                        value
                            ? _selected.addAll(paths)
                            : _selected.removeAll(paths);
                      }),
              ),
            ),
          ],
        ),
      );
      if (expanded) yield* _treeRows(directory, depth + 1);
    }
    for (final file in parent.files) {
      yield Padding(
        // Below the text of its folder.
        padding:
            indent +
            EdgeInsets.only(left: AppDensity.of(context).control + AppSpace.s8),
        child: GroupCheckbox(
          label: file.path.split('/').last,
          semanticsLabel: '选择 ${file.path}',
          strong: false,
          description: parent.path == 'legacy-backup'
              ? null
              : formatLogBytes(file.size),
          value: _selected.contains(file.path),
          onChanged: _moving
              ? null
              : (value) => setState(
                  () => value
                      ? _selected.add(file.path)
                      : _selected.remove(file.path),
                ),
        ),
      );
    }
  }

  /// `[21:38:02] [DEPLOY] …`, as the controller writes it.
  static ({String? time, String message}) _splitLog(String line) {
    final match = RegExp(r'^\[(\d{2}:\d{2}):\d{2}\] (.+)$').firstMatch(line);
    return match == null
        ? (time: null, message: line)
        : (time: match[1], message: match[2]!);
  }

  Widget? _recentOperations() {
    final logs = widget.controller.operationLogs.reversed
        .where(
          (line) =>
              line.contains('[DEPLOY]') ||
              line.contains('[DEPLOY ERROR]') ||
              line.contains('[MIGRATE]'),
        )
        .take(8)
        .toList();
    if (logs.isEmpty) return null;
    final palette = AppPalette.of(context);
    final lineStyle = _mono(context);
    return _Titled('部署与迁移记录', [
      SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final line in logs)
              if (_splitLog(line) case (:final time, :final message))
                Text.rich(
                  TextSpan(
                    style: lineStyle.copyWith(
                      color: operationLogKind(line) == LogLineKind.error
                          ? palette.error
                          : palette.ink,
                    ),
                    children: [
                      if (time case final time?)
                        TextSpan(
                          text: time,
                          style: TextStyle(color: palette.muted),
                        ),
                      TextSpan(text: time == null ? message : ' $message'),
                    ],
                  ),
                  strutStyle: _monoStrut,
                ),
          ],
        ),
      ),
    ]);
  }
}

class _Titled extends StatelessWidget {
  const _Titled(this.title, this.children);
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(header: true, child: Text(title, style: AppType.strong)),
      ...children,
    ],
  );
}
