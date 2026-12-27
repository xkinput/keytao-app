import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import 'learning_plan.dart';
import 'library_widgets.dart';

/// The sentence: the word to type now with its code, and those after it.
class LearningStrip extends StatelessWidget {
  const LearningStrip({
    super.key,
    required this.title,
    required this.source,
    required this.words,
    required this.active,
    required this.code,
    required this.typed,
    required this.wrong,
    required this.loading,
    required this.error,
    required this.onRetry,
    required this.actions,
  });
  final String title, source;
  final List<LearningWord> words;

  /// The word to type; equal to the number of [words] at the end.
  final int active;

  /// Of the active word, the way it is being typed.
  final String code;

  /// The keys of [code] that are done.
  final int typed;

  /// The last key was not the next one.
  final bool wrong;
  final bool loading;
  final String? error;
  final VoidCallback onRetry;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => AppCard(
    look: CardLook.hero,
    actions: actions,
    // The card sets the colours for what stands on it.
    children: [Builder(builder: _content)],
  );

  Widget _content(BuildContext context) {
    final palette = AppPalette.of(context);
    final muted = AppType.body.copyWith(color: palette.muted);
    final scale = MediaQuery.textScalerOf(context).scale(1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Row(
                spacing: AppSpace.s8,
                children: [
                  Flexible(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.title,
                      ),
                    ),
                  ),
                  Text(source, style: muted),
                ],
              ),
            ),
            if (words.isNotEmpty)
              Text(
                '${math.min(active + 1, words.length)} / ${words.length} 词',
                style: muted.merge(AppType.tabular),
              ),
          ],
        ),
        SizedBox(
          height: 128 * scale.clamp(1, 1.6),
          child: LayoutBuilder(
            builder: (context, box) =>
                _middle(context, box.maxWidth / scale >= 520 ? 5 : 3),
          ),
        ),
        ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.full),
          child: Container(
            height: 4,
            color: palette.track,
            alignment: AlignmentDirectional.centerStart,
            child: AnimatedFractionallySizedBox(
              duration: AppMotion.of(context, AppMotion.mid),
              curve: AppMotion.ease,
              heightFactor: 1,
              widthFactor: words.isEmpty ? 0 : active / words.length,
              child: const DecoratedBox(
                decoration: AppDecoration(gradient: AppPalette.accentFill),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _middle(BuildContext context, int slots) {
    final palette = AppPalette.of(context);
    if (loading) {
      return const Align(child: Skeleton());
    }
    if (error case final error?) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: AppSpace.s12,
        children: [
          Flexible(
            child: SingleChildScrollView(
              child: Text(
                error,
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: palette.error),
              ),
            ),
          ),
          AppButton('重试', onPress: onRetry),
        ],
      );
    }
    if (words.isEmpty) {
      return const Center(
        child: Text(
          '当前方案未匹配到词库编码，请先部署或切换输入方案',
          textAlign: TextAlign.center,
          style: AppType.body,
        ),
      );
    }
    if (active >= words.length) {
      return Semantics(
        key: const ValueKey('learning-completed-card'),
        liveRegion: true,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: AppSpace.s12,
          children: [
            Icon(
              AppIcons.circleCheck,
              size: AppIconSize.large,
              color: palette.success,
            ),
            const Flexible(
              child: Text('本句完成，即将自动切换下一句…', style: AppType.strong),
            ),
          ],
        ),
      );
    }
    return AnimatedSwitcher(
      duration: AppMotion.of(context, AppMotion.mid),
      switchInCurve: AppMotion.ease,
      switchOutCurve: AppMotion.ease.flipped,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: Tween(
            begin: const Offset(.06, 0),
            end: Offset.zero,
          ).animate(animation),
          child: child,
        ),
      ),
      child: Row(
        key: ValueKey('learning-window-$active'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          for (var slot = 0; slot < slots; slot++)
            Expanded(
              flex: slot == 0 ? 5 : 4,
              child: active + slot < words.length
                  ? _word(palette, words[active + slot], now: slot == 0)
                  : const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }

  Widget _word(AppPalette palette, LearningWord word, {required bool now}) {
    final keys = now ? code : word.primaryCode;
    final ink = now ? palette.ink : palette.muted;
    // A long word or code shrinks: the whole of it matters.
    Widget fit(Widget child) => FittedBox(fit: BoxFit.scaleDown, child: child);
    return Semantics(
      container: true,
      label: '${word.text}，编码 ${keys.toUpperCase().split('').join(' ')}',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: AppDecoration(
          color: now ? palette.tint : null,
          highlight: now ? palette.highlight : null,
          radius: AppRadius.lg,
        ),
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.s4),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: AppSpace.s8,
            children: [
              Flexible(
                child: fit(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s4,
                    children: [
                      for (var i = 0; i < keys.length; i++)
                        _CodeKey(
                          key: now
                              ? ValueKey('learning-active-code-pill-$i')
                              : null,
                          keys[i],
                          !now
                              ? _KeyState.later
                              : i < typed
                              ? _KeyState.done
                              : i > typed
                              ? _KeyState.soon
                              : wrong
                              ? _KeyState.wrong
                              : _KeyState.next,
                        ),
                    ],
                  ),
                ),
              ),
              Flexible(
                child: fit(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        word.text,
                        key: now
                            ? const ValueKey('learning-active-word')
                            : null,
                        style: (now ? AppType.page : AppType.pagePhone)
                            .copyWith(
                              color: ink,
                              fontWeight: now ? null : FontWeight.w400,
                            ),
                      ),
                      if (word.punctuation.isNotEmpty)
                        Text(
                          word.punctuation,
                          style: AppType.title.copyWith(color: palette.muted),
                        ),
                    ],
                  ),
                ),
              ),
              Text(
                word.isPhrase ? '词组' : '单字',
                style: AppType.caption.copyWith(color: ink),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _KeyState { done, next, wrong, soon, later }

/// One key of a code.
class _CodeKey extends StatelessWidget {
  const _CodeKey(this.name, this.state, {super.key});
  final String name;
  final _KeyState state;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final later = state == _KeyState.later;
    final size = later ? 20.0 : 24.0;
    return Container(
      constraints: BoxConstraints(minWidth: size, minHeight: 24),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.s2),
      decoration: AppDecoration(
        color: switch (state) {
          _KeyState.done => palette.successBackground,
          _KeyState.wrong => palette.errorSoft,
          _ => null,
        },
        gradient: switch (state) {
          _KeyState.next => AppPalette.accentFill,
          _KeyState.soon => palette.softFill,
          _ => null,
        },
        border: later ? palette.line : null,
        radius: AppRadius.xs,
      ),
      child: Text(
        name == ' ' ? '␣' : name.toUpperCase(),
        style: codeStyle(context, later ? AppType.label : AppType.strong)
            .copyWith(
              color: switch (state) {
                _KeyState.done => palette.successForeground,
                _KeyState.next => AppPalette.onAccent,
                _KeyState.wrong => palette.error,
                _KeyState.soon => palette.onAccentSoft,
                _KeyState.later => palette.muted,
              },
            ),
      ),
    );
  }
}
