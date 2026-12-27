part of 'learning_page.dart';

typedef _Candidate = ({String label, String text, String comment});

/// What the page knows and does. Its look is in learning_page.dart.
abstract class _LearningLogic extends State<LearningPage> {
  /// Keys shown ahead on the keyboard.
  static const _keyboardLookaheadCount = 5;

  final _focusNode = FocusNode(debugLabel: 'learning-keyboard');
  final _random = math.Random();

  List<LearningSentence> _sentences = builtInSentences;
  int _sentenceIndex = 0;

  List<({String id, String name})> _schemas = const [];
  String? _activeSchemaId;
  String _activeSchemaName = '';
  bool _librimeLiveAvailable = false;

  List<LearningWord> _entries = const [];
  int _activeWordIndex = 0;
  String _typedPrefix = '';
  String _rimePreedit = '';
  List<_Candidate> _rimeCandidates = const [];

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
            (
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

  LearningSentence get _currentSentence =>
      _sentences[_sentenceIndex.clamp(0, _sentences.length - 1)];

  LearningWord? get _activeEntry =>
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
      for (final code in entry.codes) {
        if (code.startsWith(_typedPrefix)) return code;
      }
    }
    return entry.primaryCode;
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
      final nextCode = _entries[idx].primaryCode;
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
      final schemaId = (raw['schemaId'] as String?)?.trim() ?? '';
      final schemaName = (raw['schemaName'] as String?)?.trim() ?? '';

      setState(() {
        _entries = learningWords(raw);
        _activeWordIndex = 0;
        _typedPrefix = '';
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
      // A dialog above keeps its own focus.
      if (mounted &&
          !_focusNode.hasPrimaryFocus &&
          ModalRoute.of(context)?.isCurrent != false) {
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
        _switchSentence();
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

    final targetWord = entry.text;
    final candidatePrefix = _typedPrefix + keyId;
    final matchingCodes = entry.codes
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
        rimeTopIsTarget = cands.isNotEmpty && cands.first.text == targetWord;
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

  List<_Candidate> _parseCandidates(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          (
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

  void _switchSentence({bool randomPick = false}) {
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
      target = (_sentenceIndex + 1) % _sentences.length;
    }
    setState(() => _sentenceIndex = target);
    unawaited(_planCurrentSentence());
  }

  Future<void> _fetchRemoteSentences() async {
    if (_fetchingRemote) return;
    setState(() {
      _fetchingRemote = true;
      _notice = null;
    });
    try {
      final raw = await widget.controller.fetchLearningSentences(refresh: true);
      if (!mounted) return;
      final list = (raw['sentences'] as List? ?? const [])
          .whereType<Map>()
          .map(
            (m) => (
              title: m['title'] as String? ?? '练习句子',
              text: m['text'] as String? ?? '',
              source: m['source'] as String? ?? 'builtin',
            ),
          )
          .where((s) => s.text.trim().isNotEmpty)
          .toList();
      final loaded = raw['remoteLoaded'] == true;
      if (loaded) widget.controller.showToast('已加载 ${list.length} 条练习句子');
      setState(() {
        if (list.isNotEmpty) {
          _sentences = list;
          _sentenceIndex = 0;
        }
        // The service has another name in the App.
        _notice = loaded
            ? null
            : (raw['notice'] as String?)?.replaceAll(' keytao-next', '在线句库');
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

  void _practise(String text) {
    setState(() {
      _sentences = [
        (title: '自定义句子', text: text, source: 'custom'),
        ..._sentences,
      ];
      _sentenceIndex = 0;
      _notice = null;
    });
    unawaited(_planCurrentSentence());
  }

  void _selectSchema(String id) {
    final name = _schemas.where((s) => s.id == id).firstOrNull?.name ?? '';
    setState(() {
      _activeSchemaId = id;
      _activeSchemaName = name.isNotEmpty ? name : id;
    });
    unawaited(_planCurrentSentence());
  }

  void _restart() {
    _autoNextSentenceTimer?.cancel();
    setState(() {
      _activeWordIndex = 0;
      _typedPrefix = '';
      _wrongKeyId = null;
    });
    unawaited(_resetRimeSession());
    _requestKeyboardFocus();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final keyId = _mapPhysicalKey(event);
    if (keyId == null) return KeyEventResult.ignored;
    // Space and Enter press the button that has the focus.
    if ((keyId == ' ' || keyId == 'enter') && !node.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }
    unawaited(_handleKeyInput(keyId));
    return KeyEventResult.handled;
  }
}
