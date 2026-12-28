import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../components/components.dart';
import '../../search/search_match.dart' show highlightedText;
import '../../search/search_reveal.dart' show SearchMark;
import 'field_tile.dart';
import 'theme_draft.dart';
import 'theme_fields.dart';

/// The settings of one category as a card. Colours stand two across, others
/// where there is room, and some need the whole width.
class ThemeFieldGrid extends StatelessWidget {
  const ThemeFieldGrid({
    super.key,
    required this.draft,
    required this.category,
    required this.title,
    this.query = '',
    this.trailing,
    required this.fields,
    required this.keyOf,
    required this.focus,
  });
  final ThemeDraft draft;
  final ThemeCategory category;
  final String title;
  final String query;
  final Widget? trailing;
  final List<ThemeField> fields;

  /// Finds a field that was opened from the preview.
  final Key Function(ThemeField field) keyOf;

  /// Goes to that field.
  final FocusNode focus;

  static _Span _spanOf(ThemeField field) => switch (field.kind) {
    FieldKind.color => _Span.colour,
    FieldKind.number || FieldKind.opacity => _Span.number,
    FieldKind.image ||
    FieldKind.gradient ||
    FieldKind.padding ||
    FieldKind.tempo => _Span.wide,
    _ => field.options.length == 3 ? _Span.wide : _Span.row,
  };

  /// A new kind starts a new line. A field without a neighbour of its kind
  /// takes the whole line.
  List<List<ThemeField?>> _lines(int Function(_Span) columns) {
    final lines = <List<ThemeField?>>[];
    for (var at = 0; at < fields.length;) {
      final span = _spanOf(fields[at]);
      final run = fields
          .skip(at)
          .takeWhile((field) => _spanOf(field) == span)
          .toList();
      at += run.length;
      final across = run.length == 1 ? 1 : columns(span);
      for (var first = 0; first < run.length; first += across) {
        final line = run.sublist(first, math.min(first + across, run.length));
        lines.add([
          ...line,
          for (var rest = line.length; rest < across; rest++) null,
        ]);
      }
    }
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SettingGroup(
      title: title,
      titleWidget: query.isEmpty
          ? null
          : highlightedText(
              title,
              query,
              style: AppType.title.copyWith(color: palette.ink),
              highlightColor: palette.accentText,
            ),
      trailing: [?trailing],
      children: [
        LayoutBuilder(
          builder: (context, box) {
            final room = box.maxWidth / MediaQuery.textScalerOf(context).scale(1);
            final lines = _lines(
              (span) => switch (span) {
                _Span.wide => 1,
                _Span.colour => room >= 300 ? 2 : 1,
                _ => room >= 480 ? 2 : 1,
              },
            );
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, line) in lines.indexed)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final field in line)
                        Expanded(
                          child: field == null
                              ? const SizedBox.shrink()
                              : _FieldFrame(
                                  key: keyOf(field),
                                  draft: draft,
                                  category: category,
                                  field: field,
                                  query: query,
                                  line: index > 0,
                                  focus: focus,
                                ),
                        ),
                    ],
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

enum _Span { colour, number, row, wide }

/// Tells the preview which part of it the field changes.
class _FieldFrame extends StatelessWidget {
  const _FieldFrame({
    super.key,
    required this.draft,
    required this.category,
    required this.field,
    required this.query,
    required this.line,
    required this.focus,
  });
  final ThemeDraft draft;
  final ThemeCategory category;
  final ThemeField field;
  final String query;

  /// Above it.
  final bool line;
  final FocusNode focus;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context), at = field.at;
    final supported = draft.supports(at), opened = draft.opened == field;
    final targetId = 'theme-field:${draft.mobile ? 'm' : 'p'}:${field.path}';
    return SearchMark(
      targetId: targetId,
      radius: AppDensity.of(context).controlRadius,
      inset: const EdgeInsets.symmetric(horizontal: AppSpace.s8, vertical: 2),
      child: Stack(
        children: [
          MouseRegion(
            onEnter: supported ? (_) => draft.hover(at, over: true) : null,
            onExit: supported ? (_) => draft.hover(at, over: false) : null,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: supported ? (_) => draft.touch(at) : null,
              child: Focus(
                focusNode: opened ? focus : null,
                skipTraversal: true,
                onFocusChange: (focused) {
                  if (focused && supported) draft.touch(at);
                },
                child: ThemeFieldTile(
                  draft: draft,
                  category: category,
                  field: field,
                  query: query,
                ),
              ),
            ),
          ),
          if (line)
            Positioned(
              left: AppSpace.s16,
              right: AppSpace.s16,
              top: 0,
              height: 1,
              child: ColoredBox(color: palette.line),
            ),
          if (opened)
            Positioned(
              left: AppSpace.s8,
              right: AppSpace.s8,
              top: 2,
              bottom: 2,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: palette.accentUi, width: 2),
                    borderRadius: BorderRadius.circular(
                      AppDensity.of(context).controlRadius,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
