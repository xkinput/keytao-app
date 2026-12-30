import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart';
import '../account/login.dart';
import 'library_widgets.dart';
import 'quick_add.dart';
import 'submission.dart';
import 'user_word_row.dart';
import 'word_editor.dart';

part 'user_words_state.dart';

Future<void> openUserWords(
  BuildContext context,
  AppController controller, {
  String? schemeKey,
  bool conflictsOnly = false,
}) => openSubPage(
  context,
  controller,
  (_) => UserWordsPage(
    controller: controller,
    schemeKey: schemeKey ?? controller.activeSchemeKey,
    conflictsOnly: conflictsOnly,
  ),
  listenable: const AlwaysStoppedAnimation(null),
);

class UserWordsPage extends StatefulWidget {
  const UserWordsPage({
    super.key,
    required this.controller,
    required this.schemeKey,
    this.conflictsOnly = false,
  });
  final AppController controller;
  final String schemeKey;
  final bool conflictsOnly;

  @override
  State<UserWordsPage> createState() => _UserWordsPageState();
}

/// What the parts of the page need for one build.
typedef _View = ({
  List<UserWordComparisonDto> rows,
  List<UserWordDto> submission,
  bool editingBlocked,
  bool browsingBlocked,
  bool blocked,
  bool cloudBlocked,
  bool keytao,
  bool member,
  bool canContribute,
});

class _UserWordsPageState extends _UserWordsLogic {
  // Memoized filtered view so scrolling or unrelated state changes do not
  // rescan 20,000+ rows on every build.
  Object? _filterCacheKey;
  List<UserWordComparisonDto> _cachedRows = const [];
  bool _cachedTicks = false;
  bool _cachedUniformHeight = false;
  Object? _submissionCacheKey;
  List<UserWordDto> _cachedSubmission = const [];

