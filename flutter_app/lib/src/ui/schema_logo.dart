import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';

class SchemaLogo extends StatelessWidget {
  const SchemaLogo({
    super.key,
    required this.controller,
    required this.size,
    this.schemeKey,
    this.appLogoFallback = true,
  });
  final AppController controller;
  final double size;
  final String? schemeKey;
  final bool appLogoFallback;

  @override
  Widget build(BuildContext context) {
    Widget fallback() => appLogoFallback
        ? Image.asset(
            logoAsset,
            width: size,
            height: size,
            filterQuality: FilterQuality.medium,
            excludeFromSemantics: true,
            gaplessPlayback: true,
          )
        : const SizedBox.shrink();
    final key = schemeKey;
    final path = key != null
        ? controller.effectiveSchemeLogoPath(key)
        : controller.activeSchemaLogoPath ??
              controller
                  .installedPackageFor(controller.activeSchemeKey)
                  ?.logoPath;
    if (path == null) return fallback();
    final file = File(path);
    final version = controller.schemaLogoVersion(path);
    return RepaintBoundary(
      child: Image(
        image: version == null
            ? FileImage(file)
            : _VersionedLogoImage(file, version),
        width: size,
        height: size,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        gaplessPlayback: true,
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
