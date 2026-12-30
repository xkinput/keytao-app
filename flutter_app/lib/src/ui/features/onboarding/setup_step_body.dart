import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'scheme_picker.dart';
import 'setup_parts.dart';

String setupStepTitle(SetupStep step) =>
    step == SetupStep.storage ? AppStrings.grantStorage : step.title;

final _invisibleBreaks = RegExp(r'[\u200B\u2060]');

/// Keeps Unix paths together after breaking before the leading slash, matching
/// Chromium line breaking without changing the spoken or copied path.
String _breakPath(String text) {
  final slash = text.indexOf('/');
  if (slash < 0) return text;
  final end = text.indexOf(RegExp(r'\s'), slash);
  final pathEnd = end < 0 ? text.length : end;
  final path = text.substring(slash, pathEnd).replaceAll('/', '/\u2060');
  return '${text.substring(0, slash)}\u200B$path${text.substring(pathEnd)}';
}

/// What to do in one step, its state and its buttons.
class SetupStepBody extends StatelessWidget {
  const SetupStepBody({
    super.key,
    required this.controller,
    required this.step,
    this.iosAccessProbed = false,
    this.onIosSettingsOpened,
  });
  final AppController controller;
  final SetupStep step;
  final bool iosAccessProbed;
  final VoidCallback? onIosSettingsOpened;

