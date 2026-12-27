import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Changes the plain text copied from [child] inside a `SelectionArea`.
class CopyEdit extends StatefulWidget {
  const CopyEdit({super.key, required this.edit, required this.child});
  final String Function(String text) edit;
  final Widget child;

  /// Joins copied child lines with `\n` without leaving a trailing newline.
  static String stripTrailingNewline(String text) =>
      text.endsWith('\n') ? text.substring(0, text.length - 1) : text;

  @override
  State<CopyEdit> createState() => _CopyEditState();
}

class _CopyEditState extends State<CopyEdit> {
  late final _delegate = _CopyEditDelegate((text) => widget.edit(text));

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SelectionContainer(delegate: _delegate, child: widget.child);
}

class _CopyEditDelegate extends MultiSelectableSelectionContainerDelegate {
  _CopyEditDelegate(this.edit);
  final String Function(String text) edit;

  @override
  void ensureChildUpdated(Selectable selectable) {}

  @override
  SelectedContent? getSelectedContent() {
    final text = super.getSelectedContent()?.plainText ?? '';
    return text.isEmpty ? null : SelectedContent(plainText: edit(text));
  }
}
