import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;

/// The system input method of a desktop, with the engine switch in it.
class DesktopImeCard extends StatelessWidget {
  const DesktopImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => switch (controller.info.platform) {
    BridgePlatform.windows => WindowsImeCard(controller: controller),
    BridgePlatform.linux => LinuxImeCard(controller: controller),
    _ => MacosImeCard(controller: controller),
  };
}

class MacosImeCard extends StatelessWidget {
  const MacosImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    // The badge speaks of librime while libjd is still on its way.
    final hidden =
        c.prefersLibjd && !c.isUsingLibjd && c.macosIme?.installed == true;
    return _ImeCard(
      controller: c,
      title: AppStrings.macosIme,
      description: c.macosIme?.appPath,
      status: hidden
          ? null
          : StatusDot(
              c.macosImeBadgeText,
              tone: switch (c.macosImeBadge) {
                ImeBadgeState.checking => Tone.neutral,
                ImeBadgeState.componentMissing => Tone.error,
                ImeBadgeState.ready => Tone.success,
                _ => Tone.warning,
              },
            ),
      errors: [?c.macosImeError],
    );
  }
}

class WindowsImeCard extends StatelessWidget {
  const WindowsImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.windowsIme;
    final busy = c.windowsRegistrationBusy;
    final checking = busy || s == null && c.windowsImeError == null;
    final tone = checking || s == null
        ? Tone.neutral
        : s.registered
        ? Tone.success
        : switch (s.registrationState) {
            'failed' || 'repair_failed' || 'missing_runtime' => Tone.error,
            _ => Tone.warning,
          };
    Tone need(bool done) => done ? Tone.success : Tone.error;
    final paths = {
      if (s?.runtimeDir case final path? when path.isNotEmpty)
        AppStrings.runtime: path,
      if (s?.registeredPath case final path? when path.isNotEmpty)
        AppStrings.registeredPath: path,
      if (s?.profileStatus case final status? when status.isNotEmpty)
        _profile: status,
    };
    final registration = s == null
        ? ''
        : s.registered
        ? AppStrings.registered
        : s.registrationState == 'partial'
        ? AppStrings.partiallyRegistered
        : AppStrings.notRegistered;
    return _ImeCard(
      controller: c,
      title: AppStrings.windowsIme,
      status: StatusDot(
        busy
            ? c.windowsRegistrationLabel
            : checking
            ? AppStrings.checkingRegistration
            : c.windowsRegistrationLabel,
        tone: tone,
      ),
      onRecheck: c.refreshWindowsIme,
      rechecking: checking,
      showEngine: !checking,
      errors: [?c.windowsImeError, ?c.imeUiError],
      children: [
        if (checking) ...[
          const AppProgress(label: AppStrings.windowsChecking),
          const Skeleton(lines: 4),
        ] else if (s != null) ...[
          _Checks([
            _Check.split(
              AppStrings.windowsPackage(s.packaged),
              need(s.packaged),
            ),
            _Check.split(AppStrings.windowsRegistration(registration), tone),
            _Check.split(
              AppStrings.windowsDll(s.registeredDll),
              need(s.registeredDll),
            ),
            _Check(
              _profile,
              AppStrings.windowsProfile(s.profileEnabled).split(' ').last,
              need(s.profileEnabled),
            ),
          ]),
          if (paths.isNotEmpty) _Paths(paths),
          if (s.message.isNotEmpty) _Message(s.message),
        ],
      ],
    );
  }

  static const _profile = '输入法配置';
}

class LinuxImeCard extends StatelessWidget {
  const LinuxImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.linuxIme;
    final running = s?.running == true;
    return _ImeCard(
      controller: c,
      title: AppStrings.linuxIme,
      description: s?.command,
      status: StatusDot(
        running ? AppStrings.running : AppStrings.notRunning,
        tone: running ? Tone.success : Tone.warning,
      ),
      errors: [?c.linuxImeError],
      children: [
        if (s != null) ...[
          _Checks([
            _Check(
              '会话',
              s.kdeSession ? AppStrings.kdeSession : AppStrings.nonKdeSession,
              Tone.success,
            ),
            if (s.kdeSession)
              _Check.split(
                AppStrings.kdeConfiguration(s.kdeConfigured),
                s.kdeConfigured ? Tone.success : Tone.warning,
              ),
            if (s.managedPid case final pid? when pid != 0)
              _Check('进程', AppStrings.managedPid(pid), Tone.success),
            if (s.kdeNativeProcesses > 0)
              _Check.split(
                AppStrings.kdeProcesses(s.kdeNativeProcesses),
                Tone.success,
              ),
            if (s.fallbackProcesses > 0)
              _Check.split(
                AppStrings.fallbackProcesses(s.fallbackProcesses),
                Tone.success,
              ),
          ]),
          if (s.message.isNotEmpty) _Message(s.message),
        ],
      ],
    );
  }
}

