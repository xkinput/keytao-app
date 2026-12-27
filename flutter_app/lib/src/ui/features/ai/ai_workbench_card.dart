import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'plans.dart';

typedef _TransformSignature = ({
  String text,
  bool translate,
  String style,
  String targetLang,
});

/// Polish and translate workbench card.
class AiWorkbenchCard extends StatefulWidget {
  const AiWorkbenchCard({
    super.key,
    required this.controller,
    this.onHasOutputChanged,
  });

  final AppController controller;
  final ValueChanged<bool>? onHasOutputChanged;

  @override
  State<AiWorkbenchCard> createState() => _AiWorkbenchCardState();
}

class _AiWorkbenchCardState extends State<AiWorkbenchCard> {
  static const _modes = {false: '润色', true: '翻译'};
  static const _styles = {
    'natural': '自然',
    'formal': '正式',
    'concise': '简洁',
    'casual': '口语',
  };
  static const _languages = {
    'en': '英语 EN',
    'zh': '中文',
    'ja': '日语',
    'ko': '韩语',
    'fr': '法语',
    'de': '德语',
    'es': '西班牙语',
    'ru': '俄语',
  };

  final GlobalKey _fieldKey = GlobalKey();
  final TextEditingController _inputController = TextEditingController();
  final FocusNode _inputFocus = FocusNode(debugLabel: 'AiWorkbenchInput');

  bool _translate = false;
  bool _liveMode = false;
  String _style = 'natural';
  String _targetLang = 'en';

  bool _loading = false;
  String? _output;
  String? _note;
  String? _error;
  AiSubscriptionEntryReason? _subscriptionReason;
  bool _copied = false;
  bool _lastReportedOutput = false;

  _TransformSignature? _inFlightSignature;
  _TransformSignature? _completedSignature;
  String _lastTrimmedText = '';
  bool _wasComposing = false;

  Timer? _liveDebounce;
  Timer? _copiedTimer;
  int _requestId = 0;
  int _lastHandledNonce = 0;
  int? _lastAccountId;
  bool _wasOnAiPage = false;

  bool get _hasOutput =>
      _loading || _output != null || _note != null || _error != null;

  bool get _isEntitlementLoading {
    final c = widget.controller;
    return c.accountUser != null &&
        c.aiEntitlement == null &&
        c.aiEntitlementError == null;
  }

  bool get _workbenchEnabled {
    final c = widget.controller;
    return c.accountUser != null &&
        c.aiTransformBlockedNotice == null &&
        !_isEntitlementLoading;
  }

  _TransformSignature _signatureFor(String trimmed) => (
    text: trimmed,
    translate: _translate,
    style: _style,
    targetLang: _targetLang,
  );

  @override
  void initState() {
    super.initState();
    _lastAccountId = widget.controller.accountUser?.id;
    _wasOnAiPage = widget.controller.activePage == AppPage.ai;
    _inputController.addListener(_onTextControllerChanged);
    widget.controller.addListener(_onControllerChanged);
    _syncLaunchRequest();
  }

