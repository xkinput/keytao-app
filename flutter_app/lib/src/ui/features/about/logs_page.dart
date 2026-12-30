import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import '../../theme.dart' show appFontFallback;

enum LogSource {
  operation('操作', AppStrings.operationLogs),
  runtime('运行', AppStrings.structuredRuntimeLogs),
  ime('输入法', 'keytao-ime', '系统服务进程'),
  app('界面', 'keytao-app', '当前界面进程');

  const LogSource(this.short, this.title, [this.process]);
  final String short, title;
  final String? process;
}

void openLogs(
  BuildContext context,
  AppController controller, {
  LogSource source = LogSource.operation,
}) {
  if (controller.bridgeReady) controller.refreshLogs();
  openSubPage(
    context,
    controller,
    (_) => LogsPage(controller: controller, source: source),
    listenable: Listenable.merge([controller, controller.progressListenable]),
  );
}

class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.controller, required this.source});
  final AppController controller;

  /// Shown first.
  final LogSource source;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  late var _source = widget.source;

  AppController get _c => widget.controller;

  @override
  Widget build(BuildContext context) {
    final columns = WidthClass.of(context) >= WidthClass.expanded;
    final gap = columns ? WidthClass.of(context).gutter : AppSpace.s24;
    final viewer = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Segmented<LogSource>(
            label: '日志来源',
            full: AppDensity.of(context).isTouch,
            options: {
              for (final source in LogSource.values) source: source.short,
            },
            value: _source,
            // The other logs are read by the core.
            onChanged: _c.bridgeReady
                ? (source) => setState(() => _source = source)
                : null,
          ),
        ),
        if (_c.debugError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
        _viewer(context),
      ],
    );
    final side = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [_settings(context), _files(context)],
    );
    return PageScaffold(
      title: '日志',
      onBack: () => Navigator.pop(context),
      form: !columns,
      children: [
        if (columns)
          PageColumns(flex: const [8, 4], children: [viewer, side])
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: gap,
            children: [viewer, side],
          ),
      ],
    );
  }

  Widget _viewer(BuildContext context) {
    final log = switch (_source) {
      LogSource.runtime => _c.runtimeLog,
      LogSource.ime => _c.systemLogs?.ime,
      LogSource.app => _c.systemLogs?.app,
      LogSource.operation => null,
    };
    final operation = _source == LogSource.operation;
    final lines = operation ? _c.operationLogs : log?.lines ?? const <String>[];
    final idle = _c.canEditLogs;
    return AppCard(
      children: [
        SectionHeader(
          title: _source.title,
          description: _source.process,
          // One or two lines: the same height for every log.
          minHeight: 44,
          trailing: [
            _flush([
              if (!operation)
                AppIconButton(
                  AppIcons.refresh,
                  label: AppStrings.refresh,
                  onPress: idle ? _c.refreshLogs : null,
                ),
              if (!operation && _c.isAndroid)
                AppIconButton(
                  AppIcons.share,
                  label: AppStrings.share,
                  onPress: idle ? _c.shareLogs : null,
                ),
              // The core can clear the runtime log only.
              if (operation || _source == LogSource.runtime)
                AppIconButton(
                  AppIcons.trash,
                  label: operation
                      ? AppStrings.clearOperationLogs
                      : AppStrings.clear,
                  onPress: lines.isEmpty || !operation && !idle
                      ? null
                      : () => _clear(context, operation: operation),
                ),
            ]),
          ],
        ),
        if (_c.logsLoading && !operation) const AppProgress(label: '正在读取日志'),
        if (_c.isAndroid && !operation)
          if (_c.sharedLogResultText case final text?)
            SelectionArea(child: Text(text, style: AppType.body)),
        _LogView(
          key: ValueKey(_source),
          title: _source.title,
          note: log?.truncated == true
              ? AppStrings.recentLines(lines.length)
              : null,
          lines: lines,
        ),
      ],
    );
  }

  Future<void> _clear(BuildContext context, {required bool operation}) async {
    if (!await confirm(
      context,
      title: operation ? '清空操作日志？' : '清空运行日志？',
      text: operation ? null : '只清空运行日志，其他两份会保留。',
      ok: AppStrings.clear,
      danger: true,
    )) {
      return;
    }
    if (operation) {
      _c.clearOperationLogs();
      if (context.mounted) showToast(context, '已清空操作日志');
    } else if (context.mounted) {
      await _tell(context, _c.clearLogs);
    }
  }

  /// Runs [action] and shows what the controller has to say about it.
  Future<void> _tell(
    BuildContext context,
    Future<bool> Function() action,
  ) async {
    if (!await action() || !context.mounted) return;
    if (_c.debugNotice case final notice?) showToast(context, notice);
  }

  Widget _settings(BuildContext context) {
    final settings = _c.logSettings;
    final ready = _c.canEditLogs && settings != null;
    final touch = AppDensity.of(context).isTouch;
    return SettingGroup(
      title: AppStrings.runtimeLogs,
      children: [
        SettingTile(
          label: '记录运行日志',
          control: AppSwitch(
            label: '记录运行日志',
            value: settings?.enabled ?? false,
            onChanged: ready
                ? (value) => _c.saveLogSettings(value, settings.level)
                : null,
          ),
        ),
        SettingTile(
          label: AppStrings.logLevel,
          enabled: settings?.enabled ?? false,
          control: Padding(
            padding: EdgeInsets.symmetric(vertical: touch ? AppSpace.s4 : 0),
            child: Segmented<RuntimeLogLevelDto>(
              label: AppStrings.logLevel,
              options: logLevels,
              value: settings?.level ?? RuntimeLogLevelDto.info,
              onChanged: ready && settings.enabled
                  ? (value) => _c.saveLogSettings(true, value)
                  : null,
            ),
          ),
        ),
      ],
    );
  }

  Widget _files(BuildContext context) {
    final files = _c.logSettings?.files ?? const <RuntimeLogFileInfoDto>[];
    final directory = _c.isMobile ? null : _c.logDirectory;
    return SettingGroup(
      title: '日志文件',
      description: _c.logStatsText,
      children: [
        for (final file in files)
          SettingTile(label: file.name, value: formatLogBytes(file.size)),
        if (directory != null)
          SettingTile(
            label: AppStrings.directory,
            description: directory,
            control: _flush([
              AppIconButton(
                AppIcons.copy,
                label: AppStrings.copyPath,
                onPress: () => _tell(context, _c.copyLogDirectory),
              ),
              AppIconButton(
                AppIcons.folderOpen,
                label: AppStrings.openLogDirectory,
                onPress: _c.openLogDirectory,
              ),
            ]),
          ),
        if (files.isEmpty && directory == null)
          const SettingTile(label: AppStrings.noLogs),
      ],
    );
  }
}

