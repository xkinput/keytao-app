import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import 'app_icons.dart';
import 'theme.dart';
import 'widgets.dart';

const _defaultLearningSentences = <({String id, String title, String text, String source})>[
  (
    id: 'builtin:1',
    title: '夜色与节奏',
    text: '夜色落下来时，桌前只剩下屏幕的光和键盘轻微的回声。',
    source: 'builtin',
  ),
  (
    id: 'builtin:2',
    title: '呼吸与专注',
    text: '输入更像是在整理呼吸、整理节奏，也整理自己看待错误的方式。',
    source: 'builtin',
  ),
  (
    id: 'builtin:3',
    title: '稳步重复',
    text: '看准字词，确认编码，按下去，再检查自己是不是在急躁里偷了步骤。',
    source: 'builtin',
  ),
  (
    id: 'builtin:4',
    title: '没有迟疑',
    text: '眼睛知道自己在看什么，手指知道下一步应该去哪里。',
    source: 'builtin',
  ),
  (
    id: 'builtin:5',
    title: '安静推进',
    text: '今天比昨天更稳一点，明天又比今天更完整一点。',
    source: 'builtin',
  ),
  (
    id: 'builtin:6',
    title: '春风词组',
    text: '春风吹过山野，清晨的阳光照亮了远方的路途。',
    source: 'builtin',
  ),
  (
    id: 'builtin:7',
    title: '高效沟通',
    text: '先理解编码规则，再通过高频词组建立自然的肌肉记忆。',
    source: 'builtin',
  ),
  (
    id: 'builtin:8',
    title: '常用短句',
    text: '收到消息后会尽快处理，有新的进展我第一时间同步给你。',
    source: 'builtin',
  ),
];

class _LearningSentenceItem {
  const _LearningSentenceItem({
    required this.id,
    required this.title,
    required this.text,
    required this.source,
  });

  final String id;
  final String title;
  final String text;
  final String source;
}

class _LearningSegmentItem {
  const _LearningSegmentItem({
    required this.text,
    required this.learnable,
    required this.primaryCode,
    required this.codes,
    required this.isPhrase,
    required this.missing,
    required this.autoCommit,
    required this.candidateIndex,
  });

  final String text;
  final bool learnable;
  final String primaryCode;
  final List<String> codes;
  final bool isPhrase;
  final bool missing;
  final bool autoCommit;
  final int candidateIndex;
}

class _VisibleWordEntry {
  const _VisibleWordEntry({
    required this.learnableIndex,
    required this.segment,
    required this.trailingPunct,
  });

  final int learnableIndex;
  final _LearningSegmentItem segment;
  final String trailingPunct;
}

class _RimeSchemaOption {
  const _RimeSchemaOption({required this.id, required this.name});

  final String id;
  final String name;
}

class _RimeCandidateItem {
  const _RimeCandidateItem({
    required this.label,
    required this.text,
    required this.comment,
  });

  final String label;
  final String text;
  final String comment;
}

class _KeySpec {
  const _KeySpec(
    this.id,
    this.label, {
    this.flex = 10,
    this.isModifier = false,
    this.homeBump = false,
  });

  final String id;
  final String label;
  final int flex;
  final bool isModifier;
  final bool homeBump;
}

const List<List<_KeySpec>> _mainZoneRows = [
  [
    _KeySpec('`', '`'),
    _KeySpec('1', '1'),
    _KeySpec('2', '2'),
    _KeySpec('3', '3'),
    _KeySpec('4', '4'),
    _KeySpec('5', '5'),
    _KeySpec('6', '6'),
    _KeySpec('7', '7'),
    _KeySpec('8', '8'),
    _KeySpec('9', '9'),
    _KeySpec('0', '0'),
    _KeySpec('-', '-'),
    _KeySpec('=', '='),
    _KeySpec('backspace', '⌫', flex: 18, isModifier: true),
  ],
  [
    _KeySpec('tab', 'Tab', flex: 14, isModifier: true),
    _KeySpec('q', 'Q'),
    _KeySpec('w', 'W'),
    _KeySpec('e', 'E'),
    _KeySpec('r', 'R'),
    _KeySpec('t', 'T'),
    _KeySpec('y', 'Y'),
    _KeySpec('u', 'U'),
    _KeySpec('i', 'I'),
    _KeySpec('o', 'O'),
    _KeySpec('p', 'P'),
    _KeySpec('[', '['),
    _KeySpec(']', ']'),
    _KeySpec('\\', '\\', flex: 14),
  ],
  [
    _KeySpec('caps', 'Caps', flex: 17, isModifier: true),
    _KeySpec('a', 'A'),
    _KeySpec('s', 'S'),
    _KeySpec('d', 'D'),
    _KeySpec('f', 'F', homeBump: true),
    _KeySpec('g', 'G'),
    _KeySpec('h', 'H'),
    _KeySpec('j', 'J', homeBump: true),
    _KeySpec('k', 'K'),
    _KeySpec('l', 'L'),
    _KeySpec(';', ';'),
    _KeySpec('\'', '\''),
    _KeySpec('enter', 'Enter', flex: 21, isModifier: true),
  ],
  [
    _KeySpec('lshift', 'Shift', flex: 22, isModifier: true),
    _KeySpec('z', 'Z'),
    _KeySpec('x', 'X'),
    _KeySpec('c', 'C'),
    _KeySpec('v', 'V'),
    _KeySpec('b', 'B'),
    _KeySpec('n', 'N'),
    _KeySpec('m', 'M'),
    _KeySpec(',', ','),
    _KeySpec('.', '.'),
    _KeySpec('/', '/'),
    _KeySpec('rshift', 'Shift', flex: 26, isModifier: true),
  ],
  [
    _KeySpec(' ', 'Space 空格', flex: 64),
  ],
];