  @override
  void didUpdateWidget(covariant AiWorkbenchCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _lastAccountId = widget.controller.accountUser?.id;
      _wasOnAiPage = widget.controller.activePage == AppPage.ai;
      widget.controller.addListener(_onControllerChanged);
    }
    _syncLaunchRequest();
  }

  @override
  void dispose() {
    _inputController.removeListener(_onTextControllerChanged);
    widget.controller.removeListener(_onControllerChanged);
    _requestId++;
    _liveDebounce?.cancel();
    _copiedTimer?.cancel();
    _inputController.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _reportOutputState() {
    final has = _hasOutput;
    if (_lastReportedOutput == has) return;
    _lastReportedOutput = has;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onHasOutputChanged?.call(has);
    });
  }

  void _clearResultState() {
    _loading = false;
    _output = null;
    _note = null;
    _error = null;
    _subscriptionReason = null;
    _copied = false;
    _inFlightSignature = null;
    _completedSignature = null;
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final c = widget.controller;

    // Account switched or signed out: cancel in-flight requests and drop old
    // output so an answer from a previous account can never appear here.
    final accountId = c.accountUser?.id;
    if (accountId != _lastAccountId) {
      _lastAccountId = accountId;
      _requestId++;
      _liveDebounce?.cancel();
      _copiedTimer?.cancel();
      if (accountId == null) {
        _lastTrimmedText = '';
        _wasComposing = false;
        _inputController.clear();
      }
      setState(_clearResultState);
      _reportOutputState();
    }

    // Leaving the AI page in AppShell keeps State alive; cancel any in-flight
    // request so a late answer does not land after the user navigates away.
    final onAiPage = c.activePage == AppPage.ai;
    if (_wasOnAiPage && !onAiPage) {
      _requestId++;
      _liveDebounce?.cancel();
      _copiedTimer?.cancel();
      _inFlightSignature = null;
      if (_loading || _copied) {
        setState(() {
          _loading = false;
          _copied = false;
        });
        _reportOutputState();
      }
    }
    _wasOnAiPage = onAiPage;

    if (!_workbenchEnabled) {
      _liveDebounce?.cancel();
    }

    _syncLaunchRequest();
  }

  void _syncLaunchRequest() {
    final req = widget.controller.aiWorkbenchRequest;
    if (req == null || req.nonce == _lastHandledNonce) return;
    _lastHandledNonce = req.nonce;
    if (!mounted) return;
    final modeChanged = _translate != req.translate;
    _liveDebounce?.cancel();
    _requestId++;
    _inFlightSignature = null;
    setState(() {
      _translate = req.translate;
      _liveMode = req.live;
      _loading = false;
      _error = null;
      _subscriptionReason = null;
      if (modeChanged) {
        _output = null;
        _note = null;
        _copied = false;
        _completedSignature = null;
      }
    });
    _reportOutputState();
    if (_workbenchEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _workbenchEnabled) _inputFocus.requestFocus();
      });
      final trimmed = _inputController.text.trim();
      if (trimmed.isNotEmpty && !_inputController.value.composing.isValid) {
        final sig = _signatureFor(trimmed);
        if (sig != _inFlightSignature && sig != _completedSignature) {
          unawaited(_runTransform());
        }
      }
    }
  }

  void _onTextControllerChanged() {
    if (!mounted) return;
    final value = _inputController.value;
    final composing = value.composing.isValid;
    final trimmed = value.text.trim();

    if (composing) {
      _wasComposing = true;
      _liveDebounce?.cancel();
      return;
    }

    final committed = _wasComposing && !composing;
    _wasComposing = false;

    // Identical trimmed text (e.g. trailing space or caret move) must not
    // cancel a matching run, clear a matching answer, or resend in live mode.
    if (trimmed == _lastTrimmedText && !committed) {
      return;
    }

    if (trimmed != _lastTrimmedText) {
      _lastTrimmedText = trimmed;
      _liveDebounce?.cancel();
      _requestId++;
      setState(_clearResultState);
      _reportOutputState();
    }

    if (trimmed.isEmpty) return;
    if (!_liveMode || !_workbenchEnabled) return;
    _scheduleLiveTransform(trimmed);
  }

  void _scheduleLiveTransform(String trimmed) {
    _liveDebounce?.cancel();
    final sig = _signatureFor(trimmed);
    if (sig == _inFlightSignature || sig == _completedSignature) return;
    _liveDebounce = Timer(const Duration(milliseconds: 750), () {
      if (!mounted || !_liveMode || !_workbenchEnabled) return;
      if (_inputController.value.composing.isValid) return;
      final current = _inputController.text.trim();
      if (current.isEmpty) return;
      final currentSig = _signatureFor(current);
      if (currentSig == _inFlightSignature ||
          currentSig == _completedSignature) {
        return;
      }
      unawaited(_runTransform());
    });
  }

  void _stopTransform() {
    _liveDebounce?.cancel();
    _requestId++;
    _inFlightSignature = null;
    setState(() {
      _loading = false;
      _output = null;
      _note = null;
      _error = null;
      _subscriptionReason = null;
      _copied = false;
      _completedSignature = null;
    });
    _reportOutputState();
  }

  void _onOptionChanged() {
    _liveDebounce?.cancel();
    _requestId++;
    final hadOutputOrLive = _hasOutput || _liveMode;
    setState(_clearResultState);
    _reportOutputState();
    if (!_workbenchEnabled) return;
    if (_inputController.value.composing.isValid) return;
    final trimmed = _inputController.text.trim();
    if (trimmed.isNotEmpty && hadOutputOrLive) {
      unawaited(_runTransform());
    }
  }

  Future<void> _runTransform() async {
    _liveDebounce?.cancel();
    if (!_workbenchEnabled) return;
    final text = _inputController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _clearResultState();
        _error = '请输入需要处理的内容。';
      });
      _reportOutputState();
      return;
    }
    if (text.runes.length > 500) {
      setState(() {
        _clearResultState();
        _error = '请输入 1–500 个字符。';
      });
      _reportOutputState();
      return;
    }
    final reqId = ++_requestId;
    final accountId = widget.controller.accountUser?.id;
    final sig = _signatureFor(text);
    final startedOnAiPage = widget.controller.activePage == AppPage.ai;

    setState(() {
      _clearResultState();
      _loading = true;
      _inFlightSignature = sig;
    });
    _reportOutputState();

    final outcome = await widget.controller.runAiTransform(
      text: sig.text,
      translate: sig.translate,
      style: sig.style,
      targetLang: sig.targetLang,
    );

    if (!mounted ||
        reqId != _requestId ||
        widget.controller.accountUser?.id != accountId ||
        _inputController.text.trim() != sig.text ||
        (startedOnAiPage && widget.controller.activePage != AppPage.ai)) {
      return;
    }

    setState(() {
      _loading = false;
      _inFlightSignature = null;
      if (outcome.result != null) {
        if (!sig.translate && outcome.result == sig.text) {
          _output = null;
          _note = '当前表达已很通顺，无需修改。';
        } else {
          _output = outcome.result;
          _note = null;
        }
        _error = null;
        _subscriptionReason = null;
        _completedSignature = sig;
      } else {
        _output = null;
        _note = null;
        _error = outcome.error ?? 'AI 服务暂时不可用，请重试。';
        _subscriptionReason = outcome.subscriptionReason;
        _completedSignature = null;
      }
    });
    _reportOutputState();
  }

  Future<void> _copyResult() async {
    final text = _output;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    // Never intercept Enter while an IME composition is active (flutter#190525).
    if (_inputController.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isShiftPressed || keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    // Holding Enter sends once; swallow repeats so no newline is inserted.
    if (event is KeyDownEvent && _workbenchEnabled && !_loading) {
      unawaited(_runTransform());
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final compact = WidthClass.of(context) == WidthClass.compact;

    final signedIn = c.accountUser != null;
    final blockedNotice = c.aiTransformBlockedNotice;
    final stopped = !signedIn || blockedNotice != null || _isEntitlementLoading;
    final bare = stopped && !(blockedNotice != null && _hasOutput);
    final liveLabel = _translate ? '边输边译' : '边输边润色';

    final liveSwitch = AppSwitch(
      key: const ValueKey('ai-workbench-live-switch'),
      label: liveLabel,
      value: _liveMode,
      onChanged: (next) {
        setState(() => _liveMode = next);
        if (!next) {
          _liveDebounce?.cancel();
          return;
        }
        if (!_workbenchEnabled || _inputController.value.composing.isValid) {
          return;
        }
        final trimmed = _inputController.text.trim();
        if (trimmed.isEmpty) return;
        final sig = _signatureFor(trimmed);
        if (sig == _inFlightSignature || sig == _completedSignature) return;
        unawaited(_runTransform());
      },
    );

    final hint = !signedIn
        ? '请先登录 KeyTao 账号以使用 AI 润色、翻译、边输边译与边输边润色'
        : _liveMode
        ? (_translate
              ? '输入内容后停顿片刻，将自动实时译为目标语言…'
              : '输入内容后停顿片刻，将自动按所选风格实时润色…')
        : (_translate ? '输入要翻译的文字…' : '输入要润色的文字…');

    final modeControl = Segmented<bool>(
      label: '处理方式',
      options: _modes,
      value: _translate,
      full: compact,
      onChanged: (next) {
        if (_translate == next) return;
        _translate = next;
        _onOptionChanged();
      },
    );

    final optionControl = _translate
        ? AppSelect<String>(
            label: '目标语言',
            options: _languages,
            value: _targetLang,
            onChanged: (next) {
              if (_targetLang == next) return;
              _targetLang = next;
              _onOptionChanged();
            },
          )
        : Segmented<String>(
            label: '润色风格',
            options: _styles,
            value: _style,
            full: compact,
            onChanged: (next) {
              if (_style == next) return;
              _style = next;
              _onOptionChanged();
            },
          );

    return Semantics(
      container: true,
      child: Container(
        key: const ValueKey('ai-transform-workbench'),
        padding: const EdgeInsets.all(AppSpace.s16),
        decoration: AppDecoration(
          color: palette.surfaceFill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final bounded = constraints.hasBoundedHeight;
            final showField = !(blockedNotice != null && bare);
            final expandField = bounded && showField;
            final field = KeyedSubtree(
              key: const ValueKey('ai-workbench-input'),
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _handleKeyEvent,
                child: AppTextField(
                  key: _fieldKey,
                  label: _translate ? '要翻译的文字' : '要润色的文字',
                  hideLabel: true,
                  controller: _inputController,
                  focusNode: _inputFocus,
                  lines: bare ? 2 : 4,
                  expands: expandField,
                  enabled: !stopped,
                  placeholder: hint,
                  onSubmitted: (_) {
                    if (_inputController.value.composing.isValid) return;
                    if (_workbenchEnabled && !_loading) {
                      unawaited(_runTransform());
                    }
                  },
                ),
              ),
            );

            final headerAndTools = <Widget>[
              SectionHeader(
                title: 'AI 润色与翻译工作台',
                minHeight: 24,
                trailing: compact
                    ? const []
                    : [
                        ExcludeSemantics(
                          child: Text(
                            liveLabel,
                            style: AppType.body.copyWith(color: palette.muted),
                          ),
                        ),
                        liveSwitch,
                      ],
              ),
              Wrap(
                spacing: AppSpace.s8,
                runSpacing: AppSpace.s8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [modeControl, optionControl],
              ),
              if (compact)
                Row(
                  spacing: AppSpace.s8,
                  children: [
                    Expanded(
                      child: ExcludeSemantics(
                        child: Text(liveLabel, style: density.labelStyle),
                      ),
                    ),
                    liveSwitch,
                  ],
                ),
              if (blockedNotice != null)
                Semantics(
                  liveRegion: true,
                  child: Column(
                    key: const ValueKey('ai-workbench-quota-blocked'),
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: AppSpace.s4,
                    children: [
                      Text(blockedNotice.title, style: AppType.strong),
                      Text(
                        blockedNotice.detail,
                        style: AppType.body.copyWith(color: palette.muted),
                      ),
                    ],
                  ),
                ),
            ];

            final actionsRow = _buildActionsRow(
              context,
              stopped: stopped,
              bare: bare,
              blockedNotice: blockedNotice,
            );

            if (expandField) {
              return Column(
                mainAxisSize: MainAxisSize.max,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s12,
                children: [
                  ...headerAndTools,
                  Expanded(child: field),
                  if (!bare && _hasOutput) _buildOutputBox(context),
                  actionsRow,
                ],
              );
            }

            return Column(
              mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: bounded || constraints.minHeight > 0
                  ? MainAxisAlignment.spaceBetween
                  : MainAxisAlignment.start,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s12,
                  children: [
                    ...headerAndTools,
                    if (showField) field,
                    if (!bare && _hasOutput) _buildOutputBox(context),
                  ],
                ),
                actionsRow,
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildOutputBox(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);

    if (_error != null) {
      return Semantics(
        liveRegion: true,
        child: Container(
          key: const ValueKey('ai-workbench-output-error'),
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.all(AppSpace.s12),
          decoration: AppDecoration(
            color: palette.errorSoft,
            radius: density.controlRadius,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [
              Icon(
                AppIcons.alertCircle,
                size: AppIconSize.normal,
                color: palette.error,
              ),
              Expanded(
                child: SelectionArea(
                  child: Text(
                    _error!,
                    style: AppType.body.copyWith(color: palette.error),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final tinted = palette.onTint;
    return Semantics(
      liveRegion: true,
      child: Container(
        key: ValueKey(
          _loading ? 'ai-workbench-output-loading' : 'ai-workbench-output',
        ),
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.all(AppSpace.s12),
        decoration: AppDecoration(
          gradient: palette.softFill,
          radius: density.controlRadius,
        ),
        child: PaletteScope(
          palette: tinted,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [
              if (_loading) ...[
                Spinner(size: AppIconSize.normal, color: palette.onAccentSoft),
                Expanded(
                  child: Text(
                    _translate ? '正在生成译文…' : '正在生成润色建议…',
                    style: AppType.body.copyWith(color: tinted.muted),
                  ),
                ),
              ] else if (_note != null) ...[
                Icon(
                  AppIcons.circleCheck,
                  size: AppIconSize.normal,
                  color: palette.onAccentSoft,
                ),
                Expanded(
                  child: SelectionArea(
                    child: Text(_note!, style: AppType.body),
                  ),
                ),
              ] else if (_output != null) ...[
                Icon(
                  _translate ? AppIcons.language : AppIcons.sparkles,
                  size: AppIconSize.normal,
                  color: palette.onAccentSoft,
                ),
                Expanded(
                  child: SelectionArea(
                    child: Text(_output!, style: AppType.body),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  double _measureButtonWidth(
    BuildContext context,
    String label, {
    bool hasIcon = true,
  }) {
    final density = AppDensity.of(context);
    final baseText = DefaultTextStyle.of(context).style;
    final textWidth = TextPainter.computeMaxIntrinsicWidth(
      text: TextSpan(text: label, style: baseText.merge(AppType.strong)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    ).ceilToDouble();
    final padX = density.isTouch ? AppSpace.s16 : AppSpace.s12;
    final slop = Theme.of(context).platform == TargetPlatform.android ? 4.0 : 0.0;
    return padX * 2 +
        textWidth +
        (hasIcon ? density.icon + AppSpace.s8 : 0.0) +
        slop;
  }

  Widget _buildActionsRow(
    BuildContext context, {
    required bool stopped,
    required bool bare,
    required AiQuotaNotice? blockedNotice,
  }) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _inputController,
      builder: (context, value, _) {
        final count = value.text.runes.length;
        final overLimit = count > 500;
        final counterText = '$count / 500';
        final counterStyle = AppType.caption
            .merge(AppType.tabular)
            .copyWith(color: overLimit ? palette.error : palette.muted);
        final counter = Text(
          counterText,
          key: const ValueKey('ai-workbench-counter'),
          maxLines: 1,
          softWrap: false,
          style: counterStyle,
        );

        final submitLabel = _translate ? '立即翻译' : '立即润色';
        final copyLabel = _copied ? '已复制' : '复制结果';
        final showStop = _loading;
        final showUpgrade =
            !_loading && _subscriptionReason != null && blockedNotice == null;
        final showCopy = !_loading && _output != null;

        final buttons = <Widget>[
          if (showStop)
            AppButton(
              '停止',
              key: const ValueKey('ai-workbench-stop'),
              icon: AppIcons.x,
              onPress: _stopTransform,
            ),
          if (showUpgrade)
            AppButton(
              '升级额度',
              onPress: () => showAiSubscriptionDialog(
                context,
                c,
                reason: _subscriptionReason!,
              ),
            ),
          if (showCopy)
            AppButton(
              copyLabel,
              key: const ValueKey('ai-workbench-copy'),
              icon: _copied ? AppIcons.check : AppIcons.copy,
              onPress: _copyResult,
            ),
          AppButton(
            submitLabel,
            key: const ValueKey('ai-workbench-submit'),
            icon: _translate ? AppIcons.language : AppIcons.sparkles,
            rank: ButtonRank.primary,
            busy: _loading,
            onPress: !stopped && !_loading ? _runTransform : null,
          ),
        ];

        return LayoutBuilder(
          builder: (context, constraints) {
            final baseText = DefaultTextStyle.of(context).style;
            final counterWidth = bare
                ? 0.0
                : TextPainter.computeMaxIntrinsicWidth(
                    text: TextSpan(
                      text: counterText,
                      style: baseText.merge(counterStyle),
                    ),
                    textDirection: Directionality.of(context),
                    textScaler: MediaQuery.textScalerOf(context),
                  ).ceilToDouble();

            final buttonWidths = <double>[
              if (showStop) _measureButtonWidth(context, '停止'),
              if (showUpgrade)
                _measureButtonWidth(context, '升级额度', hasIcon: false),
              if (showCopy) _measureButtonWidth(context, copyLabel),
              _measureButtonWidth(context, submitLabel),
            ];
            final buttonsTotal =
                buttonWidths.fold(0.0, (sum, w) => sum + w) +
                AppSpace.s8 * (buttonWidths.length - 1);
            final singleLineWidth =
                (bare ? 0.0 : counterWidth + AppSpace.s8) + buttonsTotal + 4;

            if (singleLineWidth <= constraints.maxWidth) {
              return Row(
                spacing: AppSpace.s8,
                children: [
                  if (!bare) counter,
                  const Spacer(),
                  ...buttons,
                ],
              );
            }

            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                if (!bare) counter,
                ActionBar(alignment: WrapAlignment.end, children: buttons),
              ],
            );
          },
        );
      },
    );
  }
}
