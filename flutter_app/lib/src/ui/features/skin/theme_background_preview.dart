import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';

const themeBackgroundPresets = {
  'ridge-day': '远山（浅色）',
  'ridge-day-panel': '远山候选框（浅色）',
  'ridge-night': '远山（深色）',
  'ridge-night-panel': '远山候选框（深色）',
  'sky-day': '晴空（浅色）',
  'sky-day-panel': '晴空候选框（浅色）',
  'sky-night': '晴空（深色）',
  'sky-night-panel': '晴空候选框（深色）',
  'leaves-day': '叶影（浅色）',
  'leaves-day-panel': '叶影候选框（浅色）',
  'leaves-night': '叶影（深色）',
  'leaves-night-panel': '叶影候选框（深色）',
};

const _retiredThemeBackgrounds = {'ink-mist', 'tidal-blue', 'dune-light'};

final _customBackgroundId = RegExp(r'^custom-[a-f0-9]{64}$');

/// Rounds a target physical pixel width up to a small set of steps so
/// background images decode near the size at which they are shown without
/// keeping many copies in the image cache.
int? themeBackgroundCacheWidth(double logicalWidth, double devicePixelRatio) {
  if (!logicalWidth.isFinite || logicalWidth <= 0) return null;
  final physical = (logicalWidth * devicePixelRatio).ceil();
  if (physical <= 0) return null;
  const steps = <int>[320, 480, 640, 960, 1280, 1920];
  for (final step in steps) {
    if (physical <= step) return step;
  }
  return null;
}

/// Rounds a target physical pixel height up to a small set of steps so
/// `BoxFit.cover` decodes stay sharp for wide panoramic and tall portrait
/// photos alike.
int? themeBackgroundCacheHeight(double logicalHeight, double devicePixelRatio) {
  if (!logicalHeight.isFinite || logicalHeight <= 0) return null;
  final physical = (logicalHeight * devicePixelRatio).ceil();
  if (physical <= 0) return null;
  const steps = <int>[240, 320, 480, 640, 960, 1280, 1920];
  for (final step in steps) {
    if (physical <= step) return step;
  }
  return null;
}

/// Decodes [imageProvider] at the smallest aspect-preserving size that covers
/// at least [minWidth] × [minHeight] physical pixels (never upscaling above
/// intrinsic dimensions), so `BoxFit.cover` stays sharp for wide and tall
/// photos without decoding full originals into small previews.
class CoverResizeImage extends ImageProvider<CoverResizeImageKey> {
  const CoverResizeImage(
    this.imageProvider, {
    this.minWidth,
    this.minHeight,
  }) : assert(minWidth != null || minHeight != null);

  final ImageProvider imageProvider;
  final int? minWidth;
  final int? minHeight;

  @override
  Future<CoverResizeImageKey> obtainKey(ImageConfiguration configuration) {
    Completer<CoverResizeImageKey>? completer;
    Future<CoverResizeImageKey>? result;
    imageProvider.obtainKey(configuration).then(
      (Object key) {
        final resolved = CoverResizeImageKey._(key, minWidth, minHeight);
        if (completer == null) {
          result = SynchronousFuture<CoverResizeImageKey>(resolved);
        } else {
          completer.complete(resolved);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (completer == null) {
          result = Future<CoverResizeImageKey>.error(error, stack);
        } else {
          completer.completeError(error, stack);
        }
      },
    );
    if (result != null) return result!;
    completer = Completer<CoverResizeImageKey>();
    return completer.future;
  }

  @override
  ImageStreamCompleter loadImage(
    CoverResizeImageKey key,
    ImageDecoderCallback decode,
  ) {
    Future<ui.Codec> decodeCover(
      ui.ImmutableBuffer buffer, {
      ui.TargetImageSizeCallback? getTargetSize,
    }) {
      return decode(
        buffer,
        getTargetSize: (int intrinsicWidth, int intrinsicHeight) {
          if (intrinsicWidth <= 0 || intrinsicHeight <= 0) {
            return const ui.TargetImageSize();
          }
          final scaleX = key._minWidth != null
              ? key._minWidth / intrinsicWidth
              : 0.0;
          final scaleY = key._minHeight != null
              ? key._minHeight / intrinsicHeight
              : 0.0;
          final scale = math.max(scaleX, scaleY);
          if (scale <= 0.0 || scale >= 1.0) {
            return ui.TargetImageSize(
              width: intrinsicWidth,
              height: intrinsicHeight,
            );
          }
          return ui.TargetImageSize(
            width: (intrinsicWidth * scale).ceil().clamp(1, intrinsicWidth),
            height: (intrinsicHeight * scale).ceil().clamp(1, intrinsicHeight),
          );
        },
      );
    }

    return imageProvider.loadImage(key._providerCacheKey, decodeCover);
  }
}

@immutable
class CoverResizeImageKey {
  const CoverResizeImageKey._(
    this._providerCacheKey,
    this._minWidth,
    this._minHeight,
  );

