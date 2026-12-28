import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../theme/palette.dart';
import '../../theme/tokens.dart';

/// A pending scroll-and-mark target produced by choosing a search result.
@immutable
class SearchRevealRequest {
  const SearchRevealRequest({
    required this.id,
    this.page,
    this.label,
    this.targetId,
  });

  final int id;

  /// Page heading or sub-page title that owns the target, e.g. `皮肤与键盘`.
  final String? page;

  /// Row/slider/card label to match within [page].
  final String? label;

  /// Explicit identifier for non-label targets (themes, schemes, theme fields).
  final String? targetId;
}

/// Coordinates transient search jump reveals without writing any owner setting.
class SearchReveal extends ChangeNotifier {
  SearchReveal._();

  static final _instances = Expando<SearchReveal>();
  static SearchReveal of(AppController controller) =>
      _instances[controller] ??= SearchReveal._();

  static SearchReveal? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SearchHost>()?.reveal;

  int _nextId = 0;
  int _claimedId = 0;
  SearchRevealRequest? _pending;

  /// Transiently shown scheme key when hidden by the owner's filter chips.
  String? _revealedSchemeKey;

  /// Theme card to expose (switching group / expanding grid / scrolling strip).
  String? _revealedThemeId;

  /// Theme editor field to expose (switching platform / category).
  ({bool mobile, String path})? _revealedThemeField;

  BuildContext? _rootContext;
  int _themeEditorCount = 0;

  SearchRevealRequest? get pending => _pending;
  String? get revealedSchemeKey => _revealedSchemeKey;
  String? get revealedThemeId => _revealedThemeId;
  ({bool mobile, String path})? get revealedThemeField => _revealedThemeField;
  BuildContext? get rootContext =>
      _rootContext != null && _rootContext!.mounted ? _rootContext : null;
  bool get isThemeEditorOpen => _themeEditorCount > 0;

  void attachRootContext(BuildContext context) {
    _rootContext = context;
  }

  void enterThemeEditor() {
    _themeEditorCount++;
  }

  void leaveThemeEditor() {
    if (_themeEditorCount > 0) _themeEditorCount--;
  }

  void request({String? page, String? label, String? targetId}) {
    _pending = SearchRevealRequest(
      id: ++_nextId,
      page: page,
      label: label,
      targetId: targetId,
    );
    notifyListeners();
  }

  void revealTheme(String themeId) {
    _revealedThemeId = themeId;
    request(page: '皮肤与键盘', targetId: 'theme:$themeId');
  }

  void revealScheme(String schemeKey) {
    _revealedSchemeKey = schemeKey;
    request(page: '输入工作台', targetId: 'scheme:$schemeKey');
  }

  void revealThemeField({required bool mobile, required String path}) {
    _revealedThemeField = (mobile: mobile, path: path);
    request(
      page: '编辑主题',
      targetId: 'theme-field:${mobile ? 'm' : 'p'}:$path',
    );
  }

  void clearRevealedScheme() {
    if (_revealedSchemeKey == null) return;
    _revealedSchemeKey = null;
    notifyListeners();
  }

  void clearRevealedTheme() {
    _revealedThemeId = null;
  }

  void clearRevealedThemeField() {
    _revealedThemeField = null;
  }

  /// Claims [req] once so only the first matching mounted target animates.
  bool claim(SearchRevealRequest req) {
    if (_pending?.id != req.id || _claimedId == req.id) return false;
    _claimedId = req.id;
    return true;
  }
}

/// Exposes [SearchReveal] to every widget inside a [ShellFrame].
class SearchHost extends InheritedWidget {
  const SearchHost({super.key, required this.reveal, required super.child});

  final SearchReveal reveal;

  @override
  bool updateShouldNotify(SearchHost oldWidget) => reveal != oldWidget.reveal;
}

/// Identifies the current page for [SearchMark] rows inside a [PageScaffold].
class SearchPageScope extends InheritedWidget {
  const SearchPageScope({super.key, required this.page, required super.child});

  final String page;

  static String? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SearchPageScope>()?.page;

  @override
  bool updateShouldNotify(SearchPageScope oldWidget) => page != oldWidget.page;
}

/// Shared marker: finds itself by page + [label] (or [targetId]), scrolls into
/// view and shows a quiet accent ring + fill for 1.5 s.
class SearchMark extends StatefulWidget {
  const SearchMark({
    super.key,
    this.label,
    this.targetId,
    this.radius = AppRadius.md,
    this.inset = const EdgeInsets.all(2),
    required this.child,
  });

  final String? label;
  final String? targetId;
  final double radius;
  final EdgeInsetsGeometry inset;
  final Widget child;

  static const duration = Duration(milliseconds: 1500);

  @override
  State<SearchMark> createState() => _SearchMarkState();
}

class _SearchMarkState extends State<SearchMark>
    with SingleTickerProviderStateMixin {
  SearchReveal? _reveal;
  late final AnimationController _controller =
      AnimationController(vsync: this, duration: SearchMark.duration)
        ..addStatusListener((status) {
          if (status == AnimationStatus.completed && mounted) {
            setState(() => _active = false);
          }
        });
  late final Animation<double> _fade = TweenSequence<double>([
    TweenSequenceItem(tween: ConstantTween(1.0), weight: 60),
    TweenSequenceItem(
      tween: Tween(begin: 1.0, end: 0.0).chain(CurveTween(curve: AppMotion.ease)),
      weight: 40,
    ),
  ]).animate(_controller);

  Timer? _reducedTimer;
  bool _active = false;
  bool _reduced = false;
  int _lastSeenRequest = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = SearchReveal.maybeOf(context);
    if (_reveal != next) {
      _reveal?.removeListener(_check);
      _reveal = next;
      _reveal?.addListener(_check);
    }
    _check();
  }

  @override
  void didUpdateWidget(SearchMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.label != widget.label ||
        oldWidget.targetId != widget.targetId) {
      _check();
    }
  }

  @override
  void dispose() {
    _reveal?.removeListener(_check);
    _reducedTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  bool _matches(SearchRevealRequest req) {
    final page = SearchPageScope.maybeOf(context);
    if (req.page != null && page != null && req.page != page) return false;
    if (req.targetId != null) return widget.targetId == req.targetId;
    if (req.label != null) return widget.label == req.label;
    return false;
  }

  void _check() {
    final reveal = _reveal;
    final req = reveal?.pending;
    if (req == null || req.id == _lastSeenRequest) return;
    if (!_matches(req)) return;
    if (!reveal!.claim(req)) return;
    _lastSeenRequest = req.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Scrollable.ensureVisible(
        context,
        alignment: 0.35,
        duration: Duration.zero,
      );
      _startMark();
    });
  }

  void _startMark() {
    _reducedTimer?.cancel();
    _controller.stop();
    final reduced = AppMotion.reduced(context);
    setState(() {
      _active = true;
      _reduced = reduced;
    });
    if (reduced) {
      _reducedTimer = Timer(SearchMark.duration, () {
        if (mounted) setState(() => _active = false);
      });
    } else {
      _controller.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return widget.child;
    final palette = AppPalette.of(context);
    final mark = DecoratedBox(
      key: const ValueKey('search-mark-active'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [palette.softFill.$1, palette.softFill.$2],
        ),
        border: Border.all(color: palette.accentUi, width: 2),
        borderRadius: BorderRadius.circular(widget.radius),
      ),
    );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: Padding(
              padding: widget.inset,
              child: _reduced
                  ? mark
                  : FadeTransition(opacity: _fade, child: mark),
            ),
          ),
        ),
      ],
    );
  }
}
