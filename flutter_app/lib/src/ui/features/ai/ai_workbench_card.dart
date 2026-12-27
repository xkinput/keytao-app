import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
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

  void _setRun(_WorkbenchRun? next) {
    _copiedTimer?.cancel();
    setState(() {
      _run = next;
      _copied = false;
    });
    _reportOutputState();
  }

  void _dropRun() {
    _liveDebounce?.cancel();
    _requestId++;
    if (_run == null && !_copied) return;
    _setRun(null);
  }

  /// Drops any run whose signature no longer matches [_currentSignature].
  void _syncRunSignature() {
    final run = _run;
    if (run != null && run.signature != _currentSignature) _dropRun();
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
      if (_loading) {
        _dropRun();
      } else {
        _requestId++;
        if (_copied) setState(() => _copied = false);
      }
    }
    _wasOnAiPage = onAiPage;

    if (!_workbenchEnabled) _liveDebounce?.cancel();
    _syncLaunchRequest();
  }

  void _syncLaunchRequest() {
    final req = widget.controller.aiWorkbenchRequest;
    if (req == null || req.nonce == _lastHandledNonce) return;
    _lastHandledNonce = req.nonce;
    if (!mounted) return;

    _liveDebounce?.cancel();
    setState(() {
      _translate = req.translate;
      _liveMode = req.live;
    });
    _syncRunSignature();

    if (_workbenchEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _workbenchEnabled) _inputFocus.requestFocus();
      });
      unawaited(_startTransform());
    }
  }

  void _onTextControllerChanged() {
    if (!mounted) return;
    final value = _inputController.value;
    // Rule 1: while composing, keep committed signature and existing run steady.
    if (value.composing.isValid) {
      _liveDebounce?.cancel();
      return;
    }

    final trimmed = value.text.trim();
    if (trimmed == _committedText) return;

    _committedText = trimmed;
    _liveDebounce?.cancel();
    _syncRunSignature();

    if (_committedText.isEmpty || !_liveMode || !_workbenchEnabled) return;
    final run = _run;
    final sig = _currentSignature;
    if (run != null && run.signature == sig && (run.running || run.hasResult)) {
      return;
    }
    _liveDebounce = Timer(const Duration(milliseconds: 750), () {
      if (mounted && _liveMode) unawaited(_startTransform());
    });
  }

  void _onOptionChanged() {
    final shouldRun = _hasOutput || _liveMode;
    _liveDebounce?.cancel();
    setState(() {});
    _syncRunSignature();
    if (shouldRun) unawaited(_startTransform());
  }

  /// Single entry point for button, Enter, live mode, option changes and links.
  Future<void> _startTransform({
    bool force = false,
    bool commitComposing = false,
    bool validateEmpty = false,
  }) async {
    _liveDebounce?.cancel();
    if (!_workbenchEnabled) return;

    if (_inputController.value.composing.isValid) {
      if (!commitComposing) return;
      // Rule 4: commit shown text before sending so reverting later drops it.
      _inputController.value = _inputController.value.copyWith(
        composing: TextRange.empty,
      );
      _liveDebounce?.cancel();
    }

    final sig = _currentSignature;
    if (sig.text.isEmpty || sig.text.runes.length > 500) {
      if (!validateEmpty) return;
      _requestId++;
      _setRun(
        _WorkbenchRun.done(
          sig,
          error: sig.text.isEmpty ? '请输入需要处理的内容。' : '请输入 1–500 个字符。',
        ),
      );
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
        } else {
          unawaited(_startTransform());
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

    final header = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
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
      ],
    );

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
          placeholder: hint,
          onSubmitted: (_) =>
              unawaited(_startTransform(force: true, validateEmpty: true)),
        ),
      ),
    );

    final footer = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        if (!bare && _hasOutput) _buildOutputBox(context),
        _buildActionsRow(
          context,
          stopped: stopped,
          bare: bare,
          blockedNotice: blockedNotice,
        ),
      ],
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
        child: _WorkbenchBody(
          hasField: showField,
          naturalFieldHeight: naturalFieldHeight,
          children: [header, if (showField) field, footer],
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
        child: Text(run.error!, style: AppType.body.copyWith(color: palette.error)),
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
        final count = value.text.runes.length;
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

        return OverflowBar(
          alignment: bare ? MainAxisAlignment.end : MainAxisAlignment.spaceBetween,
          spacing: AppSpace.s8,
          overflowSpacing: AppSpace.s8,
          overflowAlignment: OverflowBarAlignment.end,
          children: [
            if (!bare) counter,
            Wrap(
              spacing: AppSpace.s8,
              runSpacing: AppSpace.s8,
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: buttons,
            ),
          ],
        );
      },
    );
  }
}