Future<void> showLearningPage(
  BuildContext context, {
  required AppController controller,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => LearningPage(controller: controller),
  ),
);

Future<void> openLearningPage(
  BuildContext context, {
  required AppController controller,
}) => showLearningPage(context, controller: controller);

class LearningPage extends StatefulWidget {
  const LearningPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<LearningPage> createState() => _LearningPageState();
}

class _LearningPageState extends State<LearningPage> {
  static const _visibleWordCount = 5;
  static const _keyboardLookaheadCount = 5;
  static const _slotOpacities = <double>[1.0, 0.76, 0.54, 0.34, 0.18];

  final FocusNode _focusNode = FocusNode(debugLabel: 'learning-keyboard');
  final math.Random _random = math.Random();

  late List<_LearningSentenceItem> _sentences;
  int _sentenceIndex = 0;

  List<_RimeSchemaOption> _schemas = const [];
  String? _activeSchemaId;
  String _activeSchemaName = '';
  bool _librimeVerified = false;
  bool _librimeLiveAvailable = false;

  List<_VisibleWordEntry> _entries = const [];
  int _activeWordIndex = 0;
  String _typedPrefix = '';
  String _rimePreedit = '';
  List<_RimeCandidateItem> _rimeCandidates = const [];

  bool _planning = true;
  bool _fetchingRemote = false;
  bool _imeWarning = false;
  String? _notice;
  String? _error;
  String? _wrongKeyId;
  Timer? _wrongKeyTimer;
  Timer? _imeWarningTimer;
  Timer? _autoNextSentenceTimer;

  @override
  void initState() {
    super.initState();
    _sentences = [
      for (final item in _defaultLearningSentences)
        _LearningSentenceItem(
          id: item.id,
          title: item.title,
          text: item.text,
          source: item.source,
        ),
    ];
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _wrongKeyTimer?.cancel();
    _imeWarningTimer?.cancel();
    _autoNextSentenceTimer?.cancel();
    _focusNode.dispose();
    unawaited(widget.controller.learningCloseSession().catchError((_) {}));
    super.dispose();
  }

  Future<void> _bootstrap() async {
    try {
      final info = await widget.controller.learningRuntimeInfo();
      if (!mounted) return;
      final activeId = (info['activeSchemaId'] as String?)?.trim() ?? '';
      final activeName = (info['activeSchemaName'] as String?)?.trim() ?? '';
      final rawSchemas = info['schemas'] as List? ?? const [];
      final schemas = [
        for (final item in rawSchemas)
          if (item is Map)
            _RimeSchemaOption(
              id: (item['id'] as String?)?.trim() ?? '',
              name: (item['name'] as String?)?.trim() ?? '',
            ),
      ].where((s) => s.id.isNotEmpty).toList();
      setState(() {
        _schemas = schemas;
        if (activeId.isNotEmpty) {
          _activeSchemaId = activeId;
          _activeSchemaName = activeName.isNotEmpty ? activeName : activeId;
        }
      });
    } catch (_) {
      // Fallback gracefully when runtime info isn't available (e.g. fresh install / tests).
    }
    await _planCurrentSentence();
  }

  _LearningSentenceItem get _currentSentence =>
      _sentences[_sentenceIndex.clamp(0, _sentences.length - 1)];

  _VisibleWordEntry? get _activeEntry =>
      _activeWordIndex >= 0 && _activeWordIndex < _entries.length
      ? _entries[_activeWordIndex]
      : null;

  bool get _sentenceCompleted =>
      !_planning && _entries.isNotEmpty && _activeWordIndex >= _entries.length;

  /// The active target code for the current word — adapts seamlessly if the user
  /// types a valid alternative code from `segment.codes`.
  String get _activeCode {
    final entry = _activeEntry;
    if (entry == null) return '';
    if (_typedPrefix.isNotEmpty) {
      for (final code in entry.segment.codes) {
        if (code.startsWith(_typedPrefix)) return code;
      }
    }
    return entry.segment.primaryCode;
  }

  /// Continuous lookahead stream of up to 5 upcoming keys across the active item
  /// and seamlessly into subsequent items so keyboard lighting flows continuously.
  List<String> get _upcomingKeys {
    final out = <String>[];
    if (_entries.isEmpty || _activeWordIndex >= _entries.length) return out;

    final currentCode = _activeCode;
    final startOffset = currentCode.startsWith(_typedPrefix)
        ? _typedPrefix.length
        : 0;
    for (var i = startOffset; i < currentCode.length; i++) {
      out.add(currentCode[i]);
      if (out.length >= _keyboardLookaheadCount) return out;
    }

    for (
      var idx = _activeWordIndex + 1;
      idx < _entries.length && out.length < _keyboardLookaheadCount;
      idx++
    ) {
      final nextCode = _entries[idx].segment.primaryCode;
      for (var i = 0; i < nextCode.length; i++) {
        out.add(nextCode[i]);
        if (out.length >= _keyboardLookaheadCount) return out;
      }
    }
    return out;
  }