  bool get _done => step.isComplete(controller);
  bool get _isSchemeStep => step == SetupStep.chooseScheme;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final compact = WidthClass.of(context) == WidthClass.compact;
    if (step == SetupStep.finish && _done) return const _Ready();
    final messages = [
      if (c.isAndroid && !_isSchemeStep) ...[
        c.imeMessage,
        c.storage?['message'] as String?,
      ],
    ];
    final localError =
        !c.isMobile &&
            _isSchemeStep &&
            c.local == null &&
            c.error?.isNotEmpty == true
        ? c.error
        : null;
    final setupError = _isSchemeStep
        ? (c.setupInstallError ?? c.installError)
        : null;
    final errors = {
      if (c.isMobile && !_isSchemeStep)
        c.error
      else if (step == SetupStep.component)
        c.macosImeError,
    };
    final guide = _guide;
    final installing = _isSchemeStep && (c.setupInstalling || c.isInstalling || c.isDeploying);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            if (guide.isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s4,
                children: [
                  for (final line in guide)
                    step == SetupStep.storage
                        ? _PlainCopyText(display: _breakPath(line), plain: line)
                        : Text(line),
                ],
              ),
            if (step == SetupStep.component)
              SetupBox(
                children: [
                  SetupRow(
                    label: SetupStep.component.title,
                    description:
                        (_done ? c.macosIme?.appPath : c.macosIme?.message) ??
                        (_done ? null : '未检测到 KeyTao 输入法组件'),
                    control: StatusDot(
                      _done ? '已安装' : '未安装',
                      tone: _done ? Tone.success : Tone.warning,
                    ),
                  ),
                ],
              ),
            if (step == SetupStep.fullAccess &&
                c.isIos &&
                iosAccessProbed &&
                !_done)
              _KeyboardProbe(c),
            if (_isSchemeStep) SetupSchemePicker(controller: c),
            for (final message in messages)
              if (message?.isNotEmpty == true)
                Text(
                  message!,
                  style: AppType.body.copyWith(
                    color: AppPalette.of(context).muted,
                  ),
                ),
            if (localError != null && localError != setupError)
              SelectionArea(
                child: NoticeBanner(
                  tone: Tone.error,
                  title: localError,
                  actions: [
                    AppButton(
                      '重试',
                      icon: AppIcons.refresh,
                      onPress: c.setupBusy ? null : c.refreshState,
                    ),
                  ],
                ),
              ),
            for (final error in errors)
              if (error?.isNotEmpty == true)
                SelectionArea(
                  child: NoticeBanner(tone: Tone.error, title: error!),
                ),
            if (c.checkingStorage || installing)
              ListenableBuilder(
                listenable: c.progressListenable,
                builder: (context, _) => AppProgress(
                  label: c.checkingStorage
                      ? AppStrings.checkingPermission
                      : c.setupInstallProgressLabel,
                  value: c.checkingStorage
                      ? null
                      : c.setupInstallProgressValue,
                ),
              )
            else if (setupError != null && setupError.isNotEmpty)
              SelectionArea(
                child: NoticeBanner(
                  tone: Tone.error,
                  title: setupError,
                  actions: [
                    AppButton(
                      '重试',
                      icon: AppIcons.refresh,
                      rank: ButtonRank.primary,
                      onPress: c.setupBusy ? null : c.installSetupScheme,
                    ),
                  ],
                ),
              ),
          ],
        ),
        if (_hasActions(installing: installing, hasSetupError: setupError?.isNotEmpty == true)) ...[
          SizedBox(height: compact ? AppSpace.s12 : AppSpace.s16),
          if (_isSchemeStep && compact && c.operationLogCount == 0)
            _installButton(block: true)
          else
            ActionBar(
              children: [
                if (_isSchemeStep && !installing && setupError?.isNotEmpty != true)
                  _installButton(block: false)
                else
                  ?_action,
                if ((c.isMobile && !_isSchemeStep) || step == SetupStep.component)
                  AppButton(
                    AppStrings.recheck,
                    icon: AppIcons.refresh,
                    onPress: c.setupBusy ? null : c.refreshState,
                  ),
                if (_isSchemeStep && c.operationLogCount > 0)
                  AppButton(
                    AppStrings.operationLogCount(c.operationLogCount),
                    rank: ButtonRank.ghost,
                    onPress: () => _openLogs(context),
                  ),
              ],
            ),
        ],
      ],
    );
  }

  Widget _installButton({required bool block}) => AppButton(
    '安装并使用',
    icon: AppIcons.download,
    block: block,
    rank: _done ? ButtonRank.secondary : ButtonRank.primary,
    onPress: controller.setupBusy ? null : controller.installSetupScheme,
  );

  bool _hasActions({required bool installing, required bool hasSetupError}) {
    if (_isSchemeStep) {
      return (!installing && !hasSetupError) || controller.operationLogCount > 0;
    }
    return _action != null || controller.isMobile || step == SetupStep.component;
  }

  List<String> get _guide => switch (step) {
    SetupStep.enable when controller.isIos => const [
      AppStrings.iosAddKeyboard,
      AppStrings.iosChooseKeyboard,
    ],
    SetupStep.enable => const [AppStrings.enableDescription],
    SetupStep.fullAccess => const [
      AppStrings.iosEnableFullAccess,
      AppStrings.iosFullAccessDescription,
    ],
    SetupStep.select => const [AppStrings.selectDescription],
    SetupStep.storage => [controller.permissionDescription],
    SetupStep.chooseScheme => const [],
    SetupStep.component => const ['安装 KeyTao 输入法组件后，重新检测安装状态。'],
    SetupStep.finish => [
      controller.systemSetupReady
          ? '暂未安装方案，可先跳过进入应用，或返回选择方案。'
          : AppStrings.finishSetupFirst,
    ],
  };

  /// The primary button until the step is done. Then 继续 is.
  Widget? get _action {
    final c = controller;
    Widget button(
      String label, {
      IconData? icon,
      bool busy = false,
      ButtonRank? rank,
      required VoidCallback? onPress,
    }) => AppButton(
      label,
      icon: icon,
      busy: busy,
      rank: rank ?? (_done ? ButtonRank.secondary : ButtonRank.primary),
      onPress: onPress,
    );
    return switch (step) {
      SetupStep.enable => button(
        AppStrings.openSystemSettings,
        onPress: c.setupBusy ? null : c.openInputMethodSettings,
      ),
      SetupStep.fullAccess => button(
        AppStrings.openSystemSettings,
        rank: _done || iosAccessProbed
            ? ButtonRank.secondary
            : ButtonRank.primary,
        onPress: c.setupBusy
            ? null
            : () {
                onIosSettingsOpened?.call();
                c.openInputMethodSettings();
              },
      ),
      SetupStep.select => button(
        AppStrings.chooseKeytao,
        onPress: c.setupBusy || c.ime?['canShowPicker'] != true
            ? null
            : c.showInputMethodPicker,
      ),
      SetupStep.storage => button(
        AppStrings.authorizeStorage,
        onPress: c.canOpenStorageSettings
            ? c.openStoragePermissionSettings
            : null,
      ),
      SetupStep.component when !_done => button(
        '下载安装包',
        icon: AppIcons.externalLink,
        onPress: c.setupBusy ? null : () => c.open(installPageUrl),
      ),
      SetupStep.chooseScheme || SetupStep.component || SetupStep.finish => null,
    };
  }

  /// Opens the live operation logs dialog above onboarding.
  void _openLogs(BuildContext context) {
    unawaited(
      showAppDialog<void>(
        context,
        builder: (_) => _OperationLogsDialog(controller: controller),
      ),
    );
  }
}

/// Renders [display] for layout while preserving [plain] for semantics and copy.
class _PlainCopyText extends StatelessWidget {
  const _PlainCopyText({required this.display, required this.plain});
  final String display;
  final String plain;

  @override
  Widget build(BuildContext context) {
    final text = Text(display, semanticsLabel: plain);
    if (SelectionContainer.maybeOf(context) == null) return text;
    return CopyEdit(
      edit: (text) => text.replaceAll(_invisibleBreaks, ''),
      child: text,
    );
  }
}

/// iOS reports the full access of the keyboard only once it is typed with.
class _KeyboardProbe extends StatefulWidget {
  const _KeyboardProbe(this.controller);
  final AppController controller;

  @override
  State<_KeyboardProbe> createState() => _KeyboardProbeState();
}

class _KeyboardProbeState extends State<_KeyboardProbe> {
  final _text = TextEditingController();
  Timer? _timer;
  bool _checking = false;

