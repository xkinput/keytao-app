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

const _menuLogoSize = 20.0;
final _unsafeLogoName = RegExp(r'[/\\:\x00]|^\.\.?$|[. ]$');

/// Whether the current scheme selector has any selectable schema choices,
/// without touching the filesystem or building menu widgets.
bool hasSchemaChoices(AppController c) => _schemas(c).isNotEmpty;

/// Logo path for a schema (or the active schema when omitted): rendered schema
/// logo first, then package logo, else null.
String? schemaLogoPath(
  AppController c, {
  String? packageKey,
  String? schemaId,
  bool active = true,
}) {
  if (active && !c.activeSchemeDownloaded) return null;
  final sep = Platform.pathSeparator;
  final pkg = packageKey ??
      c.isolatedPackages.where((p) => p.active).firstOrNull?.packageKey ??
      c.activeSchemeKey;
  final id = schemaId ?? c.currentSchemaId;
  final activePath = c.activeSchemaLogoPath;
  final inLogoDir = activePath != null &&
      File(activePath).parent.path.endsWith('$sep.keytao-logo');
  if (active && id != null && id.isNotEmpty && !_unsafeLogoName.hasMatch(id)) {
    final dir = inLogoDir
        ? File(activePath).parent.path
        : '${c.info.userRoot}$sep.keytao-logo';
    final rendered = '$dir$sep$id.png';
    if (activePath == rendered) return rendered;
    if (c.cachedFileExists(rendered)) return rendered;
  }
  if (active &&
      !inLogoDir &&
      (schemaId == null || schemaId == c.currentSchemaId) &&
      activePath != null &&
      activePath.isNotEmpty &&
      c.cachedFileExists(activePath)) {
    return activePath;
  }
  final key = pkg.isNotEmpty ? pkg : (id ?? '');
  final pkgLogo = key.isEmpty ? null : c.effectiveSchemeLogoPath(key);
  return pkgLogo != null && pkgLogo.isNotEmpty && c.cachedFileExists(pkgLogo)
      ? pkgLogo
      : null;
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
    for (final s in all)
      schemaLogoPath(c, packageKey: s.packageKey, schemaId: s.id, active: s.active),
  ];
  final anyLogo = logos.any((p) => p != null);
  return [
    for (final (i, schema) in all.indexed)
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
            : logos[i] == null
            ? const SizedBox.square(dimension: _menuLogoSize)
            : SchemaLogo(
                controller: c,
                size: _menuLogoSize,
                logoPath: logos[i],
                appLogoFallback: false,
                borderRadius: BorderRadius.circular(AppRadius.xs),
                emptyFallback: const SizedBox.square(dimension: _menuLogoSize),
              ),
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
