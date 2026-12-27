import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

const themeBackgroundPresets = {
  'ink-mist': '雾山',
  'tidal-blue': '潮汐',
  'dune-light': '沙丘',
  'custom-f80ae9090305f6bd85369eb7bc27d3043777686b797c73c12c6bc2bad96c913d':
      '苔石',
  'custom-61a9f343dfbf3ec5b7497b2852f82aaffc86e4572105f0f95c03deec0e6b756c':
      '贝母',
  'custom-8f75a438425e92b4c4ab56b7e1de1e8bf09664f4360ecdd7670dae871809d665':
      '紫晶星云',
  'custom-8c35907987edab6f94e4a850c1a860af159914ef5e3f7cc242f7ce0511bc6f65':
      '蓝晒植物',
};

final _customBackgroundId = RegExp(r'^custom-[a-f0-9]{64}$');

FileImage? themeBackgroundImage(String? root, Object? id) {
  if (root == null ||
      root.isEmpty ||
      id is! String ||
      !(themeBackgroundPresets.containsKey(id) ||
          _customBackgroundId.hasMatch(id))) {
    return null;
  }
  return FileImage(
    File.fromUri(Directory(root).uri.resolve('theme-backgrounds/$id.png')),
  );
}

Widget? themePreviewImage(
  String? root,
  Object? id,
  Color background, {
  BoxFit fit = BoxFit.cover,
}) {
  final image = themeBackgroundImage(root, id);
  if (image == null) return null;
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
}) {
  final image = themePreviewImage(root, id, background, fit: fit);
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
