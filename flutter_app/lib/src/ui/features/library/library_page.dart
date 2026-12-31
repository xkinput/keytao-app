import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_page.dart';
import 'account_card.dart';
import 'dictionary_page.dart';
import 'learning_page.dart';
import 'my_words_card.dart';
import 'phrases_dialog.dart';
import 'user_words_notice.dart';
import 'user_words_page.dart';
import 'word_editor.dart';

const _learning = '键位编码学习';
const _browse = '浏览与编辑';

/// 词库: the words of the user first, then everything else about words.
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  /// The words of the active scheme and the counts of every other installed
  /// scheme, without those that hide a word. Null while nobody knows them.
  ({
    String scheme,
    int count,
    List<UserWordDto> first,
    Map<String, int> others,
  })?
  _words;
  (int, String, String)? _loaded;
  bool _inFront = false;
  bool _wasVisible = false;

  AppController get c => widget.controller;
  bool get _ready =>
      !c.busyOutsideDeployment &&
      (c.installedPackages.isNotEmpty || c.local?.installed == true);

  @override
  void initState() {
    super.initState();
    c.addListener(_onControllerChanged);
    c.activePageChanges.addListener(_onControllerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inFront = ModalRoute.isCurrentOf(context) ?? true;
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      oldWidget.controller.removeListener(_onControllerChanged);
      oldWidget.controller.activePageChanges.removeListener(
        _onControllerChanged,
      );
      c.addListener(_onControllerChanged);
      c.activePageChanges.addListener(_onControllerChanged);
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    c.activePageChanges.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) unawaited(_load());
  }

  Future<void> _load() async {
    final inFront = ModalRoute.of(context)?.isCurrent ?? _inFront;
    final visible = inFront && c.activePage == AppPage.library;
    if (visible && !_wasVisible) {
      _wasVisible = true;
      unawaited(c.refreshInputMemoryState());
      if (c.accountUser != null) {
        unawaited(c.refreshCloudUsage(maxAge: const Duration(minutes: 1)));
      }
    } else if (!visible) {
      _wasVisible = false;
    }
    final scheme = c.activeSchemeKey;
    final others = [
      for (final package in c.installedPackages)
        if (package.schemeKey != scheme) package.schemeKey,
    ];
    final key = (c.userWordsRevision, scheme, others.join(','));
    if (!inFront || c.activePage != AppPage.library || !_ready) return;
    if (key == _loaded) return;
    _loaded = key;
    ({
      String scheme,
      int count,
      List<UserWordDto> first,
      Map<String, int> others,
    })?
    words;
    try {
      final all = (await core.listUserWords(schemeKey: scheme))
          .where((word) => !word.remove)
          .toList();
      final otherCounts = <String, int>{};
      for (final other in others) {
        try {
          otherCounts[other] = (await core.listUserWords(
            schemeKey: other,
          )).where((word) => !word.remove).length;
        } catch (_) {
          // Leave unknown schemes without a number.
        }
      }
      words = (
        scheme: scheme,
        count: all.length,
        first: all.take(MyWordsCard.shown).toList(),
        others: otherCounts,
      );
    } catch (_) {
      // The page of the words tells what is wrong. Here no number is shown.
    }
    if (mounted && key == _loaded) setState(() => _words = words);
  }

  Future<void> _edit(UserWordDto word) async {
    final scheme = c.activeSchemeKey;
    final changed = await showWordEditor(
      context,
      c,
      schemeKey: scheme,
      entry: word,
      lookup: (word, code) =>
          core.lookupUserWord(schemeKey: scheme, word: word, code: code),
    );
    if (changed != false || !mounted) return;
    c.showToast('词条已变更，已刷新');
    _loaded = null;
    await _load();
  }

  @override
  Widget build(BuildContext context) => VisibleListenableBuilder(
    listenable: c,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final wide = WidthClass.of(context) >= WidthClass.expanded;
    // Not those of the scheme that was in use before.
    final known = _words?.scheme == c.activeSchemeKey ? _words : null;
    final words = MyWordsCard(
      controller: c,
      count: known?.count,
      words: known?.first ?? const [],
      otherCounts: known?.others ?? const {},
      onOpen: _ready
          ? (scheme) => openUserWords(context, c, schemeKey: scheme)
          : null,
      onEdit: _ready ? _edit : null,
    );
    final account = AccountCard(controller: c);
    // A computer has an explanation to read, a phone and a tablet only lines.
    final cards = wide && !c.isMobile;
    return ShellPage(
      controller: c,
      page: AppPage.library,
      form: !wide,
      children: [
        _groups([
          if (UserWordsNotice.any(c)) UserWordsNotice(controller: c),
          if (wide)
            PageColumns(
              flex: const [7, 5],
              children: [
                _groups([
                  words,
                  if (cards && c.accountUser != null) _learningCard(context),
                ]),
                _groups([
                  if (cards) _dictionaryCard(context) else _links(context),
                  if (cards && c.accountUser == null) _learningCard(context),
                  account,
                ]),
              ],
            )
          else ...[
            words,
            _links(context),
            account,
          ],
        ]),
      ],
    );
  }

  Widget _groups(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: children,
  );

  VoidCallback? get _openDictionary =>
      _ready ? () => openDictionaryEditor(context, c) : null;

  static const _tip =
      '右键点击候选词可置顶、隐藏、修改或插入词条。'
      '键道6等已接入的 Rime 方案也支持选中候选词后按 Ctrl+Shift+E 编辑。';

  Widget _dictionaryCard(BuildContext context) => AppCard(
    icon: AppIcons.books,
    title: 'Rime 词库',
    actions: [
      AppButton(
        _browse,
        semanticsLabel: 'Rime 词库，$_browse',
        onPress: _openDictionary,
      ),
    ],
    children: [
      Text(
        _tip,
        style: AppType.body.copyWith(color: AppPalette.of(context).muted),
      ),
    ],
  );

  Widget _learningCard(BuildContext context) => AppCard(
    icon: AppIcons.keyboard,
    title: _learning,
    trailing: [
      AppButton(
        '开始练习',
        onPress: () => showLearningPage(context, controller: c),
      ),
    ],
  );

  Widget _links(BuildContext context) {
    final phrases = c.androidSettings?.phrases;
    return SettingGroup(
      children: [
        SettingTile.action(
          icon: AppIcons.books,
          label: 'Rime 词库',
          description: c.isMobile ? _browse : _tip,
          onPress: _openDictionary,
        ),
        if (c.isMobile)
          SettingTile.action(
            icon: AppIcons.message,
            label: AppStrings.phrases,
            value: phrases == null ? null : '${phrases.length} 条',
            onPress: c.busyOutsideDeployment || phrases == null
                ? null
                : () => showPhrasesDialog(context, c),
          ),
        SettingTile.action(
          icon: AppIcons.keyboard,
          label: _learning,
          onPress: () => showLearningPage(context, controller: c),
        ),
      ],
    );
  }
}