class _ImeCard extends StatelessWidget {
  const _ImeCard({
    required this.controller,
    required this.title,
    this.description,
    required this.status,
    this.onRecheck,
    this.rechecking = false,
    this.showEngine = true,
    this.errors = const [],
    this.children = const [],
  });
  final AppController controller;
  final String title;
  final String? description;
  final Widget? status;
  final VoidCallback? onRecheck;
  final bool rechecking;
  final bool showEngine;
  final List<String> errors;
  final List<Widget> children;

  // Paths, the command and messages can be copied.
  @override
  Widget build(BuildContext context) => SelectionArea(
    child: AppCard(
      look: CardLook.hero,
      leading: const IconTile.icon(AppIcons.keyboard),
      title: title,
      description: description,
      trailing: [
        ?status,
        if (onRecheck != null)
          AppIconButton(
            AppIcons.refresh,
            label: AppStrings.recheck,
            busy: rechecking,
            onPress: rechecking ? null : onRecheck,
          ),
      ],
      children: [
        ...children,
        for (final error in errors) _Message(error, error: true),
        if (showEngine) _EngineRow(controller),
      ],
    ),
  );
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.error = false});
  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Semantics(
      container: true,
      liveRegion: error,
      child: Text(
        text,
        style: AppType.body.copyWith(
          color: error ? palette.error : palette.muted,
        ),
      ),
    );
  }
}

/// What the card says about the engine, also on the page 系统与应用.
String engineHint(AppController c) => switch (c.inputEngineTransition) {
  true => AppStrings.enablingAlgorithmEngine,
  false => AppStrings.disablingAlgorithmEngine,
  null =>
    c.info.platform == BridgePlatform.macOs
        ? AppStrings.macosAlgorithmEngineHint
        : AppStrings.algorithmEngineHint,
};

class _EngineRow extends StatelessWidget {
  const _EngineRow(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    return SearchMark(
      label: AppStrings.algorithmEngine,
      radius: AppRadius.md,
      child: Container(
        padding: const EdgeInsets.only(top: 9, bottom: 2),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: palette.line)),
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    AppStrings.algorithmEngine,
                    style: AppDensity.of(context).labelStyle,
                  ),
                  Text(
                    engineHint(c),
                    style: AppType.caption.copyWith(color: palette.muted),
                  ),
                ],
              ),
            ),
            AppSwitch(
              label: AppStrings.algorithmEngine,
              value: c.inputEngineEnabled,
              onChanged: c.busy ? null : c.setInputEngineEnabled,
            ),
          ],
        ),
      ),
    );
  }
}

/// One finding: a name above its value.
class _Check {
  const _Check(this.name, this.value, this.tone);

  /// `安装包 完整` is a name and its value.
  _Check.split(String text, this.tone)
    : name = text.split(' ').first,
      value = text.substring(text.indexOf(' ') + 1);

  final String name;
  final String value;
  final Tone tone;
}

class _Checks extends StatelessWidget {
  const _Checks(this.checks);
  final List<_Check> checks;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = AppSpace.s12;
      final least = MediaQuery.textScalerOf(context).scale(144);
      final columns = ((box.maxWidth + gap) ~/ (least + gap)).clamp(
        1,
        checks.length,
      );
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: gap,
        children: [
          for (var start = 0; start < checks.length; start += columns)
            Row(
              spacing: gap,
              children: [
                for (var i = 0; i < columns; i++)
                  Expanded(
                    child: start + i < checks.length
                        ? _cell(context, checks[start + i])
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
        ],
      );
    },
  );

  Widget _cell(BuildContext context, _Check check) {
    final palette = AppPalette.of(context);
    return Semantics(
      container: true,
      label: '${check.name} ${check.value}',
      excludeSemantics: true,
      child: Row(
        spacing: AppSpace.s8,
        children: [
          Icon(
            switch (check.tone) {
              Tone.success => AppIcons.circleCheck,
              Tone.warning => AppIcons.alertCircle,
              Tone.error => AppIcons.circleX,
              _ => AppIcons.circle,
            },
            size: AppIconSize.normal,
            color: switch (check.tone) {
              Tone.success => palette.success,
              Tone.warning => palette.warningText,
              Tone.error => palette.error,
              _ => palette.muted,
            },
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  check.name,
                  style: AppType.caption.copyWith(color: palette.muted),
                ),
                Text(check.value, style: AppType.strong),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Paths extends StatelessWidget {
  const _Paths(this.paths);
  final Map<String, String> paths;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.only(top: AppSpace.s12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: palette.line)),
      ),
      child: Table(
        columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
        children: [
          for (final (index, MapEntry(key: name, value: path))
              in paths.entries.indexed)
            TableRow(
              children: [
                Padding(
                  padding: EdgeInsets.only(
                    top: index == 0 ? 0 : AppSpace.s4,
                    right: AppSpace.s12,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 48),
                    child: Text(
                      name,
                      style: AppType.body.copyWith(color: palette.muted),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(top: index == 0 ? 0 : AppSpace.s4),
                  child: Text(path, style: AppType.body),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
