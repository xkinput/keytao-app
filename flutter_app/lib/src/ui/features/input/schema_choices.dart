import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';
import '../../schema_logo.dart';

typedef _Schema = ({
  bool active,
  String packageKey,
  String packageName,
  String id,
  String name,
  bool ready,
});

const double schemeMenuLogoSize = 20;

/// Resolves the logo file path for the currently active schema in [CurrentSchemeCard].
///
/// Returns `null` when no scheme is installed, no logo is available, or the
/// file is missing / already known to be broken.
String? resolveActiveSchemaLogoPath(AppController c) {
  if (!c.activeSchemeDownloaded) return null;
  final activePackage = c.isolatedPackages
      .where((package) => package.active)
      .firstOrNull;
  final packageKey = activePackage?.packageKey ?? c.activeSchemeKey;
  final schemaId = c.currentSchemaId ?? activePackage?.schemas.firstOrNull?.id;
  final candidate = _resolveForActive(
    c,
    packageKey: packageKey,
    schemaId: schemaId,
  );
  return _usableLogoPath(c, candidate);
}

/// Resolves the logo file path for one schema entry in the scheme menu.
String? resolveSchemaLogoPath(
  AppController c, {
  required String packageKey,
  required String schemaId,
  required bool active,
}) {
  final String? candidate;
  if (active && schemaId == c.currentSchemaId) {
    candidate = _resolveForActive(
      c,
      packageKey: packageKey,
      schemaId: schemaId,
    );
  } else if (active) {
    candidate =
        _renderedSiblingLogo(c.activeSchemaLogoPath, schemaId) ??
        _renderedUserLogo(c, schemaId) ??
        (packageKey.isEmpty
            ? c.effectiveSchemeLogoPath(schemaId)
            : _packageOrSchemaLogo(c, packageKey, schemaId));
  } else {
    candidate = _packageOrSchemaLogo(c, packageKey, schemaId);
  }
  return _usableLogoPath(c, candidate);
}

String? _resolveForActive(
  AppController c, {
  required String packageKey,
  required String? schemaId,
}) {
  final activePath = c.activeSchemaLogoPath;
  if (activePath != null && activePath.isNotEmpty) {
    final logoDir = _logoDirOf(activePath);
    if (logoDir != null && schemaId != null && _validLogoName(schemaId)) {
      final stem = _pngStem(activePath);
      if (stem != null && stem != schemaId) {
        return _renderedLogoIn(logoDir, schemaId) ??
            _renderedUserLogo(c, schemaId) ??
            _fallbackPackageLogo(c, packageKey, schemaId);
      }
    }
    return activePath;
  }
  if (schemaId != null) {
    final rendered = _renderedUserLogo(c, schemaId);
    if (rendered != null) return rendered;
  }
  return _fallbackPackageLogo(c, packageKey, schemaId);
}

String? _fallbackPackageLogo(
  AppController c,
  String packageKey,
  String? schemaId,
) {
  if (packageKey.isNotEmpty) {
    return _packageOrSchemaLogo(c, packageKey, schemaId);
  }
  return (schemaId != null ? c.effectiveSchemeLogoPath(schemaId) : null) ??
      c.effectiveSchemeLogoPath(c.activeSchemeKey) ??
      c.installedPackageFor(c.activeSchemeKey)?.logoPath;
}

String? _packageOrSchemaLogo(
  AppController c,
  String packageKey,
  String? schemaId,
) {
  final pkgLogo =
      c.effectiveSchemeLogoPath(packageKey) ??
      c.installedPackageFor(packageKey)?.logoPath;
  if (schemaId != null) {
    final sibling = _renderedSiblingLogo(pkgLogo, schemaId);
    if (sibling != null) return sibling;
  }
  return pkgLogo;
}

String? _usableLogoPath(AppController c, String? path) {
  if (path == null || path.isEmpty) return null;
  if (!SchemaLogo.isReadableLogoFile(path)) return null;
  if (SchemaLogo.isBroken(path, c.schemaLogoVersion(path))) return null;
  return path;
}

bool _validLogoName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains('/') &&
    !name.contains('\\') &&
    !name.contains(':') &&
    !name.contains('\x00') &&
    !name.endsWith('.') &&
    !name.endsWith(' ');

String? _logoDirOf(String? path) {
  if (path == null || path.isEmpty) return null;
  final parent = File(path).parent;
  final name = parent.path
      .split(RegExp(r'[/\\]'))
      .where((segment) => segment.isNotEmpty)
      .lastOrNull;
  return name == '.keytao-logo' ? parent.path : null;
}

String? _pngStem(String path) {
  final name = path
      .split(RegExp(r'[/\\]'))
      .where((segment) => segment.isNotEmpty)
      .lastOrNull;
  if (name == null || !name.endsWith('.png')) return null;
  return name.substring(0, name.length - 4);
}