/// The symbols of the buttons end with the card, not their clear edges.
Widget _flush(List<Widget> buttons) => Transform.translate(
  offset: const Offset(AppSpace.s8, 0),
  child: Row(mainAxisSize: MainAxisSize.min, children: buttons),
);

/// The lines of one log. Its lower edge can be dragged.
class _LogView extends StatefulWidget {
  const _LogView({
    super.key,
    required this.title,
    this.note,
    required this.lines,
  });
  final String title;

  /// Above the first line.
  final String? note;
  final List<String> lines;

  @override
  State<_LogView> createState() => _LogViewState();
}

class _LogViewState extends State<_LogView> {
  double _dragged = 0;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final usual = WidthClass.of(context) >= WidthClass.expanded ? 480.0 : 320.0;
    final lines = widget.lines;
    // Its line takes nothing of the space inside.
    return DecoratedBox(
      decoration: AppDecoration(
        color: palette.fieldFill,
        border: palette.line,
        radius: AppRadius.sm,
      ),
      child: SizedBox(
        height: usual + _dragged,
        child: Stack(
          children: [
            if (lines.isEmpty)
              const Padding(
                padding: EdgeInsets.all(AppSpace.s12),
                child: EmptyState(
                  icon: AppIcons.fileDescription,
                  title: AppStrings.noLogs,
                ),
              )
            else
              Semantics(
                container: true,
                label: widget.title,
                child: SelectionArea(
                  child: CopyEdit(
                    edit: CopyEdit.stripTrailingNewline,
                    child: ListView.builder(
                      primary: false,
                      padding: const EdgeInsets.all(AppSpace.s12),
                      itemCount: lines.length + (widget.note == null ? 0 : 1),
                      itemBuilder: (context, index) => switch (widget.note) {
                        final note? when index == 0 => _line(
                          context,
                          note,
                          palette.muted,
                        ),
                        final note => _line(
                          context,
                          lines[index - (note == null ? 0 : 1)],
                        ),
                      },
                    ),
                  ),
                ),
              ),
            Positioned(
              right: 0,
              bottom: 0,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeUpDown,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (drag) => setState(
                    () => _dragged = (_dragged + drag.delta.dy).clamp(
                      160 - usual,
                      1200,
                    ),
                  ),
                  child: SizedBox.square(
                    dimension: 24,
                    child: CustomPaint(painter: _Grip(palette.muted)),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _line(BuildContext context, String line, [Color? color]) {
    final palette = AppPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpace.s2),
      child: CopyEdit(
        edit: (text) => '$text\n',
        child: Text(
          line,
          // Latin and Chinese on one line would be higher than the others.
          strutStyle: StrutStyle(
            fontSize: AppType.caption.fontSize,
            height: AppType.caption.height,
            leadingDistribution: TextLeadingDistribution.even,
            forceStrutHeight: true,
          ),
          style: AppType.caption.copyWith(
            fontFamily: 'Menlo',
            fontFamilyFallback: [
              'Consolas',
              'monospace',
              ...appFontFallback(context),
            ],
            color:
                color ??
                switch (operationLogKind(line)) {
                  LogLineKind.error => palette.error,
                  LogLineKind.warning => palette.warningText,
                  LogLineKind.deploy => palette.success,
                  LogLineKind.merged => palette.accentText,
                  LogLineKind.normal when line.contains('VERBOSE') =>
                    palette.muted,
                  LogLineKind.normal => palette.ink,
                },
          ),
        ),
      ),
    );
  }
}

/// Two short lines in the corner, as browsers draw it on a text field.
class _Grip extends CustomPainter {
  const _Grip(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (final length in const [4.0, 9.0]) {
      canvas.drawLine(
        Offset(size.width - 4 - length, size.height - 4),
        Offset(size.width - 4, size.height - 4 - length),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_Grip old) => color != old.color;
}
