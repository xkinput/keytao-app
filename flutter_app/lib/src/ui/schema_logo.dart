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
    this.adaptDarkMonochrome = true,
  });

  final AppController controller;
  final double size;
  final String? schemeKey;
  final String? logoPath;
  final bool appLogoFallback;
  final BorderRadius? borderRadius;
  final EdgeInsetsGeometry? padding;
  final Widget? emptyFallback;
  final bool gaplessPlayback;
  final bool adaptDarkMonochrome;

  /// Fires after a frame whenever a logo file fails to decode, so open menus
  /// can drop an empty gutter if no valid logos remain.
  static final ValueNotifier<int> brokenLogos = ValueNotifier<int>(0);
  static final ValueNotifier<int> _darkTintUpdates = ValueNotifier<int>(0);

  static final _broken = <(String, Object?)>{};
  static final _darkTintCache = <(String, Object?), _DarkTint>{};
  static final _darkTintPending = <(String, Object?)>{};
  static bool _brokenNotifyScheduled = false;

  static bool isBroken(String path, Object? version) =>
      _broken.contains((path, version));

  static bool fileExists(String path) {
    if (path.isEmpty) return false;
    try {
      return File(path).existsSync();
    } on FileSystemException {
      return false;
    }
  }

  /// Fast synchronous sanity check that [path] exists and begins with a
  /// supported raster image header, so missing or obviously corrupt files
  /// never reserve an empty gap or menu gutter on frame 0.
  static bool isReadableLogoFile(String path) {
    if (path.isEmpty) return false;
    RandomAccessFile? raf;
    try {
      final file = File(path);
      if (!file.existsSync()) return false;
      final length = file.lengthSync();
      if (length < 12) return false;
      raf = file.openSync();
      final head = raf.readSync(16);
      if (head.length < 12) return false;
      // PNG: 89 50 4E 47 0D 0A 1A 0A
      if (head[0] == 0x89 &&
          head[1] == 0x50 &&
          head[2] == 0x4E &&
          head[3] == 0x47 &&
          head[4] == 0x0D &&
          head[5] == 0x0A &&
          head[6] == 0x1A &&
          head[7] == 0x0A) {
        return true;
      }
      // JPEG: FF D8 FF
      if (head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF) return true;
      // GIF: GIF87a / GIF89a
      if (head[0] == 0x47 &&
          head[1] == 0x49 &&
          head[2] == 0x46 &&
          head[3] == 0x38) {
        return true;
      }
      // WebP: RIFF....WEBP
      if (head[0] == 0x52 &&
          head[1] == 0x49 &&
          head[2] == 0x46 &&
          head[3] == 0x46 &&
          head[8] == 0x57 &&
          head[9] == 0x45 &&
          head[10] == 0x42 &&
          head[11] == 0x50) {
        return true;
      }
      // BMP: BM
      if (head[0] == 0x42 && head[1] == 0x4D) return true;
      return false;
    } on FileSystemException {
      return false;
    } finally {
      raf?.closeSync();
    }
  }

  static void _markBroken(String path, Object? version) {
    if (_broken.length >= 256) _broken.clear();
    if (!_broken.add((path, version))) return;
    if (_brokenNotifyScheduled) return;
    _brokenNotifyScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _brokenNotifyScheduled = false;
      brokenLogos.value++;
    });
  }

  @visibleForTesting
  static void resetCache() {
    _broken.clear();
    _darkTintCache.clear();
    _darkTintPending.clear();
  }

  @override
  State<SchemaLogo> createState() => _SchemaLogoState();
}

typedef _DarkTint = ({bool adapt, Color? color});

