import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../../shell_frame.dart';
import '../account/login.dart';
import 'chain_editor.dart';
import 'dictionary_drafts.dart';
import 'dictionary_row.dart';
import 'library_widgets.dart';
import 'submission.dart';
import 'word_window.dart';

part 'dictionary_state.dart';

Future<void> openDictionaryEditor(
  BuildContext context,
  AppController controller,
) => openSubPage(
  context,
  controller,
  (_) => DictionaryEditor(controller: controller),
);

/// Changes the words of one code from a candidate of the input method.
Future<void> showShortcutWordEditor(
  BuildContext context,
  AppController controller, {
  required String package,
  required String? schema,
  required String? code,
  required String? word,
  bool insertAtCandidate = false,
  CandidateQuickAction? quickAction,
}) async {
  if (schema == null || schema.isEmpty || code == null || code.isEmpty) {
    controller.showToast('缺少输入方案或编码，请选中候选词后重新触发。');
    return;
  }
  if (await openWordActionWindow(
    controller,
    package: package,
    schema: schema,
    action:
        quickAction?.wireName ??
        (insertAtCandidate ? 'insert_code_word' : 'edit_code_order'),
    word: word,
    code: code,
  )) {
    return;
  }
  if (!context.mounted) return;
  final saved = await showAppDialog<bool>(
    context,
    large: quickAction == null,
    fullPage: quickAction == null,
    dismissible: false,
    builder: (_) => DictionaryEditor(
      controller: controller,
      initialPackage: package,
      initialSchema: schema,
      initialCode: code,
      initialWord: word,
      insertAtCandidate: insertAtCandidate,
      shortcut: true,
      quickAction: quickAction,
    ),
  );
  if (saved == true) controller.didSaveInQuickAddWindow(package);
}

/// Rime 词库: the words of a scheme and the changes made to them.
class DictionaryEditor extends StatefulWidget {
  const DictionaryEditor({
    super.key,
    required this.controller,
    this.initialPackage,
    this.initialSchema,
    this.initialCode,
    this.initialWord,
    this.shortcut = false,
    this.insertAtCandidate = false,
    this.quickAction,
  }) : assert(quickAction == null || (shortcut && !insertAtCandidate));
  final AppController controller;
  final String? initialPackage;
  final String? initialSchema;
  final String? initialCode;
  final String? initialWord;

  /// Only the form for [initialCode], without the page around it.
  final bool shortcut;
  final bool insertAtCandidate;
  final CandidateQuickAction? quickAction;

  @override
  State<DictionaryEditor> createState() => _DictionaryEditorState();
}

class _DictionaryEditorState extends _DictionaryLogic {
  bool get _ready => !_saving && _schema != null;

  @override
  Widget build(BuildContext context) => widget.shortcut
      ? _shortcut(context)
      : LeaveGuard(
          // A failed deployment is repeated here.
          dirty: () => _deploying,
          ask: () => _deployment!,
          child: ListenableBuilder(
            listenable: c,
            builder: (context, _) => _browser(context),
          ),
        );

