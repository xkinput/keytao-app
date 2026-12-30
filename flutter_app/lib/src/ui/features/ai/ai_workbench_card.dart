import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;
import 'plans.dart';

typedef _TransformSignature = ({
  String text,
  bool translate,
  String style,
  String targetLang,
});

enum _OwedRun { live, immediate }

/// Single source of truth for the active or finished workbench run.
class _WorkbenchRun {
  const _WorkbenchRun.running(this.signature)
    : running = true,
      output = null,
      note = null,
      error = null,
      subscriptionReason = null;

  const _WorkbenchRun.done(
    this.signature, {
    this.output,
    this.note,
    this.error,
    this.subscriptionReason,
  }) : running = false;

  final _TransformSignature signature;
  final bool running;
  final String? output, note, error;
  final AiSubscriptionEntryReason? subscriptionReason;

  bool get hasResult => output != null || note != null;
  bool get hasContent => running || hasResult || error != null;
}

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

class _AiWorkbenchMemory {
  TextEditingValue input = TextEditingValue.empty;
  bool translate = false;
  bool liveMode = false;
  String style = 'natural';
  String targetLang = 'en';
  String committedText = '';
  _WorkbenchRun? run;
  int lastHandledNonce = 0;
  int? lastAccountId;
}

final _aiWorkbenchMemory = Expando<_AiWorkbenchMemory>();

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

  final TextEditingController _inputController = TextEditingController();
  final FocusNode _inputFocus = FocusNode(debugLabel: 'AiWorkbenchInput');

  bool _translate = false;
  bool _liveMode = false;
  String _style = 'natural';
  String _targetLang = 'en';

  /// Trimmed committed text (held steady while an IME composition is open).
  String _committedText = '';
  _WorkbenchRun? _run;
  _OwedRun? _owedRun;
  bool _copied = false;
  bool _lastReportedOutput = false;

  Timer? _liveDebounce;
  Timer? _copiedTimer;
  int _requestId = 0;
  int _lastHandledNonce = 0;
  int? _lastAccountId;
  bool _wasOnAiPage = false;

  bool get _loading => _run?.running == true;
  bool get _hasOutput => _run?.hasContent == true;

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

  _TransformSignature get _currentSignature => (
    text: _committedText,
    translate: _translate,
    style: _style,
    targetLang: _targetLang,
  );

  void _saveMemory() {
    final memory = _aiWorkbenchMemory[widget.controller] ??=
        _AiWorkbenchMemory();
    memory
      ..input = _inputController.value
      ..translate = _translate
      ..liveMode = _liveMode
      ..style = _style
      ..targetLang = _targetLang
      ..committedText = _committedText
      ..run = _run?.running == true ? null : _run
      ..lastHandledNonce = _lastHandledNonce
      ..lastAccountId = _lastAccountId;
  }

  void _restoreMemory() {
    final memory = _aiWorkbenchMemory[widget.controller];
    final accountId = widget.controller.accountUser?.id;
    if (memory == null) {
      _lastAccountId = accountId;
      return;
    }
    if (memory.lastAccountId != accountId) {
      _lastAccountId = accountId;
      if (accountId == null) {
        _committedText = '';
        _inputController.clear();
      } else {
        _inputController.value = memory.input;
        _committedText = memory.committedText;
      }
      _translate = memory.translate;
      _liveMode = memory.liveMode;
      _style = memory.style;
      _targetLang = memory.targetLang;
      _run = null;
      _lastHandledNonce = memory.lastHandledNonce;
      return;
    }
    _inputController.value = memory.input;
    _translate = memory.translate;
    _liveMode = memory.liveMode;
    _style = memory.style;
    _targetLang = memory.targetLang;
    _committedText = memory.committedText;
    _run = memory.run;
    _lastHandledNonce = memory.lastHandledNonce;
    _lastAccountId = memory.lastAccountId;
  }

  @override
  void initState() {
    super.initState();
    _restoreMemory();
    _wasOnAiPage = widget.controller.activePage == AppPage.ai;
    _inputController.addListener(_onTextControllerChanged);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.activePageChanges.addListener(_onControllerChanged);
    _syncLaunchRequest();
    if (_hasOutput) _reportOutputState();
  }

  @override
  void didUpdateWidget(covariant AiWorkbenchCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      oldWidget.controller.activePageChanges.removeListener(
        _onControllerChanged,
      );
      _restoreMemory();
      _wasOnAiPage = widget.controller.activePage == AppPage.ai;
      widget.controller.addListener(_onControllerChanged);
      widget.controller.activePageChanges.addListener(_onControllerChanged);
    }
    _syncLaunchRequest();
  }

  @override
  void dispose() {
    _saveMemory();
    _inputController.removeListener(_onTextControllerChanged);
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.activePageChanges.removeListener(_onControllerChanged);
    _requestId++;
    _owedRun = null;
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

  void _oweRun(_OwedRun kind) {
    if (_owedRun == _OwedRun.immediate) return;
    _owedRun = kind;
  }

  void _setRun(_WorkbenchRun? next) {
    _copiedTimer?.cancel();
    setState(() {
      _run = next;
      _copied = false;
    });
    _reportOutputState();
  }

  void _dropRun({bool clearOwed = true}) {
    _liveDebounce?.cancel();
    _requestId++;
    if (clearOwed) _owedRun = null;
    if (_run == null && !_copied) return;
    _setRun(null);
  }

  /// Drops any run whose signature no longer matches [_currentSignature].
  void _syncRunSignature({bool clearOwed = true}) {
    final run = _run;
    if (run != null && run.signature != _currentSignature) {
      _dropRun(clearOwed: clearOwed);
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final c = widget.controller;

    final accountId = c.accountUser?.id;
    if (accountId != _lastAccountId) {
      _lastAccountId = accountId;
      _dropRun();
      if (accountId == null) {
        _committedText = '';
        _inputController.clear();
      }
    }

    final onAiPage = c.activePage == AppPage.ai;
    if (_wasOnAiPage && !onAiPage) {
      _liveDebounce?.cancel();
      _copiedTimer?.cancel();
      _owedRun = null;
      if (_loading) {
        _dropRun();
      } else {
        _requestId++;
        if (_copied) setState(() => _copied = false);
      }
    }
    _wasOnAiPage = onAiPage;

    if (!_workbenchEnabled) {
      _liveDebounce?.cancel();
      _owedRun = null;
    }
    _syncLaunchRequest();
  }

  void _syncLaunchRequest() {
    final req = widget.controller.aiWorkbenchRequest;
    if (req == null || req.nonce == _lastHandledNonce) return;
    _lastHandledNonce = req.nonce;
    if (!mounted) return;

    _liveDebounce?.cancel();
    if (!req.live && _owedRun == _OwedRun.live) _owedRun = null;
    setState(() {
      _translate = req.translate;
      _liveMode = req.live;
    });
    _syncRunSignature(clearOwed: false);

    if (_workbenchEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _workbenchEnabled) _inputFocus.requestFocus();
      });
      unawaited(_startTransform(owedOnComposing: _OwedRun.immediate));
    }
  }

  void _scheduleLiveTransform() {
    _liveDebounce?.cancel();
    final run = _run;
    final sig = _currentSignature;
    if (run != null && run.signature == sig && (run.running || run.hasResult)) {
      return;
    }
    _liveDebounce = Timer(const Duration(milliseconds: 750), () {
      if (mounted && _liveMode) {
        unawaited(_startTransform(owedOnComposing: _OwedRun.live));
      }
    });
  }

  void _onTextControllerChanged() {
    if (!mounted) return;
    final value = _inputController.value;
    // Rule 1: while composing, keep committed signature and existing run steady,
    // and remember if an opening composition cancelled a waiting live timer.
    if (value.composing.isValid) {
      if (_liveDebounce?.isActive == true) {
        _liveDebounce?.cancel();
        _oweRun(_OwedRun.live);
      }
      return;
    }

    final trimmed = value.text.trim();
    final textChanged = trimmed != _committedText;
    final owed = _owedRun;
    if (!textChanged && owed == null) return;

    _owedRun = null;
    if (textChanged) {
      _committedText = trimmed;
      _liveDebounce?.cancel();
      _syncRunSignature(clearOwed: false);
    }

    if (_committedText.isEmpty) {
      _liveDebounce?.cancel();
      return;
    }
    if (!_workbenchEnabled) return;

    if (owed == _OwedRun.immediate) {
      unawaited(_startTransform());
      return;
    }
    if (_liveMode && (textChanged || owed == _OwedRun.live)) {
      _scheduleLiveTransform();
    }
  }

  void _onOptionChanged() {
    final shouldRun = _hasOutput || _liveMode;
    _liveDebounce?.cancel();
    setState(() {});
    _syncRunSignature(clearOwed: false);
    if (shouldRun) {
      unawaited(_startTransform(owedOnComposing: _OwedRun.immediate));
    }
  }

  /// Single entry point for button, Enter, live mode, option changes and links.
  Future<void> _startTransform({
    bool force = false,
    bool commitComposing = false,
    bool validateEmpty = false,
    _OwedRun? owedOnComposing,
  }) async {
    _liveDebounce?.cancel();
    if (!_workbenchEnabled) return;

    if (_inputController.value.composing.isValid) {
      if (!commitComposing) {
        if (owedOnComposing != null) {
          final existing = _run;
          final alreadySatisfied =
              existing != null &&
              existing.signature == _currentSignature &&
              (existing.running || existing.hasResult);
          if (!alreadySatisfied) _oweRun(owedOnComposing);
        }
        return;
      }
      // Rule 4: commit shown text before sending so reverting later drops it.
      _inputController.value = _inputController.value.copyWith(
        composing: TextRange.empty,
      );
      _liveDebounce?.cancel();
    }

    _owedRun = null;
    final sig = _currentSignature;
    if (sig.text.isEmpty) {
      if (!validateEmpty) return;
      _requestId++;
      _setRun(_WorkbenchRun.done(sig, error: '请输入需要处理的内容。'));
      return;
    }
    if (sig.text.runes.length > 500) {
      _requestId++;
      _setRun(_WorkbenchRun.done(sig, error: '请输入 1–500 个字符。'));
      return;
    }

    final existing = _run;
    if (existing != null &&
        existing.signature == sig &&
        (existing.running || (!force && existing.hasResult))) {
      return;
    }

    final reqId = ++_requestId;
    final accountId = widget.controller.accountUser?.id;
    final startedOnAiPage = widget.controller.activePage == AppPage.ai;
    _setRun(_WorkbenchRun.running(sig));

    final outcome = await widget.controller.runAiTransform(
      text: sig.text,
      translate: sig.translate,
      style: sig.style,
      targetLang: sig.targetLang,
    );

    // Rule 2: store answer when request id, account and page still match.
    if (!mounted ||
        reqId != _requestId ||
        widget.controller.accountUser?.id != accountId ||
        (startedOnAiPage && widget.controller.activePage != AppPage.ai)) {
      return;
    }

    final result = outcome.result;
    _setRun(
      result != null
          ? (!sig.translate && result == sig.text
                ? _WorkbenchRun.done(sig, note: '当前表达已很通顺，无需修改。')
                : _WorkbenchRun.done(sig, output: result))
          : _WorkbenchRun.done(
              sig,
              error: outcome.error ?? 'AI 服务暂时不可用，请重试。',
              subscriptionReason: outcome.subscriptionReason,
            ),
    );
  }

  Future<void> _copyResult() async {
    final text = _run?.output;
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
    if (!isEnter || _inputController.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    final kb = HardwareKeyboard.instance;
    if (kb.isShiftPressed || kb.isAltPressed) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      unawaited(_startTransform(force: true, validateEmpty: true));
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
    final showField = !(blockedNotice != null && bare);
    final liveLabel = _translate ? '边输边译' : '边输边润色';

    final liveSwitch = AppSwitch(
      key: const ValueKey('ai-workbench-live-switch'),
      label: liveLabel,
      value: _liveMode,
      onChanged: (next) {
        setState(() => _liveMode = next);
        if (!next) {
          _liveDebounce?.cancel();
          if (_owedRun == _OwedRun.live) _owedRun = null;
        } else {
          unawaited(_startTransform(owedOnComposing: _OwedRun.live));
        }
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

    final labelText = DefaultTextStyle.of(context).style.merge(
      density.labelStyle,
    );
    final lineHeight = MediaQuery.textScalerOf(context).scale(
      labelText.fontSize! * labelText.height!,
    );
    final naturalFieldHeight = math.max(
      80.0,
      (bare ? 2 : 4) * lineHeight + (AppSpace.s8 + 1) * 2,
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

    final field = KeyedSubtree(
      key: const ValueKey('ai-workbench-input'),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleKeyEvent,
        child: AppTextField(
          label: _translate ? '要翻译的文字' : '要润色的文字',
          hideLabel: true,
          controller: _inputController,
          focusNode: _inputFocus,
          lines: bare ? 2 : 4,
          expands: true,
          enabled: !stopped,
          clearWhenDisabled: true,
          placeholder: hint,
          onSubmitted: (_) =>
              unawaited(_startTransform(force: true, validateEmpty: true)),
        ),
      ),
    );

    final actionsRow = _buildActionsRow(
      context,
      stopped: stopped,
      bare: bare,
      blockedNotice: blockedNotice,
    );

    return SearchMark(
      label: 'AI 润色与翻译工作台',
      radius: AppRadius.lg,
      inset: EdgeInsets.zero,
      child: Semantics(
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
            return Column(
              mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s12,
              children: [
                ...headerAndTools,
                if (showField)
                  Flexible(
                    flex: bounded ? 1 : 0,
                    fit: FlexFit.tight,
                    child: SizedBox(
                      height: bounded ? null : naturalFieldHeight,
                      child: field,
                    ),
                  ),
                if (!bare && _hasOutput) _buildOutputBox(context),
                if (!showField && bounded)
                  Expanded(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: actionsRow,
                    ),
                  )
                else
                  actionsRow,
              ],
            );
          },
        ),
      ),
      ),
    );
  }

  Widget _buildOutputBox(BuildContext context) {
    final run = _run;
    if (run == null) return const SizedBox.shrink();
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final isError = run.error != null;
    final tinted = palette.onTint;

    final Widget leading;
    final Widget body;
    if (isError) {
      leading = Icon(
        AppIcons.alertCircle,
        size: AppIconSize.normal,
        color: palette.error,
      );
      body = SelectionArea(
        child: Text(
          run.error!,
          style: AppType.body.copyWith(color: palette.error),
        ),
      );
    } else if (run.running) {
      leading = Spinner(size: AppIconSize.normal, color: palette.onAccentSoft);
      body = Text(
        _translate ? '正在生成译文…' : '正在生成润色建议…',
        style: AppType.body.copyWith(color: tinted.muted),
      );
    } else if (run.note case final note?) {
      leading = Icon(
        AppIcons.circleCheck,
        size: AppIconSize.normal,
        color: palette.onAccentSoft,
      );
      body = SelectionArea(child: Text(note, style: AppType.body));
    } else {
      leading = Icon(
        _translate ? AppIcons.language : AppIcons.sparkles,
        size: AppIconSize.normal,
        color: palette.onAccentSoft,
      );
      body = SelectionArea(child: Text(run.output ?? '', style: AppType.body));
    }

    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s8,
      children: [leading, Expanded(child: body)],
    );

    return Semantics(
      liveRegion: true,
      child: Container(
        key: ValueKey(
          isError
              ? 'ai-workbench-output-error'
              : run.running
              ? 'ai-workbench-output-loading'
              : 'ai-workbench-output',
        ),
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.all(AppSpace.s12),
        decoration: AppDecoration(
          color: isError ? palette.errorSoft : null,
          gradient: isError ? null : palette.softFill,
          radius: density.controlRadius,
        ),
        child: isError ? row : PaletteScope(palette: tinted, child: row),
      ),
    );
  }

  Widget _buildActionsRow(
    BuildContext context, {
    required bool stopped,
    required bool bare,
    required AiQuotaNotice? blockedNotice,
  }) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final run = _run;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _inputController,
      builder: (context, value, _) {
        final count = value.text.trim().runes.length;
        final counter = Text(
          '$count / 500',
          key: const ValueKey('ai-workbench-counter'),
          maxLines: 1,
          softWrap: false,
          style: AppType.caption
              .merge(AppType.tabular)
              .copyWith(color: count > 500 ? palette.error : palette.muted),
        );

        final running = run?.running == true;
        final subReason = run?.subscriptionReason;
        final buttons = <Widget>[
          if (running)
            AppButton(
              '停止',
              key: const ValueKey('ai-workbench-stop'),
              icon: AppIcons.x,
              onPress: _dropRun,
            ),
          if (!running && subReason != null && blockedNotice == null)
            AppButton(
              '升级额度',
              onPress: () =>
                  showAiSubscriptionDialog(context, c, reason: subReason),
            ),
          if (!running && run?.output != null)
            AppButton(
              _copied ? '已复制' : '复制结果',
              key: const ValueKey('ai-workbench-copy'),
              icon: _copied ? AppIcons.check : AppIcons.copy,
              onPress: _copyResult,
            ),
          AppButton(
            _translate ? '立即翻译' : '立即润色',
            key: const ValueKey('ai-workbench-submit'),
            icon: _translate ? AppIcons.language : AppIcons.sparkles,
            rank: ButtonRank.primary,
            busy: running,
            onPress: !stopped && !running
                ? () => unawaited(
                    _startTransform(
                      force: true,
                      commitComposing: true,
                      validateEmpty: true,
                    ),
                  )
                : null,
          ),
        ];

        final buttonGroup = Wrap(
          spacing: AppSpace.s8,
          runSpacing: AppSpace.s8,
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: buttons,
        );

        if (bare) {
          return Align(
            alignment: AlignmentDirectional.centerEnd,
            child: buttonGroup,
          );
        }
        return _SpaceBetweenWrap(leading: counter, trailing: buttonGroup);
      },
    );
  }
}

