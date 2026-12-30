import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/core.dart' show GrammarModelItemDto;
import '../../../rust/api/types.dart' show PackageSchemaDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import 'choice_lines.dart';
import 'model_parameters.dart';

/// 语法模型 of one package: which model each of its schemas uses.
void showModelSettings(
  BuildContext context,
  AppController controller,
  String packageKey,
) => showAppDialog<void>(
  context,
  large: true,
  fullPage: true,
  builder: (_) =>
      _ModelSettings(controller: controller, packageKey: packageKey),
);

class _ModelSettings extends StatefulWidget {
  const _ModelSettings({required this.controller, required this.packageKey});
  final AppController controller;
  final String packageKey;

  @override
  State<_ModelSettings> createState() => _ModelSettingsState();
}

class _ModelSettingsState extends State<_ModelSettings> {
  late Future<List<PackageSchemaDto>> _schemas = _load();
  String? _editing;

  /// The key of the choice that is being saved.
  String? _saving;

  AppController get _c => widget.controller;

  Future<List<PackageSchemaDto>> _load() =>
      _c.packageSchemas(widget.packageKey, includeModelTranslators: true);

  @override
  Widget build(BuildContext context) => DialogPane(
    title: AppStrings.grammarModelMenu,
    actions: [
      AppButton(
        '完成',
        rank: ButtonRank.primary,
        onPress: () => Navigator.pop(context),
      ),
    ],
    child: FutureBuilder<List<PackageSchemaDto>>(
      future: _schemas,
      builder: (context, result) {
        if (result.hasError) {
          return NoticeBanner(
            tone: Tone.error,
            title: errorText(result.error!),
            actions: [
              AppButton(
                '重试',
                icon: AppIcons.refresh,
                // As a body: setState refuses a callback that returns a Future.
                onPress: () => setState(() {
                  _schemas = _load();
                }),
              ),
            ],
          );
        }
        if (!result.hasData) return const Skeleton(lines: 5);
        final schemas = [
          for (final schema in result.requireData)
            if (schema.selected && schema.id != 'easy_en') schema,
        ];
        if (schemas.isEmpty) {
          return Text(
            '此方案包中没有可配置的输入方案。',
            style: TextStyle(color: AppPalette.of(context).muted),
          );
        }
        return ListenableBuilder(
          listenable: _c,
          builder: (context, _) => _settings(context, schemas),
        );
      },
    ),
  );

