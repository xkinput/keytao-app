import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import 'learning_keyboard.dart';
import 'learning_plan.dart';
import 'learning_strip.dart';
import 'library_widgets.dart';

part 'learning_state.dart';

Future<void> showLearningPage(
  BuildContext context, {
  required AppController controller,
}) => openSubPage(
  context,
  controller,
  (_) => LearningPage(controller: controller),
);

/// 键位编码学习: types a sentence word by word and shows the keys for it.
class LearningPage extends StatefulWidget {
  const LearningPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<LearningPage> createState() => _LearningPageState();
}

class _LearningPageState extends _LearningLogic {
  Future<void> _custom() async {
    final text = await showAppDialog<String>(
      context,
      dismissible: false,
      builder: (_) => _SentenceForm(text: _currentSentence.text),
    );
    if (mounted && text != null) _practise(text);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final touch = AppDensity.of(context).isTouch;
    final inHeader =
        WidthClass.of(context) != WidthClass.compact && !largeText(context);
    final schemaLabel = _activeSchemaName.isNotEmpty
        ? _activeSchemaName
        : widget.controller.currentSchemaName ??
              widget.controller.activeSchemeKey;
    final scheme = _schemas.length > 1
        ? AppSelect<String>(
            key: const ValueKey('learning-scheme'),
            label: '切换练习的 Rime 方案',
            options: {
              for (final s in _schemas) s.id: s.name.isEmpty ? s.id : s.name,
            },
            value: _activeSchemaId,
            placeholder: schemaLabel,
            onChanged: _selectSchema,
          )
        : Text(schemaLabel, style: AppType.body.copyWith(color: palette.muted));
    final sources = [
      AppButton(
        _fetchingRemote ? '拉取中…' : '在线句库',
        key: const ValueKey('learning-fetch-remote'),
        icon: touch ? null : AppIcons.download,
        busy: _fetchingRemote,
        onPress: _fetchingRemote ? null : _fetchRemoteSentences,
      ),
      AppButton(
        '自定义',
        key: const ValueKey('learning-custom-sentence'),
        icon: touch ? null : AppIcons.pencil,
        onPress: _custom,
      ),
    ];
    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _onKey,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        excludeFromSemantics: true,
        onTap: _requestKeyboardFocus,
        child: PageScaffold(
          title: '键位编码学习',
          onBack: () => Navigator.maybePop(context),
          actions: [
            if (inHeader) ...[scheme, ...sources],
          ],
          children: [
            Column(
              key: const ValueKey('learning-page'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s16,
              children: [
                if (!inHeader)
                  ActionBar(
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      scheme,
                      ActionBar(children: sources),
                    ],
                  ),
                if (_notice case final notice?)
                  NoticeBanner(
                    tone: Tone.warning,
                    title: notice,
                    onDismiss: () => setState(() => _notice = null),
                  ),
                _practice(),
                KeyboardCard(
                  bar: _association(context, touch),
                  child: LearningKeyboard(
                    codes: [for (final word in _entries) ...word.codes],
                    next: _upcomingKeys,
                    wrong: _wrongKeyId,
                    onKey: (key) {
                      _requestKeyboardFocus();
                      unawaited(_handleKeyInput(key));
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _practice() => LearningStrip(
    title: _currentSentence.title,
    source: switch (_currentSentence.source) {
      'keytao-next' => '在线',
      'custom' => '自定义',
      _ => '内置',
    },
    words: _entries,
    active: _activeWordIndex,
    code: _activeCode,
    typed: _typedPrefix.length,
    wrong: _wrongKeyId != null,
    loading: _planning || _fetchingRemote,
    error: _error,
    onRetry: _planCurrentSentence,
    actions: [
      AppButton(
        '换一句',
        key: const ValueKey('learning-random-sentence'),
        icon: AppIcons.refresh,
        onPress: () => _switchSentence(randomPick: true),
      ),
      AppButton(
        '重练',
        key: const ValueKey('learning-restart'),
        icon: AppIcons.arrowBackUp,
        onPress: _restart,
      ),
    ],
  );

  /// What the input method makes of the typed keys, or which key is next.
  Widget _association(BuildContext context, bool touch) {
    final palette = AppPalette.of(context);
    final next = _upcomingKeys.firstOrNull?.toUpperCase();
    if (_imeWarning) {
      return touch
          ? const SizedBox.shrink()
          : Text(
              '检测到中文输入法正在拦截按键，请先将系统输入法切换为英文模式（ABC）',
              key: const ValueKey('learning-english-banner'),
              style: AppType.strong.copyWith(color: palette.warningText),
            );
    }
    if (_wrongKeyId != null && next != null) {
      return Text(
        '按键偏了，请按 $next',
        style: AppType.strong.copyWith(color: palette.error),
      );
    }
    if (_rimeCandidates.isNotEmpty) {
      return Row(
        spacing: AppSpace.s16,
        children: [
          _preedit(palette),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                spacing: AppSpace.s16,
                children: [
                  for (final candidate in _rimeCandidates)
                    _candidate(palette, candidate),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return Wrap(
      spacing: AppSpace.s16,
      runSpacing: AppSpace.s2,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (next != null)
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s16,
            children: [
              if (_rimePreedit.isNotEmpty) _preedit(palette),
              Text('下一步按 $next', style: AppType.strong),
            ],
          )
        else
          const SizedBox.shrink(),
        if (!touch)
          Text(
            '请将系统输入法切换至英文模式（ABC）',
            key: const ValueKey('learning-english-banner'),
            style: AppType.body.copyWith(color: palette.muted),
          ),
      ],
    );
  }

  Widget _preedit(AppPalette palette) => Text(
    _rimePreedit,
    style: codeStyle(
      context,
      AppType.title,
    ).copyWith(color: palette.accentText),
  );

  Widget _candidate(AppPalette palette, _Candidate candidate) {
    final wanted = candidate.text == _activeEntry?.text;
    return Builder(
      builder: (context) {
        // The word to type is always in view. The page itself must not move.
        if (wanted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted) return;
            Scrollable.of(context).position.ensureVisible(
              context.findRenderObject()!,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            );
          });
        }
        return Text.rich(
          TextSpan(
            text: '${candidate.label} ${candidate.text}',
            children: [
              if (candidate.comment.isNotEmpty)
                TextSpan(
                  text: ' ${candidate.comment}',
                  style: AppType.caption.copyWith(
                    color: palette.muted,
                    fontWeight: FontWeight.w400,
                  ),
                ),
            ],
          ),
          style: (wanted ? AppType.strong : AppType.body).copyWith(
            color: wanted ? palette.success : palette.ink,
          ),
        );
      },
    );
  }
}

class _SentenceForm extends StatefulWidget {
  const _SentenceForm({required this.text});
  final String text;

  @override
  State<_SentenceForm> createState() => _SentenceFormState();
}

class _SentenceFormState extends State<_SentenceForm> {
  late final _text = TextEditingController(text: widget.text);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => EditGuard(
    dirty: _text.text != widget.text,
    child: DialogPane(
      title: '自定义练习句子',
      actions: [
        AppButton(AppStrings.cancel, onPress: () => EditGuard.close(context)),
        AppButton(
          '开始练习',
          rank: ButtonRank.primary,
          onPress: _text.text.trim().isEmpty
              ? null
              : () => Navigator.pop(context, _text.text.trim()),
        ),
      ],
      child: AppTextField(
        label: '练习句子',
        hideLabel: true,
        placeholder: '粘贴或输入任意中文句子',
        controller: _text,
        lines: 4,
        autofocus: true,
        onChanged: (_) => setState(() {}),
      ),
    ),
  );
}
