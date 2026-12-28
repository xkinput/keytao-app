import 'package:material_ui/material_ui.dart';

import '../skin/editor/theme_fields.dart';
import '../skin/system_font_picker.dart' show themeFontWeights;
import '../skin/theme_background_preview.dart' show themeBackgroundPresets;

/// Bidirectional synonym groups shared by App search and 编辑主题 search.
const searchSynonyms = <List<String>>[
  ['底色', '背景', '背景色'],
  ['弧度', '圆角'],
  ['大小', '字号', '尺寸'],
  ['缝隙', '间距', '间隔'],
  ['行间距', '垂直间距'],
  ['列间距', '水平间距'],
  ['透明', '透明度', '不透明度'],
  ['描边', '边框'],
  ['阴影', '投影'],
  ['毛玻璃', '磨砂', '磨砂玻璃'],
  ['动效', '动画', '特效'],
  ['内边距', '内间距'],
];

/// Splits a search query into trimmed lowercase terms.
List<String> searchTerms(String query) {
  final trimmed = query.trim().toLowerCase();
  if (trimmed.isEmpty) return const [];
  return trimmed.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
}

/// Expands a single lowercase term using [searchSynonyms] (both exact and
/// compound substring replacements, e.g. `按键弧度` -> `按键圆角`).
List<String> expandSearchTerm(String term) {
  final result = <String>{term};
  for (final group in searchSynonyms) {
    if (group.contains(term)) {
      result.addAll(group);
    }
    for (final word in group) {
      if (word.length >= 2 && term.contains(word)) {
        for (final other in group) {
          result.add(term.replaceAll(word, other));
        }
      }
    }
  }
  return result.toList();
}

/// Whether every term in [query] matches at least one string in [texts]
/// (directly or via [searchSynonyms], case-insensitively).
bool matchesSearch(String query, Iterable<String> texts) {
  final terms = searchTerms(query);
  if (terms.isEmpty) return false;
  final haystack = texts
      .where((text) => text.isNotEmpty)
      .join(' ')
      .toLowerCase();
  if (haystack.isEmpty) return false;
  return terms.every(
    (term) => expandSearchTerm(term).any(haystack.contains),
  );
}

/// Builds a [TextSpan] marking all substrings matching [query] (or its
/// synonyms) in [highlightStyle].
TextSpan highlightedTextSpan(
  String text,
  String query, {
  required TextStyle style,
  required TextStyle highlightStyle,
}) {
  final terms = searchTerms(query);
  if (terms.isEmpty || text.isEmpty) {
    return TextSpan(text: text, style: style);
  }
  final needles = {for (final term in terms) ...expandSearchTerm(term)}
      .where((needle) => needle.isNotEmpty)
      .toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  if (needles.isEmpty) return TextSpan(text: text, style: style);

  final lower = text.toLowerCase();
  final spans = <TextSpan>[];
  var cursor = 0;
  var index = 0;
  while (index < text.length) {
    String? hit;
    for (final needle in needles) {
      if (lower.startsWith(needle, index)) {
        hit = needle;
        break;
      }
    }
    if (hit != null) {
      if (index > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, index)));
      }
      spans.add(
        TextSpan(
          text: text.substring(index, index + hit.length),
          style: highlightStyle,
        ),
      );
      index += hit.length;
      cursor = index;
    } else {
      index++;
    }
  }
  if (spans.isEmpty) return TextSpan(text: text, style: style);
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }
  return TextSpan(style: style, children: spans);
}

/// Renders [text] with any part matching [query] highlighted in [highlightColor].
Widget highlightedText(
  String text,
  String query, {
  required TextStyle style,
  required Color highlightColor,
  int? maxLines,
  TextOverflow? overflow,
}) {
  if (query.trim().isEmpty) {
    return Text(
      text,
      style: style,
      maxLines: maxLines,
      overflow: overflow,
    );
  }
  return Text.rich(
    highlightedTextSpan(
      text,
      query,
      style: style,
      highlightStyle: style.copyWith(
        color: highlightColor,
        fontWeight: FontWeight.w600,
      ),
    ),
    maxLines: maxLines,
    overflow: overflow,
  );
}

/// Visible choice names of a [ThemeField] for search matching.
List<String> themeFieldChoices(ThemeField field) => switch (field.kind) {
  FieldKind.choice => field.options.values.toList(growable: false),
  FieldKind.tempo => tempos.keys.toList(growable: false),
  FieldKind.weight => themeFontWeights.values.toList(growable: false),
  FieldKind.gradient => const ['无', '双色', '三色'],
  FieldKind.image => ['无', ...themeBackgroundPresets.values],
  _ => const [],
};

/// All searchable text tokens for a [ThemeField] in [category].
List<String> themeFieldSearchTexts(
  ThemeCategory category,
  ThemeField field, {
  bool? mobile,
}) => [
  field.label,
  category.label,
  if (mobile != null) mobile ? '移动端 手机' : '电脑端 PC 桌面',
  ...themeFieldChoices(field),
];

/// Returns matched choice labels when [query] matched [field] only through its
/// choices (not through its label or category name).
String? matchedThemeFieldChoices(
  ThemeCategory category,
  ThemeField field,
  String query,
) {
  if (query.trim().isEmpty) return null;
  if (matchesSearch(query, [field.label, category.label])) return null;
  final hits = [
    for (final choice in themeFieldChoices(field))
      if (matchesSearch(query, [choice])) choice,
  ];
  if (hits.isEmpty) return null;
  return hits.take(3).join(' · ');
}
