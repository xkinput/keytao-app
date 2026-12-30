import 'dart:io';
import 'dart:ui' show ImageFilter;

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
}) {
  final file = themeBackgroundImage(root, id);
  if (file == null) return null;
  final ImageProvider image = ResizeImage.resizeIfNeeded(cacheWidth, null, file);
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
}) {
  final image = themePreviewImage(
    root,
    id,
    background,
    fit: fit,
    cacheWidth: cacheWidth,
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
      filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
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
