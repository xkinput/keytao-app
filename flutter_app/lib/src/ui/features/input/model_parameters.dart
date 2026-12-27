import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/core.dart'
    show GrammarModelItemDto, GrammarModelParameterDto;
import '../../../rust/api/types.dart' show PackageSchemaDto;
import '../../components/components.dart';

/// The parameters of [model] for one schema.
Future<void> showModelParameters(
  BuildContext context,
  AppController controller, {
  required String packageKey,
  required PackageSchemaDto schema,
  required GrammarModelItemDto model,
}) => showAppDialog<void>(
  context,
  large: true,
  fullPage: true,
  builder: (_) => _ModelParameters(
    controller: controller,
    packageKey: packageKey,
    schema: schema,
    model: model,
  ),
);

class _ModelParameters extends StatefulWidget {
  const _ModelParameters({
    required this.controller,
    required this.packageKey,
    required this.schema,
    required this.model,
  });
  final AppController controller;
  final String packageKey;
  final PackageSchemaDto schema;
  final GrammarModelItemDto model;

  @override
  State<_ModelParameters> createState() => _ModelParametersState();
}

class _ModelParametersState extends State<_ModelParameters> {
  late final _saved = widget.controller.modelParametersForSchema(
    widget.packageKey,
    widget.schema.id,
    widget.model.id,
  );
  late final _draft = Map.of(_saved);
  bool _saving = false;
  String? _failure;

  List<GrammarModelParameterDto> get _parameters =>
      widget.model.parameters ?? const [];

  /// What reads the parameter, and whether the schema has it. Null when the
  /// schema does not say.
  (bool?, String)? _reader(String key) {
    bool? uses(String translator) =>
        widget.schema.translators?.contains(translator);
    return switch (key) {
      'max_sentences' ||
      'sentence_cutoff_percent' ||
      'max_homophones' => (uses('script_translator'), '脚本翻译器'),
      'max_homographs' => (uses('table_translator'), '码表翻译器'),
      'contextual_suggestions' => (
        widget.schema.translators?.any(
          (t) => t == 'script_translator' || t == 'table_translator',
        ),
        '脚本或码表翻译器',
      ),
      _ => null,
    };
  }

  bool _supported(String key) => _reader(key)?.$1 != false;

  String _help(String key, String text) => switch (_reader(key)) {
    (false, final reader) => '当前方案未使用$reader，此项不可调。',
    (null, final reader) => '$text 仅在方案使用$reader时生效。',
    _ => text,
  };

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _failure = null;
    });
    final ok = await widget.controller.setSchemaModelParameters(
      widget.packageKey,
      widget.schema.id,
      widget.model.id,
      Map.of(_draft),
    );
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _failure = widget.controller.wanxiangGrammarError ?? '保存失败，请重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final canEdit =
        model.installed && _parameters.any((p) => _supported(p.key));
    final editable = canEdit && !_saving;
    return PopScope(
      canPop: !_saving,
      child: DialogPane(
        title: '${model.shortName}参数',
        actions: [
          if (canEdit)
            AppButton(
              '恢复默认',
              rank: ButtonRank.ghost,
              onPress: editable
                  ? () => setState(() {
                      _draft.removeWhere((key, _) => _supported(key));
                      _failure = null;
                    })
                  : null,
            ),
          AppButton(
            canEdit ? AppStrings.cancel : AppStrings.close,
            onPress: _saving ? null : () => Navigator.pop(context),
          ),
          if (canEdit)
            ListenableBuilder(
              listenable: widget.controller,
              builder: (_, _) => AppButton(
                _saving ? '正在保存…' : '保存',
                rank: ButtonRank.primary,
                busy: _saving,
                onPress:
                    widget.controller.busy ||
                        !editable ||
                        mapEquals(_saved, _draft)
                    ? null
                    : _save,
              ),
            ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            _intro(context),
            if (!model.installed) const Text('模型尚未下载。请先在「语法模型」中下载，再修改参数。'),
            if (_failure case final failure?)
              NoticeBanner(tone: Tone.error, title: failure),
            LayoutBuilder(
              builder: (context, box) => _columns(box.maxWidth >= 540, [
                for (final parameter in _parameters)
                  _field(context, parameter, editable: editable),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _intro(BuildContext context) {
    final schema = widget.schema;
    final reranker = AppController.rerankerModelIds.contains(widget.model.id);
    return Text(
      '输入方案 · ${schema.name.isEmpty ? schema.id : schema.name}\n'
      '${reranker ? '水杉比较 Rime 脚本翻译器生成的整句。精确命中的词条保留首选。' : '搭配长度和搭配分数适用于读取 Rime 语法模型的组词组件。'}'
      '未调整的参数沿用输入方案或模型的默认设置。',
      style: TextStyle(color: AppPalette.of(context).muted),
    );
  }

  Widget _columns(bool two, List<Widget> fields) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s16,
    children: two
        ? [
            for (var i = 0; i < fields.length; i += 2)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: AppSpace.s24,
                children: [
                  Expanded(child: fields[i]),
                  Expanded(
                    child: i + 1 < fields.length
                        ? fields[i + 1]
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
          ]
        : fields,
  );

  Widget _field(
    BuildContext context,
    GrammarModelParameterDto p, {
    required bool editable,
  }) {
    final value = _draft[p.key] ?? p.defaultValue;
    final enabled = editable && _supported(p.key);
    void change(int value) => setState(() => _draft[p.key] = value);
    final toggle = p.key == 'contextual_suggestions';
    final help = toggle
        // A switch has no numbers to set.
        ? _help(p.key, '开启后，翻译器会参考之前输入的文字。')
        : '${_help(p.key, p.description)}（${p.min}–${p.max}，'
              '${p.key == 'max_sentences' ? '默认最大' : '参考值'} ${p.defaultValue}）';
    return Column(
      key: ValueKey('model-parameter-${p.key}'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (toggle)
          Row(
            children: [
              Expanded(
                child: Text(p.label, style: AppDensity.of(context).labelStyle),
              ),
              if (!AppDensity.of(context).isTouch)
                SizedBox(
                  width: 40,
                  height: 24,
                  child: OverflowBox(
                    minWidth: 40,
                    maxWidth: 40,
                    minHeight: 32,
                    maxHeight: 32,
                    child: AppSwitch(
                      label: p.label,
                      value: value == 1,
                      onChanged: enabled ? (on) => change(on ? 1 : 0) : null,
                    ),
                  ),
                )
              else
                AppSwitch(
                  label: p.label,
                  value: value == 1,
                  onChanged: enabled ? (on) => change(on ? 1 : 0) : null,
                ),
            ],
          )
        else
          AppSlider(
            label: p.label,
            value: value.toDouble(),
            min: p.min.toDouble(),
            max: p.max.toDouble(),
            format: (value) =>
                '${value.round()}'
                '${p.key == 'sentence_cutoff_percent' ? '%' : ''}',
            onChanged: enabled ? (value) => change(value.round()) : null,
          ),
        Text(
          help,
          style: AppType.caption.copyWith(color: AppPalette.of(context).muted),
        ),
      ],
    );
  }
}
