import 'package:material_ui/material_ui.dart';

import 'components/components.dart';

/// Renders release notes from the CDN: headings (`# …` or standalone `**…**`),
/// `- ` bullets with hanging indent, inline `**bold**`, and plain text for
/// `[text](url)` and `` `code` ``.
class UpdateNotes extends StatelessWidget {
  const UpdateNotes(this.text, {super.key});

  final String text;

  static final _inline = RegExp(
    r'`([^`]+)`|\[([^\]]+)\]\([^)]+\)|\*\*([^*]+(?:\*(?!\*)[^*]*)*)\*\*',
  );
  static final _plain = RegExp(r'`([^`]+)`|\[([^\]]+)\]\([^)]+\)');
  static final _headingPrefix = RegExp(r'^#+\s*');
  static final _bold = RegExp(r'\*\*([^*]+(?:\*(?!\*)[^*]*)*)\*\*');

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final children = <Widget>[];
    var gap = false;
    for (final raw
        in text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) {
        if (children.isNotEmpty) gap = true;
        continue;
      }
      if (children.isNotEmpty) {
        children.add(SizedBox(height: gap ? AppSpace.s12 : AppSpace.s4));
      }
      gap = false;
      children.add(_buildLine(line, palette));
    }
    if (children.isEmpty) return const SizedBox.shrink();
    return SelectionArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  static Widget _buildLine(String line, AppPalette palette) {
    if (_headingText(line) case final heading?) {
      return Semantics(
        header: true,
        child: Text(heading, style: AppType.strong),
      );
    }
    if (line.startsWith('- ')) {
      final body = line.substring(2).trimLeft();
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: AppSpace.s16,
            child: Text(
              '•',
              style: AppType.body.copyWith(color: palette.muted),
            ),
          ),
          Expanded(child: Text.rich(TextSpan(children: _inlineSpans(body)))),
        ],
      );
    }
    return Text.rich(TextSpan(children: _inlineSpans(line)));
  }

  static String? _headingText(String line) {
    if (line.startsWith('#')) {
      final text = line.replaceFirst(_headingPrefix, '').trim();
      if (text.isEmpty) return null;
      return _stripHeading(text);
    }
    if (line.startsWith('**') && line.endsWith('**') && line.length > 4) {
      final inner = line.substring(2, line.length - 2);
      if (!inner.contains('**')) {
        return _stripPlain(inner.trim());
      }
    }
    return null;
  }

  static String _stripPlain(String text) =>
      text.replaceAllMapped(_plain, (m) => m.group(1) ?? m.group(2)!);

  static String _stripHeading(String text) =>
      _stripPlain(text).replaceAllMapped(_bold, (m) => m.group(1)!);

  static List<InlineSpan> _inlineSpans(String text) {
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final match in _inline.allMatches(text)) {
      if (match.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, match.start)));
      }
      if (match.group(1) case final code?) {
        spans.add(TextSpan(text: code));
      } else if (match.group(2) case final link?) {
        spans.add(TextSpan(text: link));
      } else if (match.group(3) case final bold?) {
        spans.add(TextSpan(text: _stripPlain(bold), style: AppType.strong));
      }
      cursor = match.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    if (spans.isEmpty) spans.add(TextSpan(text: text));
    return spans;
  }
}
