import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'choice_lines.dart';

const selectConversionSchemaLabel = '选择转换方案';

/// Asks which schemas of a folder or archive to import. Null means cancelled.
Future<List<String>?> showLocalImportSchemaSelection(
  BuildContext context,
  LocalImportInspectionDto inspection,
) => showAppDialog<List<String>>(
  context,
  dismissible: false,
  builder: (_) => _LocalImportSelection(inspection: inspection),
);

class _LocalImportSelection extends StatefulWidget {
  const _LocalImportSelection({required this.inspection});
  final LocalImportInspectionDto inspection;

  @override
  State<_LocalImportSelection> createState() => _LocalImportSelectionState();
}

class _LocalImportSelectionState extends State<_LocalImportSelection> {
  late final _all = [
    for (final group in widget.inspection.groups) ...group.schemas,
  ];
  late final Set<String> _selected = {
    for (final schema in _all)
      if (schema.selected) schema.id,
  };

  @override
  void initState() {
    super.initState();
    if (_selected.isEmpty) _selected.addAll(_all.map((schema) => schema.id));
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.inspection.groups;
    final total = widget.inspection.totalSchemas;
    final several = groups.length > 1;
    return DialogPane(
      title: '选择要导入的方案',
      actions: [
        AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
        AppButton(
          '导入 (${_selected.length})',
          rank: ButtonRank.primary,
          onPress: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, [
                  for (final schema in _all)
                    if (_selected.contains(schema.id)) schema.id,
                ]),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            several
                ? '检测到 ${groups.length} 个独立方案（共 $total 个子方案）。同一方案下的子方案将归集为一个方案包并支持切换，不同方案将分别创建独立方案包。'
                : '检测到同一方案下的 $total 个子方案，将归集为一个方案包并支持切换使用，请选择要导入的方案。',
          ),
          const SizedBox(height: AppSpace.s12),
          for (final group in groups) ...[
            if (several) _group(group),
            for (final schema in group.schemas)
              Padding(
                padding: EdgeInsets.only(left: several ? AppSpace.s32 : 0),
                child: AppCheckbox(
                  label: schema.name,
                  description: schema.id,
                  value: _selected.contains(schema.id),
                  onChanged: (value) => _set([schema], value),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _group(LocalImportGroupDto group) {
    final count = group.schemas.where((s) => _selected.contains(s.id)).length;
    return Row(
      spacing: AppSpace.s8,
      children: [
        Expanded(
          child: GroupCheckbox(
            label: group.displayName,
            value: count == 0
                ? false
                : count == group.schemas.length
                ? true
                : null,
            onChanged: (value) => _set(group.schemas, value),
          ),
        ),
        if (group.schemas.length > 1)
          StatusBadge('${group.schemas.length} 个子方案'),
      ],
    );
  }

  void _set(List<PackageSchemaDto> schemas, bool value) => setState(() {
    final ids = schemas.map((schema) => schema.id);
    value ? _selected.addAll(ids) : _selected.removeAll(ids);
  });
}

/// 选择方案, or with [convert] 选择转换方案 for ime-jd, of an installed package.
Future<void> showPackageSchemaSelection(
  BuildContext context,
  AppController controller,
  String packageKey, {
  bool activateOnConfirm = false,
  bool convert = false,
}) async {
  final schemaIds = await showAppDialog<List<String>>(
    context,
    dismissible: false,
    builder: (_) => _SchemaSelection(
      controller: controller,
      packageKey: packageKey,
      convert: convert,
    ),
  );
  if (schemaIds == null) {
    if (controller.autoDeployQueued) await controller.refreshSchemas();
    return;
  }
  if (convert) {
    await controller.convertSchemePackage(packageKey, schemaIds.single);
  } else {
    await controller.setPackageSchemas(
      packageKey,
      schemaIds,
      activate: activateOnConfirm,
    );
  }
}

class _SchemaSelection extends StatefulWidget {
  const _SchemaSelection({
    required this.controller,
    required this.packageKey,
    required this.convert,
  });

  final AppController controller;
  final String packageKey;
  final bool convert;

  @override
  State<_SchemaSelection> createState() => _SchemaSelectionState();
}

class _SchemaSelectionState extends State<_SchemaSelection> {
  List<PackageSchemaDto> _schemas = [];

  /// Holds a single id while converting.
  final Set<String> _selected = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final schemas = await widget.controller.packageSchemas(widget.packageKey);
      if (!mounted) return;
      setState(() {
        _schemas = schemas;
        if (widget.convert) {
          if (_conversionDefault(schemas) case final id?) _selected.add(id);
        } else {
          _selected.addAll(schemas.where((s) => s.selected).map((s) => s.id));
        }
      });
    } catch (failure) {
      if (mounted) setState(() => _error = failure.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String? _conversionDefault(List<PackageSchemaDto> schemas) {
    final c = widget.controller;
    final key = widget.packageKey;
    final active = c.usesLibjd(key)
        ? c.isolatedPackages
              .where((package) => package.packageKey == key)
              .firstOrNull
              ?.schemas
              .firstOrNull
              ?.id
        : null;
    return (schemas.where((schema) => schema.id == active).firstOrNull ??
            schemas.where((schema) => schema.selected).firstOrNull ??
            schemas.firstOrNull)
        ?.id;
  }

  void _confirm() {
    if (widget.controller.busy) return;
    Navigator.pop(context, [
      for (final schema in _schemas)
        if (_selected.contains(schema.id)) schema.id,
    ]);
  }

  @override
  Widget build(BuildContext context) => DialogPane(
    title: widget.convert
        ? selectConversionSchemaLabel
        : AppStrings.selectSchemas,
    actions: [
      AppButton(AppStrings.cancel, onPress: () => Navigator.pop(context)),
      ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) => AppButton(
          widget.convert ? '转换词库' : AppStrings.deploy,
          rank: ButtonRank.primary,
          onPress: widget.controller.busy || _loading || _selected.isEmpty
              ? null
              : _confirm,
        ),
      ),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loading) const AppProgress(label: '正在读取输入方案'),
        if (_error case final error?)
          NoticeBanner(tone: Tone.error, title: error),
        if (widget.convert && !_loading && _error == null && _schemas.isEmpty)
          const EmptyState(icon: AppIcons.language, title: '此方案包没有可转换的子方案'),
        for (final schema in _schemas)
          if (widget.convert)
            RadioLine(
              label: schema.name,
              description: schema.id,
              selected: _selected.contains(schema.id),
              onPress: () => setState(
                () => _selected
                  ..clear()
                  ..add(schema.id),
              ),
            )
          else
            AppCheckbox(
              label: schema.name,
              description: schema.id,
              value: _selected.contains(schema.id),
              // One has to stay.
              onChanged: _selected.length == 1 && _selected.contains(schema.id)
                  ? null
                  : (value) => setState(
                      () => value
                          ? _selected.add(schema.id)
                          : _selected.remove(schema.id),
                    ),
            ),
      ],
    ),
  );
}
