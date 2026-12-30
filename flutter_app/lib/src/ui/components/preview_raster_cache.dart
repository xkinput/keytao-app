import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Bounded LRU cache of rasterized preview pictures ([ui.Image]) for complex
/// read-only thumbnails (theme cards and keyboard cards).
///
/// Each cached entry owns one GPU handle. Mounted consumers acquire a cloned
/// handle via [ui.Image.clone] and dispose their clone on unmount/replacement,
/// so LRU eviction never invalidates a handle currently being painted.
class PreviewRasterCache with WidgetsBindingObserver {
  PreviewRasterCache._();

  static final PreviewRasterCache instance = PreviewRasterCache._();

  static const int maxEntries = 32;
  final _entries = <Object, ui.Image>{};
  bool _observing = false;

  /// Disabled under `flutter_test` bindings where `RenderRepaintBoundary.toImage`
  /// would stall fake-async pumps or alter deterministic screenshot captures.
  static bool get enabled {
    final override = debugForceEnabled;
    if (override != null) return override;
    return !WidgetsBinding.instance.runtimeType.toString().contains('Test');
  }

  /// Test hook to exercise the cache inside unit tests.
  @visibleForTesting
  static bool? debugForceEnabled;

  int get length => _entries.length;

  void _ensureObserver() {
    if (_observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
  }

  /// Returns a cloned [ui.Image] handle that the caller must dispose, or null
  /// on a cache miss.
  ui.Image? acquire(Object key) {
    final existing = _entries.remove(key);
    if (existing == null) return null;
    if (existing.debugDisposed) return null;
    _entries[key] = existing;
    return existing.clone();
  }

  /// Stores [image] under [key], transferring ownership of [image] to the cache.
  void put(Object key, ui.Image image) {
    _ensureObserver();
    final previous = _entries.remove(key);
    if (previous != null && !identical(previous, image)) {
      previous.dispose();
    }
    _entries[key] = image;
    while (_entries.length > maxEntries) {
      final oldestKey = _entries.keys.first;
      final evicted = _entries.remove(oldestKey);
      evicted?.dispose();
    }
  }

  /// Disposes all cached raster handles.
  void clear() {
    for (final image in _entries.values) {
      image.dispose();
    }
    _entries.clear();
  }

  @override
  void didHaveMemoryPressure() => clear();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      clear();
    }
  }
}

/// Renders a complex preview [builder] once, then caches its rasterized picture
/// off the first frame in [PreviewRasterCache] so scrolling and revisiting cards
/// paint a single texture without rebuilding or re-blurring the widget subtree.
class CachedPreviewPicture extends StatefulWidget {
  const CachedPreviewPicture({
    super.key,
    required this.cacheKey,
    required this.builder,
    this.cacheable = true,
    this.maxDimension = 720,
  });

  final Object cacheKey;
  final WidgetBuilder builder;
  final bool cacheable;
  final int maxDimension;

  @override
  State<CachedPreviewPicture> createState() => _CachedPreviewPictureState();
}

class _CachedPreviewPictureState extends State<CachedPreviewPicture> {
  final _boundaryKey = GlobalKey();
  ui.Image? _image;
  Object? _resolvedKey;
  bool _capturing = false;
  bool _scheduled = false;
  Timer? _deferTimer;

  double _clampedPixelRatio(Size size, double dpr) {
    final longest = math.max(size.width, size.height);
    if (longest <= 0) return 1.0;
    final cap = widget.maxDimension / longest;
    return math.min(dpr, cap).clamp(1.0, 3.0);
  }

  void _replaceImage(ui.Image? next, Object? key) {
    if (!identical(_image, next)) {
      _image?.dispose();
      _image = next;
    }
    _resolvedKey = key;
  }

  void _cancelDeferred() {
    _deferTimer?.cancel();
    _deferTimer = null;
  }

  @override
  void didUpdateWidget(CachedPreviewPicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.cacheable || oldWidget.cacheKey != widget.cacheKey) {
      _cancelDeferred();
      if (!widget.cacheable) {
        _replaceImage(null, null);
      }
    }
  }

  @override
  void dispose() {
    _cancelDeferred();
    _image?.dispose();
    _image = null;
    super.dispose();
  }

  void _scheduleCapture(Object key, double pixelRatio) {
    if (_capturing || _scheduled) return;
    _scheduled = true;
    // Wait two post-frame callbacks so the very first paint/transition frame
    // finishes without GPU readback contention.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _resolvedKey != key || _image != null) {
        _scheduled = false;
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scheduled = false;
        if (!mounted || _resolvedKey != key || _image != null) return;
        if (Scrollable.recommendDeferredLoadingForContext(context)) {
          _deferTimer ??= Timer(const Duration(milliseconds: 120), () {
            _deferTimer = null;
            if (mounted && _resolvedKey == key && _image == null) {
              _scheduleCapture(key, pixelRatio);
            }
          });
          return;
        }
        unawaited(_capture(key, pixelRatio));
      });
    });
  }

  Future<void> _capture(Object key, double pixelRatio) async {
    if (!mounted || _capturing || _resolvedKey != key || _image != null) return;
    final boundary = _boundaryKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary ||
        !boundary.attached ||
        boundary.debugNeedsPaint ||
        boundary.size.isEmpty) {
      return;
    }
    _capturing = true;
    try {
      final captured = await boundary.toImage(pixelRatio: pixelRatio);
      if (!mounted || _resolvedKey != key) {
        captured.dispose();
        return;
      }
      PreviewRasterCache.instance.put(key, captured);
      final handle = PreviewRasterCache.instance.acquire(key);
      if (handle == null) return;
      if (!mounted || _resolvedKey != key) {
        handle.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = handle;
      });
    } catch (_) {
      // Keep the live widget tree if GPU readback is unavailable.
    } finally {
      _capturing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.cacheable || !PreviewRasterCache.enabled) {
      if (_image != null || _resolvedKey != null) {
        _replaceImage(null, null);
      }
      return RepaintBoundary(child: widget.builder(context));
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedWidth ||
            !constraints.hasBoundedHeight ||
            constraints.biggest.isEmpty) {
          return RepaintBoundary(child: widget.builder(context));
        }
        final size = constraints.biggest;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final pixelRatio = _clampedPixelRatio(size, dpr);
        final w = (size.width * pixelRatio).round();
        final h = (size.height * pixelRatio).round();
        final key = (widget.cacheKey, w, h);
        if (_resolvedKey != key) {
          _cancelDeferred();
          _replaceImage(PreviewRasterCache.instance.acquire(key), key);
        }
        if (_image case final cached?) {
          return SizedBox.fromSize(
            size: size,
            child: RawImage(
              image: cached,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.low,
            ),
          );
        }
        _scheduleCapture(key, pixelRatio);
        return RepaintBoundary(
          key: _boundaryKey,
          child: widget.builder(context),
        );
      },
    );
  }
}
