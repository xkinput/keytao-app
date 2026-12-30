import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart'
    show AddonStatusDto, WanxiangGrammarStatusDto;
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/account/login.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/app_search.dart';
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

const _fixturesDir = String.fromEnvironment(
  'PERF_FIXTURES_DIR',
  defaultValue: 'test/fixtures',
);
const _logoPath = String.fromEnvironment(
  'PERF_LOGO_PATH',
  defaultValue: 'assets/logo.png',
);
const _outPathDefault = String.fromEnvironment(
  'PERF_OUT_PATH',
  defaultValue: '',
);

String _outPath = _outPathDefault;
String _userRoot = '/tmp/keytao-perf-nonexistent';

void _log(String line) {
  stderr.writeln(line);
  if (_outPath.isNotEmpty) {
    File(_outPath).writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  }
}

Map<String, dynamic> _copyMap(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

class _FixtureData {
  _FixtureData()
    : library =
          jsonDecode(File('$_fixturesDir/input_library.json').readAsStringSync())
              as Map<String, dynamic>,
      themesCapture =
          jsonDecode(
                utf8.decode(
                  gzip.decode(
                    File('$_fixturesDir/themes.json.gz').readAsBytesSync(),
                  ),
                ),
              )
              as Map<String, dynamic>,
      candidateThemes =
          jsonDecode(
                File(
                  '$_fixturesDir/candidate_panel_themes.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;

  final Map<String, dynamic> library;
  final Map<String, dynamic> themesCapture;
  final Map<String, dynamic> candidateThemes;
}

class _ProfileCore implements RustLibApi {
  _ProfileCore(this.fixtures) {
    final rawThemes = (fixtures.themesCapture['themes'] as List)
        .cast<Map<String, dynamic>>();
    for (final t in rawThemes) {
      final id = t['id'] as String;
      themesById[id] = t;
      themeSummaries.add(
        ThemeSummaryDto(
          id: id,
          name: t['name'] as String,
          builtIn: true,
          category: t['category'] as String? ?? 'custom',
          current: id == 'keytao.blank',
          light: _colors(t['light']),
          dark: _colors(t['dark']),
        ),
      );
    }
    final themeIds = themesById.keys.toList();
    for (var i = 0; i < 200; i++) {
      final backing = themeIds[i % themeIds.length];
      final id = 'mkt-theme-${i.toString().padLeft(3, '0')}';
      marketBackingTheme[id] = backing;
      marketItems.add(
        MarketItemDto(
          id: id,
          kind: MarketKindDto.theme,
          name: '市场主题 #${i + 1} (${themesById[backing]!['name']})',
          description: '用于性能压测的在线市场主题条目，展示昼夜候选框与键盘缩略图。',
          author: MarketAuthorDto(
            id: 'author-${i % 12}',
            name: '作者${i % 12}',
          ),
          formatVersion: 3,
          contentHash: 'hash$i'.padRight(64, '0'),
          contentBytes: BigInt.from(2048),
          publishedAt: '2026-12-27',
          downloadCount: 3000 - i * 10,
          likeCount: 600 - i * 2,
        ),
      );
    }
    // Lazy so memory probes that do not open UserWordsPage do not pay for
    // 40,000 synthetic mock DTOs in the test harness itself.
    userWords = const [];
    userWordComparisons = const [];
  }

  List<UserWordDto>? _lazyUserWords;
  List<UserWordComparisonDto>? _lazyUserWordComparisons;

  List<UserWordDto> _getUserWords() => _lazyUserWords ??= List.generate(
    20000,
    (i) => UserWordDto(
      id: i + 1,
      word: '自造词条$i',
      code: 'zz${(i % 9000 + 1000).toString()}',
    ),
  );

  List<UserWordComparisonDto> _getUserWordComparisons() =>
      _lazyUserWordComparisons ??= [
        for (final w in _getUserWords())
          UserWordComparisonDto(
            entry: w,
            status: 'new',
            words: const [],
            codes: const [],
          ),
      ];

  final _FixtureData fixtures;
  final Map<String, Map<String, dynamic>> themesById = {};
  final List<ThemeSummaryDto> themeSummaries = [];
  final Map<String, String> marketBackingTheme = {};
  final List<MarketItemDto> marketItems = [];
  late final List<UserWordDto> userWords;
  late final List<UserWordComparisonDto> userWordComparisons;
  String currentThemeId = 'keytao.blank';

  static ThemePreviewColorsDto _colors(dynamic resolved) {
    final map = resolved as Map<String, dynamic>;
    String hex(Map<String, dynamic> c) {
      int ch(String k) => (c[k] as num).toInt().clamp(0, 255);
      return '#'
          '${ch('red').toRadixString(16).padLeft(2, '0')}'
          '${ch('green').toRadixString(16).padLeft(2, '0')}'
          '${ch('blue').toRadixString(16).padLeft(2, '0')}';
    }

    final panel = map['panel'] as Map<String, dynamic>;
    final cand = map['candidate'] as Map<String, dynamic>;
    final ui = map['ui'] as Map<String, dynamic>;
    return ThemePreviewColorsDto(
      background: hex(panel['background'] as Map<String, dynamic>),
      foreground: hex(cand['foreground'] as Map<String, dynamic>),
      accent: hex(ui['accentColor'] as Map<String, dynamic>),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiCoreGetThemeLibrary:
        return Future.value(themeSummaries);
      case #crateApiCoreGetSchemaSwitches:
        return Future.value(const <SchemaSwitchDto>[]);
      case #crateApiCoreActiveSchemaLogoPath:
        return Future.value(null);
      case #crateApiCoreExportTheme:
        final id = invocation.namedArguments[#id] as String;
        final t = themesById[id] ?? themesById.values.first;
        return Future.value(
          ThemeExportDto(
            id: id,
            fileName: '$id.json',
            json: jsonEncode(t['source']),
            shareString: 'KEYTAO-THEME-PERF',
            useFile: false,
          ),
        );
      case #crateApiCoreGetThemeEditor:
        final t = themesById[currentThemeId] ?? themesById.values.first;
        return Future.value(
          jsonEncode({
            'source': t['source'],
            'resolvedLight': t['light'],
            'resolvedDark': t['dark'],
            'capabilities': {
              'supportedFields': [
                'common.accentColor',
                'common.backgroundColor',
                'common.cornerRadius',
                'common.font.family',
                'common.font.weight',
                'pc.font.size',
                'pc.panel.background',
                'pc.panel.borderColor',
                'pc.panel.cornerRadius',
                'pc.candidate.textColor',
                'pc.candidate.highlightedBackground',
                'pc.candidate.highlightedTextColor',
              ],
            },
          }),
        );
      case #crateApiCoreListUserWords:
        return Future.value(_getUserWords());
      case #crateApiCoreCompareUserWords:
        return Future.value(_getUserWordComparisons());
      case #crateApiCoreListSystemFontFamilies:
        return Future.value(const [
          SystemFontFamilyDto(
            family: 'PingFang SC',
            displayName: 'PingFang SC',
            weights: ['regular', 'bold'],
          ),
        ]);
      case #crateApiCoreGetKeyboardDocument:
        final id = invocation.namedArguments[#id] as String;
        final base = keyboardBaseId(id);
        final kb = (fixtures.library['keyboards'] as List)
            .cast<Map<String, dynamic>>()
            .firstWhere((k) => k['id'] == base);
        return Future.value(
          KeyboardDocumentDto(
            id: id,
            name: kb['name'] as String,
            description: kb['description'] as String?,
            builtIn: kb['builtIn'] as bool,
            current: kb['current'] as bool,
            hasMnemonics: kb['hasMnemonics'] as bool,
            recommendedSchemas: (kb['recommendedSchemas'] as List).cast(),
            layoutJson: jsonEncode(kb['layout']),
          ),
        );
      case #crateApiMarketMarketList:
        final cursor = invocation.namedArguments[#cursor] as String?;
        final offset = int.tryParse(cursor ?? '0') ?? 0;
        const pageSize = 50;
        final end = math.min(offset + pageSize, marketItems.length);
        return Future.value(
          MarketListPageDto(
            items: marketItems.sublist(offset, end),
            nextCursor: end < marketItems.length ? '$end' : null,
            statsSupported: true,
          ),
        );
      case #crateApiMarketMarketLoad:
        final item = invocation.namedArguments[#item] as MarketItemDto;
        final backing = marketBackingTheme[item.id] ?? 'keytao.blank';
        final t = themesById[backing] ?? themesById.values.first;
        return Future.value(
          MarketLoadedItemDto(
            kind: item.kind,
            contentHash: item.contentHash,
            fromCache: true,
            lightPreviewJson: jsonEncode(t['light']),
            darkPreviewJson: jsonEncode(t['dark']),
          ),
        );
      case #crateApiMarketMarketInstalledItems:
        return Future.value(const <String, InstalledMarketItemDto>{});
      case #crateApiMarketMarketBlockedAuthors:
        return Future.value(const <String>[]);
      case #crateApiMarketMarketMarks:
        return Future.value(const <MarketMarkDto>[]);
      case #crateApiCoreSchemeDownloadSizes:
        return Future.value(const <String, BigInt>{});
      case #crateApiCoreRemoteSchemeLogo:
        return Future.value(null);
      case #crateApiCoreGetVoiceEngine:
        return Future.value('sensevoice');
      case #crateApiCoreKagiroiStatus:
      case #crateApiCoreJaroomajiStatus:
      case #crateApiCoreBopomofoStatus:
        return Future.value(
          const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          ),
        );
      case #crateApiCoreDismissSchemeUpdate:
        return Future<void>.value();
      case #crateApiCoreInputEngineEnabled:
        return Future.value(true);
      case #crateApiCoreGetSchemas:
        return Future.value(
          const SchemaListDto(
            current: 'keytao',
            schemas: [SchemaDto(id: 'keytao', name: '键道6')],
          ),
        );
      case #crateApiCoreAccountSession:
        return Future<AccountUserDto?>.value(null);
      default:
        return Future<void>.value();
    }
  }
}

class _ProfileController extends AppController {
  _ProfileController(this.profileCore, {required String userRoot})
    : super(
        info: BridgeInfo(
          platform: BridgePlatform.linux,
          appVersion: '4.0.0-perf',
          userRoot: userRoot,
        ),
      ) {
    final keyboardsRaw = (profileCore.fixtures.library['keyboards'] as List)
        .cast<Map<String, dynamic>>();
    local = const LocalSchemaDto(
      installed: true,
      deployed: true,
      version: '2026.09.26',
      schemas: ['keytao', 'english'],
    );
    addon = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.09',
      englishAvailable: true,
    );
    wanxiang = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.09.26',
      variant: 'base',
      englishAvailable: false,
    );
    wanxiangGrammar = WanxiangGrammarStatusDto(
      available: true,
      installed: false,
      version: '',
      size: BigInt.from(390786092),
      enabledPackages: const [],
    );
    macosIme = const MacosImeStatusDto(
      installed: true,
      appPath: '/Library/Input Methods/KeyTao.app',
      message: '',
    );
    uiSettings = const ImeUiSettingsDto(
      colorScheme: UiColorSchemeDto.light,
      effectiveColorScheme: EffectiveColorSchemeDto.light,
      orientation: PanelOrientationDto.horizontal,
      embeddedComposition: false,
      hideCandidatePanel: false,
      showTrayModeIndicator: true,
      candidatePanelMaxWidth: 640,
      effectiveEmbeddedComposition: false,
      accentColor: '#3B73D9',
      backgroundColor: '',
      fontSize: 17,
      themeExists: true,
      themePath: '/tmp/keytao-perf-nonexistent/theme.yaml',
      message: '',
    );
    versions = const ComponentVersionsDto(
      appVersion: '4.0.0-perf',
      librimeVersion: '1.18.0',
      openccVersion: '1.4.2',
      dataDir: '/tmp/keytao-perf-nonexistent',
    );
    activeThemeId = 'keytao.blank';
    final logoFile = File(_logoPath);
    if (logoFile.existsSync()) {
      activeSchemaLogoPath = logoFile.absolute.path;
    }
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '2026.09.26',
        active: true,
        hasPackageZip: true,
        logoPath: activeSchemaLogoPath,
      ),
      const InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '2026.09.26',
        active: false,
        hasPackageZip: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-custom',
        source: 'local',
        displayName: '小鹤双拼',
        active: false,
        hasPackageZip: true,
      ),
    ];
    schemaSwitches = const [
      SchemaSwitchDto(
        schemaId: 'keytao',
        name: 'ascii_mode',
        states: ['中文', '西文'],
        options: [],
        value: 0,
        title: '中英文',
        toggle: false,
      ),
      SchemaSwitchDto(
        schemaId: 'keytao',
        name: 'full_shape',
        states: ['半角', '全角'],
        options: [],
        value: 0,
        title: '全半角',
        toggle: false,
      ),
      SchemaSwitchDto(
        schemaId: 'keytao',
        name: 'traditional',
        states: ['简体', '繁體'],
        options: [],
        value: 0,
        title: '简繁',
        toggle: false,
      ),
    ];
    cloudPredictionSettings = const CloudPredictionSettingsDto(
      enabled: false,
      composing: false,
      trigger: CloudPredictionTriggerDto.auto,
      delayMs: 300,
      digitSelect: false,
      contextChars: 64,
    );
    keyboards = [
      for (final kb in keyboardsRaw)
        () {
          final isCurrent = kb['id'] == 'keytao.keytao26';
          final rawVariants = (kb['variants'] as List?) ?? const [];
          return KeyboardSummaryDto(
            id: kb['id'] as String,
            name: kb['name'] as String,
            description: kb['description'] as String?,
            builtIn: kb['builtIn'] as bool,
            current: isCurrent,
            hasMnemonics: kb['hasMnemonics'] as bool,
            recommendedSchemas: (kb['recommendedSchemas'] as List).cast(),
            previewLayoutJson: jsonEncode(kb['layout']),
            variants: [
              for (final (idx, v) in rawVariants.indexed)
                KeyboardVariantSummaryDto(
                  id: v['id'] as String,
                  name: v['name'] as String,
                  current: isCurrent && idx == 0,
                  hasMnemonics: v['hasMnemonics'] as bool,
                  recommendedSchemas: (v['recommendedSchemas'] as List).cast(),
                  previewLayoutJson: jsonEncode(v['layout']),
                ),
            ],
          );
        }(),
    ];
    recommendedKeyboards = resolveRecommendedKeyboards(keyboards, 'keytao');
  }

  final _ProfileCore profileCore;

  @override
  void onResume() {
    // Keep profile harness free of unmocked bridge calls on resume.
  }

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    final dark =
        colorScheme == UiColorSchemeDto.dark ||
        (colorScheme == UiColorSchemeDto.auto && systemDark);
    final t = profileCore.themesById[profileCore.currentThemeId]!;
    final look = _copyMap(t[dark ? 'dark' : 'light'] as Map<String, dynamic>);
    (look['ui'] as Map<String, dynamic>)['colorScheme'] = colorScheme.name;
    final accent = int.tryParse(
      accentColor.replaceFirst('#', '').padRight(6, '0').substring(0, 6),
      radix: 16,
    );
    if (accent != null) {
      look['ui']['accentColor'] = {
        'red': (accent >> 16) & 255,
        'green': (accent >> 8) & 255,
        'blue': accent & 255,
        'alpha': 255,
      };
    }
    return look;
  }

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final id = (source['meta'] as Map?)?['id'] as String?;
    final t =
        profileCore.themesById[id] ??
        profileCore.themesById[profileCore.currentThemeId]!;
    final look = _copyMap(t[dark ? 'dark' : 'light'] as Map<String, dynamic>);
    final modeMap = source[dark ? 'dark' : 'light'] as Map<String, dynamic>?;
    final pcPanel = (modeMap?['pc'] as Map?)?['panel'] as Map?;
    final bgHex = pcPanel?['background'] as String?;
    if (bgHex != null && bgHex.startsWith('#') && bgHex.length >= 7) {
      final rgb = int.tryParse(bgHex.substring(1, 7), radix: 16);
      if (rgb != null) {
        final bg = look['panel']['background'] as Map<String, dynamic>;
        bg['red'] = (rgb >> 16) & 255;
        bg['green'] = (rgb >> 8) & 255;
        bg['blue'] = rgb & 255;
      }
    }
    return look;
  }
}