  final Object _providerCacheKey;
  final int? _minWidth;
  final int? _minHeight;

  @override
  bool operator ==(Object other) =>
      other is CoverResizeImageKey &&
      other._providerCacheKey == _providerCacheKey &&
      other._minWidth == _minWidth &&
      other._minHeight == _minHeight;

  @override
  int get hashCode => Object.hash(_providerCacheKey, _minWidth, _minHeight);
}

ImageProvider themeBackgroundPreviewProvider(
  ImageProvider provider, {
  int? cacheWidth,
  int? cacheHeight,
  BoxFit fit = BoxFit.cover,
}) {
  if (cacheWidth == null && cacheHeight == null) return provider;
  if (fit == BoxFit.cover) {
    return CoverResizeImage(
      provider,
      minWidth: cacheWidth,
      minHeight: cacheHeight,
    );
  }
  return ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, provider);
}

FileImage? themeBackgroundImage(String? root, Object? id) {
  if (root == null ||
      root.isEmpty ||
      id is! String ||
      !(themeBackgroundPresets.containsKey(id) ||
          _retiredThemeBackgrounds.contains(id) ||
          _customBackgroundId.hasMatch(id))) {
    return null;
  }
  final dir = Directory(root).uri;
  if (themeBackgroundPresets.containsKey(id)) {
    final jpg = File.fromUri(dir.resolve('theme-backgrounds/$id.jpg'));
    if (jpg.existsSync()) return FileImage(jpg);
  }
  return FileImage(
    File.fromUri(dir.resolve('theme-backgrounds/$id.png')),
  );
}

Widget? themePreviewImage(
  String? root,
  Object? id,
  Color background, {
  BoxFit fit = BoxFit.cover,
  int? cacheWidth,
  int? cacheHeight,
}) {
  final file = themeBackgroundImage(root, id);
  if (file == null) return null;
  final image = themeBackgroundPreviewProvider(
    file,
    cacheWidth: cacheWidth,
    cacheHeight: cacheHeight,
    fit: fit,
  );
  Widget fallback() => ColoredBox(color: background);
  return Image(
    image: image,
    fit: fit,
    excludeFromSemantics: true,
    opacity: AlwaysStoppedAnimation(background.a),
    frameBuilder: (_, child, frame, _) => frame == null ? fallback() : child,
    errorBuilder: (_, _, _) => fallback(),
  );
}

Widget? themePreviewPanelBackdrop(
  String? root,
  Object? id,
  Color background,
  Object? material, {
  Gradient? gradient,
  BoxFit fit = BoxFit.cover,
  int? cacheWidth,
  int? cacheHeight,
}) {
  final image = themePreviewImage(
    root,
    id,
    background,
    fit: fit,
    cacheWidth: cacheWidth,
    cacheHeight: cacheHeight,
  );
  final sigma = switch (material) {
    'frosted' => 12.0,
    'liquid' => 6.0,
    _ => null,
  };
  if (sigma == null) return image;
  final liquid = material == 'liquid';
  return ClipRect(
    child: BackdropFilter(
      filter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      child: Stack(
        fit: StackFit.expand,
        children: [
          image ??
              DecoratedBox(
                decoration: BoxDecoration(
                  color: gradient == null ? background : null,
                  gradient: gradient,
                ),
              ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  const Color(0xFFFFFFFF)
                      .withValues(alpha: (liquid ? .23 : .11) * background.a),
                  const Color(0x00FFFFFF),
                  const Color(0x00FFFFFF),
                ],
                stops: [0, liquid ? .36 : .8, 1],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

extension ThemePreviewBackground on Widget {
  Widget withThemeBackground(Widget? image, {EdgeInsetsGeometry? padding}) {
    final content = padding == null
        ? this
        : Padding(padding: padding, child: this);
    return image == null
        ? content
        : Stack(
            children: [
              Positioned.fill(child: image),
              content,
            ],
          );
  }
}