  Widget _settings(BuildContext context, List<PackageSchemaDto> schemas) {
    final c = _c;
    final key = widget.packageKey;
    final active = c.activeIsolatedPackageKey == key || c.activeSchemeKey == key
        ? c.currentSchemaId
        : null;
    final schema =
        schemas.where((s) => s.id == (_editing ?? active)).firstOrNull ??
        schemas.first;
    final rerankers = c.rerankerModels.toList();
    String name(PackageSchemaDto item) =>
        item.name.isEmpty ? item.id : item.name;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        Text(
          '方案包 · ${c.packageDisplayName(key)}',
          style: TextStyle(color: AppPalette.of(context).muted),
        ),
        if (schemas.length == 1)
          Text(name(schema), style: AppType.strong)
        else
          AppSelect<String>(
            key: const ValueKey('model-schema-selector'),
            label: '编辑输入方案',
            showLabel: true,
            options: {
              for (final item in schemas) item.id: '${name(item)}　${item.id}',
            },
            value: schema.id,
            onChanged: c.busy || _saving != null
                ? null
                : (id) => setState(() => _editing = id),
          ),
        ..._grammar(context, schema),
        if (rerankers.isNotEmpty) _rerankers(context, schema, rerankers),
        if (c.wanxiangGrammarError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
      ],
    );
  }

  List<Widget> _grammar(BuildContext context, PackageSchemaDto schema) {
    final c = _c;
    final key = widget.packageKey;
    final model = c.grammarModelForSchema(key, schema.id);
    final files = schema.bundledModelFiles;
    final language = schema.defaultGrammarLanguage;
    final declared =
        files?.isNotEmpty == true || language != null || model == '@off';
    // The core knows the files of the scheme, even if there are none.
    final hasDefault = declared || files != null;
    final path = language == null ? null : '$language.gram';
    final canChoose = c.canToggleWanxiangGrammarOnPackages;
    final note = switch ((path, files?[path])) {
      (null, _) => '默认关闭 · 此输入方案未引用语法模型',
      (final path?, null) => '缺少模型文件 · $path',
      (final path?, final size?) =>
        '默认引用 · $path · ${formatLogBytes(size)}',
    };
    final unreferenced = [
      for (final file in (files ?? const <String, BigInt>{}).entries)
        if (file.key != path) file,
    ]..sort((a, b) => a.key.compareTo(b.key));
    return [
      if (canChoose)
        _Choices(
          title: '整句组词（单选）',
          children: [
            if (hasDefault)
              _choice(
                id: 'grammar-model-option-$key-default',
                title: '跟随方案默认',
                description: note,
                selected: model == null,
                save: () => c.setSchemaGrammarModel(key, schema.id, '@default'),
              ),
            _choice(
              id: 'grammar-model-option-$key-off',
              title: AppStrings.grammarModelOff,
              selected: model == '@off' || (!hasDefault && model == null),
              save: () => c.setSchemaGrammarModel(key, schema.id, null),
            ),
            for (final option in c.effectiveGrammarModels)
              if (!AppController.rerankerModelIds.contains(option.id))
                _modelChoice(
                  context,
                  schema,
                  option,
                  id: 'grammar-model-option-$key-${option.id}',
                  selected: model == option.id,
                  save: () =>
                      c.setSchemaGrammarModel(key, schema.id, option.id),
                ),
          ],
        )
      else if (!declared && !c.showModelLibrary)
        Text(
          '此输入方案未声明语法模型，也没有随包的 .gram 文件。',
          style: TextStyle(color: AppPalette.of(context).muted),
        )
      else if (hasDefault)
        Text(
          '$note\n当前平台未加载语法模型插件。',
          style: TextStyle(color: AppPalette.of(context).muted),
        ),
      if (unreferenced.isNotEmpty)
        _Unreferenced(
          key: ValueKey('bundled-grammar-files-${schema.id}'),
          files: unreferenced,
        ),
    ];
  }

  Widget _rerankers(
    BuildContext context,
    PackageSchemaDto schema,
    List<GrammarModelItemDto> rerankers,
  ) {
    final c = _c;
    final key = widget.packageKey;
    final selected = c.rerankerModelForSchema(key, schema.id);
    return _Choices(
      title: '候选重排（单选）',
      children: [
        _choice(
          id: 'schema-reranker-off',
          title: AppStrings.grammarModelOff,
          selected: selected == null,
          save: () =>
              c.setSchemaReranker(key, schema.id, false, modelId: selected),
        ),
        for (final option in rerankers)
          _modelChoice(
            context,
            schema,
            option,
            id: 'schema-reranker-${option.id}',
            selected: selected == option.id,
            save: () =>
                c.setSchemaReranker(key, schema.id, true, modelId: option.id),
          ),
      ],
    );
  }

  RadioLine _modelChoice(
    BuildContext context,
    PackageSchemaDto schema,
    GrammarModelItemDto option, {
    required String id,
    required bool selected,
    required Future<bool> Function() save,
  }) => _choice(
    id: id,
    title: option.installed
        ? option.shortName
        : option.damaged == true
        ? '${option.shortName} · 文件已损坏'
        : '${option.shortName} · 未下载',
    description: option.description,
    selected: selected,
    available: option.installed,
    trailing: _modelButton(context, schema, option),
    save: save,
  );

  RadioLine _choice({
    required String id,
    required String title,
    String? description,
    required bool selected,
    bool available = true,
    Widget? trailing,
    required Future<bool> Function() save,
  }) => RadioLine(
    key: ValueKey(id),
    label: title,
    description: description,
    selected: selected,
    busy: _saving == id,
    trailing: trailing,
    onPress: !available || _c.busy || _saving != null
        ? null
        : () async {
            if (selected) return;
            setState(() => _saving = id);
            try {
              await save();
            } finally {
              if (mounted) setState(() => _saving = null);
            }
          },
  );

  /// 参数 of a downloaded model, 下载 of another one.
  Widget? _modelButton(
    BuildContext context,
    PackageSchemaDto schema,
    GrammarModelItemDto option,
  ) {
    final c = _c;
    if (option.installed) {
      if (option.parameters?.isNotEmpty != true) return null;
      return AppButton(
        '参数',
        key: ValueKey('model-parameters-${option.id}'),
        rank: ButtonRank.ghost,
        semanticsLabel: '查看${option.shortName}参数',
        onPress: c.busyOutsideDeployment
            ? null
            : () => showModelParameters(
                context,
                c,
                packageKey: widget.packageKey,
                schema: schema,
                model: option,
              ),
      );
    }
    final downloading =
        c.isManagingWanxiangGrammar && c.managingGrammarModelId == option.id;
    Widget buildButton() {
      final percent = c.wanxiangGrammarProgress?.percent ?? 0;
      return AppButton(
        !downloading
            ? AppStrings.download
            : percent > 0
            ? '下载中 $percent%'
            : '下载中…',
        key: ValueKey('model-download-${option.id}'),
        rank: ButtonRank.ghost,
        semanticsLabel: downloading ? null : '下载${option.shortName}',
        busy: downloading,
        onPress: _saving == null && c.canManageGrammarModel(option)
            ? () => c.manageGrammarModel(option.id, true)
            : null,
      );
    }
    if (!downloading) return buildButton();
    return ListenableBuilder(
      listenable: c.progressListenable,
      builder: (context, _) => buildButton(),
    );
  }
}