class _TimingBucket {
  final List<double> buildMs = [];
  final List<double> rasterMs = [];
  final List<double> totalMs = [];

  void add(FrameTiming t) {
    final b = t.buildDuration.inMicroseconds / 1000.0;
    final r = t.rasterDuration.inMicroseconds / 1000.0;
    buildMs.add(b);
    rasterMs.add(r);
    totalMs.add(math.max(b, r));
  }

  static double _pct(List<double> sorted, double p) {
    if (sorted.isEmpty) return 0;
    final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  String toRow(String name) {
    final b = List<double>.of(buildMs)..sort();
    final r = List<double>.of(rasterMs)..sort();
    final over8 = totalMs.where((ms) => ms > 8.3).length;
    final over16 = totalMs.where((ms) => ms > 16.0).length;
    String f(double v) => v.toStringAsFixed(2);
    return '| $name | ${buildMs.length} '
        '| ${f(_pct(b, 0.50))} / ${f(_pct(b, 0.95))} / ${f(_pct(b, 0.99))} / ${f(b.isEmpty ? 0 : b.last)} '
        '| ${f(_pct(r, 0.50))} / ${f(_pct(r, 0.95))} / ${f(_pct(r, 0.99))} / ${f(r.isEmpty ? 0 : r.last)} '
        '| $over8 | $over16 |';
  }
}

Future<void> _waitFrame() {
  final c = Completer<void>();
  SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!c.isCompleted) c.complete();
  });
  SchedulerBinding.instance.scheduleForcedFrame();
  return c.future.timeout(const Duration(seconds: 2), onTimeout: () {});
}

