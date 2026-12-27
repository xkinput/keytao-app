import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

const _full = [
  '` 1 2 3 4 5 6 7 8 9 0 - = backspace',
  r'tab q w e r t y u i o p [ ] \',
  "caps a s d f g h j k l ; ' enter",
  'lshift z x c v b n m , . / rshift',
  'space',
];

/// Ten columns, as on a phone. The keys without a letter for a code are left
/// out.
const _phone = [
  '1 2 3 4 5 6 7 8 9 0',
  'q w e r t y u i o p',
  'a s d f g h j k l ;',
  'z x c v b n m , . backspace',
  "' space /",
];

/// Width against that of a letter, and the name of a key that types nothing.
const _wide = <String, (int, String)>{
  'backspace': (16, '退格'),
  'tab': (16, 'Tab'),
  'caps': (18, 'Caps'),
  'enter': (22, 'Enter'),
  'lshift': (22, 'Shift'),
  'rshift': (22, 'Shift'),
};

/// The card of the keyboard, with a line of text above the keys.
class KeyboardCard extends StatelessWidget {
  const KeyboardCard({super.key, required this.bar, required this.child});
  final Widget bar, child;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            key: const ValueKey('learning-rime-bar'),
            constraints: const BoxConstraints(minHeight: 48),
            alignment: AlignmentDirectional.centerStart,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpace.s16,
              vertical: AppSpace.s8,
            ),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: palette.line)),
            ),
            child: SizedBox(
              width: double.infinity,
              child: Semantics(container: true, liveRegion: true, child: bar),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

/// The keys, with the next five marked by order.
class LearningKeyboard extends StatelessWidget {
  const LearningKeyboard({
    super.key,
    required this.codes,
    required this.next,
    required this.wrong,
    required this.onKey,
  });

  /// All that can be typed for the sentence.
  final List<String> codes;
  final List<String> next;
  final String? wrong;
  final ValueChanged<String> onKey;

  @override
  Widget build(BuildContext context) {
    final compact = WidthClass.of(context) == WidthClass.compact;
    // Some schemes use keys that a phone layout has no room for.
    final small =
        (compact || AppDensity.of(context).isTouch) &&
        !codes.any((code) => code.contains(RegExp(r'[`\-=\[\]\\]')));
    final gap = compact ? AppSpace.s4 : AppSpace.s8;
    final order = <String, int>{};
    for (final (index, key) in next.indexed) {
      order.putIfAbsent(key, () => index);
    }
    return Semantics(
      container: true,
      label: '主键区连贯键位指引',
      explicitChildNodes: true,
      child: Padding(
        key: const ValueKey('learning-main-keyboard'),
        padding: EdgeInsets.all(compact ? AppSpace.s12 : AppSpace.s16),
        // The keys have a fixed place each.
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              for (final row in small ? _phone : _full)
                if (row == 'space')
                  Center(
                    child: FractionallySizedBox(
                      widthFactor: 0.5,
                      child: _key(' ', order),
                    ),
                  )
                else if (row == "' space /")
                  LayoutBuilder(
                    builder: (context, box) => Row(
                      spacing: gap,
                      children: [
                        Expanded(child: _key("'", order)),
                        SizedBox(
                          width: box.maxWidth * 0.5,
                          child: _key(' ', order),
                        ),
                        Expanded(child: _key('/', order)),
                      ],
                    ),
                  )
                else
                  Row(
                    spacing: gap,
                    children: [
                      for (final name in row.split(' '))
                        Expanded(
                          flex: _wide[name]?.$1 ?? 10,
                          child: _key(name, order),
                        ),
                    ],
                  ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _key(String id, Map<String, int> order) => _KeyCap(
    key: ValueKey('learning-key-$id'),
    id: id,
    order: order[id],
    wrong: wrong == id,
    onPress: _wide.containsKey(id) && id != 'backspace'
        ? null
        : () => onKey(id),
  );
}

class _KeyCap extends StatelessWidget {
  const _KeyCap({
    super.key,
    required this.id,
    required this.order,
    required this.wrong,
    required this.onPress,
  });
  final String id;

  /// 0 for the key to press now.
  final int? order;
  final bool wrong;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final wide = _wide.containsKey(id);
    final name = id == ' ' ? '空格' : _wide[id]?.$2 ?? id.toUpperCase();
    final order = wrong ? null : this.order;
    final now = order == 0;
    final ink = wrong
        ? palette.error
        : now
        ? AppPalette.onAccent
        : order != null
        ? palette.onAccentSoft
        : wide
        ? palette.muted
        : palette.ink;
    final cap = AnimatedContainer(
      duration: AppMotion.of(context, AppMotion.fast),
      height: 44,
      decoration: AppDecoration(
        color: wrong
            ? palette.errorSoft
            : now
            ? null
            : order != null
            ? palette.surface
            : wide
            ? palette.control
            : palette.thumbFill,
        gradient: now
            ? AppPalette.accentFill
            : order != null
            ? palette.softFill
            : null,
        highlight: now ? AppPalette.accentLight : null,
        shadows: now
            ? palette.shadowAccent
            : wide || wrong || order == 1
            ? const []
            : palette.shadowThumb,
        radius: AppRadius.sm,
      ),
      foregroundDecoration: wrong || order == 1
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                width: 2,
                color: wrong ? palette.error : palette.accentUi,
              ),
            )
          : null,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (id == 'backspace')
            Icon(AppIcons.backspace, size: AppIconSize.normal, color: ink)
          else
            Text(
              name,
              maxLines: 1,
              softWrap: false,
              style:
                  (id == ' '
                          ? AppType.body.copyWith(height: 24 / 14)
                          : wide
                          ? AppType.caption.copyWith(height: 24 / 12)
                          : AppType.large)
                      .copyWith(
                        color: ink,
                        fontWeight: order != null && order < 2
                            ? FontWeight.w600
                            : null,
                      ),
            ),
          if (order != null)
            PositionedDirectional(
              top: AppSpace.s2,
              end: AppSpace.s4,
              child: Text(
                '${order + 1}',
                style: AppType.caption.copyWith(
                  color: ink,
                  fontWeight: order < 2 ? FontWeight.w600 : null,
                ),
              ),
            ),
          // To be felt on a real keyboard.
          if (id == 'f' || id == 'j')
            Positioned(
              bottom: 6,
              child: Container(
                width: 12,
                height: 2,
                decoration: BoxDecoration(
                  color: now ? ink : palette.controlBorder,
                  borderRadius: BorderRadius.circular(AppRadius.full),
                ),
              ),
            ),
        ],
      ),
    );
    if (onPress == null) return ExcludeSemantics(child: cap);
    return Pressable(
      label: order == null ? name : '$name，第 ${order + 1} 个',
      onPress: onPress,
      builder: (context, _) => cap,
    );
  }
}