class _Choices extends StatelessWidget {
  const _Choices({required this.title, required this.children});
  final String title;
  final List<RadioLine> children;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final pad = density.isTouch ? AppSpace.s16 : AppSpace.s12;
    var reserved = 0.0;
    for (final line in children) {
      if (line.trailing case AppButton(:final label)) {
        final width =
            TextPainter.computeMaxIntrinsicWidth(
              text: TextSpan(
                text: label,
                style: DefaultTextStyle.of(context).style.merge(AppType.strong),
              ),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
            ).ceilToDouble() +
            2 * pad;
        if (width > reserved) reserved = width;
      }
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(header: true, child: Text(title, style: AppType.strong)),
        for (final line in children)
          if (reserved > 0 && line.trailing == null)
            RadioLine(
              key: line.key,
              label: line.label,
              description: line.description,
              selected: line.selected,
              busy: line.busy,
              trailing: SizedBox(width: reserved),
              onPress: line.onPress,
            )
          else
            line,
      ],
    );
  }
}

/// Models of the package that the schema does not use, folded.
class _Unreferenced extends StatefulWidget {
  const _Unreferenced({super.key, required this.files});
  final List<MapEntry<String, BigInt>> files;

  @override
  State<_Unreferenced> createState() => _UnreferencedState();
}

class _UnreferencedState extends State<_Unreferenced> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final title = '随包但此方案未引用的模型（${widget.files.length}）';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Pressable(
          label: title,
          expanded: _open,
          bounce: false,
          radius: AppRadius.xs,
          onPress: () => setState(() => _open = !_open),
          builder: (context, _) => ConstrainedBox(
            constraints: BoxConstraints(minHeight: AppDensity.of(context).row),
            child: Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(child: Text(title)),
                Icon(
                  _open ? AppIcons.chevronUp : AppIcons.chevronDown,
                  size: AppIconSize.small,
                  color: palette.muted,
                ),
              ],
            ),
          ),
        ),
        if (_open)
          for (final file in widget.files)
            Padding(
              padding: const EdgeInsets.only(
                left: AppSpace.s16,
                bottom: AppSpace.s4,
              ),
              child: Text(
                '${file.key} · ${formatLogBytes(file.value)}',
                style: TextStyle(color: palette.muted),
              ),
            ),
      ],
    );
  }
}
