import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/strings.dart';
import '../../../rust/api/core.dart' show GrammarModelItemDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import 'scheme_card.dart' show VariantMenu, lineHasRoom;
import 'scheme_view.dart';

/// 语法模型: the models to download, one card per family.
class ModelShelf extends StatefulWidget {
  const ModelShelf({
    super.key,
    required this.controller,
    this.packageKeys = const {},
  });
  final AppController controller;

  /// The packages that can choose a model.
  final Set<String> packageKeys;

  @override
  State<ModelShelf> createState() => _ModelShelfState();
}

class _ModelShelfState extends State<ModelShelf> {
  static const _families = [
    [AppController.wanxiangHansModelId, 'wanxiang-lts-zh-hant'],
    ['metasequoia-25m', AppController.rerankerModelId],
    ['zh-hans-t-essay-bgw', 'zh-hant-t-essay-bgw'],
  ];
  final _selection = <String, String>{};

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final models = {
      for (final model in c.effectiveGrammarModels)
        if (c.supportsGrammarModel(model.id)) model.id: model,
    };
    final families = <String, List<GrammarModelItemDto>>{
      for (final ids in _families)
        ids.first: [for (final id in ids) ?models.remove(id)],
      for (final model in models.values) model.id: [model],
    };
    final touch = AppDensity.of(context).isTouch;
    final cards = [
      for (final MapEntry(key: family, value: variants) in families.entries)
        if (variants.isNotEmpty) _card(family, variants, touch: touch),
    ];
    return PageSection(
      key: const ValueKey('addon-models'),
      title: AppStrings.grammarModelMenu,
      trailing: [
        if (!c.prefersLibjd && widget.packageKeys.isNotEmpty)
          AppMenu(
            key: const ValueKey('model-shelf-settings'),
            trigger:
                (
                  context, {
                  required open,
                  required toggle,
                  required focusNode,
                }) => AppButton(
                  '按方案设置',
                  icon: AppIcons.adjustmentsHorizontal,
                  focusNode: focusNode,
                  expanded: open,
                  onPress: c.busyOutsideDeployment ? null : toggle,
                ),
            groups: [
              [
                for (final key in widget.packageKeys)
                  modelEntry(context, c, key, label: c.packageDisplayName(key)),
              ],
            ],
          ),
      ],
      children: [
        KeyedSubtree(
          key: const ValueKey('model-shelf'),
          child: touch
              ? SettingGroup(children: cards)
              : Masonry(
                  minColumnWidth: 280,
                  maxColumns: 3,
                  gap: AppSpace.s16,
                  shortestFirst: true,
                  children: cards,
                ),
        ),
        if (c.wanxiangGrammarError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
      ],
    );
  }

  Widget _card(
    String family,
    List<GrammarModelItemDto> variants, {
    required bool touch,
  }) {
    final model =
        variants.where((model) => model.id == _selection[family]).firstOrNull ??
        variants.first;
    return KeyedSubtree(
      key: ValueKey('shelf-model-${model.id}'),
      child: _ModelCard(
        key: model.id == AppController.wanxiangHansModelId
            ? const ValueKey('wanxiang-grammar')
            : ValueKey('grammar-model-${model.id}'),
        controller: widget.controller,
        model: model,
        touch: touch,
        variants: variants.length == 1
            ? null
            : (
                key: ValueKey('model-variant-title-$family'),
                options: {
                  for (final variant in variants) variant.id: _title(variant),
                },
                selected: model.id,
                onSelect: (id) => setState(() => _selection[family] = id),
              ),
      ),
    );
  }
}

String _title(GrammarModelItemDto model) =>
    model.shortName.replaceFirst('水杉 ', '水杉·');

