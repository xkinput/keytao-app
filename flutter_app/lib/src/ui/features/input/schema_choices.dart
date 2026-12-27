import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../components/components.dart';

typedef _Schema = ({
  bool active,
  String packageKey,
  String packageName,
  String id,
  String name,
  bool ready,
});

/// The menu below the name of the current scheme: every schema of the active
/// package, then those of the other installed ones.
List<MenuEntry> schemaChoices(AppController c) {
  final all = _schemas(c);
  final counts = <String, int>{};
  for (final schema in all) {
    counts[schema.name] = (counts[schema.name] ?? 0) + 1;
  }
  return [
    for (final schema in all)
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