  /// While a change from the candidate box is read, written and deployed.
  Widget _shortcut(BuildContext context) {
    if (_shortcutEditor case final form?) return form;
    final working = _loading || _saving;
    return PopScope(
      canPop: !working,
      child: EditorPane(
        window: c.quickAddWindow,
        title: widget.quickAction == null
            ? '同码词条 · ${widget.initialCode}'
            : '${widget.quickAction!.label}「${widget.initialWord}」',
        actions: [
          if (!working) ...[
            AppButton(AppStrings.close, onPress: _closeShortcut),
            if (_needsDeploy)
              AppButton(
                '重试部署',
                rank: ButtonRank.primary,
                onPress: _retryShortcutDeploy,
              ),
            if (!_shortcutSaved && _schema != null)
              AppButton(
                '重新加载',
                rank: ButtonRank.primary,
                onPress: () =>
                    _edit(widget.initialCode!, focusWord: widget.initialWord),
              ),
          ],
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: [
            if (_error case final error?)
              NoticeBanner(tone: Tone.error, title: error),
            if (working)
              AppProgress(label: _status ?? '正在读取词条')
            else if (_status case final status?)
              Semantics(
                liveRegion: true,
                child: _needsDeploy
                    ? NoticeBanner(tone: Tone.error, title: status)
                    : Text(status, style: AppType.body),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _redeploy() async {
    await _deploy();
    if (mounted) await _load(0);
  }

  Widget _browser(BuildContext context) {
    final media = MediaQuery.of(context);
    final bottomInset =
        media.viewInsets.bottom > 0 ? 0.0 : media.padding.bottom;
    final deploy = _needsDeploy ? '重试部署' : '重新部署词库';
    final width = MediaQuery.sizeOf(context).width;
    final large = largeText(context);
    final compact =
        WidthClass.of(context) == WidthClass.compact || large && width < 1000;
    // A phone has room for the words of one action.
    final room = compact && width >= 360 && !large;
    final rank = _needsDeploy ? ButtonRank.primary : null;
    return PageScaffold(
      title: 'Rime 词库',
      onBack: () => Navigator.maybePop(context),
      actions: [
        if (!c.isMobile)
          AppIconButton(
            AppIcons.folderOpen,
            label: '打开方案词典目录',
            onPress: () => c.openSchemeDirectory(_package),
          ),
        if (_keytao) _account(context, compact: compact, words: room),
        if (compact && !(room && _needsDeploy))
          AppIconButton(
            AppIcons.refresh,
            label: deploy,
            rank: rank ?? ButtonRank.ghost,
            onPress: _ready ? _redeploy : null,
          )
        else
          AppButton(
            deploy,
            icon: compact ? null : AppIcons.refresh,
            rank: rank ?? ButtonRank.secondary,
            onPress: _ready ? _redeploy : null,
          ),
      ],
      sliver: SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(child: _tools(context)),
          if (_error == _noDictionary)
            const SliverCard(
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    DictionaryHead(total: 0, columns: false, action: null),
                    EmptyState(title: _noDictionary),
                  ],
                ),
              ),
            )
          else if (_page != null || _loading)
            _results(bottomInset: bottomInset),
        ],
      ),
    );
  }

  /// Signing in, or what the account does with the changes.
  Widget _account(
    BuildContext context, {
    required bool compact,
    required bool words,
  }) {
    final signedIn = _drafts.account != null;
    final drafts = _drafts.drafts.length;
    final label = !signedIn
        ? '登录或注册'
        : drafts == 0
        ? '同步与草稿'
        : '同步与草稿 ($drafts)';
    final icon = signedIn ? AppIcons.cloud : AppIcons.login;
    final onPress = signedIn
        ? () => unawaited(
            showDictionarySync(
              context,
              _drafts,
              onSynced: () {
                if (mounted && !_saving) unawaited(_load(0));
              },
            ),
          )
        : _saving
        ? null
        : () => unawaited(showAccountDialog(context, c));
    if (!compact) return AppButton(label, icon: icon, onPress: onPress);
    if (words && !signedIn) return AppButton(label, onPress: onPress);
    if (signedIn && drafts > 0) {
      return AppButton(
        '$drafts',
        icon: icon,
        rank: ButtonRank.ghost,
        semanticsLabel: label,
        onPress: onPress,
      );
    }
    return AppIconButton(icon, label: label, onPress: onPress);
  }

  Widget _tools(BuildContext context) {
    final compact = WidthClass.of(context) == WidthClass.compact;
    final packages = {
      _package,
      for (final p in c.isolatedPackages) p.packageKey,
      for (final p in c.installedPackages) p.schemeKey,
    };
    final selects = [
      AppSelect<String>(
        label: '方案包',
        showLabel: true,
        options: {for (final p in packages) p: c.packageDisplayName(p)},
        value: _package,
        onChanged: _saving ? null : _selectPackage,
      ),
      AppSelect<String>(
        label: '输入方案',
        showLabel: true,
        options: _schemas.isEmpty && !_loading
            ? {'': c.packageDisplayName(_package)}
            : {for (final s in _schemas) s.id: s.name.isEmpty ? s.id : s.name},
        value: _schemas.isEmpty && !_loading ? '' : _schema,
        onChanged: _ready
            ? _selectSchema
            : _schemas.isEmpty && !_loading
            ? (_) {}
            : null,
      ),
    ];
    // Names that differ at their end only are never cut in large text.
    final scope = compact && largeText(context)
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s12,
            children: selects,
          )
        : Row(
            spacing: AppSpace.s12,
            children: [
              for (final select in selects)
                compact
                    ? Expanded(child: select)
                    : SizedBox(width: 200, child: select),
            ],
          );
    final search = AppSearchField(
      label: '搜索词语或编码',
      controller: _search,
      enabled: _ready,
      onChanged: (_) => _searchChanged(),
      onSubmitted: (_) => _searchNow(),
    );
    final filters = [
      AppSelect<String>(
        label: '来源词表',
        options: {'': '全部词表', for (final table in _tables) table: table},
        value: _tables.contains(_table) ? _table : '',
        onChanged: _ready
            ? (table) => _filter(() => _table = table.isEmpty ? null : table)
            : null,
      ),
      AppFilterChip(
        label: '仅重码',
        selected: _homographs,
        onChanged: _ready
            ? (value) => _filter(() => _homographs = value)
            : null,
      ),
      AppFilterChip(
        label: '仅已修改',
        selected: _modified,
        onChanged: _ready ? (value) => _filter(() => _modified = value) : null,
      ),
    ];
    final tools = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        if (_error case final error? when error != _noDictionary)
          NoticeBanner(
            tone: Tone.error,
            title: error,
            actions: [
              if (_page == null && !_loading && _ready)
                AppButton('重试', onPress: () => _load(_offset)),
            ],
          ),
        if (_status case final status?)
          _deploying
              ? AppProgress(label: status)
              : NoticeBanner(
                  tone: _needsDeploy ? Tone.error : Tone.neutral,
                  title: status,
                  onDismiss: () => setState(() => _status = null),
                ),
        scope,
        if (compact)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [search, ActionBar(children: filters)],
          )
        else
          Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(child: search),
              ...filters,
            ],
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpace.s16),
      child: tools,
    );
  }

  void _filter(VoidCallback change) {
    setState(change);
    _load(0);
  }

  Widget _results({required double bottomInset}) {
    final page = _page;
    final code = _search.text.trim();
    final rows = page?.rows ?? const <core.DictionaryRowDto>[];
    return SliverLayoutBuilder(
      builder: (context, box) {
        // The text size counts: larger words need the room of the columns.
        final columns =
            box.crossAxisExtent >=
            MediaQuery.textScalerOf(context).scale(560).clamp(560, 760);
        final lines = <Widget>[
          DictionaryHead(
            total: page?.total,
            columns: columns && rows.isNotEmpty,
            action: code.isEmpty
                ? null
                : AppButton(
                    '编辑此编码',
                    icon: AppIcons.pencil,
                    onPress: _ready ? () => _edit(code) : null,
                  ),
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(AppSpace.s16),
              child: Skeleton(lines: 8),
            )
          else if (page != null && rows.isEmpty)
            const EmptyState(title: '没有匹配的词条'),
        ];
        final pager = _pager(context);
        return SliverCard(
          sliver: SliverStickyFooter(
            footer: pager,
            bottomInset: bottomInset,
            sliver: SliverList.builder(
              itemCount: lines.length + rows.length,
              itemBuilder: (context, index) => SliverCardLine(
                first: index == 0,
                last: pager == null && index == lines.length + rows.length - 1,
                child: index < lines.length
                    ? lines[index]
                    : DictionaryRow(
                        row: rows[index - lines.length],
                        columns: columns,
                        onPress: _saving
                            ? null
                            : () => _edit(
                                rows[index - lines.length].code,
                                focusWord: rows[index - lines.length].word,
                              ),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget? _pager(BuildContext context) {
    final page = _lastPage;
    if (page == null || page.total <= _pageSize) return null;
    final palette = AppPalette.of(context);
    final slop = touchSlop(context);
    final ready = _ready && _page != null;
    const round = Radius.circular(AppRadius.lg - AppDecoration.borderWidth);
    return ToastDock(
      child: ClipRRect(
        borderRadius: const BorderRadius.vertical(bottom: round),
        child: GlassSurface(
          child: Container(
            foregroundDecoration: BoxDecoration(
              border: Border(top: BorderSide(color: palette.line)),
            ),
            padding: EdgeInsets.fromLTRB(
              AppSpace.s16,
              AppSpace.s4 + 1 - slop.top,
              AppSpace.s8 - slop.right,
              AppSpace.s4 - slop.bottom,
            ),
            child: Row(
              spacing: AppSpace.s4 - slop.left,
              children: [
                Expanded(
                  child: Text(
                    '${_offset + 1}–${_offset + page.rows.length} / ${page.total}',
                    style: AppType.body
                        .merge(AppType.tabular)
                        .copyWith(color: palette.onGlass.muted),
                  ),
                ),
                AppIconButton(
                  AppIcons.chevronLeft,
                  label: '上一页',
                  onPress: ready && _offset > 0
                      ? () => _load(_offset - _pageSize)
                      : null,
                ),
                AppIconButton(
                  AppIcons.chevronRight,
                  label: '下一页',
                  onPress: ready && _offset + _pageSize < page.total
                      ? () => _load(_offset + _pageSize)
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