  void _onFocus(bool focused) {
    _timer?.cancel();
    if (!focused) return;
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) => _check());
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      await widget.controller.refreshIosKeyboardStatus();
    } finally {
      _checking = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      const Text('长按地球键切换到 KeyTao，然后随意输入。'),
      Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: _onFocus,
        child: AppTextField(
          label: AppStrings.testInput,
          hideLabel: true,
          placeholder: AppStrings.testInput,
          controller: _text,
          onChanged: (_) => _check(),
          onSubmitted: (_) => _check(),
        ),
      ),
    ],
  );
}

class _OperationLogsDialog extends StatefulWidget {
  const _OperationLogsDialog({required this.controller});
  final AppController controller;

  @override
  State<_OperationLogsDialog> createState() => _OperationLogsDialogState();
}

class _OperationLogsDialogState extends State<_OperationLogsDialog> {
  final _scroll = ScrollController();
  final _tailKey = GlobalKey();

  /// The lines before it grow upwards from the scroll offset 0, the others
  /// down from there: new ones move nothing while the user reads older ones.
  late int _anchor = widget.controller.operationLogs.length;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onLogsChanged);
  }

  void _onLogsChanged() {
    final count = widget.controller.operationLogs.length;
    final position = _scroll.hasClients ? _scroll.position : null;
    final atEnd =
        position == null || position.pixels >= position.maxScrollExtent - 2;
    setState(() {
      if (atEnd || count < _anchor) _anchor = count;
    });
    if (atEnd && position != null && position.pixels != 0) _scroll.jumpTo(0);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onLogsChanged);
    _scroll.dispose();
    super.dispose();
  }

  /// What the rest of the dialog leaves, so that only the lines scroll.
  double _maxHeight(BuildContext context) =>
      (MediaQuery.sizeOf(context).height -
              160 -
              MediaQuery.textScalerOf(context).scale(60))
          .clamp(80.0, 360.0);

  /// The height of all lines, at most [max]. Measures no more than that.
  double _height(BuildContext context, double width, double max) {
    final defaults = DefaultTextStyle.of(context);
    var style = defaults.style.merge(_lineStyle);
    if (MediaQuery.boldTextOf(context)) {
      style = style.copyWith(fontWeight: FontWeight.bold);
    }
    var height = -AppSpace.s8;
    for (final line in widget.controller.operationLogs.reversed) {
      final painter = TextPainter(
        text: TextSpan(text: line, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        textHeightBehavior: defaults.textHeightBehavior,
        locale: Localizations.maybeLocaleOf(context),
      )..layout(maxWidth: width);
      height += painter.height + AppSpace.s8;
      painter.dispose();
      if (height >= max) return max;
    }
    return height;
  }

  static final _lineStyle = AppType.body.merge(AppType.tabular);

  Widget _line(AppPalette palette, int index, String text) => Padding(
    key: ValueKey(index),
    padding: EdgeInsets.only(top: index == 0 ? 0 : AppSpace.s8),
    child: CopyEdit(
      edit: (text) => '$text\n',
      child: Text(
        text,
        style: _lineStyle.copyWith(
          color: text.contains('ERROR') || text.contains('失败')
              ? palette.error
              : text.contains('部署完成')
              ? palette.success
              : palette.ink,
        ),
      ),
    ),
  );

  /// The lines before the anchor, the newest first, or those after it.
  Widget _lines({Key? key, required bool before}) {
    final palette = AppPalette.of(context);
    final entries = widget.controller.operationLogs;
    final count = before ? _anchor : entries.length - _anchor;
    return SliverList.builder(
      key: key,
      itemCount: count,
      findChildIndexCallback: (key) {
        final line = (key as ValueKey<int>).value;
        final index = before ? _anchor - 1 - line : line - _anchor;
        return index >= 0 && index < count ? index : null;
      },
      itemBuilder: (context, index) {
        final line = before ? _anchor - 1 - index : _anchor + index;
        return _line(palette, line, entries[line]);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final entries = widget.controller.operationLogs;
    final Widget body;
    if (entries.isEmpty) {
      body = Text(
        AppStrings.noLogs,
        style: AppType.body.copyWith(color: palette.muted),
      );
    } else {
      final max = _maxHeight(context);
      body = LayoutBuilder(
        builder: (context, constraints) => SizedBox(
          height: _height(context, constraints.maxWidth, max),
          child: SelectionArea(
            child: CopyEdit(
              edit: CopyEdit.stripTrailingNewline,
              child: CustomScrollView(
                controller: _scroll,
                anchor: 1,
                center: _tailKey,
                slivers: [
                  _lines(before: true),
                  _lines(key: _tailKey, before: false),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return DialogPane(
      title: AppStrings.operationLogs,
      actions: [
        AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
      ],
      child: body,
    );
  }
}

class _Ready extends StatelessWidget {
  const _Ready();

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      spacing: AppSpace.s16,
      children: [
        Container(
          width: 64,
          height: 64,
          alignment: Alignment.center,
          decoration: AppDecoration(
            color: palette.successBackground,
            radius: AppRadius.full,
          ),
          child: Icon(
            AppIcons.check,
            size: AppIconSize.large,
            color: palette.successForeground,
          ),
        ),
        const Text(
          '设置已就绪，点击完成开始使用 KeyTao。',
          textAlign: TextAlign.center,
          style: AppType.large,
        ),
      ],
    );
  }
}