class _SchemaLogoState extends State<SchemaLogo> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  (String, Object?)? _resolvedKey;

  String? _effectivePath() {
    final explicit = widget.logoPath;
    if (explicit != null) return explicit.isEmpty ? null : explicit;
    final key = widget.schemeKey;
    return key != null
        ? widget.controller.effectiveSchemeLogoPath(key)
        : widget.controller.activeSchemaLogoPath ??
              widget.controller
                  .installedPackageFor(widget.controller.activeSchemeKey)
                  ?.logoPath;
  }

  ImageProvider _providerFor(String path, Object? version) {
    final file = File(path);
    return version == null
        ? FileImage(file)
        : _VersionedLogoImage(file, version);
  }

  void _detachStream() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
    _resolvedKey = null;
  }

  void _maybeInspectDarkTint(BuildContext context) {
    if (!widget.adaptDarkMonochrome || !AppPalette.of(context).isDark) {
      _detachStream();
      return;
    }
    final path = _effectivePath();
    if (path == null) {
      _detachStream();
      return;
    }
    final version = widget.controller.schemaLogoVersion(path);
    final cacheKey = (path, version);
    if (SchemaLogo._darkTintCache.containsKey(cacheKey) ||
        SchemaLogo._broken.contains(cacheKey)) {
      _detachStream();
      return;
    }
    if (_resolvedKey == cacheKey && _stream != null) return;
    _detachStream();
    _resolvedKey = cacheKey;
    final provider = _providerFor(path, version);
    final stream = provider.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(
      (info, _) {
        final image = info.image.clone();
        _detachStream();
        unawaited(_analyzeDarkTint(cacheKey, image));
      },
      onError: (_, _) {
        _detachStream();
        SchemaLogo._markBroken(path, version);
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  Future<void> _analyzeDarkTint(
    (String, Object?) cacheKey,
    ui.Image image,
  ) async {
    if (!SchemaLogo._darkTintPending.add(cacheKey)) {
      image.dispose();
      return;
    }
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return;
      final tint = _classifyDarkMonochrome(data, image.width, image.height);
      if (SchemaLogo._darkTintCache.length >= 256) {
        SchemaLogo._darkTintCache.clear();
      }
      SchemaLogo._darkTintCache[cacheKey] = tint;
      if (tint.adapt) {
        SchemaLogo._darkTintUpdates.value++;
      }
    } catch (_) {
      // Best-effort contrast inspection; leave original logo unchanged.
    } finally {
      SchemaLogo._darkTintPending.remove(cacheKey);
      image.dispose();
    }
  }

  static _DarkTint _classifyDarkMonochrome(
    ByteData data,
    int width,
    int height,
  ) {
    if (width <= 0 || height <= 0) return (adapt: false, color: null);
    final stepX = math.max(1, width ~/ 32);
    final stepY = math.max(1, height ~/ 32);
    var transparent = 0;
    var visible = 0;
    var minR = 255, maxR = 0;
    var minG = 255, maxG = 0;
    var minB = 255, maxB = 0;
    var sumR = 0, sumG = 0, sumB = 0;
    var sumLum = 0.0;
    for (var y = 0; y < height; y += stepY) {
      for (var x = 0; x < width; x += stepX) {
        final offset = (y * width + x) * 4;
        final r = data.getUint8(offset);
        final g = data.getUint8(offset + 1);
        final b = data.getUint8(offset + 2);
        final a = data.getUint8(offset + 3);
        if (a < 32) {
          transparent++;
          continue;
        }
        if (a < 64) continue;
        visible++;
        if (r < minR) minR = r;
        if (r > maxR) maxR = r;
        if (g < minG) minG = g;
        if (g > maxG) maxG = g;
        if (b < minB) minB = b;
        if (b > maxB) maxB = b;
        sumR += r;
        sumG += g;
        sumB += b;
        sumLum += Color.fromARGB(255, r, g, b).computeLuminance();
      }
    }
    if (visible == 0 || transparent == 0) return (adapt: false, color: null);
    final spread = math.max(maxR - minR, math.max(maxG - minG, maxB - minB));
    final avgLum = sumLum / visible;
    if (spread > 48 || avgLum >= 0.16) return (adapt: false, color: null);
    final avg = Color.fromARGB(
      255,
      (sumR / visible).round(),
      (sumG / visible).round(),
      (sumB / visible).round(),
    );
    final hsl = HSLColor.fromColor(avg);
    if (hsl.saturation < 0.15) {
      return (adapt: true, color: null);
    }
    return (adapt: true, color: hsl.withLightness(0.76).toColor());
  }

  void _onDarkTintUpdated() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    SchemaLogo._darkTintUpdates.addListener(_onDarkTintUpdated);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _maybeInspectDarkTint(context);
  }

  @override
  void didUpdateWidget(covariant SchemaLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeInspectDarkTint(context);
  }

  @override
  void dispose() {
    SchemaLogo._darkTintUpdates.removeListener(_onDarkTintUpdated);
    _detachStream();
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

    final path = _effectivePath();
    if (path == null) return fallback();
    final version = widget.controller.schemaLogoVersion(path);
    final palette = AppPalette.of(context);
    final darkTint = widget.adaptDarkMonochrome && palette.isDark
        ? SchemaLogo._darkTintCache[(path, version)]
        : null;
    final tintColor = darkTint != null && darkTint.adapt
        ? (darkTint.color ?? palette.ink)
        : null;

    Widget wrap(Widget child) {
      var result = child;
      if (widget.borderRadius case final radius?) {
        result = ClipRRect(borderRadius: radius, child: result);
      }
      if (widget.padding case final padding?) {
        result = Padding(padding: padding, child: result);
      }
      return result;
    }

    return RepaintBoundary(
      child: Image(
        image: _providerFor(path, version),
        width: widget.size,
        height: widget.size,
        fit: BoxFit.contain,
        color: tintColor,
        colorBlendMode: tintColor == null ? null : BlendMode.srcIn,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        gaplessPlayback: widget.gaplessPlayback,
        frameBuilder: (_, child, _, _) => wrap(child),
        errorBuilder: (_, _, _) {
          SchemaLogo._markBroken(path, version);
          return fallback();
        },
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