/// Keeps [leading] flush-left and [trailing] flush-right (`.ai-acts` with
/// `margin-right: auto`): on one line when both fit, or [leading] at left on
/// row 1 and [trailing] at right on row 2 when they break.
class _SpaceBetweenWrap extends MultiChildRenderObjectWidget {
  _SpaceBetweenWrap({required Widget leading, required Widget trailing})
    : super(children: [leading, trailing]);

  @override
  _RenderSpaceBetweenWrap createRenderObject(BuildContext context) =>
      _RenderSpaceBetweenWrap();
}

class _SpaceBetweenWrapParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderSpaceBetweenWrap extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SpaceBetweenWrapParentData>,
        RenderBoxContainerDefaultsMixin<
          RenderBox,
          _SpaceBetweenWrapParentData
        > {
  static const _gap = AppSpace.s8;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SpaceBetweenWrapParentData) {
      child.parentData = _SpaceBetweenWrapParentData();
    }
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final maxW = constraints.maxWidth;
    final loose = BoxConstraints(maxWidth: maxW);
    final l = firstChild!.getDryLayout(loose);
    final t = lastChild!.getDryLayout(loose);
    final h = l.width + _gap + t.width <= maxW
        ? math.max(l.height, t.height)
        : l.height + _gap + t.height;
    return constraints.constrain(Size(maxW, h));
  }

  @override
  void performLayout() {
    final leading = firstChild!;
    final trailing = lastChild!;
    final maxW = constraints.maxWidth;
    final loose = BoxConstraints(maxWidth: maxW);
    leading.layout(loose, parentUsesSize: true);
    trailing.layout(loose, parentUsesSize: true);

    final lData = leading.parentData! as _SpaceBetweenWrapParentData;
    final tData = trailing.parentData! as _SpaceBetweenWrapParentData;
    if (leading.size.width + _gap + trailing.size.width <= maxW) {
      final h = math.max(leading.size.height, trailing.size.height);
      lData.offset = Offset(0, (h - leading.size.height) / 2);
      tData.offset = Offset(
        maxW - trailing.size.width,
        (h - trailing.size.height) / 2,
      );
      size = constraints.constrain(Size(maxW, h));
    } else {
      lData.offset = Offset.zero;
      tData.offset = Offset(
        maxW - trailing.size.width,
        leading.size.height + _gap,
      );
      size = constraints.constrain(
        Size(maxW, leading.size.height + _gap + trailing.size.height),
      );
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