  Future<void> _planCurrentSentence() async {
    _autoNextSentenceTimer?.cancel();
    final sentence = _currentSentence;
    setState(() {
      _planning = true;
      _error = null;
      _typedPrefix = '';
      _rimePreedit = '';
      _rimeCandidates = const [];
      _wrongKeyId = null;
    });
    try {
      final raw = await widget.controller.planLearningSentence(
        sentence.text,
        schemeKey: _activeSchemaId ?? widget.controller.activeSchemeKey,
      );
      if (!mounted) return;
      final segList = (raw['segments'] as List? ?? const [])
          .whereType<Map>()
          .map(
            (m) => _LearningSegmentItem(
              text: m['text'] as String? ?? '',
              learnable: m['learnable'] == true,
              primaryCode: (m['primaryCode'] as String? ?? '').toLowerCase(),
              codes: (m['codes'] as List? ?? const [])
                  .whereType<String>()
                  .map((c) => c.toLowerCase())
                  .toList(),
              isPhrase: m['isPhrase'] == true,
              missing: m['missing'] == true,
              autoCommit: m['autoCommit'] == true,
              candidateIndex: (m['candidateIndex'] as num?)?.toInt() ?? 0,
            ),
          )
          .toList();

      // Group trailing punctuation onto the preceding learnable item so all 5 visible
      // slots are real learnable words/phrases.
      final entries = <_VisibleWordEntry>[];
      for (var i = 0; i < segList.length; i++) {
        final seg = segList[i];
        if (!seg.learnable) continue;
        final punct = StringBuffer();
        var j = i + 1;
        while (j < segList.length &&
            !segList[j].learnable &&
            !segList[j].missing) {
          punct.write(segList[j].text);
          j++;
        }
        entries.add(
          _VisibleWordEntry(
            learnableIndex: entries.length,
            segment: seg,
            trailingPunct: punct.toString(),
          ),
        );
      }

      final schemaId = (raw['schemaId'] as String?)?.trim() ?? '';
      final schemaName = (raw['schemaName'] as String?)?.trim() ?? '';
      final verified = raw['librimeVerified'] == true;

      setState(() {
        _entries = entries;
        _activeWordIndex = 0;
        _typedPrefix = '';
        _librimeVerified = verified;
        if (schemaId.isNotEmpty) {
          _activeSchemaId = schemaId;
          _activeSchemaName = schemaName.isNotEmpty ? schemaName : schemaId;
        }
        _planning = false;
      });
      unawaited(_resetRimeSession());
      _requestKeyboardFocus();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _planning = false;
        _error = '生成编码计划失败：$e';
      });
    }
  }

  Future<void> _resetRimeSession() async {
    try {
      final state = await widget.controller.learningResetSession(
        schemaId: _activeSchemaId,
      );
      if (!mounted) return;
      setState(() {
        _librimeLiveAvailable = state['available'] == true;
        _rimePreedit = '';
        _rimeCandidates = const [];
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _librimeLiveAvailable = false;
      });
    }
  }

  void _requestKeyboardFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_focusNode.hasFocus) {
        _focusNode.requestFocus();
      }
    });
  }

  void _flashWrongKey(String keyId) {
    _wrongKeyTimer?.cancel();
    setState(() => _wrongKeyId = keyId);
    _wrongKeyTimer = Timer(const Duration(milliseconds: 360), () {
      if (mounted) setState(() => _wrongKeyId = null);
    });
  }

  void _flashImeWarning() {
    _imeWarningTimer?.cancel();
    setState(() => _imeWarning = true);
    _imeWarningTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _imeWarning = false);
    });
  }

  void _advanceToNextWord() {
    final nextIdx = _activeWordIndex + 1;
    setState(() {
      _activeWordIndex = nextIdx;
      _typedPrefix = '';
      _wrongKeyId = null;
      _rimePreedit = '';
      _rimeCandidates = const [];
    });
    unawaited(_resetRimeSession());

    if (nextIdx >= _entries.length && _sentences.length > 1) {
      _autoNextSentenceTimer?.cancel();
      _autoNextSentenceTimer = Timer(const Duration(milliseconds: 650), () {
        if (!mounted) return;
        setState(() {
          _sentenceIndex = (_sentenceIndex + 1) % _sentences.length;
        });
        unawaited(_planCurrentSentence());
      });
    }
  }

  Future<void> _handleKeyInput(String keyId) async {
    if (_planning || _entries.isEmpty) return;

    if (_sentenceCompleted) {
      if (keyId == ' ' || keyId == 'enter') {
        _switchSentence(next: true);
      }
      return;
    }

    final entry = _activeEntry;
    if (entry == null) return;

    if (keyId == 'backspace') {
      if (_typedPrefix.isNotEmpty) {
        setState(() {
          _typedPrefix = _typedPrefix.substring(0, _typedPrefix.length - 1);
          _wrongKeyId = null;
        });
        await _sendRimeKey(0xff08);
      }
      return;
    }

    if (keyId == 'tab' ||
        keyId == 'caps' ||
        keyId == 'lshift' ||
        keyId == 'rshift') {
      return;
    }

    if (keyId == 'enter') {
      return;
    }

    final targetWord = entry.segment.text;
    final candidatePrefix = _typedPrefix + keyId;
    final matchingCodes = entry.segment.codes
        .where((c) => c.startsWith(candidatePrefix))
        .toList();

    // Feed live keystroke to librime for real-time candidate associations & commit detection.
    String? rimeCommitted;
    var rimeTopIsTarget = false;
    if (keyId.length == 1) {
      final step = await _sendRimeKey(keyId.codeUnitAt(0));
      if (step != null && step['available'] == true) {
        rimeCommitted = step['committed'] as String?;
        final cands = _parseCandidates(step['candidates']);
        rimeTopIsTarget =
            cands.isNotEmpty && cands.first.text == targetWord;
      }
    }

    // 1. If librime directly committed the exact target word (auto-commit / space / select key),
    // immediately advance!
    if (rimeCommitted != null &&
        (rimeCommitted == targetWord || rimeCommitted.endsWith(targetWord))) {
      _advanceToNextWord();
      return;
    }

    // 2. If the key matches any valid code prefix for the current word/phrase:
    if (matchingCodes.isNotEmpty) {
      setState(() {
        _typedPrefix = candidatePrefix;
        _wrongKeyId = null;
      });
      final exactMatch = matchingCodes.contains(candidatePrefix);
      if (exactMatch || rimeTopIsTarget) {
        _advanceToNextWord();
      }
      return;
    }

    // 3. Space confirms if librime's top candidate is already the target word.
    if (keyId == ' ' && rimeTopIsTarget) {
      _advanceToNextWord();
      return;
    }

    // 4. Wrong key — flash red and roll back the extra key in librime so flow never breaks.
    _flashWrongKey(keyId);
    if (keyId.length == 1 && _librimeLiveAvailable) {
      await _sendRimeKey(0xff08);
    }
  }

  List<_RimeCandidateItem> _parseCandidates(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          _RimeCandidateItem(
            label: item['label'] as String? ?? '',
            text: item['text'] as String? ?? '',
            comment: item['comment'] as String? ?? '',
          ),
    ];
  }

  Future<Map<String, dynamic>?> _sendRimeKey(int keycode) async {
    try {
      final step = await widget.controller.learningProcessKey(
        keycode,
        schemaId: _activeSchemaId,
      );
      if (!mounted) return null;
      if (step['available'] == true) {
        setState(() {
          _librimeLiveAvailable = true;
          _rimePreedit = step['preedit'] as String? ?? '';
          _rimeCandidates = _parseCandidates(step['candidates']);
        });
      }
      return step;
    } catch (_) {
      return null;
    }
  }

  String? _mapPhysicalKey(KeyEvent event) {
    final logical = event.logicalKey;
    if (logical == LogicalKeyboardKey.backspace) return 'backspace';
    if (logical == LogicalKeyboardKey.space) return ' ';
    if (logical == LogicalKeyboardKey.enter ||
        logical == LogicalKeyboardKey.numpadEnter) {
      return 'enter';
    }
    if (logical == LogicalKeyboardKey.escape) {
      setState(() {
        _typedPrefix = '';
        _wrongKeyId = null;
      });
      unawaited(_resetRimeSession());
      return null;
    }
    final ch = event.character;
    if (ch != null && ch.isNotEmpty) {
      final codeUnit = ch.codeUnitAt(0);
      // Detect non-ASCII character (user still has Chinese IME enabled).
      if (codeUnit > 0x7f) {
        _flashImeWarning();
        return null;
      }
      final lower = ch.toLowerCase();
      if (RegExp(r"^[a-z0-9;`'.,/\-\[\]\\= ]$").hasMatch(lower)) {
        return lower;
      }
    }
    final label = logical.keyLabel.toLowerCase();
    if (label.length == 1 &&
        RegExp(r"^[a-z0-9;`'.,/\-\[\]\\=]$").hasMatch(label)) {
      return label;
    }
    return null;
  }

  void _switchSentence({required bool next, bool randomPick = false}) {
    _autoNextSentenceTimer?.cancel();
    if (_sentences.length <= 1) {
      unawaited(_planCurrentSentence());
      return;
    }
    var target = _sentenceIndex;
    if (randomPick) {
      while (target == _sentenceIndex) {
        target = _random.nextInt(_sentences.length);
      }
    } else {
      target = (_sentenceIndex + (next ? 1 : -1)) % _sentences.length;
      if (target < 0) target += _sentences.length;
    }
    setState(() => _sentenceIndex = target);
    unawaited(_planCurrentSentence());
  }

  Future<void> _fetchRemoteSentences({bool refresh = false}) async {
    if (_fetchingRemote) return;
    setState(() {
      _fetchingRemote = true;
      _notice = null;
    });
    try {
      final raw = await widget.controller.fetchLearningSentences(
        refresh: refresh,
      );
      if (!mounted) return;
      final list = (raw['sentences'] as List? ?? const [])
          .whereType<Map>()
          .map(
            (m) => _LearningSentenceItem(
              id: m['id'] as String? ?? '',
              title: m['title'] as String? ?? '练习句子',
              text: m['text'] as String? ?? '',
              source: m['source'] as String? ?? 'builtin',
            ),
          )
          .where((s) => s.text.trim().isNotEmpty)
          .toList();
      setState(() {
        if (list.isNotEmpty) {
          _sentences = list;
          _sentenceIndex = 0;
        }
        _notice = raw['notice'] as String?;
        _fetchingRemote = false;
      });
      await _planCurrentSentence();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchingRemote = false;
        _notice = '在线句子获取失败，继续使用内置句子（$e）';
      });
    }
  }

  Future<void> _showCustomSentenceDialog() async {
    var draft = _currentSentence.text;
    final submitted = await showFDialog<String>(
      context: context,
      builder: (context, _, animation) => AppDialog(
        title: '自定义练习句子',
        animation: animation,
        actions: [
          ActionButton('取消', onPress: () => Navigator.pop(context)),
          ActionButton(
            '开始练习',
            primary: true,
            onPress: () => Navigator.pop(context, draft.trim()),
          ),
        ],
        child: FTextField.multiline(
          control: FTextFieldControl.managed(
            initial: TextEditingValue(text: draft),
            onChange: (value) => draft = value.text,
          ),
          minLines: 3,
          maxLines: 5,
          hint: '粘贴或输入任意中文句子，将调用 librime 自动匹配当前方案的最短词组编码',
        ),
      ),
    );
    if (!mounted || submitted == null || submitted.isEmpty) return;
    final item = _LearningSentenceItem(
      id: 'custom:${DateTime.now().millisecondsSinceEpoch}',
      title: '自定义句子',
      text: submitted,
      source: 'custom',
    );
    setState(() {
      _sentences = [item, ..._sentences];
      _sentenceIndex = 0;
      _notice = null;
    });
    await _planCurrentSentence();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final typography = context.theme.typography;
    final schemaLabel = _activeSchemaName.isNotEmpty
        ? _activeSchemaName
        : widget.controller.currentSchemaName ??
              widget.controller.activeSchemeKey;

    final actionButtons = <Widget>[
      ActionButton(
        '换一句',
        key: const ValueKey('learning-random-sentence'),
        compact: true,
        onPress: () => _switchSentence(next: true, randomPick: true),
      ),
      ActionButton(
        _fetchingRemote ? '拉取中…' : '在线句库',
        key: const ValueKey('learning-fetch-remote'),
        compact: true,
        onPress: _fetchingRemote
            ? null
            : () => _fetchRemoteSentences(refresh: true),
      ),
      ActionButton(
        '自定义',
        key: const ValueKey('learning-custom-sentence'),
        compact: true,
        onPress: _showCustomSentenceDialog,
      ),
      ActionButton(
        '重练',
        key: const ValueKey('learning-restart'),
        compact: true,
        onPress: () {
          _autoNextSentenceTimer?.cancel();
          setState(() {
            _activeWordIndex = 0;
            _typedPrefix = '';
            _wrongKeyId = null;
          });
          unawaited(_resetRimeSession());
        },
      ),
    ];

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
          return KeyEventResult.ignored;
        }
        if (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isAltPressed) {
          return KeyEventResult.ignored;
        }
        final keyId = _mapPhysicalKey(event);
        if (keyId == null) return KeyEventResult.ignored;
        unawaited(_handleKeyInput(keyId));
        return KeyEventResult.handled;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _requestKeyboardFocus,
        child: FScaffold(
          child: Material(
            type: MaterialType.transparency,
            child: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isCompact = constraints.maxWidth < 640;
                  return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Top bar
                Container(
                  padding: EdgeInsets.fromLTRB(
                    isCompact ? 10 : 16,
                    isCompact ? 8 : 10,
                    isCompact ? 12 : 16,
                    isCompact ? 10 : 10,
                  ),
                  decoration: BoxDecoration(
                    color: palette.surface,
                    border: Border(bottom: BorderSide(color: palette.hairline)),
                  ),
                  child: isCompact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8,
                          children: [
                            Row(
                              children: [
                                FButton.icon(
                                  variant: FButtonVariant.ghost,
                                  onPress: () => Navigator.of(context).pop(),
                                  child: const Icon(
                                    AppIcons.arrowLeft,
                                    size: 18,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  '键位编码学习',
                                  style: typography.body.md.copyWith(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Align(
                                    alignment: Alignment.centerRight,
                                    child: _buildSchemaChip(
                                      palette,
                                      accent,
                                      typography,
                                      schemaLabel,
                                      compact: true,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                spacing: 8,
                                children: actionButtons,
                              ),
                            ),
                          ],
                        )
                      : Row(
                          children: [
                            FButton.icon(
                              variant: FButtonVariant.ghost,
                              onPress: () => Navigator.of(context).pop(),
                              child: const Icon(AppIcons.arrowLeft, size: 18),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '键位编码学习',
                              style: typography.body.md.copyWith(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: 10),
                            _buildSchemaChip(
                              palette,
                              accent,
                              typography,
                              schemaLabel,
                            ),
                            const Spacer(),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: actionButtons,
                            ),
                          ],
                        ),
                ),

                // Content area
                Expanded(
                  child: SingleChildScrollView(
                    key: const ValueKey('learning-page'),
                    padding: EdgeInsets.fromLTRB(
                      isCompact ? 10 : 18,
                      isCompact ? 10 : 12,
                      isCompact ? 10 : 18,
                      isCompact ? 18 : 22,
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 880),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: isCompact ? 10 : 12,
                          children: [
                            // English-mode reminder banner
                            _buildEnglishModeBanner(palette, accent, typography),
                            if (_notice != null)
                              Text(
                                _notice!,
                                style: typography.body.xs.copyWith(
                                  color: palette.muted,
                                ),
                              ),
                            if (_error != null) ErrorMessage(_error!),

                            // Bright-to-dim auto-scrolling strip with codes directly above words
                            _buildFiveItemStripCard(
                              palette,
                              accent,
                              typography,
                              compact: isCompact,
                            ),

                            // Slim live librime association bar
                            _buildRimeAssociationBar(
                              palette,
                              accent,
                              typography,
                              schemaLabel,
                            ),

                            // Main-zone keyboard with multi-key bright-to-dim lookahead
                            _buildMainZoneKeyboard(
                              palette,
                              accent,
                              typography,
                              compact: isCompact,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSchemaChip(
    AppPalette palette,
    Color accent,
    FTypography typography,
    String schemaLabel, {
    bool compact = false,
  }) {
    final badgeText = compact
        ? schemaLabel
        : _librimeVerified
        ? '$schemaLabel · librime 最短词组'
        : '$schemaLabel · 最短词组';

    if (_schemas.length <= 1) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: palette.ground,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: palette.hairline),
        ),
        child: Text(
          badgeText,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: typography.body.xs.copyWith(
            color: palette.muted,
            fontWeight: FontWeight.w500,
          ),
        ),
      );
    }

    return PopupMenuButton<String>(
      tooltip: '切换练习的 Rime 方案',
      initialValue: _activeSchemaId,
      onSelected: (schemaId) {
        final chosen = _schemas.where((s) => s.id == schemaId).firstOrNull;
        setState(() {
          _activeSchemaId = schemaId;
          _activeSchemaName = chosen?.name.isNotEmpty == true
              ? chosen!.name
              : schemaId;
        });
        unawaited(_planCurrentSentence());
      },
      itemBuilder: (_) => [
        for (final schema in _schemas)
          PopupMenuItem<String>(
            value: schema.id,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (schema.id == _activeSchemaId)
                  Icon(AppIcons.check, size: 14, color: accent)
                else
                  const SizedBox(width: 14),
                const SizedBox(width: 8),
                Text(schema.name.isNotEmpty ? schema.name : schema.id),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: palette.ground,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: palette.hairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                badgeText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: typography.body.xs.copyWith(
                  color: palette.ink,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Icon(AppIcons.chevronDown, size: 13, color: palette.muted),
          ],
        ),
      ),
    );
  }

  Widget _buildEnglishModeBanner(
    AppPalette palette,
    Color accent,
    FTypography typography,
  ) {
    final warnColor = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFF59E0B)
        : const Color(0xFFD97706);
    final bg = _imeWarning
        ? warnColor.withValues(alpha: 0.14)
        : accent.withValues(alpha: 0.08);
    final border = _imeWarning
        ? warnColor.withValues(alpha: 0.55)
        : accent.withValues(alpha: 0.25);
    final fg = _imeWarning ? warnColor : palette.ink;

    return AnimatedContainer(
      key: const ValueKey('learning-english-banner'),
      duration: const Duration(milliseconds: 180),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(
            _imeWarning ? AppIcons.alertTriangle : AppIcons.keyboard,
            size: 15,
            color: _imeWarning ? warnColor : accent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _imeWarning
                  ? '检测到中文输入法正在拦截按键，请先将系统输入法切换为英文模式（ABC）再直接敲击键盘'
                  : '请将系统输入法切换至英文模式（ABC），直接敲击键盘即可由 librime 实时联想并自动滚动练习',
              style: typography.body.xs.copyWith(
                color: fg,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFiveItemStripCard(
    AppPalette palette,
    Color accent,
    FTypography typography, {
    bool compact = false,
  }) {
    final visibleCount = compact ? 3 : _visibleWordCount;
    final progressText = _entries.isEmpty
        ? ''
        : '${math.min(_activeWordIndex + 1, _entries.length)} / ${_entries.length} 词';

    final visibleWindow = <_VisibleWordEntry>[];
    if (_entries.isNotEmpty && _activeWordIndex < _entries.length) {
      final end = math.min(_activeWordIndex + visibleCount, _entries.length);
      for (var i = _activeWordIndex; i < end; i++) {
        visibleWindow.add(_entries[i]);
      }
    }

    return Container(
      padding: compact
          ? const EdgeInsets.fromLTRB(10, 12, 10, 14)
          : const EdgeInsets.fromLTRB(18, 14, 18, 18),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: compact ? 12 : 14,
        children: [
          Row(
            children: [
              Text(
                _currentSentence.title,
                style: typography.body.xs.copyWith(
                  color: palette.muted,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _currentSentence.source == 'keytao-next'
                    ? '· keytao-next'
                    : _currentSentence.source == 'custom'
                    ? '· 自定义'
                    : '· 内置',
                style: typography.body.xs.copyWith(color: palette.muted),
              ),
              const Spacer(),
              if (progressText.isNotEmpty)
                Text(
                  progressText,
                  style: typography.body.xs.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
            ],
          ),

          if (_planning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: SizedBox(width: 140, child: FProgress())),
            )
          else if (_entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Center(
                child: Text(
                  '当前方案未匹配到词库编码，请先部署或切换输入方案',
                  style: typography.body.sm.copyWith(color: palette.muted),
                ),
              ),
            )
          else if (_sentenceCompleted)
            Container(
              key: const ValueKey('learning-completed-card'),
              padding: const EdgeInsets.symmetric(vertical: 22),
              alignment: Alignment.center,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 10,
                children: [
                  Icon(AppIcons.circleCheck, size: 20, color: palette.success),
                  Text(
                    '本句完成，即将自动切换下一句…',
                    style: typography.body.md.copyWith(
                      color: palette.success,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            )
          else
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) {
                final slide = Tween<Offset>(
                  begin: const Offset(0.06, 0),
                  end: Offset.zero,
                ).animate(animation);
                return FadeTransition(
                  opacity: animation,
                  child: SlideTransition(position: slide, child: child),
                );
              },
              child: Row(
                key: ValueKey('learning-window-$_activeWordIndex'),
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var slot = 0; slot < visibleCount; slot++)
                    Expanded(
                      child: slot < visibleWindow.length
                          ? _buildRubyWordSlot(
                              entry: visibleWindow[slot],
                              slotIndex: slot,
                              palette: palette,
                              accent: accent,
                              typography: typography,
                              compact: compact,
                            )
                          : const SizedBox.shrink(),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildRubyWordSlot({
    required _VisibleWordEntry entry,
    required int slotIndex,
    required AppPalette palette,
    required Color accent,
    required FTypography typography,
    bool compact = false,
  }) {
    final isCurrent = slotIndex == 0;
    final hasError = isCurrent && _wrongKeyId != null;
    final slotOpacity = _slotOpacities[slotIndex.clamp(0, _slotOpacities.length - 1)];
    final code = isCurrent ? _activeCode : entry.segment.primaryCode;
    final typedLen = isCurrent && code.startsWith(_typedPrefix)
        ? _typedPrefix.length
        : 0;

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: compact ? 3 : 4),
      child: Opacity(
        opacity: slotOpacity,
        child: AnimatedContainer(
          key: isCurrent
              ? const ValueKey('learning-active-slot')
              : ValueKey('learning-slot-$slotIndex'),
          duration: const Duration(milliseconds: 160),
          padding: compact
              ? const EdgeInsets.fromLTRB(6, 10, 6, 10)
              : const EdgeInsets.fromLTRB(8, 10, 8, 10),
          decoration: BoxDecoration(
            color: isCurrent
                ? (hasError
                      ? palette.error.withValues(alpha: 0.08)
                      : accent.withValues(alpha: 0.08))
                : palette.ground.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isCurrent
                  ? (hasError
                        ? palette.error.withValues(alpha: 0.65)
                        : accent.withValues(alpha: 0.55))
                  : palette.hairline.withValues(alpha: 0.6),
              width: isCurrent ? 1.4 : 1,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Code directly ABOVE the word/phrase with bright-to-dim step styling
              Wrap(
                alignment: WrapAlignment.center,
                spacing: compact ? 3 : 4,
                runSpacing: 4,
                children: [
                  for (var i = 0; i < code.length; i++)
                    _buildCodeCharPill(
                      pillKey: isCurrent
                          ? ValueKey('learning-active-code-pill-$i')
                          : null,
                      ch: code[i].toUpperCase(),
                      isCurrentWord: isCurrent,
                      isDone: isCurrent && i < typedLen,
                      stepOffset: isCurrent ? i - typedLen : i + 1,
                      hasError: hasError && i == typedLen,
                      palette: palette,
                      accent: accent,
                      compact: compact,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              // Word / Phrase underneath with clean underline
              Container(
                padding: const EdgeInsets.only(bottom: 3),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: isCurrent
                          ? (hasError ? palette.error : accent)
                          : palette.hairline,
                      width: isCurrent ? 2.2 : 1.5,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Flexible(
                      child: Text(
                        entry.segment.text,
                        key: isCurrent
                            ? const ValueKey('learning-active-word')
                            : null,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: isCurrent
                              ? (compact ? 22 : 24)
                              : (compact ? 19 : 21),
                          fontWeight: isCurrent
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: hasError ? palette.error : palette.ink,
                          height: 1.2,
                        ),
                      ),
                    ),
                    if (entry.trailingPunct.isNotEmpty)
                      Text(
                        entry.trailingPunct,
                        style: TextStyle(
                          fontSize: isCurrent ? 18 : 16,
                          color: palette.muted,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Text(
                entry.segment.isPhrase ? '词组' : '单字',
                style: typography.body.xs.copyWith(
                  fontSize: 10,
                  color: isCurrent ? accent : palette.muted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCodeCharPill({
    Key? pillKey,
    required String ch,
    required bool isCurrentWord,
    required bool isDone,
    required int stepOffset,
    required bool hasError,
    required AppPalette palette,
    required Color accent,
    bool compact = false,
  }) {
    Color bg;
    Color fg;
    Color border;

    if (isDone) {
      bg = palette.success.withValues(alpha: 0.16);
      fg = palette.success;
      border = palette.success.withValues(alpha: 0.6);
    } else if (isCurrentWord && stepOffset == 0) {
      bg = hasError ? palette.error : accent;
      fg = Colors.white;
      border = bg;
    } else if (isCurrentWord && stepOffset > 0) {
      // Smooth bright-to-dim fade across remaining keys of the current code
      final fade = (0.72 - (stepOffset - 1) * 0.22).clamp(0.18, 0.72);
      bg = accent.withValues(alpha: fade * 0.26);
      fg = accent.withValues(alpha: (fade + 0.22).clamp(0.35, 0.95));
      border = accent.withValues(alpha: fade * 0.65);
    } else {
      bg = palette.surface;
      fg = palette.ink;
      border = palette.hairline;
    }

    return Container(
      key: pillKey,
      constraints: BoxConstraints(minWidth: compact ? 20 : 24),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 5 : 6,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          ch == ' ' ? '␣' : ch,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: isCurrentWord && stepOffset == 0
                ? (compact ? 12 : 13)
                : (compact ? 11 : 12),
            fontWeight: FontWeight.w700,
            fontFamily: 'monospace',
            color: fg,
          ),
        ),
      ),
    );
  }

  Widget _buildRimeAssociationBar(
    AppPalette palette,
    Color accent,
    FTypography typography,
    String schemaLabel,
  ) {
    final targetWord = _activeEntry?.segment.text ?? '';
    return Container(
      key: const ValueKey('learning-rime-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: palette.hairline),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              'librime 联想',
              style: typography.body.xs.copyWith(
                color: accent,
                fontWeight: FontWeight.w600,
                fontSize: 11,
              ),
            ),
          ),
          const SizedBox(width: 10),
          if (_rimePreedit.isNotEmpty) ...[
            Text(
              _rimePreedit,
              style: typography.body.sm.copyWith(
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
                color: accent,
              ),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: _rimeCandidates.isEmpty
                ? Text(
                    _wrongKeyId != null && _upcomingKeys.isNotEmpty
                        ? '按键偏了，请按 ${_upcomingKeys.first.toUpperCase()}'
                        : _upcomingKeys.isNotEmpty
                        ? '下一步按 ${_upcomingKeys.first.toUpperCase()} · 当前方案：$schemaLabel${_librimeLiveAvailable ? '（已连接 librime）' : ''}'
                        : '当前方案：$schemaLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: typography.body.xs.copyWith(
                      color: _wrongKeyId != null
                          ? palette.error
                          : palette.muted,
                      fontWeight: _wrongKeyId != null
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  )
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      spacing: 10,
                      children: [
                        for (final cand in _rimeCandidates)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: cand.text == targetWord
                                  ? palette.success.withValues(alpha: 0.14)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 4,
                              children: [
                                Text(
                                  '${cand.label}.',
                                  style: typography.body.xs.copyWith(
                                    color: palette.muted,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                                Text(
                                  cand.text,
                                  style: typography.body.sm.copyWith(
                                    color: cand.text == targetWord
                                        ? palette.success
                                        : palette.ink,
                                    fontWeight: cand.text == targetWord
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                  ),
                                ),
                                if (cand.comment.isNotEmpty)
                                  Text(
                                    cand.comment,
                                    style: typography.body.xs.copyWith(
                                      color: palette.muted,
                                      fontSize: 10.5,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildMainZoneKeyboard(
    AppPalette palette,
    Color accent,
    FTypography typography, {
    bool compact = false,
  }) {
    final lookahead = _upcomingKeys;
    // Map each key id -> earliest rank (0 = brightest next key, 1..4 = fading sequence).
    final rankByKey = <String, int>{};
    for (var rank = 0; rank < lookahead.length; rank++) {
      rankByKey.putIfAbsent(lookahead[rank], () => rank);
    }

    return Container(
      key: const ValueKey('learning-main-keyboard'),
      padding: compact
          ? const EdgeInsets.fromLTRB(6, 10, 6, 12)
          : const EdgeInsets.fromLTRB(12, 12, 12, 14),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: compact ? 5 : 6,
        children: [
          Padding(
            padding: EdgeInsets.only(
              bottom: 4,
              left: compact ? 4 : 2,
              right: compact ? 4 : 2,
            ),
            child: Row(
              children: [
                Text(
                  '主键区连贯键位指引',
                  style: typography.body.xs.copyWith(
                    color: palette.muted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Row(
                  spacing: 4,
                  children: [
                    Text(
                      '由亮到暗',
                      style: typography.body.xs.copyWith(
                        color: palette.muted,
                        fontSize: 11,
                      ),
                    ),
                    for (final alpha in const [1.0, 0.68, 0.44, 0.26, 0.14])
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: alpha),
                          shape: BoxShape.circle,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          for (final row in _mainZoneRows)
            Row(
              children: [
                for (var i = 0; i < row.length; i++) ...[
                  if (i > 0) SizedBox(width: compact ? 2.5 : 5),
                  Expanded(
                    flex: row[i].flex,
                    child: _buildKeycap(
                      spec: row[i],
                      rank: rankByKey[row[i].id],
                      isWrong: _wrongKeyId == row[i].id,
                      palette: palette,
                      accent: accent,
                      compact: compact,
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  String _compactKeyLabel(_KeySpec spec) => switch (spec.id) {
    'caps' => '⇪',
    'enter' => '↵',
    'lshift' || 'rshift' => '⇧',
    'tab' => '⇥',
    _ => spec.label,
  };

  Widget _buildKeycap({
    required _KeySpec spec,
    required int? rank,
    required bool isWrong,
    required AppPalette palette,
    required Color accent,
    bool compact = false,
  }) {
    // 5-tier bright-to-dim progression for continuous multi-key lookahead
    const fillAlphas = [1.0, 0.42, 0.24, 0.14, 0.07];
    const borderAlphas = [1.0, 0.85, 0.56, 0.34, 0.20];
    const textAlphas = [1.0, 0.96, 0.82, 0.68, 0.55];

    Color bg;
    Color fg;
    Color border;
    List<BoxShadow>? shadow;

    if (isWrong) {
      bg = palette.error;
      fg = Colors.white;
      border = palette.error;
      shadow = [
        BoxShadow(
          color: palette.error.withValues(alpha: 0.35),
          blurRadius: 10,
          offset: const Offset(0, 2),
        ),
      ];
    } else if (rank == 0) {
      bg = accent;
      fg = Colors.white;
      border = accent;
      shadow = [
        BoxShadow(
          color: accent.withValues(alpha: 0.42),
          blurRadius: 12,
          offset: const Offset(0, 2),
        ),
      ];
    } else if (rank != null && rank < fillAlphas.length) {
      bg = accent.withValues(alpha: fillAlphas[rank]);
      fg = rank == 1
          ? palette.ink
          : accent.withValues(alpha: textAlphas[rank]);
      border = accent.withValues(alpha: borderAlphas[rank]);
    } else {
      bg = spec.isModifier
          ? palette.ground.withValues(alpha: 0.72)
          : palette.ground;
      fg = spec.isModifier ? palette.muted : palette.ink;
      border = palette.hairline;
    }

    final radius = compact ? 6.0 : 8.0;
    final displayLabel = compact ? _compactKeyLabel(spec) : spec.label;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('learning-key-${spec.id}'),
        onTap: spec.isModifier && spec.id != 'backspace'
            ? null
            : () {
                _requestKeyboardFocus();
                unawaited(_handleKeyInput(spec.id));
              },
        borderRadius: BorderRadius.circular(radius),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          height: compact ? 38 : 44,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(
              color: border,
              width: rank == 0 || isWrong ? 1.5 : 1,
            ),
            boxShadow: shadow,
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Text(
                displayLabel,
                maxLines: 1,
                overflow: TextOverflow.fade,
                softWrap: false,
                style: TextStyle(
                  fontSize: compact
                      ? (spec.isModifier ? 11 : 12.5)
                      : (spec.isModifier ? 11.5 : 13.5),
                  fontWeight: rank == 0 || isWrong
                      ? FontWeight.w700
                      : FontWeight.w500,
                  color: fg,
                ),
              ),
              if (rank != null && !isWrong)
                Positioned(
                  top: compact ? 2 : 3,
                  right: compact ? 3 : 5,
                  child: Text(
                    '${rank + 1}',
                    style: TextStyle(
                      fontSize: compact ? 8 : 9,
                      fontWeight: FontWeight.w700,
                      color: rank == 0
                          ? Colors.white.withValues(alpha: 0.9)
                          : accent.withValues(
                              alpha: borderAlphas[rank.clamp(0, 4)],
                            ),
                    ),
                  ),
                ),
              if (spec.homeBump)
                Positioned(
                  bottom: compact ? 3 : 4,
                  child: Container(
                    width: compact ? 9 : 11,
                    height: 2,
                    decoration: BoxDecoration(
                      color: rank == 0 || isWrong
                          ? Colors.white.withValues(alpha: 0.85)
                          : palette.muted.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