  _View _view() {
    final c = widget.controller;
    final keytao = c.isKeytaoScheme(_scheme);
    final editingBlocked =
        c.busyWithoutPendingUserWordDeletes ||
        _saving ||
        _confirmingSync ||
        _switching;
    final blocked = editingBlocked || _loading;
    final query = _search.text.toLowerCase();
    final filterKey = Object.hash(
      _entries,
      _entries.length,
      _stockWords,
      _stockWords.length,
      query,
      _conflictsOnly,
      _pendingDelete,
      keytao,
      _submitted.length,
      _pending.length,
    );
    if (_filterCacheKey != filterKey) {
      _filterCacheKey = filterKey;
      final removed = <WordKey>{};
      for (final row in _entries) {
        if (row.entry.remove) {
          removed.add(wordKey(row.entry.word, row.entry.code));
        }
      }
      final rows = <UserWordComparisonDto>[];
      var ticks = false;
      var uniform = true;
      void consider(UserWordComparisonDto row) {
        final entry = row.entry;
        // 撤销 stays in reach whatever is searched for.
        if (_isPendingDelete(row) ||
            (!_conflictsOnly || hasConflict(row)) &&
                (query.isEmpty ||
                    entry.word.toLowerCase().contains(query) ||
                    entry.code.toLowerCase().contains(query))) {
          rows.add(row);
          if (!ticks && _canSubmit(row)) ticks = true;
          if (uniform && entry.word.length > 18) uniform = false;
        }
      }

      for (final row in _entries) {
        consider(row);
      }
      for (final word in _stockWords) {
        if (!removed.contains(wordKey(word.word, word.code))) {
          consider(
            UserWordComparisonDto(
              entry: word,
              status: 'stock',
              words: const [],
              codes: const [],
            ),
          );
        }
      }
      _cachedRows = rows;
      _cachedTicks = ticks;
      _cachedUniformHeight = uniform;
    }
    final rows = _cachedRows;
    final submissionKey = Object.hash(
      filterKey,
      _selected.length,
      _selected.isEmpty ? 0 : Object.hashAllUnordered(_selected),
    );
    if (_submissionCacheKey != submissionKey) {
      _submissionCacheKey = submissionKey;
      final source = _selected.isEmpty ? rows : _entries;
      final submission = <UserWordDto>[];
      for (final row in source) {
        if (!_isPendingDelete(row) &&
            _canSubmit(row) &&
            (_selected.isEmpty
                ? !hasConflict(row)
                : _selected.contains(
                    wordKey(row.entry.word, row.entry.code),
                  ))) {
          submission.add(row.entry);
          if (submission.length >= 500) break;
        }
      }
      _cachedSubmission = submission;
    }
    return (
      rows: rows,
      submission: _cachedSubmission,
      editingBlocked: editingBlocked,
      // A deletion that waits for its undo counts as busy in the controller,
      // but switching schemes writes it first.
      browsingBlocked:
          c.busyWithoutPendingUserWordDeletes && c.busyOutsideDeployment ||
          _saving ||
          _confirmingSync ||
          _switching,
      blocked: blocked,
      cloudBlocked:
          blocked || _opening || _pendingLoading || c.syncingDictionary,
      keytao: keytao,
      member: keytao && c.accountUser != null,
      canContribute: _canContribute,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller.libraryPageListenable,
    builder: (context, _) {
      final view = _view();
      // Beside a list that keeps room for words, codes and marks.
      final side = view.keytao && MediaQuery.sizeOf(context).width >= 1000;
      final submit = view.member && view.canContribute;
      final gutter = WidthClass.of(context).gutter;
      final list = SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(child: _tools(context, view)),
          // Nothing was read: only the message above and 重试.
          if (_error == null ||
              _loading ||
              _entries.isNotEmpty ||
              _search.text.isNotEmpty)
            _list(context, view),
        ],
      );
      final stacked =
          _selected.isNotEmpty &&
          MediaQuery.sizeOf(context).width <
              MediaQuery.textScalerOf(context).scale(360);
      final media = MediaQuery.of(context);
      final floatingBar =
          submit && !side && media.viewInsets.bottom == 0
          ? ToastDock(
              child: GlassSurface(
                radius: AppRadius.lg,
                border: AppPalette.of(context).edge,
                raised: true,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpace.s8),
                  child: _bar(view, stacked: stacked),
                ),
              ),
            )
          : null;
      final page = PageScaffold(
        title: '自造词',
        onBack: () => Navigator.maybePop(context),
        actions: [
          if (view.keytao && !side) _more(context, view),
          if (MediaQuery.sizeOf(context).width < 360 && largeText(context))
            AppIconButton(
              AppIcons.plus,
              label: '添加',
              rank: ButtonRank.primary,
              onPress: view.editingBlocked ? null : _edit,
            )
          else
            AppButton(
              '添加',
              icon: AppIcons.plus,
              rank: ButtonRank.primary,
              onPress: view.editingBlocked ? null : _edit,
            ),
        ],
        sliver: side
            ? SliverCrossAxisGroup(
                slivers: [
                  SliverCrossAxisExpanded(flex: 1, sliver: list),
                  SliverConstrainedCrossAxis(
                    maxExtent: 296 + gutter,
                    sliver: SliverBeside(
                      child: Padding(
                        padding: EdgeInsets.only(left: gutter),
                        child: _platform(context, view),
                      ),
                    ),
                  ),
                ],
              )
            : SliverStickyFooter(
                sliver: list,
                footer: floatingBar,
                topGap: AppSpace.s16,
                bottomInset: media.padding.bottom + AppSpace.s8,
              ),
      );
      return LeaveGuard(
        dirty: () => _hasPendingDelete,
        ask: _leave,
        child: page,
      );
    },
  );

  Widget _tools(BuildContext context, _View view) {
    final c = widget.controller;
    final schemes = {
      _scheme,
      for (final package in c.installedPackages) package.schemeKey,
    };
    final scheme = AppSelect<String>(
      key: const ValueKey('words-scheme'),
      label: '方案',
      options: {for (final key in schemes) key: c.packageDisplayName(key)},
      value: _scheme,
      onChanged: view.browsingBlocked ? null : _switchScheme,
    );
    final search = AppSearchField(
      label: '搜索词语或编码',
      controller: _search,
      onChanged: (_) => _searchChanged(),
    );
    final conflicts = AppFilterChip(
      label: '仅看冲突',
      selected: _conflictsOnly,
      onChanged: (value) => setState(() => _conflictsOnly = value),
    );
    final deploy =
        !view.keytao &&
            c.userWordsAffectActiveScheme(_scheme) &&
            c.userWordsPendingDeploy.contains(c.activeSchemeKey)
        ? AppButton('部署生效', onPress: view.blocked ? null : _deploy)
        : null;
    final error = _error ?? (view.keytao ? c.accountError : null);
    final busy = c.syncingDictionary && view.member
        ? '正在同步个人词库'
        : _searchingStock
        ? '正在搜索方案词库'
        : _loading && _entries.isNotEmpty
        ? '正在核对词条'
        : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpace.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          if (WidthClass.of(context) == WidthClass.compact)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                search,
                ActionBar(children: [scheme, conflicts, ?deploy]),
              ],
            )
          else
            Row(
              spacing: AppSpace.s8,
              children: [
                scheme,
                Expanded(child: search),
                conflicts,
                ?deploy,
              ],
            ),
          if (error != null)
            NoticeBanner(
              tone: Tone.error,
              title: error,
              actions: [
                if (error == _contributionOff)
                  AppButton(
                    '开启',
                    onPress: view.blocked ? null : () => _setContribution(true),
                  )
                else if (_error != null &&
                    (_error == _loadError || _entries.isEmpty) &&
                    !_loading)
                  AppButton(
                    '重试',
                    // Writing a deletion reads the list again.
                    onPress: _pendingDelete == null
                        ? _load
                        : _flushPendingDeletes,
                  ),
              ],
            ),
          if (busy != null) AppProgress(label: busy),
        ],
      ),
    );
  }

  Widget _list(BuildContext context, _View view) {
    final rows = view.rows;
    final Widget? instead =
        rows.isEmpty && (_loading || _loadedRevision == -1 && _error == null)
        ? const Padding(
            padding: EdgeInsets.all(AppSpace.s16),
            child: Skeleton(lines: 6),
          )
        : rows.isNotEmpty
        ? null
        : _search.text.isNotEmpty || _conflictsOnly
        ? const EmptyState(title: '没有匹配的词语')
        : const EmptyState(icon: AppIcons.book, title: '暂无自造词');
    if (instead != null) {
      return SliverCard(sliver: SliverToBoxAdapter(child: instead));
    }
    final ticks = _cachedTicks;
    return SliverLayoutBuilder(
      builder: (context, box) {
        // The text size counts: larger words need the room of the columns.
        final scaler = MediaQuery.textScalerOf(context);
        final columns =
            box.crossAxisExtent >= scaler.scale(440).clamp(440, 640);
        final head = columns ? 1 : 0;
        Widget buildLine(int index) {
          final row = rows[index];
          return SliverCardLine(
            key: ValueKey((
              row.status == 'stock',
              row.entry.id,
              wordKey(row.entry.word, row.entry.code, row.entry.remove),
            )),
            first: !columns && index == 0,
            last: index == rows.length - 1,
            divider: true,
            child: _row(row, view, columns, ticks),
          );
        }

        // For large dictionaries (>= 100 rows), fixed/varied extent avoids
        // O(N) widget materialization when jumping or scrolling deep into
        // 20,000+ rows.
        final density = AppDensity.of(context);
        final baseRowHeight = columns ? density.row : density.rowTall;
        final useExtentList = rows.length >= 100 && scaler.scale(1) <= 1.05;
        if (useExtentList) {
          final Widget rowsSliver = _cachedUniformHeight
              ? SliverFixedExtentList.builder(
                  itemExtent: baseRowHeight,
                  itemCount: rows.length,
                  itemBuilder: (context, index) => buildLine(index),
                )
              : SliverVariedExtentList.builder(
                  itemCount: rows.length,
                  itemExtentBuilder: (index, _) {
                    final len = rows[index].entry.word.length;
                    if (len <= 18) return baseRowHeight;
                    final extraLines = ((len - 1) ~/ 18);
                    return baseRowHeight + extraLines * 20.0;
                  },
                  itemBuilder: (context, index) => buildLine(index),
                );
          return SliverCard(
            sliver: SliverMainAxisGroup(
              slivers: [
                if (columns)
                  SliverToBoxAdapter(
                    child: SliverCardLine(
                      first: true,
                      last: false,
                      divider: false,
                      child: UserWordsHead(ticks: ticks),
                    ),
                  ),
                rowsSliver,
              ],
            ),
          );
        }
        return SliverCard(
          sliver: SliverList.builder(
            itemCount: rows.length + head,
            itemBuilder: (context, index) => SliverCardLine(
              key: index < head
                  ? null
                  : ValueKey((
                      rows[index - head].status == 'stock',
                      rows[index - head].entry.id,
                      wordKey(
                        rows[index - head].entry.word,
                        rows[index - head].entry.code,
                        rows[index - head].entry.remove,
                      ),
                    )),
              first: index == 0,
              last: index == rows.length + head - 1,
              divider: index > 0 || !columns,
              child: index < head
                  ? UserWordsHead(ticks: ticks)
                  : _row(rows[index - head], view, columns, ticks),
            ),
          ),
        );
      },
    );
  }

  Widget _row(UserWordComparisonDto row, _View view, bool columns, bool ticks) {
    final entry = row.entry;
    if (_isPendingDelete(row)) {
      return DeletedWordRow(
        word: entry.word,
        columns: columns,
        onUndo: _isUndoableRow(row) ? _undoDelete : null,
      );
    }
    final key = wordKey(entry.word, entry.code, entry.remove);
    final stock = row.status == 'stock';
    final canSubmit = _canSubmit(row);
    return UserWordRow(
      entry: entry,
      columns: columns,
      ticks: ticks,
      selected: canSubmit ? _selected.contains(key) : null,
      onSelect: view.cloudBlocked
          ? null
          : (value) => setState(
              () => value ? _selected.add(key) : _selected.remove(key),
            ),
      badges: [
        if (entry.remove) const StatusBadge('已移除'),
        if (view.keytao && _submitted.contains(key))
          const StatusBadge('已提交审核', tone: Tone.success)
        else if (view.keytao && _pending.contains(key))
          const StatusBadge('审核中', tone: Tone.accent)
        else if (canSubmit)
          const StatusBadge('可提交'),
        if (hasConflict(row)) const StatusBadge('冲突', tone: Tone.warning),
      ],
      onEdit: view.blocked || entry.remove || stock ? null : () => _edit(entry),
      action: entry.remove || stock
          ? AppButton(
              entry.remove ? '恢复' : '移除',
              rank: ButtonRank.ghost,
              semanticsLabel: '${entry.remove ? '恢复' : '移除'} ${entry.word}',
              onPress: view.blocked ? null : () => _setRemoved(entry, stock),
            )
          : AppIconButton(
              AppIcons.trash,
              label: '删除 ${entry.word}',
              onPress: view.blocked ? null : () => _delete(entry),
            ),
    );
  }

  Widget _bar(_View view, {required bool stacked}) {
    final submit = _submitButton(view, block: true);
    if (_selected.isEmpty) return submit;
    final draft = _draftButton(view, block: true);
    return stacked
        ? Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s8,
            children: [submit, draft],
          )
        : Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(child: draft),
              Expanded(child: submit),
            ],
          );
  }

  Widget _submitButton(_View view, {bool block = false}) {
    final ready = !view.cloudBlocked && view.submission.isNotEmpty;
    return AppButton(
      view.submission.isEmpty ? '检测并提交' : '检测并提交（${view.submission.length}）',
      rank: ButtonRank.primary,
      block: block,
      busy: _submitting,
      onPress: ready ? () => _submitWords(view.submission) : null,
    );
  }

  Widget _draftButton(_View view, {bool block = false}) => AppButton(
    '生成公共草稿',
    block: block,
    onPress: view.cloudBlocked ? null : _draftSelected,
  );

  void _signIn() => unawaited(showAccountDialog(context, widget.controller));

  /// Signing in, sync and public drafts, beside the list.
  Widget _platform(BuildContext context, _View view) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    return AppCard(
      title: '加词平台',
      trailing: [
        AppIconButton(
          AppIcons.externalLink,
          label: '打开加词平台',
          onPress: () => c.open(keytaoWordPlatformUrl),
        ),
      ],
      children: [
        if (!view.member) ...[
          Text(
            '同步个人词库、创建公共草稿',
            style: AppType.body.copyWith(color: palette.muted),
          ),
          AppButton(
            '登录或注册',
            icon: AppIcons.login,
            block: true,
            onPress: _signIn,
          ),
        ] else ...[
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              if (view.canContribute) _submitButton(view, block: true),
              if (view.canContribute && _selected.isNotEmpty)
                _draftButton(view, block: true),
              AppButton(
                c.syncingDictionary ? '同步中…' : '同步',
                icon: AppIcons.refresh,
                block: true,
                busy: c.syncingDictionary,
                onPress: view.cloudBlocked ? null : _sync,
              ),
            ],
          ),
          if (_contributes case final on? when view.canContribute)
            Container(
              padding: const EdgeInsets.only(top: AppSpace.s12),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: palette.line)),
              ),
              child: Row(
                spacing: AppSpace.s8,
                children: [
                  const Expanded(
                    child: Text('自动创建公共词库草稿', style: AppType.body),
                  ),
                  AppSwitch(
                    label: '自动创建公共词库草稿',
                    value: on,
                    onChanged: view.blocked ? null : _setContribution,
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  /// The same where the list has the whole width.
  Widget _more(BuildContext context, _View view) => AppMenuButton(
    label: '更多',
    groups: [
      [
        if (view.member)
          MenuEntry(
            widget.controller.syncingDictionary ? '同步中…' : '同步',
            icon: AppIcons.refresh,
            onPress: view.cloudBlocked ? null : _sync,
          )
        else
          MenuEntry('登录或注册', icon: AppIcons.login, onPress: _signIn),
        MenuEntry(
          '加词平台',
          icon: AppIcons.externalLink,
          onPress: () => widget.controller.open(keytaoWordPlatformUrl),
        ),
      ],
      if (_contributes case final on? when view.canContribute)
        [
          MenuEntry(
            '自动创建公共词库草稿',
            checked: on,
            onPress: view.blocked ? null : () => _setContribution(!on),
          ),
        ],
    ],
  );
}