/// Lays out `[header, ?field, footer]` in one unchanging tree across unbounded
/// and bounded passes so `AppTextField(expands: true)` keeps its `EditableText`
/// and active text input connection across resizes and equal-height columns.
class _WorkbenchBody extends MultiChildRenderObjectWidget {
  const _WorkbenchBody({
    required this.hasField,
    required this.naturalFieldHeight,
    required super.children,
  });

  final bool hasField;
  final double naturalFieldHeight;

  @override
  _RenderWorkbenchBody createRenderObject(BuildContext context) =>
      _RenderWorkbenchBody(hasField, naturalFieldHeight);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderWorkbenchBody renderObject,
  ) {
    renderObject
      ..hasField = hasField
      ..naturalFieldHeight = naturalFieldHeight;
  }
}

class _WorkbenchBodyParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderWorkbenchBody extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _WorkbenchBodyParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _WorkbenchBodyParentData>,
        DebugOverflowIndicatorMixin {
  _RenderWorkbenchBody(this._hasField, this._naturalFieldHeight);

  static const _gap = AppSpace.s12;

  bool _hasField;
  set hasField(bool value) {
    if (value == _hasField) return;
    _hasField = value;
    markNeedsLayout();
  }

  double _naturalFieldHeight;
  set naturalFieldHeight(double value) {
    if (value == _naturalFieldHeight) return;
    _naturalFieldHeight = value;
    markNeedsLayout();
  }

  double _contentHeight = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _WorkbenchBodyParentData) {
      child.parentData = _WorkbenchBodyParentData();
    }
  }

  @override
  void performLayout() {
    final header = firstChild;
    final footer = lastChild;
    if (header == null || footer == null) {
      size = constraints.smallest;
      _contentHeight = size.height;
      return;
    }

    final width = constraints.maxWidth;
    final childWidth = BoxConstraints(minWidth: width, maxWidth: width);
    header.layout(childWidth, parentUsesSize: true);
    footer.layout(childWidth, parentUsesSize: true);

    if (!_hasField) {
      final naturalHeight = header.size.height + _gap + footer.size.height;
      size = constraints.constrain(Size(width, naturalHeight));
      _contentHeight = math.max(naturalHeight, size.height);
      (header.parentData! as _WorkbenchBodyParentData).offset = Offset.zero;
      (footer.parentData! as _WorkbenchBodyParentData).offset = Offset(
        0,
        math.max(header.size.height + _gap, size.height - footer.size.height),
      );
      return;
    }

    final field = childAfter(header)!;
    final overhead = header.size.height + _gap + _gap + footer.size.height;
    final freeHeight = constraints.hasBoundedHeight
        ? constraints.minHeight - overhead
        : 0.0;
    final fieldHeight = math.max(_naturalFieldHeight, freeHeight);

    field.layout(
      BoxConstraints.tightFor(width: width, height: fieldHeight),
      parentUsesSize: true,
    );

    _contentHeight = overhead + fieldHeight;
    size = constraints.constrain(Size(width, _contentHeight));

    (header.parentData! as _WorkbenchBodyParentData).offset = Offset.zero;
    (field.parentData! as _WorkbenchBodyParentData).offset = Offset(
      0,
      header.size.height + _gap,
    );
    (footer.parentData! as _WorkbenchBodyParentData).offset = Offset(
      0,
      header.size.height + _gap + fieldHeight + _gap,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
    assert(() {
      if (_contentHeight - size.height > precisionErrorTolerance) {
        paintOverflowIndicator(
          context,
          offset,
          Offset.zero & size,
          Rect.fromLTWH(0, 0, size.width, _contentHeight),
        );
      }
      return true;
    }());
  }
}
