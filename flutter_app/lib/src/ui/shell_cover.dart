import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Leaves [child] alone while a page lies over it: nothing in it is built,
/// laid out or reached with the keyboard. It catches up when it shows again.
///
/// Flutter keeps building the pages below the top one, and lays out some of
/// them. A change of the App would do that work for every open page, and the
/// semantics of a page laid out unseen crash with the next key press.
class CoveredPage extends StatelessWidget {
  const CoveredPage({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // The overlay of the Navigator turns it off below a page that covers all.
    final covered = !TickerMode.valuesOf(context).enabled;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      descendantsAreTraversable: !covered,
      child: _Covered(
        covered: covered,
        // Builds in the layout, which does not take place while covered.
        child: LayoutBuilder(builder: (context, _) => child),
      ),
    );
  }
}

class _Covered extends SingleChildRenderObjectWidget {
  const _Covered({required this.covered, required super.child});
  final bool covered;

  @override
  _RenderCovered createRenderObject(BuildContext context) =>
      _RenderCovered(covered);

  @override
  void updateRenderObject(BuildContext context, _RenderCovered renderObject) =>
      renderObject.covered = covered;
}

/// Takes the page out of the render tree while it is covered.
class _RenderCovered extends RenderProxyBox {
  _RenderCovered(this._covered);

  bool _covered;
  set covered(bool value) {
    if (value == _covered) return;
    _covered = value;
    super.child = value ? null : _page;
  }

  RenderBox? _page;

  /// What the element has put here, also while it is outside the tree.
  @override
  RenderBox? get child => _page;
  @override
  set child(RenderBox? value) {
    _page = value;
    if (!_covered) super.child = value;
  }

  @override
  void performLayout() {
    if (_covered) {
      size = constraints.biggest;
    } else {
      super.performLayout();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_covered) super.paint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      !_covered && super.hitTestChildren(result, position: position);
}
