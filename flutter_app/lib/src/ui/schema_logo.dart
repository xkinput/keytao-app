import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import 'theme/palette.dart';

class SchemaLogo extends StatefulWidget {
  const SchemaLogo({
    super.key,
    required this.controller,
    required this.size,
    this.schemeKey,
    this.logoPath,
    this.appLogoFallback = true,
    this.borderRadius,
    this.padding,
    this.emptyFallback,
    this.gaplessPlayback = true,
  });

  final AppController controller;
  final double size;
  final String? schemeKey, logoPath;
  final bool appLogoFallback, gaplessPlayback;
  final BorderRadius? borderRadius;
  final EdgeInsetsGeometry? padding;
  final Widget? emptyFallback;

  static final _darkUpdates = ValueNotifier<int>(0);
  static final _darkTints = <(String, Object?), Color?>{};
  static final _darkPending = <(String, Object?)>{};

  @visibleForTesting
  static void resetCache() {
    _darkTints.clear();
    _darkPending.clear();
  }

  @override
  State<SchemaLogo> createState() => _SchemaLogoState();
}

class _SchemaLogoState extends State<SchemaLogo> {
  ImageStream? _stream;
  ImageStreamListener? _listener;

  String? _path() => switch (widget.logoPath) {
    final explicit? => explicit.isEmpty ? null : explicit,
    null => widget.schemeKey != null
        ? widget.controller.effectiveSchemeLogoPath(widget.schemeKey!)
        : widget.controller.activeSchemaLogoPath ??
              widget.controller
                  .installedPackageFor(widget.controller.activeSchemeKey)
                  ?.logoPath,
  };

  ImageProvider _provider(String path, Object? version) => version == null
      ? FileImage(File(path))
      : _VersionedLogoImage(File(path), version);

  void _detach() {
    if (_stream != null) _stream!.removeListener(_listener!);
    _stream = _listener = null;
  }

  void _inspectDark() {
    final palette = AppPalette.of(context);
    final path = palette.isDark ? _path() : null;
    if (path == null) return _detach();
    final version = widget.controller.schemaLogoVersion(path);
    final key = (path, version);
    if (SchemaLogo._darkTints.containsKey(key)) return _detach();
    _detach();
    _stream = _provider(
      path,
      version,
    ).resolve(createLocalImageConfiguration(context));
    _listener = ImageStreamListener(
      (info, _) {
        final image = info.image.clone();
        _detach();
        unawaited(_analyzeDark(key, image, palette.ink));
      },
      onError: (_, _) => _detach(),
    );
    _stream!.addListener(_listener!);
  }

  Future<void> _analyzeDark(
    (String, Object?) key,
    ui.Image image,
    Color ink,
  ) async {
    if (!SchemaLogo._darkPending.add(key)) {
      image.dispose();
      return;
    }
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return;
      final tint = _darkTintOf(data, image.width, image.height, ink);
      if (SchemaLogo._darkTints.length >= 256) SchemaLogo._darkTints.clear();
      SchemaLogo._darkTints[key] = tint;
      if (tint != null) SchemaLogo._darkUpdates.value++;
    } catch (_) {
    } finally {
      SchemaLogo._darkPending.remove(key);
      image.dispose();
    }
  }

  static Color? _darkTintOf(ByteData data, int w, int h, Color ink) {
    final sx = math.max(1, w ~/ 32), sy = math.max(1, h ~/ 32);
    var clear = false, n = 0, sumR = 0, sumG = 0, sumB = 0;
    int? r0, g0, b0;
    for (var y = 0; y < h; y += sy) {
      for (var x = 0; x < w; x += sx) {
        final i = (y * w + x) * 4, a = data.getUint8(i + 3);
        if (a < 32) {
          clear = true;
          continue;
        }
        if (a < 64) continue;
        final r = data.getUint8(i), g = data.getUint8(i + 1), b = data.getUint8(i + 2);
        if (Color.fromARGB(255, r, g, b).computeLuminance() >= 0.16) return null;
        r0 ??= r; g0 ??= g; b0 ??= b;
        if ((r - r0).abs() > 48 || (g - g0).abs() > 48 || (b - b0).abs() > 48) {
          return null;
        }
        n++; sumR += r; sumG += g; sumB += b;
      }
    }
    if (!clear || n == 0) return null;
    final avg = Color.fromARGB(255, (sumR / n).round(), (sumG / n).round(), (sumB / n).round());
    final hsl = HSLColor.fromColor(avg);
    return hsl.saturation < 0.15 ? ink : hsl.withLightness(0.76).toColor();
  }

  void _refresh() => setState(() {});

  @override
  void initState() {
    super.initState();
    SchemaLogo._darkUpdates.addListener(_refresh);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inspectDark();
  }

  @override
  void didUpdateWidget(covariant SchemaLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    _inspectDark();
  }

  @override
  void dispose() {
    SchemaLogo._darkUpdates.removeListener(_refresh);
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget fallback() => widget.appLogoFallback
        ? Image.asset(
            logoAsset,
            width: widget.size,
            height: widget.size,
            filterQuality: FilterQuality.medium,
            excludeFromSemantics: true,
            gaplessPlayback: true,
          )
        : widget.emptyFallback ?? const SizedBox.shrink();
    final path = _path();
    if (path == null) return fallback();
    final version = widget.controller.schemaLogoVersion(path);
    final tint = AppPalette.of(context).isDark
        ? SchemaLogo._darkTints[(path, version)]
        : null;
    return RepaintBoundary(
      child: Image(
        image: _provider(path, version),
        width: widget.size,
        height: widget.size,
        fit: BoxFit.contain,
        color: tint,
        colorBlendMode: tint == null ? null : BlendMode.srcIn,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        gaplessPlayback: widget.gaplessPlayback,
        frameBuilder: (_, child, _, _) {
          if (widget.borderRadius case final radius?) {
            child = ClipRRect(borderRadius: radius, child: child);
          }
          if (widget.padding case final padding?) {
            child = Padding(padding: padding, child: child);
          }
          return child;
        },
        errorBuilder: (_, _, _) => fallback(),
      ),
    );
  }
}

// Rendered active logos and remote previews can change without changing their path.
class _VersionedLogoImage extends FileImage {
  const _VersionedLogoImage(super.file, this.version);

  final Object version;

  @override
  bool operator ==(Object other) =>
      other is _VersionedLogoImage &&
      other.file.path == file.path &&
      other.version == version;

  @override
  int get hashCode => Object.hash(file.path, version);
}