Future<void> _pumpFrames(int count, {Duration delay = const Duration(milliseconds: 16)}) async {
  for (var i = 0; i < count; i++) {
    await _waitFrame();
    await Future<void>.delayed(delay);
  }
}

Element get _rootEl => WidgetsBinding.instance.rootElement!;

ScrollPosition? _findTopScrollPosition([Element? root]) {
  ScrollableState? last;
  void visit(Element el) {
    if (el is StatefulElement && el.state is ScrollableState) {
      final s = el.state as ScrollableState;
      final ro = el.renderObject;
      if (ro is RenderBox && ro.attached && ro.hasSize && s.position.axis == Axis.vertical) {
        if (s.position.maxScrollExtent > 0) {
          last = s;
        }
      }
    }
    el.visitChildren(visit);
  }

  (root ?? _rootEl).visitChildren(visit);
  return last?.position;
}

Element? _findElementWhere(bool Function(Widget w) test, [Element? root, bool last = false]) {
  Element? found;
  void visit(Element el) {
    if (!last && found != null) return;
    if (test(el.widget)) {
      final ro = el.renderObject;
      if (ro is! RenderBox || (ro.attached && ro.hasSize)) {
        found = el;
        if (!last) return;
      }
    }
    el.visitChildren(visit);
  }

  (root ?? _rootEl).visitChildren(visit);
  return found;
}