class _ModelCard extends StatelessWidget {
  const _ModelCard({
    super.key,
    required this.controller,
    required this.model,
    required this.touch,
    required this.variants,
  });
  final AppController controller;
  final GrammarModelItemDto model;
  final bool touch;
  final SchemeVariants? variants;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    if (c.isManagingGrammarModel(model.id)) {
      return VisibleListenableBuilder(
        listenable: c.progressListenable,
        builder: (context, _) => _buildCard(context),
      );
    }
    return _buildCard(context);
  }

  Widget _buildCard(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final managing = c.isManagingGrammarModel(model.id);
    final cancel = managing && c.canCancelWanxiangGrammarDownload;
    final percent = c.wanxiangGrammarProgress?.percent ?? 0;
    final job = cancel ? downloadJob(percent) : null;
    final damaged = !model.installed && model.damaged == true;
    final done = managing
        ? null
        : model.installed
        ? const StatusBadge('已下载', tone: Tone.success)
        : damaged
        ? const StatusBadge('文件已损坏', tone: Tone.error)
        : null;
    final button = _button(context, managing: managing, cancel: cancel);
    final deleteDamaged = damaged && !managing
        ? AppIconButton(
            AppIcons.trash,
            key: ValueKey('delete-damaged-model-${model.id}'),
            label: '${AppStrings.uninstall}，${_title(model)}',
            onPress: c.canManageGrammarModel(model)
                ? () => _uninstall(context)
                : null,
          )
        : null;
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s4,
          children: [
            Flexible(
              child: Text(
                _title(model),
                semanticsLabel: model.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.title,
              ),
            ),
            if (variants != null)
              const Icon(AppIcons.chevronDown, size: AppIconSize.small),
          ],
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 20),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            heightFactor: 1,
            child: Wrap(
              spacing: AppSpace.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (touch) ?done,
                Text(
                  formatLogBytes(model.size),
                  style: AppType.caption
                      .merge(AppType.tabular)
                      .copyWith(color: palette.muted),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    final head = [
      const IconTile.icon(AppIcons.cpu),
      const SizedBox(width: AppSpace.s12),
      Expanded(
        child: switch (variants) {
          null => text,
          final variants => VariantMenu(
            variants: variants,
            name: _title(model),
            child: text,
          ),
        },
      ),
    ];
    final repository = AppIconButton(
      AppIcons.externalLink,
      label: '仓库地址，${_title(model)}',
      onPress: () => c.open(model.repoUrl),
    );
    final description = Text(
      model.description,
      style: (touch ? AppType.caption : AppType.body).copyWith(
        color: palette.muted,
      ),
    );
    final bar = job == null
        ? null
        : AppProgress(label: job.label, value: job.value);
    if (touch) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpace.s16,
          AppSpace.s12,
          AppSpace.s4,
          AppSpace.s12,
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            final wide = lineHasRoom(context, box);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s4,
              children: [
                Row(
                  children: [
                    ...head,
                    const SizedBox(width: AppSpace.s12),
                    if (wide) ...[
                      button,
                      if (deleteDamaged != null) ...[
                        const SizedBox(width: AppSpace.s4),
                        deleteDamaged,
                      ],
                      const SizedBox(width: AppSpace.s4),
                    ],
                    repository,
                  ],
                ),
                for (final part in [
                  description,
                  ?bar,
                  if (!wide)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: AppSpace.s4,
                        children: [button, ?deleteDamaged],
                      ),
                    ),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: AppSpace.s12),
                    child: part,
                  ),
              ],
            );
          },
        ),
      );
    }
    return AppCard(
      children: [
        Row(
          children: [
            ...head,
            Transform.translate(
              offset: const Offset(AppSpace.s8, 0),
              child: repository,
            ),
          ],
        ),
        description,
        if (bar != null)
          Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(child: bar),
              button,
            ],
          )
        else
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: AppSpace.s4,
                children: [button, ?deleteDamaged],
              ),
              ?done,
            ],
          ),
      ],
    );
  }

  Widget _button(
    BuildContext context, {
    required bool managing,
    required bool cancel,
  }) {
    final c = controller;
    final installed = model.installed;
    final percent = c.wanxiangGrammarProgress?.percent ?? 0;
    final label = cancel
        ? AppStrings.cancel
        : managing
        ? percent > 0
              ? '${AppStrings.deploying} $percent%'
              : AppStrings.deploying
        : installed
        ? AppStrings.uninstall
        : AppStrings.download;
    return AppButton(
      label,
      semanticsLabel: '$label，${_title(model)}',
      icon: touch
          ? null
          : cancel
          ? AppIcons.x
          : installed
          ? AppIcons.trash
          : AppIcons.download,
      busy: managing && !cancel,
      onPress: cancel
          ? c.cancelWanxiangGrammarDownload
          : !c.canManageGrammarModel(model)
          ? null
          : installed
          ? () => _uninstall(context)
          : () => c.manageGrammarModel(model.id, true),
    );
  }

  Future<void> _uninstall(BuildContext context) async {
    final sure = await confirm(
      context,
      title: '卸载${_title(model)}？',
      text: '模型文件会被删除，需要时可重新下载。',
      ok: AppStrings.uninstall,
      danger: true,
    );
    if (sure && controller.canManageGrammarModel(model)) {
      await controller.manageGrammarModel(model.id, false);
    }
  }
}