String? _renderedLogoIn(String dirPath, String schemaId) {
  if (!_validLogoName(schemaId)) return null;
  final path = '$dirPath${Platform.pathSeparator}$schemaId.png';
  return SchemaLogo.fileExists(path) ? path : null;
}

String? _renderedSiblingLogo(String? referencePath, String schemaId) {
  final dir = _logoDirOf(referencePath);
  return dir == null ? null : _renderedLogoIn(dir, schemaId);
}

String? _renderedUserLogo(AppController c, String schemaId) {
  final root = c.info.userRoot;
  if (root.isEmpty) return null;
  return _renderedLogoIn('$root${Platform.pathSeparator}.keytao-logo', schemaId);
}

/// The menu below the name of the current scheme: every schema of the active
/// package, then those of the other installed ones.
List<MenuEntry> schemaChoices(AppController c) {
  final all = _schemas(c);
  final counts = <String, int>{};
  for (final schema in all) {
    counts[schema.name] = (counts[schema.name] ?? 0) + 1;
  }
  final logos = [
    for (final schema in all)
      resolveSchemaLogoPath(
        c,
        packageKey: schema.packageKey,
        schemaId: schema.id,
        active: schema.active,
      ),
  ];
  final anyLogo = logos.any((path) => path != null);
  return [
    for (final (index, schema) in all.indexed)
      MenuEntry(
        [
          schema.name,
          if (c.prefersLibjd && schema.packageKey == 'easy_en')
            '使用 Rime'
          else ...[
            if (counts[schema.name]! > 1 &&
                schema.packageName.isNotEmpty &&
                schema.packageName != schema.name)
              schema.packageName,
            if (!schema.ready) c.prefersLibjd ? '转换后可用' : '部署后可用',
          ],
        ].join(' · '),
        leading: !anyLogo
            ? null
            : switch (logos[index]) {
                final path? => SchemaLogo(
                  controller: c,
                  size: schemeMenuLogoSize,
                  logoPath: path,
                  appLogoFallback: false,
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  emptyFallback: const SizedBox.square(
                    dimension: schemeMenuLogoSize,
                  ),
                ),
                null => const SizedBox.square(dimension: schemeMenuLogoSize),
              },
        checked:
            schema.active &&
            schema.id == c.currentSchemaId &&
            !(schema.packageKey == 'easy_en' && c.prefersLibjd),
        onPress: c.busy ? null : () => _select(c, schema),
      ),
  ];
}

void _select(AppController c, _Schema schema) {
  if (schema.packageKey.isEmpty || (schema.active && !c.prefersLibjd)) {
    c.selectSchema(schema.id);
  } else {
    c.selectPackageSchema(schema.packageKey, schema.id);
  }
}

List<_Schema> _schemas(AppController c) {
  _Schema plain(SchemaDto schema) => (
    active: true,
    packageKey: '',
    packageName: '',
    id: schema.id,
    name: schema.name,
    ready: true,
  );
  if (c.isolatedPackages.isEmpty) {
    return [
      for (final schema in c.schemas)
        if (!c.prefersLibjd || schema.id != 'easy_en') plain(schema),
    ];
  }

  final active = c.isolatedPackages
      .where((package) => package.active)
      .firstOrNull;
  final hasEnglishPackage = c.isolatedPackages.any(
    (package) => package.packageKey == 'easy_en',
  );
  final skipEnglish = hasEnglishPackage || c.prefersLibjd;
  _Schema of(
    IsolatedPackageDto package,
    String id,
    String name, {
    required bool ready,
  }) => (
    active: package.active,
    packageKey: package.packageKey,
    packageName: package.displayName,
    id: id,
    name: name,
    ready: c.prefersLibjd ? c.usesImportedLibjd(package.packageKey) : ready,
  );

  return [
    if (active == null)
      for (final schema in c.schemas)
        if (!skipEnglish || schema.id != 'easy_en') plain(schema),
    if (active != null)
      for (final schema in c.schemas.isNotEmpty ? c.schemas : active.schemas)
        if (schema.id != 'easy_en' ||
            active.packageKey == 'easy_en' ||
            !skipEnglish)
          of(
            active,
            schema.id,
            schema.name,
            ready: c.schemas.isNotEmpty || active.ready,
          ),
    for (final package in c.isolatedPackages)
      if (!package.active)
        if (package.schemas.isEmpty)
          of(
            package,
            package.packageKey,
            package.displayName,
            ready: package.ready,
          )
        else
          for (final schema in package.schemas)
            // Older package inventories may still list the shared English
            // schema.
            if (schema.id != 'easy_en' || package.packageKey == 'easy_en')
              of(package, schema.id, schema.name, ready: package.ready),
  ];
}