Map<String, dynamic> _buildEmojiLayout(Map<String, dynamic> baseLayout) {
  const sampleEmojis = [
    '😀', '😁', '😂', '🤣', '😃', '😄', '😅', '😆', '😉', '😊',
    '😋', '😎', '😍', '😘', '🥰', '😗', '😙', '😚', '🙂', '🤗',
    '🤩', '🤔', '🤨', '😐', '😑', '😶', '🙄', '😏', '😣', '😥',
    '😮', '🤐', '😯', '😪', '😫', '🥱', '😴', '😌', '😛', '😜',
  ];
  final emojiRows = <List<Map<String, dynamic>>>[
    [
      {'label': '最近', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_recent'}},
      {'label': '笑脸', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_face'}},
      {'label': '手势', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_hand'}},
    ],
  ];
  for (var r = 0; r < 30; r++) {
    emojiRows.add([
      for (var c = 0; c < 8; c++)
        () {
          final e = sampleEmojis[(r * 8 + c) % sampleEmojis.length];
          return {'label': e, 'value': e};
        }(),
    ]);
  }
  emojiRows.add([
    {'label': '符号', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
    {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
    {'label': '空格', 'action': {'type': 'space'}},
  ]);
  final copy = _copyMap(baseLayout);
  copy['layers'] = {
    'symbols_emoji_face': emojiRows,
    'symbols': [
      [
        {'label': '常用', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
      ],
      [
        {'label': '，', 'value': '，'},
        {'label': '。', 'value': '。'},
      ],
      [
        {'label': '表情', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_face'}},
        {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
      ],
    ],
  };
  return copy;
}

Future<void> main(List<String> args) async {
  for (final arg in args) {
    if (arg.startsWith('--out=')) {
      _outPath = arg.substring('--out='.length);
    } else if (arg.startsWith('--user-root=')) {
      _userRoot = arg.substring('--user-root='.length);
    }
  }
  if (_outPath.isNotEmpty) {
    File(_outPath).writeAsStringSync('[perf] main entered (pid=$pid, args=$args)\n', flush: true);
  }
  try {
    if (args.contains('--empty-reference')) {
      await _runEmptyReference();
    } else if (args.contains('--memory-probe')) {
      await _runMemoryProbe();
    } else {
      await _runProfile();
    }
  } catch (e, st) {
    _log('PROFILE BENCHMARK ERROR: $e\n$st');
    await stderr.flush();
    exit(1);
  }
}

int _countRenderObjects() {
  var count = 0;
  void visit(RenderObject ro) {
    count++;
    ro.visitChildren(visit);
  }
  for (final view in WidgetsBinding.instance.renderViews) {
    visit(view);
  }
  return count;
}

void _logFootprintSummary(String label) {
  final res = Process.runSync('/usr/bin/footprint', ['-p', '$pid']);
  final lines = '${res.stdout}'.split('\n');
  final fp = lines.where((l) => l.contains('phys_footprint:')).firstOrNull?.trim() ?? '?';
  final top = lines
      .where((l) => l.contains(' MB ') && !l.contains('TOTAL') && !l.contains('Footprint:'))
      .take(6)
      .map((l) => l.trim().replaceAll(RegExp(r'\s+'), ' '))
      .join(' | ');
  _log('[mem] $label: $fp, renderObjects=${_countRenderObjects()} || $top');
}

void _logFootprint(String label) {
  final res = Process.runSync('/usr/bin/footprint', ['-p', '$pid']);
  final text = '${res.stdout}\n${res.stderr}';
  final cache = PaintingBinding.instance.imageCache;
  final summary = StringBuffer('\n--- FOOTPRINT [$label] (pid=$pid) ---\n');
  summary.writeln(
    'renderObjects=${_countRenderObjects()}, '
    'imageCache: count=${cache.currentSize}/${cache.maximumSize}, '
    'bytes=${(cache.currentSizeBytes / (1024 * 1024)).toStringAsFixed(2)}/'
    '${(cache.maximumSizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB, '
    'live=${cache.liveImageCount}',
  );
  summary.write(text);
  _log(summary.toString());
}

Future<void> _runEmptyReference() async {
  WidgetsFlutterBinding.ensureInitialized();
  final firstFrameDone = Completer<void>();
  SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!firstFrameDone.isCompleted) firstFrameDone.complete();
  });
  runApp(const ColoredBox(color: Color(0xFFFFFFFF)));
  await firstFrameDone.future.timeout(const Duration(seconds: 15));
  await Future<void>.delayed(const Duration(seconds: 2));
  _logFootprint('empty_flutter_window_2s');
  await Future<void>.delayed(const Duration(seconds: 3));
  _logFootprint('empty_flutter_window_5s');
  await stdout.flush();
  exit(0);
}

bool _setOwnProcessVisible(bool visible) {
  final res = Process.runSync('/usr/bin/osascript', [
    '-e',
    'tell application "System Events" to set visible of '
        '(first process whose unix id is $pid) to ${visible ? 'true' : 'false'}',
  ]);
  if (res.exitCode != 0) {
    _log('[mem] osascript visible=$visible failed (${res.exitCode}): ${res.stderr}');
    return false;
  }
  return true;
}

Future<void> _runMemoryProbe() async {
  WidgetsFlutterBinding.ensureInitialized();

  final fixtures = _FixtureData();
  final core = _ProfileCore(fixtures);
  RustLib.initMock(api: core);

  final controller = _ProfileController(core, userRoot: _userRoot);
  _logFootprint('0_after_fixtures_before_runApp');

  final firstFrameDone = Completer<void>();
  SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!firstFrameDone.isCompleted) firstFrameDone.complete();
  });

  runApp(
    KeyTaoApp(
      controller: controller,
      initialOnboarding: const OnboardingDto(completed: true),
    ),
  );
  _setOwnProcessVisible(true);
  WidgetsBinding.instance.handleAppLifecycleStateChanged(
    AppLifecycleState.resumed,
  );

  await firstFrameDone.future.timeout(const Duration(seconds: 15));
  await Future<void>.delayed(const Duration(seconds: 2));
  _logFootprint('1a_after_first_frame_2s');
  await _pumpFrames(12);
  await Future<void>.delayed(const Duration(seconds: 2));
  _logFootprint('1b_after_warmup_12f_2s');

  Future<void> scrollCurrent(int steps) async {
    final pos = _findTopScrollPosition();
    if (pos == null) return;
    final max = pos.maxScrollExtent;
    if (max <= 0) return;
    final half = steps ~/ 2;
    for (var i = 1; i <= half; i++) {
      pos.jumpTo((max * i / half).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
    for (var i = half - 1; i >= 0; i--) {
      pos.jumpTo((max * i / half).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
  }

  // 2. Visit all pages once
  const allPages = [
    AppPage.input,
    AppPage.skin,
    AppPage.market,
    AppPage.library,
    AppPage.ai,
    AppPage.settings,
    AppPage.about,
  ];
  for (final page in allPages) {
    controller.selectPage(page);
    await _pumpFrames(15);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    _logFootprintSummary('2_page_${page.id}');
  }
  await Future<void>.delayed(const Duration(seconds: 2));
  _logFootprint('2_after_all_pages');

  // 3. Scroll theme, keyboard, and market lists once
  controller.selectPage(AppPage.skin);
  await _pumpFrames(15);
  final showAllBtn = _findElementWhere(
    (w) => w is AppButton && w.label.startsWith('显示全部'),
  );
  if (showAllBtn != null) {
    (showAllBtn.widget as AppButton).onPress?.call();
    await _pumpFrames(15);
  }
  await scrollCurrent(30);

  final shellEl = _findElementWhere((w) => w is AppShell);
  if (shellEl != null) {
    unawaited(openKeyboardLibrary(shellEl, controller));
    await _pumpFrames(15);
    await scrollCurrent(30);
    Navigator.of(shellEl).pop();
    await _pumpFrames(10);
  }

  controller.selectPage(AppPage.market);
  await _pumpFrames(15);
  final marketState = MarketState.of(controller);
  for (var p = 0; p < 4 && marketState.hasMore; p++) {
    await marketState.loadMore();
    await _pumpFrames(6);
  }
  await scrollCurrent(40);
  await Future<void>.delayed(const Duration(seconds: 2));
  _logFootprint('3_after_scrolling_lists');

  // 4. Hide window and wait 30s
  final osHid = _setOwnProcessVisible(false);
  WidgetsBinding.instance.handleAppLifecycleStateChanged(
    AppLifecycleState.inactive,
  );
  WidgetsBinding.instance.handleAppLifecycleStateChanged(
    AppLifecycleState.hidden,
  );
  await _pumpFrames(4);
  _log('[mem] hidden (osascript=$osHid), waiting 30s...');
  await Future<void>.delayed(const Duration(seconds: 30));
  _logFootprint('4_hidden_30s');

  // 5. Unhide and visit all pages for 10 full rounds
  if (osHid) _setOwnProcessVisible(true);
  WidgetsBinding.instance.handleAppLifecycleStateChanged(
    AppLifecycleState.inactive,
  );
  WidgetsBinding.instance.handleAppLifecycleStateChanged(
    AppLifecycleState.resumed,
  );
  await _pumpFrames(10);
  for (var round = 1; round <= 10; round++) {
    for (final page in allPages) {
      controller.selectPage(page);
      await _pumpFrames(6);
    }
    if (round == 1 || round == 5 || round == 10) {
      await Future<void>.delayed(const Duration(seconds: 2));
      _logFootprint('5_after_round_$round');
    }
  }

  await stdout.flush();
  exit(0);
}

Future<void> _runProfile() async {
  final startWatch = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();

  final fixtures = _FixtureData();
  final core = _ProfileCore(fixtures);
  RustLib.initMock(api: core);

  final controller = _ProfileController(core, userRoot: _userRoot);
  final firstFrameDone = Completer<FrameTiming>();
  _TimingBucket? activeBucket;

  SchedulerBinding.instance.addTimingsCallback((timings) {
    for (final t in timings) {
      if (!firstFrameDone.isCompleted) {
        firstFrameDone.complete(t);
      }
      activeBucket?.add(t);
    }
  });

  final shellKey = GlobalKey();
  if (_outPath.isNotEmpty) {
    File(_outPath).writeAsStringSync('', flush: true);
  }
  _log('[perf] starting runApp...');
  runApp(
    KeyTaoTheme(
      platform: BridgePlatform.linux,
      scheme: UiColorSchemeDto.light,
      home: AppShell(key: shellKey, controller: controller),
    ),
  );

  _log('[perf] waiting for first frame...');
  final firstTiming = await firstFrameDone.future.timeout(
    const Duration(seconds: 15),
    onTimeout: () => throw StateError('Timed out waiting for first FrameTiming'),
  );
  final firstFrameWallMs = startWatch.elapsedMicroseconds / 1000.0;
  _log('[perf] first frame done in ${firstFrameWallMs.toStringAsFixed(1)}ms');
  final firstBucket = _TimingBucket()..add(firstTiming);

  await _pumpFrames(15);

  final results = <String, _TimingBucket>{
    'first_start (wall=${firstFrameWallMs.toStringAsFixed(1)}ms)': firstBucket,
  };

  Future<void> record(String name, Future<void> Function() body) async {
    _log('[perf] running $name...');
    await _pumpFrames(4);
    final bucket = _TimingBucket();
    activeBucket = bucket;
    try {
      await body();
      await _pumpFrames(4);
    } finally {
      activeBucket = null;
    }
    results[name] = bucket;
    _log('[perf] done $name (frames=${bucket.buildMs.length})');
  }

  Future<void> scrollCurrent(int steps) async {
    final pos = _findTopScrollPosition();
    if (pos == null) return;
    final max = pos.maxScrollExtent;
    if (max <= 0) return;
    final half = steps ~/ 2;
    for (var i = 1; i <= half; i++) {
      pos.jumpTo((max * i / half).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
    for (var i = half - 1; i >= 0; i--) {
      pos.jumpTo((max * i / half).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
  }

  // 1. Scroll scheme library (InputPage)
  controller.selectPage(AppPage.input);
  await _pumpFrames(10);
  await record('scroll_scheme_library', () => scrollCurrent(40));

  // 2. Scroll theme list (SkinPage)
  controller.selectPage(AppPage.skin);
  await _pumpFrames(20);
  // Expand "显示全部" if present
  final showAllBtn = _findElementWhere(
    (w) => w is AppButton && w.label.startsWith('显示全部'),
  );
  if (showAllBtn != null) {
    (showAllBtn.widget as AppButton).onPress?.call();
    await _pumpFrames(15);
  }
  await record('scroll_theme_list', () => scrollCurrent(40));

  // 3. Scroll keyboard list (KeyboardLibraryPage)
  unawaited(openKeyboardLibrary(shellKey.currentContext!, controller));
  await _pumpFrames(15);
  await record('scroll_keyboard_list', () => scrollCurrent(40));
  Navigator.of(shellKey.currentContext!).pop();
  await _pumpFrames(8);

  // 4. Scroll market (200 items)
  controller.selectPage(AppPage.market);
  await _pumpFrames(15);
  final marketState = MarketState.of(controller);
  for (var p = 0; p < 4 && marketState.hasMore; p++) {
    await marketState.loadMore();
    await _pumpFrames(6);
  }
  await record('scroll_market_200', () => scrollCurrent(60));

  // 5. Scroll own words (20,000 rows)
  controller.selectPage(AppPage.library);
  await _pumpFrames(8);
  unawaited(openUserWords(shellKey.currentContext!, controller, schemeKey: 'keytao'));
  await _pumpFrames(15);
  await record('scroll_user_words_20k', () => scrollCurrent(60));
  Navigator.of(shellKey.currentContext!).pop();
  await _pumpFrames(8);

  // 6. Scroll emoji/symbol page of MobileKeyboardPreview
  final baseLayout = (fixtures.library['keyboards'] as List).first['layout']
      as Map<String, dynamic>;
  final emojiLayout = _buildEmojiLayout(baseLayout);
  final previewTheme = controller.resolveCandidatePanelPreview(
    colorScheme: UiColorSchemeDto.light,
    accentColor: '#3B73D9',
    fontSize: 17,
    systemDark: false,
  );
  final emojiDialogKey = GlobalKey();
  unawaited(
    showAppDialog<void>(
      shellKey.currentContext!,
      builder: (_) => DialogPane(
        key: emojiDialogKey,
        title: 'Emoji/Symbol Preview',
        child: SizedBox(
          width: 390,
          height: 300,
          child: MobileKeyboardPreview(
            theme: previewTheme,
            schemeName: '键道6',
            layerName: 'symbols_emoji_face',
            layoutOverride: emojiLayout,
            showToolbar: true,
            fullHeight: true,
            recentEntries: const ['😀', '😂', '😍', '👍'],
          ),
        ),
      ),
    ),
  );
  await _pumpFrames(10);
  await record('scroll_emoji_symbol_preview', () async {
    final pos = _findTopScrollPosition(emojiDialogKey.currentContext as Element?);
    if (pos == null) return;
    final max = pos.maxScrollExtent;
    for (var i = 1; i <= 25; i++) {
      pos.jumpTo((max * i / 25).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
    for (var i = 24; i >= 0; i--) {
      pos.jumpTo((max * i / 25).clamp(0.0, pos.maxScrollExtent));
      await _waitFrame();
    }
  });
  Navigator.of(shellKey.currentContext!).pop();
  await _pumpFrames(8);

  // 7. Open and close dialogs
  controller.selectPage(AppPage.input);
  await _pumpFrames(6);
  await record('dialogs_open_close', () async {
    for (var i = 0; i < 6; i++) {
      if (i.isEven) {
        unawaited(showAppSearch(shellKey.currentContext!, controller));
      } else {
        unawaited(showAccountDialog(shellKey.currentContext!, controller));
      }
      await _pumpFrames(6);
      Navigator.of(shellKey.currentContext!).pop();
      await _pumpFrames(6);
    }
  });

  // 8. Change pages 20 times
  const cycle = [
    AppPage.skin,
    AppPage.market,
    AppPage.library,
    AppPage.ai,
    AppPage.settings,
    AppPage.about,
    AppPage.input,
  ];
  await record('page_changes_20x', () async {
    for (var i = 0; i < 20; i++) {
      controller.selectPage(cycle[i % cycle.length]);
      await _pumpFrames(8);
    }
  });

  // 9. Edit a theme colour by dragging in ThemeEditorPage
  controller.selectPage(AppPage.skin);
  await _pumpFrames(8);
  unawaited(showThemeEditorDialog(shellKey.currentContext!, controller: controller));
  await _pumpFrames(15);
  await record('edit_theme_color_drag', () async {
    final colorTrigger = _findElementWhere(
      (w) => w is ThemeColorSwatch,
      null,
      true,
    );
    if (colorTrigger != null) {
      final ro = colorTrigger.renderObject as RenderBox?;
      if (ro != null && ro.attached && ro.hasSize) {
        final center = ro.localToGlobal(ro.size.center(Offset.zero));
        GestureBinding.instance.handlePointerEvent(
          PointerDownEvent(position: center, pointer: 1),
        );
        GestureBinding.instance.handlePointerEvent(
          PointerUpEvent(position: center, pointer: 1),
        );
        await _pumpFrames(10);
        final picker = _findElementWhere(
          (w) => w is Semantics && w.properties.label == '饱和度与亮度',
          null,
          true,
        );
        if (picker != null) {
          final pRo = picker.renderObject as RenderBox?;
          if (pRo != null && pRo.attached && pRo.hasSize) {
            final start = pRo.localToGlobal(
              Offset(pRo.size.width * 0.2, pRo.size.height * 0.25),
            );
            GestureBinding.instance.handlePointerEvent(
              PointerDownEvent(position: start, pointer: 2),
            );
            for (var s = 1; s <= 20; s++) {
              final pt = pRo.localToGlobal(
                Offset(
                  pRo.size.width * (0.2 + 0.6 * (s / 20)),
                  pRo.size.height * (0.25 + 0.5 * ((s % 5) / 5)),
                ),
              );
              GestureBinding.instance.handlePointerEvent(
                PointerMoveEvent(position: pt, pointer: 2),
              );
              await _waitFrame();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            GestureBinding.instance.handlePointerEvent(
              PointerUpEvent(
                position: pRo.localToGlobal(
                  Offset(pRo.size.width * 0.8, pRo.size.height * 0.25),
                ),
                pointer: 2,
              ),
            );
            await _pumpFrames(6);
          }
        }
        Navigator.of(shellKey.currentContext!).pop();
        await _pumpFrames(4);
      }
    }
  });
  Navigator.of(shellKey.currentContext!).pop();
  await _pumpFrames(6);

  final out = StringBuffer('\n=== PROFILE PERF BEGIN ===\n');
  out.writeln(
    '| Scenario | Frames | Build p50/p95/p99/max (ms) | Raster p50/p95/p99/max (ms) | >8.3ms | >16ms |',
  );
  out.writeln('|---|---:|---|---|---:|---:|');
  for (final e in results.entries) {
    out.writeln(e.value.toRow(e.key));
  }
  out.writeln('=== PROFILE PERF END ===\n');
  _log(out.toString());
  stdout.writeln(out.toString());
  await stdout.flush();
  exit(0);
}
