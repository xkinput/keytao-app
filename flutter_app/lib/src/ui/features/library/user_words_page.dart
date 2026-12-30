import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/rendering.dart';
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
  Object? _submissionCacheKey;
  List<UserWordDto> _cachedSubmission = const [];

  // Memoized per-row extent + prefix-sum table for _SliverPrefixSumExtentList
  // so 20,000+ rows jump in O(log N) while keeping exact heights at any width
  // and textScale.
  Object? _extentLayoutKey;
  _WordRowMetrics? _cachedMetrics;
  Float64List _cachedExtents = Float64List(0);
  Float64List _cachedPrefixSums = Float64List(1);
  Object? _cachedSliverCardKey;
  Widget? _cachedSliverCard;

  _View _view() {
    final c = widget.controller;
    final keytao = c.isKeytaoScheme(_scheme);
    final canContribute = _canContribute;
    final editingBlocked =
        c.busyWithoutPendingUserWordDeletes ||
        _saving ||
        _confirmingSync ||
        _switching;
    final blocked = editingBlocked || _loading;
    final query = _search.text.toLowerCase();
    final filterKey = (
      _entries,
      _entries.length,
      _stockWords,
      _stockWords.length,
      query,
      _conflictsOnly,
      _scheme,
      keytao,
      c.accountUser?.id,
      canContribute,
      _comparisonAvailable,
      _undoable,
      _writeQueueRevision,
      _pendingRevision,
      _submittedRevision,
      _publishedRevision,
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
    }
    final rows = _cachedRows;
    final submissionKey = (filterKey, _selectedRevision);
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
      canContribute: canContribute,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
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
        cacheExtent: 96,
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
        final boldText = MediaQuery.boldTextOf(context);
        final density = AppDensity.of(context);
        final direction = Directionality.of(context);
        final defaults = DefaultTextStyle.of(context);
        final locale = Localizations.maybeLocaleOf(context);
        final columns =
            box.crossAxisExtent >= scaler.scale(440).clamp(440, 640);
        final innerWidth = math.max(
          1.0,
          box.crossAxisExtent - 2 * AppDecoration.borderWidth,
        );
        final layoutKey = (
          innerWidth,
          columns,
          ticks,
          density,
          scaler,
          boldText,
          direction,
          locale,
          _filterCacheKey,
        );
        if (_extentLayoutKey != layoutKey || _cachedMetrics == null) {
          _extentLayoutKey = layoutKey;
          final metrics = _cachedMetrics = _WordRowMetrics(
            innerWidth: innerWidth,
            columns: columns,
            ticks: ticks,
            density: density,
            scaler: scaler,
            boldText: boldText,
            direction: direction,
            defaults: defaults,
            locale: locale,
            codeTextStyle: codeStyle(context),
          );
          final extents = Float64List(rows.length);
          final prefixSums = Float64List(rows.length + 1);
          var sum = 0.0;
          for (var i = 0; i < rows.length; i++) {
            final row = rows[i];
            final entry = row.entry;
            final double extent;
            if (_isPendingDelete(row)) {
              extent = metrics.measureDeleted(entry.word);
            } else {
              final badgeLabels = _badgeLabels(row, view);
              final isButtonAction = entry.remove || row.status == 'stock';
              extent =
                  metrics.fastSingleLineHeight(
                    entry.word,
                    badgeLabels,
                    isButtonAction: isButtonAction,
                  ) ??
                  metrics.measureRow(
                    entry.word,
                    badgeLabels,
                    isButtonAction: isButtonAction,
                  );
            }
            extents[i] = extent;
            sum += extent;
            prefixSums[i + 1] = sum;
          }
          _cachedExtents = extents;
          _cachedPrefixSums = prefixSums;
        }
        final extents = _cachedExtents;
        final prefixSums = _cachedPrefixSums;

        final palette = AppPalette.of(context);
        final sliverCardKey = (
          layoutKey,
          palette,
          view.editingBlocked,
          view.browsingBlocked,
          view.blocked,
          view.cloudBlocked,
          view.keytao,
          view.member,
          view.canContribute,
          _selectedRevision,
          _pendingDelete,
          _undoable,
        );
        if (_cachedSliverCardKey == sliverCardKey && _cachedSliverCard != null) {
          return _cachedSliverCard!;
        }
        _cachedSliverCardKey = sliverCardKey;
        final wordTextStyle = density.labelStyle.copyWith(
          fontWeight: FontWeight.w600,
        );
        final codeTextStyle = codeStyle(context).copyWith(color: palette.muted);
        final codeWidth = scaler.scale(120);
        final lastIndex = rows.length - 1;

        Widget buildLine(int index) {
          final row = rows[index];
          final first = !columns && index == 0;
          final last = index == lastIndex;
          final rowKey = wordKey(
            row.entry.word,
            row.entry.code,
            row.entry.remove,
          );
          final pendingDelete = _isPendingDelete(row);
          if (!first && !last && !pendingDelete) {
            return _row(
              row,
              view,
              columns,
              ticks,
              key: rowKey,
              palette: palette,
              density: density,
              wordTextStyle: wordTextStyle,
              codeTextStyle: codeTextStyle,
              codeWidth: codeWidth,
              topDividerColor: palette.line,
              widgetKey: row.status == 'stock'
                  ? ValueKey(rowKey)
                  : ValueKey(row.entry.id),
            );
          }
          final child = _row(
            row,
            view,
            columns,
            ticks,
            key: rowKey,
            palette: palette,
            density: density,
            wordTextStyle: wordTextStyle,
            codeTextStyle: codeTextStyle,
            codeWidth: codeWidth,
          );
          return SliverCardLine(
            key: ValueKey((row.status == 'stock', row.entry.id, rowKey)),
            first: first,
            last: last,
            divider: true,
            child: child,
          );
        }
        return _cachedSliverCard = SliverCard(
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
              _SliverPrefixSumExtentList(
                extents: extents,
                prefixSums: prefixSums,
                delegate: SliverChildBuilderDelegate(
                  (context, index) => buildLine(index),
                  childCount: rows.length,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: false,
                  addSemanticIndexes: false,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  List<String> _badgeLabels(UserWordComparisonDto row, _View view) {
    final entry = row.entry;
    final key = wordKey(entry.word, entry.code, entry.remove);
    final canSubmit = _canSubmit(row);
    return [
      if (entry.remove) '已移除',
      if (view.keytao && _submitted.contains(key))
        '已提交审核'
      else if (view.keytao && _pending.contains(key))
        '审核中'
      else if (canSubmit)
        '可提交',
      if (hasConflict(row)) '冲突',
    ];
  }

  Widget _row(
    UserWordComparisonDto row,
    _View view,
    bool columns,
    bool ticks, {
    required WordKey key,
    required AppPalette palette,
    required AppDensity density,
    required TextStyle wordTextStyle,
    required TextStyle codeTextStyle,
    required double codeWidth,
    Color? topDividerColor,
    Key? widgetKey,
  }) {
    final entry = row.entry;
    if (_isPendingDelete(row)) {
      return DeletedWordRow(
        key: widgetKey,
        word: entry.word,
        columns: columns,
        onUndo: _isUndoableRow(row) ? _undoDelete : null,
      );
    }
    final stock = row.status == 'stock';
    final canSubmit = _canSubmit(row);
    final hasConflictBadge = hasConflict(row);
    final submitted = view.keytao && _submitted.contains(key);
    final pending = view.keytao && !submitted && _pending.contains(key);
    final badges =
        !entry.remove && !submitted && !pending && !canSubmit && !hasConflictBadge
        ? const <StatusBadge>[]
        : <StatusBadge>[
            if (entry.remove) const StatusBadge('已移除'),
            if (submitted)
              const StatusBadge('已提交审核', tone: Tone.success)
            else if (pending)
              const StatusBadge('审核中', tone: Tone.accent)
            else if (canSubmit)
              const StatusBadge('可提交'),
            if (hasConflictBadge) const StatusBadge('冲突', tone: Tone.warning),
          ];
    return UserWordRow(
      key: widgetKey,
      entry: entry,
      columns: columns,
      ticks: ticks,
      selected: canSubmit ? _selected.contains(key) : null,
      onSelect: view.cloudBlocked
          ? null
          : (value) => setState(() {
              value ? _selected.add(key) : _selected.remove(key);
              _selectedRevision++;
            }),
      badges: badges,
      onEdit: view.blocked || entry.remove || stock ? null : () => _edit(entry),
      wordTextStyle: wordTextStyle,
      codeTextStyle: codeTextStyle,
      codeWidth: codeWidth,
      palette: palette,
      density: density,
      topDividerColor: topDividerColor,
      action: entry.remove || stock
          ? AppButton(
              entry.remove ? '恢复' : '移除',
              rank: ButtonRank.ghost,
              semanticsLabel: '${entry.remove ? '恢复' : '移除'} ${entry.word}',
              onPress: view.blocked ? null : () => _setRemoved(entry, stock),
            )
          : RowActionIconButton(
              AppIcons.trash,
              label: '删除 ${entry.word}',
              palette: palette,
              density: density,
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

/// Computes exact [UserWordRow] / [DeletedWordRow] heights from real width,
/// text scale, density, and badges, using an O(1) fast path for rows that
/// surely fit on one line and cached [TextPainter] measurement for the rest.
class _WordRowMetrics {
  _WordRowMetrics({
    required this.innerWidth,
    required this.columns,
    required this.ticks,
    required this.density,
    required this.scaler,
    required this.boldText,
    required this.direction,
    required this.defaults,
    required this.locale,
    required TextStyle codeTextStyle,
  }) : baseMinHeight = columns ? density.row : density.rowTall,
       _wordStyle = _applyBold(
         defaults.style.merge(
           density.labelStyle.copyWith(fontWeight: FontWeight.w600),
         ),
         boldText,
       ),
       _codeStyle = _applyBold(
         defaults.style.merge(codeTextStyle),
         boldText,
       ),
       _badgeStyle = _applyBold(
         defaults.style.merge(AppType.label),
         boldText,
       ),
       _deletedStyle = _applyBold(
         defaults.style.merge(AppType.body),
         boldText,
       ),
       _buttonStyle = _applyBold(
         defaults.style.merge(AppType.strong),
         boldText,
       ) {
    final wordSample = _measureText('测', _wordStyle);
    _wordLineHeight = wordSample.height;
    final codeSample = _measureText('abcd', _codeStyle);
    _codeLineHeight = codeSample.height;
    final badgeSample = _measureText('测', _badgeStyle);
    _badgeHeight = badgeSample.height + AppSpace.s2 * 2;
    _maxCharWidth = math.max(
      wordSample.width * 1.15,
      scaler.scale(density.labelStyle.fontSize ?? 14.0) * 1.15,
    );
    final buttonPad = (density.isTouch ? AppSpace.s16 : AppSpace.s12) * 2;
    final restoreSize = _measureText('恢复', _buttonStyle);
    final removeSize = _measureText('移除', _buttonStyle);
    final undoSize = _measureText('撤销', _buttonStyle);
    final restoreW = math.max(restoreSize.width, removeSize.width) + buttonPad;
    final actionMinW = density.isTouch ? 72.0 : 56.0;
    _iconActionW = columns ? math.max(actionMinW, density.control) : density.control;
    _buttonActionW = columns ? math.max(actionMinW, restoreW) : restoreW;
    _undoActionW = undoSize.width + buttonPad;
    _undoActionH = math.max(density.control, undoSize.height);
    _leftInset = ticks ? AppSpace.s4 + density.control + AppSpace.s4 : AppSpace.s16;
    _codeWidth = scaler.scale(120);
  }

  final double innerWidth;
  final bool columns;
  final bool ticks;
  final AppDensity density;
  final TextScaler scaler;
  final bool boldText;
  final TextDirection direction;
  final DefaultTextStyle defaults;
  final Locale? locale;
  final double baseMinHeight;

  final TextStyle _wordStyle;
  final TextStyle _codeStyle;
  final TextStyle _badgeStyle;
  final TextStyle _deletedStyle;
  final TextStyle _buttonStyle;

  late final double _wordLineHeight;
  late final double _codeLineHeight;
  late final double _badgeHeight;
  late final double _maxCharWidth;
  late final double _iconActionW;
  late final double _buttonActionW;
  late final double _undoActionW;
  late final double _undoActionH;
  late final double _leftInset;
  late final double _codeWidth;
  final Map<String, double> _badgeWidths = {};

  static TextStyle _applyBold(TextStyle style, bool boldText) =>
      boldText ? style.copyWith(fontWeight: FontWeight.bold) : style;

  Size _measureText(String text, TextStyle style, {double maxWidth = double.infinity}) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: direction,
      textScaler: scaler,
      textHeightBehavior: defaults.textHeightBehavior,
      locale: locale,
    )..layout(maxWidth: maxWidth);
    final size = painter.size;
    painter.dispose();
    return size;
  }

  double _badgeWidth(String label) => _badgeWidths[label] ??=
      _measureText(label, _badgeStyle).width + AppSpace.s4 * 2;

  double _wordMaxWidth({required bool isButtonAction}) {
    final actionW = isButtonAction ? _buttonActionW : _iconActionW;
    final codeSpace = columns ? AppSpace.s16 + _codeWidth : 0.0;
    return math.max(
      1.0,
      innerWidth - _leftInset - AppSpace.s12 - actionW - AppSpace.s4 - codeSpace,
    );
  }

  double _singleLineRowHeight({required bool hasBadges}) {
    final wordH = hasBadges
        ? math.max(_wordLineHeight, _badgeHeight)
        : _wordLineHeight;
    final contentH = columns
        ? math.max(wordH, _codeLineHeight)
        : wordH + _codeLineHeight;
    return math.max(baseMinHeight, contentH + AppSpace.s8);
  }

  /// Returns the exact single-line height in O(1) when [word] + [badges]
  /// are guaranteed to fit on one line, or null when [TextPainter] is needed.
  double? fastSingleLineHeight(
    String word,
    List<String> badges, {
    required bool isButtonAction,
  }) {
    if (word.contains('\n')) return null;
    final maxW = _wordMaxWidth(isButtonAction: isButtonAction);
    var totalW = word.length * _maxCharWidth;
    for (final badge in badges) {
      totalW += AppSpace.s8 + _badgeWidth(badge);
    }
    if (totalW <= maxW - 4.0) {
      return _singleLineRowHeight(hasBadges: badges.isNotEmpty);
    }
    return null;
  }

  /// Measures the true height of a [UserWordRow] including wrapped text and
  /// [Wrap] badge runs.
  double measureRow(
    String word,
    List<String> badges, {
    required bool isButtonAction,
  }) {
    final maxW = _wordMaxWidth(isButtonAction: isButtonAction);
    final wordSize = _measureText(word, _wordStyle, maxWidth: maxW);
    var runW = wordSize.width;
    var runH = wordSize.height;
    var totalH = 0.0;
    for (final badge in badges) {
      final bw = math.min(_badgeWidth(badge), maxW);
      if (runW + AppSpace.s8 + bw > maxW) {
        totalH += runH + AppSpace.s2;
        runW = bw;
        runH = _badgeHeight;
      } else {
        runW += AppSpace.s8 + bw;
        runH = math.max(runH, _badgeHeight);
      }
    }
    final wrapH = totalH + runH;
    final contentH = columns
        ? math.max(wrapH, _codeLineHeight)
        : wrapH + _codeLineHeight;
    return math.max(baseMinHeight, contentH + AppSpace.s8);
  }

  /// Measures the true height of a [DeletedWordRow].
  double measureDeleted(String word) {
    final maxW = math.max(
      1.0,
      innerWidth - AppSpace.s16 - AppSpace.s4 - AppSpace.s8 - _undoActionW,
    );
    final textH = _measureText('已删除 $word', _deletedStyle, maxWidth: maxW).height;
    return math.max(baseMinHeight, math.max(textH, _undoActionH));
  }
}

class _SliverPrefixSumExtentList extends SliverMultiBoxAdaptorWidget {
  const _SliverPrefixSumExtentList({
    required super.delegate,
    required this.extents,
    required this.prefixSums,
  });

  final Float64List extents;
  final Float64List prefixSums;

  @override
  _RenderSliverPrefixSumExtentList createRenderObject(BuildContext context) {
    final element = context as SliverMultiBoxAdaptorElement;
    return _RenderSliverPrefixSumExtentList(
      element,
      extents,
      prefixSums,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSliverPrefixSumExtentList renderObject,
  ) {
    renderObject
      ..extents = extents
      ..prefixSums = prefixSums;
  }
}

class _RenderSliverPrefixSumExtentList extends RenderSliverFixedExtentBoxAdaptor {
  _RenderSliverPrefixSumExtentList(
    RenderSliverBoxChildManager childManager,
    this._extents,
    this._prefixSums,
  ) : super(childManager: childManager);

  Float64List _extents;
  set extents(Float64List value) {
    if (identical(_extents, value)) return;
    _extents = value;
    markNeedsLayout();
  }

  Float64List _prefixSums;
  set prefixSums(Float64List value) {
    if (identical(_prefixSums, value)) return;
    _prefixSums = value;
    markNeedsLayout();
  }

  @override
  double? get itemExtent => null;

  @override
  ItemExtentBuilder get itemExtentBuilder => _extentAt;

  double? _extentAt(int index, SliverLayoutDimensions _) =>
      index >= 0 && index < _extents.length ? _extents[index] : null;

  @override
  double indexToLayoutOffset(double itemExtent, int index) {
    if (index <= 0 || _prefixSums.isEmpty) return 0.0;
    final maxIndex = _prefixSums.length - 1;
    return _prefixSums[index >= maxIndex ? maxIndex : index];
  }

  int _indexForScrollOffset(double scrollOffset) {
    final count = _prefixSums.length - 1;
    if (scrollOffset <= 0.0 || count <= 0) return 0;
    var low = 1;
    var high = count;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_prefixSums[mid] < scrollOffset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low - 1;
  }

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset, double itemExtent) =>
      _indexForScrollOffset(scrollOffset);

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset, double itemExtent) =>
      _indexForScrollOffset(scrollOffset);

  @override
  double computeMaxScrollOffset(
    SliverConstraints constraints,
    double itemExtent,
  ) => _prefixSums.isEmpty ? 0.0 : _prefixSums[_prefixSums.length - 1];

  @override
  double estimateMaxScrollOffset(
    SliverConstraints constraints, {
    int? firstIndex,
    int? lastIndex,
    double? leadingScrollOffset,
    double? trailingScrollOffset,
  }) => _prefixSums.isEmpty ? 0.0 : _prefixSums[_prefixSums.length - 1];
}
