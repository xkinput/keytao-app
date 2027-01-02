import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Slider;
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase_scenes.dart';
import 'package:keytao/src/ui/features/ai/showcase_specs.dart';
import 'package:keytao/src/ui/features/input/scheme_filters.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/library/learning_page.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_editor_page.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/schema_logo.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import '../keyboard_fixture.dart';
import '../skin_fixture.dart';
import 'shots.dart';

final _outRoot =
    Platform.environment['README_SHOTS_DIR'] ?? '../target/readme-shots';

final _only = (Platform.environment['README_ONLY'] ?? '')
    .split(',')
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toSet();

bool _shouldRun(String name) => _only.isEmpty || _only.contains(name);

final _userRoot = (Directory('/tmp/keytao-readme-shots')..createSync()).path;
final _logoPath = File('assets/logo.png').absolute.path;
const _boundaryKey = ValueKey('readme-capture');

const _sampleTryOutText = '今天下午三点开会，记得带上材料。';
const _samplePhoneTryOutText = '明天上午十点开会';
const _sampleAiInput = '明天开会改到下午三点，麻烦提前把材料发我看下';
const _sampleAiPolish = '明天的会改到下午三点了，麻烦提前把材料发给我看一下。';

const _learningSentence = [
  ('夜色', 'yese'),
  ('落下', 'llxs'),
  ('来', 'lh'),
  ('时', 'ek'),
  ('，', ''),
  ('桌前', 'flqm'),
  ('只', 'fko'),
  ('剩下', 'erxs'),
  ('屏幕', 'pgmj'),
  ('的', 'd'),
  ('光', 'gx'),
  ('和', 'h'),
  ('键盘', 'jmpf'),
  ('轻微', 'qgww'),
  ('的', 'd'),
  ('回声', 'hberi'),
  ('。', ''),
];

// Real 键道6 (keytao-v1.4.10.zip, schema v2.2, page_size 6, default schema
// options with topup_hint=true -> ⎵) candidate states captured from librime
// 1.19.0 (vendor/librime/macos-universal) against .agent-runs/readme/keytao6-cdn/data
// layered over general Rime files with a fresh empty user directory.
// Full capture: .agent-runs/readme/keytao6-candidates.json.
const _keytaoPreviewPreedit = 'f';
const _keytaoPreviewCandidates = <({String text, String comment})>[
  (text: '这', comment: '⎵'),
  (text: '之', comment: ''),
  (text: '支', comment: ''),
  (text: '只能', comment: '~a'),
  (text: '服从', comment: '~c'),
  (text: '中国', comment: '~g'),
];

const _keytaoHeroPreedit = 'jv';
const _keytaoHeroCandidates = <({String text, String comment})>[
  (text: '今天', comment: ''),
  (text: '计划', comment: '~a'),
  (text: '基本', comment: '~i'),
  (text: '出来', comment: '~o'),
  (text: '价格', comment: '~u'),
  (text: '出现', comment: '~v'),
];

const _learningCandidatesByPrefix = <String, List<Map<String, String>>>{
  'y': [
    {'label': '1', 'text': '一', 'comment': '⎵'},
    {'label': '2', 'text': '意', 'comment': ''},
    {'label': '3', 'text': '疫', 'comment': ''},
    {'label': '4', 'text': '已经', 'comment': '~a'},
    {'label': '5', 'text': '因此', 'comment': '~c'},
    {'label': '6', 'text': '一个', 'comment': '~i'},
  ],
  'ye': [
    {'label': '1', 'text': '也', 'comment': '⎵'},
    {'label': '2', 'text': '耶', 'comment': ''},
    {'label': '3', 'text': '原上草', 'comment': '~c'},
    {'label': '4', 'text': '以上的', 'comment': '~d'},
    {'label': '5', 'text': '硬生生', 'comment': '~e'},
    {'label': '6', 'text': '一生中', 'comment': '~f'},
  ],
  'yes': [
    {'label': '1', 'text': '野叟', 'comment': '~d'},
    {'label': '2', 'text': '夜色', 'comment': '~e'},
    {'label': '3', 'text': '液塞', 'comment': '~h'},
    {'label': '4', 'text': '耶稣', 'comment': '~j'},
    {'label': '5', 'text': '也似', 'comment': '~k'},
    {'label': '6', 'text': '原始森林', 'comment': '~l'},
  ],
  'yese': [
    {'label': '1', 'text': '夜色', 'comment': ''},
  ],
  'l': [
    {'label': '1', 'text': '了', 'comment': '⎵'},
    {'label': '2', 'text': '啦', 'comment': ''},
    {'label': '3', 'text': '例如', 'comment': '~a'},
    {'label': '4', 'text': '两个', 'comment': '~i'},
    {'label': '5', 'text': '林', 'comment': '~b'},
    {'label': '6', 'text': '聊', 'comment': '~c'},
  ],
  'lk': [
    {'label': '1', 'text': '里', 'comment': '⎵'},
    {'label': '2', 'text': '铝扣板', 'comment': '~b'},
    {'label': '3', 'text': '零库存', 'comment': '~c'},
    {'label': '4', 'text': '里看到', 'comment': '~d'},
    {'label': '5', 'text': '流口水', 'comment': '~e'},
    {'label': '6', 'text': '李开复', 'comment': '~f'},
  ],
  'll': [
    {'label': '1', 'text': '落', 'comment': '⎵'},
    {'label': '2', 'text': '咯', 'comment': ''},
    {'label': '3', 'text': '流量包', 'comment': '~b'},
    {'label': '4', 'text': '拉拉队', 'comment': '~d'},
    {'label': '5', 'text': '理论上', 'comment': '~e'},
    {'label': '6', 'text': '理论值', 'comment': '~f'},
  ],
  'llx': [
    {'label': '1', 'text': '伦理学', 'comment': '⎵'},
    {'label': '2', 'text': '滤芯', 'comment': '~b'},
    {'label': '3', 'text': '落萧', 'comment': '~c'},
    {'label': '4', 'text': '绿鞋', 'comment': '~d'},
    {'label': '5', 'text': '绿安', 'comment': '~f'},
    {'label': '6', 'text': '旅行', 'comment': '~g'},
  ],
  'llxs': [
    {'label': '1', 'text': '落下', 'comment': ''},
    {'label': '2', 'text': '落霞', 'comment': '~i'},
  ],
  'lh': [
    {'label': '1', 'text': '来', 'comment': '⎵'},
    {'label': '2', 'text': '六合彩', 'comment': '~c'},
    {'label': '3', 'text': '绿化带', 'comment': '~d'},
    {'label': '4', 'text': '老和尚', 'comment': '~e'},
    {'label': '5', 'text': '蓝孩纸', 'comment': '~f'},
    {'label': '6', 'text': '联合国', 'comment': '~g'},
  ],
  'e': [
    {'label': '1', 'text': '是', 'comment': '⎵'},
    {'label': '2', 'text': '识', 'comment': ''},
    {'label': '3', 'text': '实', 'comment': ''},
    {'label': '4', 'text': '生活', 'comment': '~a'},
    {'label': '5', 'text': '上次', 'comment': '~c'},
    {'label': '6', 'text': '时候', 'comment': '~i'},
  ],
  'ek': [
    {'label': '1', 'text': '时', 'comment': '⎵'},
    {'label': '2', 'text': '氏', 'comment': ''},
    {'label': '3', 'text': '视', 'comment': ''},
    {'label': '4', 'text': '时刻表', 'comment': '~b'},
    {'label': '5', 'text': '刷卡单', 'comment': '~d'},
    {'label': '6', 'text': '事实', 'comment': '~e'},
  ],
  'f': [
    {'label': '1', 'text': '这', 'comment': '⎵'},
    {'label': '2', 'text': '之', 'comment': ''},
    {'label': '3', 'text': '支', 'comment': ''},
    {'label': '4', 'text': '只能', 'comment': '~a'},
    {'label': '5', 'text': '服从', 'comment': '~c'},
    {'label': '6', 'text': '中国', 'comment': '~g'},
  ],
  'fl': [
    {'label': '1', 'text': '桌', 'comment': '⎵'},
    {'label': '2', 'text': '菲律宾', 'comment': '~b'},
    {'label': '3', 'text': '这里错', 'comment': '~c'},
    {'label': '4', 'text': '直流电', 'comment': '~d'},
    {'label': '5', 'text': '法律上', 'comment': '~e'},
    {'label': '6', 'text': '分类法', 'comment': '~f'},
  ],
  'flq': [
    {'label': '1', 'text': '专利权', 'comment': '⎵'},
    {'label': '2', 'text': '酌情', 'comment': '~g'},
    {'label': '3', 'text': '卓宅', 'comment': '~h'},
    {'label': '4', 'text': '佛珠', 'comment': '~j'},
    {'label': '5', 'text': '浊气', 'comment': '~k'},
    {'label': '6', 'text': '桌前', 'comment': '~m'},
  ],
  'flqm': [
    {'label': '1', 'text': '桌前', 'comment': ''},
  ],
};

const _sampleAdoption = <String, dynamic>{
  'today': {
    'wordCommits': 1386,
    'spaceWordCommits': 1180,
    'tabWordCommits': 94,
    'aiShownCount': 268,
    'aiAcceptedCount': 112,
    'aiAcceptedTabCount': 94,
    'aiAcceptedSpaceCount': 18,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 9,
    'aiCorrectionAcceptedCount': 6,
    'adoptionRate': 112 / 268,
    'correctionAdoptionRate': 6 / 9,
    'aiContributionRate': 112 / 1386,
  },
  'month': {
    'wordCommits': 31204,
    'spaceWordCommits': 26918,
    'tabWordCommits': 1873,
    'aiShownCount': 5842,
    'aiAcceptedCount': 2266,
    'aiAcceptedTabCount': 1873,
    'aiAcceptedSpaceCount': 393,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 130,
    'aiCorrectionAcceptedCount': 80,
    'adoptionRate': 2266 / 5842,
    'correctionAdoptionRate': 80 / 130,
    'aiContributionRate': 2266 / 31204,
  },
  'total': {
    'wordCommits': 126540,
    'spaceWordCommits': 108722,
    'tabWordCommits': 7514,
    'aiShownCount': 24310,
    'aiAcceptedCount': 9086,
    'aiAcceptedTabCount': 7514,
    'aiAcceptedSpaceCount': 1572,
    'aiAcceptedOtherCount': 0,
    'aiCorrectionShownCount': 485,
    'aiCorrectionAcceptedCount': 290,
    'adoptionRate': 9086 / 24310,
    'correctionAdoptionRate': 290 / 485,
    'aiContributionRate': 9086 / 126540,
  },
};

// What macOS takes from the font lists of 远山 and 荧屏.
const _serif = 'Readme Songti';
const _mono = 'Readme Menlo';

/// A font collection that starts with the face [index]: a test loads only the first.
Future<ByteData> _face(String path, int index) async {
  final bytes = ByteData.sublistView(await File(path).readAsBytes());
  bytes.setUint32(12, bytes.getUint32(12 + 4 * index));
  return bytes;
}

class _ReadmeCore extends SkinCore {
  _ReadmeCore({String initialTheme = 'keytao.blank'}) {
    current = initialTheme;
    final standard = this.find('keytao.blank');
    for (final look in const ['light', 'dark']) {
      final key = standard.looks[look]['mobile']['keyboard']['key'] as Map;
      key['fontScale'] = 1.0;
      key['pressEffectColor'] = standard.looks[look]['ui']['accentColor'];
      standard.looks[look]['mobile']['keyboard']['backgroundTextureColor'] = {
        'red': look == 'dark' ? 238 : 22,
        'green': look == 'dark' ? 242 : 29,
        'blue': look == 'dark' ? 252 : 46,
        'alpha': 36,
      };
    }
  }

  String _learningPreedit = '';

  @override
  Map<String, dynamic> resolve(Map<String, dynamic> source, bool dark) {
    final look = super.resolve(source, dark);
    final font = look['font'] as Map;
    final family = font['effectiveFamily'] as String?;
    font['effectiveFamily'] = switch (family) {
      null => '.AppleSystemUIFont',
      _ when family.contains('Songti SC') => _serif,
      _ when family.contains('Menlo') => _mono,
      _ => family,
    };
    return look;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final named = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreLearningRuntimeInfo:
        return Future.value(
          jsonEncode({
            'activeSchemaId': 'keytao',
            'activeSchemaName': '键道6',
            'schemas': const [
              {'id': 'keytao', 'name': '键道6'},
              {'id': 'xmjd', 'name': '星猫键道·顶功'},
              {'id': 'txjx', 'name': '天行键'},
              {'id': 'rime_ice', 'name': '雾凇拼音'},
            ],
          }),
        );
      case #crateApiCorePlanLearningSentence:
        return Future.value(
          jsonEncode({
            'schemaId': 'keytao',
            'schemaName': '键道6',
            'segments': [
              for (final (text, code) in _learningSentence)
                {
                  'text': text,
                  'learnable': code.isNotEmpty,
                  'primaryCode': code,
                  'codes': [if (code.isNotEmpty) code],
                  'isPhrase': text.length > 1,
                  'missing': false,
                },
            ],
          }),
        );
      case #crateApiCoreLearningResetSession:
        _learningPreedit = '';
        return Future.value(
          jsonEncode({
            'available': true,
            'preedit': '',
            'candidates': const <Object>[],
          }),
        );
      case #crateApiCoreLearningCloseSession:
        _learningPreedit = '';
        return Future<void>.value();
      case #crateApiCoreLearningProcessKey:
        final keycode = named[#keycode] as int? ?? 0;
        if (keycode == 0xff08) {
          if (_learningPreedit.isNotEmpty) {
            _learningPreedit = _learningPreedit.substring(
              0,
              _learningPreedit.length - 1,
            );
          }
        } else if (keycode >= 32 && keycode < 127) {
          _learningPreedit += String.fromCharCode(keycode);
        }
        final candidates =
            _learningCandidatesByPrefix[_learningPreedit] ??
            const <Map<String, String>>[];
        return Future.value(
          jsonEncode({
            'available': true,
            'preedit': _learningPreedit,
            'candidates': candidates,
          }),
        );
    }
    return super.noSuchMethod(invocation);
  }
}

class _ReadmeController extends SkinController with KeyboardCalls {
  _ReadmeController(
    super.platform,
    super.core, {
    bool signedIn = true,
    bool withAi = false,
  }) : super(userRoot: _userRoot) {
    versions = ComponentVersionsDto(
      appVersion: '4.0.0',
      librimeVersion: '1.19.0',
      openccVersion: '1.4.2',
      dataDir: defaultDir,
    );
    logSettings = RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: '~/Library/keytao/log',
      files: [
        for (final (name, size) in const [
          ('keytao-runtime.log', 24),
          ('keytao-ime.log', 8),
        ])
          RuntimeLogFileInfoDto(name: name, size: BigInt.from(size * 1024)),
      ],
      fileCount: 2,
      totalBytes: BigInt.from(32 * 1024),
    );
    candidatePageSize = 6;
    candidatePreviewPageSize = 6;
    candidatePreviewPreedit = _keytaoPreviewPreedit;
    candidatePreviewCandidates = _keytaoPreviewCandidates;
    activeSchemaLogoPath = _logoPath;
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: 'v1.4.10',
        active: true,
        hasPackageZip: true,
        supportsUserWords: true,
        logoPath: _logoPath,
      ),
      const InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '20261207',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'txjx',
        version: '20260710',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-flypy',
        source: 'local',
        displayName: '小鹤双拼',
        active: false,
        hasPackageZip: true,
      ),
      const InstalledPackageDto(
        schemeKey: 'local-git-moran',
        source: 'git',
        displayName: '魔然',
        version: '2026.11.02',
        active: false,
        hasPackageZip: true,
        git: GitSchemeConfigDto(
          repoUrl: 'https://github.com/rimeinn/rime-moran',
          mode: 'release',
        ),
      ),
    ];
    isolatedPackages = [
      for (final (key, name, sId, sName) in const [
        ('keytao', '键道6', 'keytao', '键道6'),
        ('xmjd', '星猫键道·顶功', 'xmjd', '星猫键道·顶功'),
        ('txjx', '天行键', 'txjx', '天行键'),
        ('local-flypy', '小鹤双拼', 'double_pinyin_flypy', '小鹤双拼'),
        ('local-git-moran', '魔然', 'moran', '魔然'),
        ('rime_ice', '雾凇拼音', 'rime_ice', '雾凇拼音'),
      ])
        IsolatedPackageDto(
          packageKey: key,
          displayName: name,
          active: key == 'keytao',
          ready: true,
          schemas: [SchemaDto(id: sId, name: sName)],
        ),
    ];
    const notInstalledAddon = AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      englishAvailable: false,
    );
    for (final slot in rimeAddons.values) {
      slot.status = notInstalledAddon;
    }
    addon = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '54a4a0728941',
      englishAvailable: true,
    );
    wanxiang = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: 'v18.4.3',
      variant: 'base',
      englishAvailable: false,
    );
    rimeAddons['rime_ice']!
      ..latestVersion = '2026.06.30'
      ..status = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.06.30',
        englishAvailable: false,
      );
    systemFonts = [
      for (final (display, family) in const [
        ('苹方-简', 'PingFang SC'),
        ('黑体-简', 'Heiti SC'),
        ('宋体-简', 'Songti SC'),
        ('楷体-简', 'Kaiti SC'),
        ('圆体-简', 'Yuanti SC'),
        ('冬青黑体', 'Hiragino Sans GB'),
        ('霞鹜文楷', 'LXGW WenKai'),
        ('思源黑体', 'Noto Sans CJK SC'),
      ])
        SystemFontFamilyDto(
          family: family,
          displayName: display,
          weights: const ['regular', 'medium', 'semibold', 'bold'],
        ),
    ];
    for (final keyboard in keyboards) {
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      if (keyboard.id == 'keytao.keytao26') {
        layout['description'] = '键道 26 键与分号键盘布局，含助记与常用编辑滑键';
        layout['recommendedSchemas'] = const ['keytao', 'xmjd6', 'txjx'];
      }
      documents[keyboard.id] = jsonEncode({
        ...layout,
        'asciiRows': layout['rows'],
        ...keyboardLayers,
      });
      for (final variant in keyboard.variants) {
        final vLayout =
            jsonDecode(variant.previewLayoutJson) as Map<String, dynamic>;
        documents[variant.id] = jsonEncode({
          ...vLayout,
          'asciiRows': vLayout['rows'],
          ...keyboardLayers,
        });
      }
    }
    if (signedIn) {
      accountUser = const AccountUserDto(
        id: 1,
        nickname: '键友',
        email: 'user@example.invalid',
      );
    }
    if (withAi) {
      cloudPredictionSettings = const CloudPredictionSettingsDto(
        enabled: true,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 650,
        digitSelect: false,
        contextChars: 48,
      );
      aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'ACTIVE',
          'tier': 'pro',
          'planName': '专业版 Pro',
          'expiresAt': '2027-06-18T00:00:00Z',
          'daysRemaining': 172,
          'canClaimTrial': false,
          'isUnlimited': false,
          'trialDays': 3,
          'trialPredictTotal': 300,
          'trialTransformTotal': 20,
          'plans': const [],
          'channels': const {'redeemCode': true},
          'adoption': _sampleAdoption,
          'usage': {
            'remaining': {
              'dailyPredict': 932,
              'dailyTransform': 112,
              'monthlyPredict': 19158,
              'monthlyTransform': 1684,
            },
            'limits': {
              'dailyPredict': 1200,
              'dailyTransform': 130,
              'monthlyPredict': 25000,
              'monthlyTransform': 2000,
            },
            'bonus': {'predict': 0, 'transform': 0},
          },
        }),
      );
    }
  }

  @override
  BridgeInfo get info => BridgeInfo(
    platform: super.info.platform,
    appVersion: '4.0.0',
    userRoot: super.info.userRoot,
  );

  @override
  List<SchemeUpdateDto> get visibleSchemeUpdates => const [];

  @override
  bool shouldFetchRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    bool? addonInstalled,
  }) => false;

  @override
  Future<void> refreshAiEntitlement() async {}

  @override
  Future<AiTransformOutcome> runAiTransform({
    required String text,
    required bool translate,
    String style = 'natural',
    String targetLang = 'en',
  }) async => const AiTransformOutcome(result: _sampleAiPolish);
}

void _installChannelMocks(WidgetTester tester) {
  const window = MethodChannel('ink.rea.keytao/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (
    call,
  ) async {
    if (call.method == 'resolveSystemFontFamily') {
      return (call.arguments as Map)['family'];
    }
    if (call.method == 'checkImeAccessibilityStatus') {
      return const {
        'installed': true,
        'trusted': true,
        'effective': true,
        'needsRestart': false,
      };
    }
    return null;
  });
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      window,
      null,
    ),
  );
}

Future<void> _settle(WidgetTester tester, [int steps = 10]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _precacheCommonImages(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.runAsync(() async {
    final context = tester.element(find.byType(SizedBox));
    await Future.wait([
      precacheImage(const AssetImage(logoAsset), context),
      precacheImage(FileImage(File(_logoPath)), context),
    ]);
    for (final id in themeBackgroundPresets.keys) {
      final image = themeBackgroundImage(_userRoot, id)!;
      if (context.mounted) {
        await precacheImage(image, context);
      }
      if (context.mounted) {
        await precacheImage(ResizeImage(image, width: 320), context);
      }
    }
  });
}

Future<Uint8List> _capturePngBytes(
  WidgetTester tester, {
  required double pixelRatio,
  Key key = _boundaryKey,
}) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  return (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    image.dispose();
    return data.buffer.asUint8List();
  }))!;
}

void _writePng(String relativePath, Uint8List bytes) {
  final file = File('$_outRoot/$relativePath');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes, flush: true);
}

int _fnv1a64(Uint8List bytes) {
  var hash = 0xcbf29ce484222325;
  for (var i = 0; i < bytes.length; i += 4) {
    hash ^= bytes[i];
    hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
  }
  return hash;
}

Future<void> _mountApp(
  WidgetTester tester, {
  required _ReadmeController controller,
  required Size logicalSize,
  required double pixelRatio,
  required Brightness brightness,
  AppPage page = AppPage.input,
  Widget? home,
}) async {
  debugDefaultTargetPlatformOverride = controller.isMobile
      ? TargetPlatform.iOS
      : TargetPlatform.macOS;
  tester.view
    ..devicePixelRatio = pixelRatio
    ..physicalSize = Size(
      logicalSize.width * pixelRatio,
      logicalSize.height * pixelRatio,
    );
  tester.platformDispatcher
    ..platformBrightnessTestValue = brightness
    ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: false,
    );
  await tester.pumpWidget(const SizedBox());
  rootBundle.clear();
  await _precacheCommonImages(tester);
  controller.activePage = page;
  await tester.pumpWidget(
    RepaintBoundary(
      key: _boundaryKey,
      child: KeyTaoTheme(
        platform: controller.info.platform,
        scheme: brightness == Brightness.dark
            ? UiColorSchemeDto.dark
            : UiColorSchemeDto.light,
        home: home ?? AppShell(controller: controller),
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _cleanupWidgetTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 5));
  debugDefaultTargetPlatformOverride = null;
}

Future<void> _captureAppStill(
  WidgetTester tester, {
  required String name,
  required Brightness brightness,
  required BridgePlatform platform,
  required Size logicalSize,
  required double pixelRatio,
  required AppPage page,
  String? initialTheme,
  bool withAi = false,
  void Function(_ReadmeController c)? prepare,
  Future<void> Function(_ReadmeController c)? afterOpen,
}) async {
  final core = _ReadmeCore(
    initialTheme:
        initialTheme ??
        (platform == BridgePlatform.ios
            ? 'keytao.liquid-glass'
            : 'keytao.macos'),
  );
  RustLib.initMock(api: core);
  final controller = _ReadmeController(platform, core, withAi: withAi);
  prepare?.call(controller);
  try {
    await _mountApp(
      tester,
      controller: controller,
      logicalSize: logicalSize,
      pixelRatio: pixelRatio,
      brightness: brightness,
      page: page,
    );
    await afterOpen?.call(controller);
    FocusManager.instance.primaryFocus?.unfocus();
    await _settle(tester, 6);
    expect(tester.takeException(), isNull, reason: '$name ${brightness.name}');
    final bytes = await _capturePngBytes(tester, pixelRatio: pixelRatio);
    _writePng('stills/$name-${brightness.name}.png', bytes);
    await _cleanupWidgetTree(tester);
  } finally {
    controller.dispose();
    RustLib.dispose();
  }
}

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    // macOS draws U+23B5 (⎵, keytao6 v1.4.10 topup_hint) from Apple Symbols as a
    // system fallback. Register Apple Symbols into the last macOS/iOS fallback
    // family BEFORE loadShotFonts() so every route (including pushed subpages)
    // resolves ⎵ cleanly in comment colour; no color emoji appear in this test.
    final symbolFallback = FontLoader('Apple Color Emoji');
    symbolFallback.addFont(
      File(
        '/System/Library/Fonts/Apple Symbols.ttf',
      ).readAsBytes().then(ByteData.sublistView),
    );
    await symbolFallback.load();
    const songti = '/System/Library/Fonts/Supplemental/Songti.ttc';
    await (FontLoader(_serif)
          ..addFont(_face(songti, 6))
          ..addFont(_face(songti, 1)))
        .load();
    await (FontLoader(_mono)..addFont(_face('/System/Library/Fonts/Menlo.ttc', 0)))
        .load();
    await loadShotFonts();
    final backgroundsLink = Link('$_userRoot/theme-backgrounds');
    if (backgroundsLink.existsSync()) backgroundsLink.deleteSync();
    backgroundsLink.createSync(
      Directory('../crates/keytao-theme/backgrounds').absolute.path,
    );
    Directory(_outRoot).createSync(recursive: true);
  });

  group('readme stills', () {
    for (final brightness in Brightness.values) {
      testWidgets('desktop, library & learning (${brightness.name})', (
        tester,
      ) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 1. desktop (1280x800, 2x)
        await _captureAppStill(
          tester,
          name: 'desktop',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.input,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('workbench-trial-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, _sampleTryOutText);
              await _settle(tester, 4);
            }
          },
        );

        // 2. library (1280x800, 2x)
        await _captureAppStill(
          tester,
          name: 'library',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.input,
          afterOpen: (_) async {
            final scrollable = tester.state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(PageScaffold).hitTestable(),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            final filters = find.byType(SchemeFilters);
            if (filters.evaluate().isNotEmpty) {
              final top = tester.getTopLeft(filters).dy;
              final target = (scrollable.position.pixels + top - 128).clamp(
                0.0,
                scrollable.position.maxScrollExtent,
              );
              scrollable.position.jumpTo(target);
              await _settle(tester, 6);
            }
          },
        );

        // 3. learning (1280x800, 2x) — in the middle of a sentence, next key marked
        await _captureAppStill(
          tester,
          name: 'learning',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.library,
          afterOpen: (c) async {
            final ctx = tester.element(find.byType(PageScaffold).last);
            unawaited(showLearningPage(ctx, controller: c));
            await _settle(tester, 8);
            // Type first four words ("夜色" yese, "落下" llxs, "来" lh, "时" ek)
            // plus "flq" of "桌前" (flqm) so the page sits mid-sentence with real
            // keytao6 candidates (highlighting "6 桌前 ~m" in green) and next keys
            // M -> F -> K -> O -> E lit on the keyboard.
            for (final ch in 'yesellxslhekflq'.split('')) {
              await tester.tap(find.byKey(ValueKey('learning-key-$ch')));
              await tester.pump(const Duration(milliseconds: 50));
            }
            await _settle(tester, 6);
          },
        );
      }, skip: !shotsEnabled || !_shouldRun('stills'));

      testWidgets('phone, keyboard & candidate (${brightness.name})', (
        tester,
      ) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 4. phone (390x844, 3x)
        await _captureAppStill(
          tester,
          name: 'phone',
          brightness: brightness,
          platform: BridgePlatform.ios,
          logicalSize: const Size(390, 844),
          pixelRatio: 3,
          page: AppPage.input,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('workbench-trial-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, _samplePhoneTryOutText);
              await _settle(tester, 4);
            }
          },
        );

        // 5. keyboard alone (390 wide, 3x)
        {
          final core = _ReadmeCore();
          RustLib.initMock(api: core);
          final c = _ReadmeController(BridgePlatform.ios, core);
          try {
            const scale = 3.0;
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            tester.view
              ..devicePixelRatio = scale
              ..physicalSize = const Size(420 * scale, 480 * scale);
            tester.platformDispatcher
              ..platformBrightnessTestValue = brightness
              ..accessibilityFeaturesTestValue =
                  const FakeAccessibilityFeatures(disableAnimations: false);
            await _precacheCommonImages(tester);
            final theme = core.resolve(
              core.find('keytao.liquid-glass').source,
              brightness == Brightness.dark,
            );
            await tester.pumpWidget(
              KeyTaoTheme(
                platform: BridgePlatform.ios,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: ColoredBox(
                  color: const Color(0x00000000),
                  child: Center(
                    child: RepaintBoundary(
                      key: _boundaryKey,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          width: 390,
                          child: CandidatePanelPreview(
                            userRoot: _userRoot,
                            fontCatalog: SystemFontCatalog.forController(c),
                            theme: theme,
                            orientation: PanelOrientationDto.horizontal,
                            showPreedit: false,
                            candidateCount: 6,
                            candidates: c.candidatePreviewCandidates,
                            keyboard: true,
                            showKeyboardCandidates: true,
                            editorPreview: true,
                            keyboardSettings: c.androidSettings,
                            spaceVoiceAvailable: false,
                            keyboardSchemeName: '键道6',
                            keyboardLogo: SchemaLogo(controller: c, size: 28),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await _settle(tester, 6);
            expect(tester.takeException(), isNull);
            final bytes = await _capturePngBytes(tester, pixelRatio: scale);
            _writePng('stills/keyboard-${brightness.name}.png', bytes);
            await _cleanupWidgetTree(tester);
          } finally {
            c.dispose();
            RustLib.dispose();
          }
        }

        // 6. candidate alone (content size, 3x) with generous shadow padding and
        // distinct candidates so the Hero does not repeat the in-page preview.
        {
          final core = _ReadmeCore();
          RustLib.initMock(api: core);
          final c = _ReadmeController(BridgePlatform.macOs, core);
          try {
            const scale = 3.0;
            debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
            tester.view
              ..devicePixelRatio = scale
              ..physicalSize = const Size(900 * scale, 260 * scale);
            tester.platformDispatcher
              ..platformBrightnessTestValue = brightness
              ..accessibilityFeaturesTestValue =
                  const FakeAccessibilityFeatures(disableAnimations: false);
            await _precacheCommonImages(tester);
            final theme = core.resolve(
              core.find('keytao.macos').source,
              brightness == Brightness.dark,
            );
            await tester.pumpWidget(
              KeyTaoTheme(
                platform: BridgePlatform.macOs,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: ColoredBox(
                  color: const Color(0x00000000),
                  child: Center(
                    child: RepaintBoundary(
                      key: _boundaryKey,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(36, 26, 36, 48),
                        child: UnconstrainedBox(
                          child: CandidatePanelPreview(
                            userRoot: _userRoot,
                            fontCatalog: SystemFontCatalog.forController(c),
                            theme: theme,
                            orientation: PanelOrientationDto.horizontal,
                            maxPanelWidth: 680,
                            showPreedit: true,
                            preedit: _keytaoHeroPreedit,
                            candidateCount: 6,
                            candidates: _keytaoHeroCandidates,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await _settle(tester, 6);
            expect(tester.takeException(), isNull);
            final bytes = await _capturePngBytes(tester, pixelRatio: scale);
            _writePng('stills/candidate-${brightness.name}.png', bytes);
            await _cleanupWidgetTree(tester);
          } finally {
            c.dispose();
            RustLib.dispose();
          }
        }
      }, skip: !shotsEnabled || !_shouldRun('stills'));

      testWidgets('skin, editors & ai (${brightness.name})', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        _installChannelMocks(tester);

        // 7. skin (1280x800, 2x) — 晴空 active, so both previews show a picture theme.
        await _captureAppStill(
          tester,
          name: 'skin',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          initialTheme: 'keytao.sky',
          prepare: (c) => openSkin(c, SkinTab.theme),
        );

        // 8. editor-desktop (1280x800, 2x) — colourful theme (蜜桃) with a full
        // category (动效与特效) open.
        await _captureAppStill(
          tester,
          name: 'editor-desktop',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          initialTheme: 'keytao.peach',
          prepare: (c) => openSkin(c, SkinTab.theme),
          afterOpen: (_) async {
            await tester.tap(find.bySemanticsLabel('编辑主题').last);
            await _settle(tester, 8);
            final mobileBtn = find.text('移动端');
            if (mobileBtn.evaluate().isNotEmpty) {
              await tester.tap(mobileBtn.last, warnIfMissed: false);
              await _settle(tester, 8);
            }
            if (brightness == Brightness.dark) {
              final darkBtn = find.text('深色');
              if (darkBtn.evaluate().isNotEmpty) {
                await tester.tap(darkBtn.last, warnIfMissed: false);
                await _settle(tester, 8);
              }
            }
            final motionCategory = find.text('动效与特效');
            if (motionCategory.evaluate().isNotEmpty) {
              await tester.tap(motionCategory.last, warnIfMissed: false);
              await _settle(tester, 6);
            }
          },
        );

        // 8b. the same editor for the candidate panel of computers
        await _captureAppStill(
          tester,
          name: 'editor-candidate',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          initialTheme: 'keytao.flow',
          prepare: (c) => openSkin(c, SkinTab.theme),
          afterOpen: (_) async {
            await tester.tap(find.bySemanticsLabel('编辑主题').last);
            await _settle(tester, 8);
            await tester.tap(find.text('PC').last, warnIfMissed: false);
            await _settle(tester, 8);
            if (brightness == Brightness.dark) {
              await tester.tap(find.text('深色').last, warnIfMissed: false);
              await _settle(tester, 8);
            }
            await tester.tap(find.text('候选').last, warnIfMissed: false);
            await _settle(tester, 6);
          },
        );

        // 9. editor-phone (390x844, 3x)
        await _captureAppStill(
          tester,
          name: 'editor-phone',
          brightness: brightness,
          platform: BridgePlatform.ios,
          logicalSize: const Size(390, 844),
          pixelRatio: 3,
          page: AppPage.skin,
          prepare: (c) {
            c.core.phone = true;
            openSkin(c, SkinTab.theme);
          },
          afterOpen: (_) async {
            await tester.tap(find.bySemanticsLabel('编辑主题').last);
            await _settle(tester, 8);
            if (brightness == Brightness.dark) {
              final darkBtn = find.text('深色');
              if (darkBtn.evaluate().isNotEmpty) {
                await tester.tap(darkBtn.last, warnIfMissed: false);
                await _settle(tester, 8);
              }
            }
          },
        );

        // 10. layout-editor (1280x800, 2x) — one key selected
        await _captureAppStill(
          tester,
          name: 'layout-editor',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.skin,
          prepare: (c) => openSkin(c, SkinTab.keyboard),
          afterOpen: (c) async {
            final ctx = tester.element(find.byType(PageScaffold).last);
            unawaited(
              openKeyboardEditor(ctx, c, id: 'keytao.keytao26#semicolon'),
            );
            await _settle(tester, 8);
            final keyTarget = find.byKey(
              const ValueKey('keyboard-editable-key-1-1'),
            );
            if (keyTarget.evaluate().isNotEmpty) {
              await tester.tap(keyTarget.first);
              await _settle(tester, 6);
            }
          },
        );

        // 11. ai (1280x800, 2x)
        await _captureAppStill(
          tester,
          name: 'ai',
          brightness: brightness,
          platform: BridgePlatform.macOs,
          logicalSize: const Size(1280, 800),
          pixelRatio: 2,
          page: AppPage.ai,
          withAi: true,
          afterOpen: (_) async {
            final input = find.byKey(const ValueKey('ai-workbench-input'));
            if (input.evaluate().isNotEmpty) {
              await tester.enterText(input, _sampleAiInput);
              await _settle(tester, 4);
              await tester.tap(
                find.byKey(const ValueKey('ai-workbench-submit')),
              );
              await _settle(tester, 8);
            }
          },
        );
      }, skip: !shotsEnabled || !_shouldRun('stills'));
    }
  });

  group('readme hero', () {
    for (final brightness in Brightness.values) {
      testWidgets('compose hero (${brightness.name})', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        _installChannelMocks(tester);

        final dark = brightness == Brightness.dark;
        final mode = brightness.name;
        final desktopBytes = File(
          '$_outRoot/stills/desktop-$mode.png',
        ).readAsBytesSync();
        final phoneBytes = File(
          '$_outRoot/stills/phone-$mode.png',
        ).readAsBytesSync();
        final candidateBytes = File(
          '$_outRoot/stills/candidate-$mode.png',
        ).readAsBytesSync();
        final logoBytes = File(_logoPath).readAsBytesSync();

        const logical = Size(1140, 720);
        const scale = 2.0; // 2280 x 1440 exact
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view
          ..devicePixelRatio = scale
          ..physicalSize = Size(logical.width * scale, logical.height * scale);
        tester.platformDispatcher.platformBrightnessTestValue = brightness;

        final desktopImg = MemoryImage(desktopBytes);
        final phoneImg = MemoryImage(phoneBytes);
        final candidateImg = MemoryImage(candidateBytes);
        final logoImg = MemoryImage(logoBytes);

        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          final ctx = tester.element(find.byType(SizedBox));
          await Future.wait([
            precacheImage(desktopImg, ctx),
            precacheImage(phoneImg, ctx),
            precacheImage(candidateImg, ctx),
            precacheImage(logoImg, ctx),
          ]);
        });

        await tester.pumpWidget(
          RepaintBoundary(
            key: _boundaryKey,
            child: KeyTaoTheme(
              platform: BridgePlatform.macOs,
              scheme: dark ? UiColorSchemeDto.dark : UiColorSchemeDto.light,
              home: _HeroStage(
                dark: dark,
                logo: logoImg,
                desktop: desktopImg,
                phone: phoneImg,
                candidate: candidateImg,
              ),
            ),
          ),
        );
        await _settle(tester, 4);
        expect(tester.takeException(), isNull);
        final bytes = await _capturePngBytes(tester, pixelRatio: scale);
        _writePng(
          dark ? 'hero/showcase-dark.png' : 'hero/showcase.png',
          bytes,
        );
        await _cleanupWidgetTree(tester);
      }, skip: !shotsEnabled || !_shouldRun('hero'));
    }
  });

  group('readme animations', () {
    // 1. press-effects: keyboard fills ~600 of 720 px across real themes (light & dark)
    testWidgets('press-effects animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _ReadmeCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.ios, core);
      try {
        const size = Size(720, 444);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        const combos = [
          (
            themeId: 'keytao.blank',
            themeName: '留白',
            dark: false,
            body: 'swing',
            bodyLabel: '摇摆',
            overlay: 'pixels',
            overlayLabel: '像素',
            neighbors: 'lightWave',
            neighborsLabel: '光浪',
            accent: '#2563EB',
          ),
          (
            themeId: 'keytao.peach',
            themeName: '蜜桃',
            dark: false,
            body: 'shine',
            bodyLabel: '扫光',
            overlay: 'hearts',
            overlayLabel: '爱心',
            neighbors: 'domino',
            neighborsLabel: '多米诺',
            accent: '#DB2777',
          ),
          (
            themeId: 'keytao.flow',
            themeName: '流光',
            dark: true,
            body: 'glow',
            bodyLabel: '光晕',
            overlay: 'firework',
            overlayLabel: '烟花',
            neighbors: 'rainbowWave',
            neighborsLabel: '彩虹浪',
            accent: '#FBBF24',
          ),
          (
            themeId: 'keytao.leaves',
            themeName: '叶影',
            dark: false,
            body: 'lift',
            bodyLabel: '上浮',
            overlay: 'petals',
            overlayLabel: '花瓣',
            neighbors: 'avoid',
            neighborsLabel: '避让',
            accent: '#EC4899',
          ),
          (
            themeId: 'keytao.flow',
            themeName: '流光',
            dark: true,
            body: 'bounce',
            bodyLabel: '回弹',
            overlay: 'snow',
            overlayLabel: '雪花',
            neighbors: 'lightWave',
            neighborsLabel: '光浪',
            accent: '#BAE6FD',
          ),
          (
            themeId: 'keytao.peach',
            themeName: '蜜桃',
            dark: true,
            body: 'jelly',
            bodyLabel: '果冻',
            overlay: 'lanterns',
            overlayLabel: '灯笼',
            neighbors: 'shake',
            neighborsLabel: '晃动',
            accent: '#F87171',
          ),
        ];

        // Real 键道6 keystroke sequence j-m-d-z-i ("键道") from
        // .agent-runs/readme/keytao6-candidates.json (librime 1.19.0, keytao
        // v1.4.10, default schema options with topup_hint=true -> ⎵).
        const strokes = [
          (
            key: (1, 6), // j
            candidates: [
              (text: '就', comment: '⎵'),
              (text: '及', comment: ''),
              (text: '鸡', comment: ''),
              (text: '继续', comment: '~a'),
              (text: '结果', comment: '~i'),
              (text: '进', comment: '~b'),
            ],
          ),
          (
            key: (2, 7), // m
            candidates: [
              (text: '间', comment: '⎵'),
              (text: '出毛病', comment: '~b'),
              (text: '健美操', comment: '~c'),
              (text: '长明灯', comment: '~d'),
              (text: '触摸式', comment: '~e'),
              (text: '加盟费', comment: '~f'),
            ],
          ),
          (
            key: (1, 2), // d
            candidates: [
              (text: '长明灯', comment: '⎵'),
              (text: '加盟店', comment: '~a'),
              (text: '舰队', comment: '~b'),
              (text: '剪掉', comment: '~c'),
              (text: '间谍', comment: '~d'),
              (text: '兼得', comment: '~e'),
            ],
          ),
          (
            key: (2, 1), // z
            candidates: [
              (text: '见到', comment: ''),
              (text: '鸡毛掸子', comment: '~a'),
              (text: '键道', comment: '~i'),
              (text: '剪刀', comment: '~o'),
              (text: '尖刀', comment: '~ia'),
              (text: '剑道', comment: '~io'),
            ],
          ),
          (
            key: (0, 7), // i
            candidates: [
              (text: '键道', comment: ''),
              (text: '尖刀', comment: '~a'),
              (text: '剑道', comment: '~o'),
              (text: '捡到', comment: '~v'),
            ],
          ),
        ];

        final state = ValueNotifier<_PressDemoState>(
          _PressDemoState(
            comboIndex: 0,
            themeName: combos[0].themeName,
            dark: combos[0].dark,
            bodyLabel: combos[0].bodyLabel,
            overlayLabel: combos[0].overlayLabel,
            neighborsLabel: combos[0].neighborsLabel,
            accent: combos[0].accent,
            theme: _themeWithPressFx(
              core,
              themeId: combos[0].themeId,
              dark: combos[0].dark,
              body: combos[0].body,
              overlay: combos[0].overlay,
              neighbors: combos[0].neighbors,
              accent: combos[0].accent,
            ),
            candidates: strokes[0].candidates,
            demoNonce: 0,
            focusedKey: strokes[0].key,
          ),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            scheme: UiColorSchemeDto.light,
            home: RepaintBoundary(
              key: _boundaryKey,
              child: ValueListenableBuilder<_PressDemoState>(
                valueListenable: state,
                builder: (context, s, _) => _PressFxStage(
                  key: ValueKey(s.comboIndex),
                  controller: c,
                  state: s,
                  comboCount: combos.length,
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 4);

        const step = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/press-effects');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;
        var nonce = 0;

        Future<void> captureFrame() async {
          final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
          hashes.add(_fnv1a64(bytes));
          final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
          File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
          frameIndex++;
        }

        for (var ci = 0; ci < combos.length; ci++) {
          final combo = combos[ci];
          final theme = _themeWithPressFx(
            core,
            themeId: combo.themeId,
            dark: combo.dark,
            body: combo.body,
            overlay: combo.overlay,
            neighbors: combo.neighbors,
            accent: combo.accent,
          );
          _PressDemoState demoState(int si, int nonce) => _PressDemoState(
            comboIndex: ci,
            themeName: combo.themeName,
            dark: combo.dark,
            bodyLabel: combo.bodyLabel,
            overlayLabel: combo.overlayLabel,
            neighborsLabel: combo.neighborsLabel,
            accent: combo.accent,
            theme: theme,
            candidates: strokes[si].candidates,
            demoNonce: nonce,
            focusedKey: strokes[si].key,
          );
          // A fresh stage without any effect; its pictures decode outside the clock
          // of the test, in several steps.
          state.value = demoState(0, 0);
          for (var i = 0; i < 10; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 40)),
            );
            await tester.pump(step);
          }
          for (var si = 0; si < strokes.length; si++) {
            nonce++;
            state.value = demoState(si, nonce);
            await tester.pump();
            final ticks = si == strokes.length - 1 ? 16 : 8;
            for (var t = 0; t < ticks; t++) {
              await tester.pump(step);
              await captureFrame();
            }
          }
        }

        expect(tester.takeException(), isNull);
        // ignore: avoid_print
        print(
          'press-effects: captured $frameIndex frames, ${hashes.length} distinct',
        );
        expect(hashes.length, greaterThan(60));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('press-effects'));

    // 2. theme-editing: record the REAL ThemeEditorPage with a pointer dot driving
    // real controls (强调色, 圆角, 按键圆角, 按键底色, switch to PC, 背景图).
    testWidgets('theme-editing animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _ReadmeCore(initialTheme: 'keytao.blank');
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.macOs, core);
      final pointer = ValueNotifier<_PointerState>(const _PointerState());
      addTearDown(pointer.dispose);
      try {
        const size = Size(980, 660);
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        await tester.pumpWidget(
          RepaintBoundary(
            key: _boundaryKey,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: _PointerOverlay(
                pointer: pointer,
                child: SizedBox(
                  width: size.width,
                  height: size.height,
                  child: ColoredBox(
                    color: const Color(0xFFF3F6FB),
                    child: KeyTaoTheme(
                      platform: BridgePlatform.macOs,
                      scheme: UiColorSchemeDto.light,
                      home: ThemeEditorPage(controller: c),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 8);

        // Pictures decode outside the clock of the test.
        Future<void> loadPictures() => tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 150)),
        );
        await tester.tap(find.text('PC').last, warnIfMissed: false);
        await _settle(tester, 4);
        await loadPictures();

        // Start on 移动端 -> 全局与按键 so all key controls are right in view.
        await tester.tap(find.text('移动端').last, warnIfMissed: false);
        await _settle(tester, 8);
        await tester.tap(find.text('全局与按键').last, warnIfMissed: false);
        await _settle(tester, 6);

        const step = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/theme-editing');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;

        Future<void> capture({int count = 1}) async {
          for (var i = 0; i < count; i++) {
            await tester.pump(step);
            final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
            hashes.add(_fnv1a64(bytes));
            final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
            File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
            frameIndex++;
          }
        }

        Future<void> glideTo(Offset target, {int frames = 8}) async {
          final start = pointer.value.pos ?? target + const Offset(40, 30);
          for (var i = 1; i <= frames; i++) {
            final t = _smoothstep(i / frames);
            pointer.value = _PointerState(
              pos: Offset.lerp(start, target, t),
              pressed: false,
            );
            await capture();
          }
        }

        Future<void> clickFinder(Finder finder, {int hold = 2}) async {
          final center = tester.getCenter(finder);
          await glideTo(center, frames: 7);
          pointer.value = _PointerState(pos: center, pressed: true);
          await capture(count: 2);
          await tester.tap(finder, warnIfMissed: false);
          await tester.pump(step);
          await loadPictures();
          pointer.value = _PointerState(pos: center, pressed: false);
          await capture(count: hold);
        }

        Future<void> pickRealColor(String label, String hex) async {
          final tile = find.text(label).last;
          await clickFinder(tile, hold: 4);
          final input = find.descendant(
            of: find.byKey(const ValueKey('theme-color-popup')),
            matching: find.byType(EditableText),
          );
          await tester.enterText(input, hex);
          await tester.pump(step);
          await capture(count: 4);
          await clickFinder(find.text('应用').last, hold: 6);
        }

        Future<void> dragSlider(String label, double endFraction) async {
          final slider = find.descendant(
            of: sliderOf(label),
            matching: find.byType(Slider),
          );
          final box = tester.getRect(slider);
          final trackLeft = box.left + 12;
          final trackWidth = box.width - 24;
          final startPos = Offset(trackLeft + trackWidth * 0.35, box.center.dy);
          final endPos = Offset(
            trackLeft + trackWidth * endFraction,
            box.center.dy,
          );
          await glideTo(startPos, frames: 7);
          pointer.value = _PointerState(pos: startPos, pressed: true);
          final gesture = await tester.startGesture(startPos);
          await capture(count: 2);
          const steps = 10;
          for (var i = 1; i <= steps; i++) {
            final t = _smoothstep(i / steps);
            final next = Offset.lerp(startPos, endPos, t)!;
            await gesture.moveTo(next);
            pointer.value = _PointerState(pos: next, pressed: true);
            await capture();
          }
          await gesture.up();
          pointer.value = _PointerState(pos: endPos, pressed: false);
          await capture(count: 5);
        }

        // Initial resting frames
        await capture(count: 6);

        // Step 1: Change 强调色 -> bright rose #DB2777
        await pickRealColor('强调色', '#DB2777');

        // Step 2: Drag 圆角 & 按键圆角 far so both keyboard keys & PC panel round visibly
        await dragSlider('圆角', 0.92);
        await dragSlider('按键圆角', 0.90);

        // Step 3: Change 按键底色 -> warm blush #FCE7F3FF
        await pickRealColor('按键底色', '#FCE7F3FF');

        // Step 4: Switch to PC — candidate panel immediately shares the rose accent & big radius
        // and 背景与材质 is already the active PC category.
        await clickFinder(find.text('PC').last, hold: 10);

        // Step 5: Set a background picture in 背景与材质
        await clickFinder(find.text('晴空候选框（浅色）').last, hold: 12);
        await clickFinder(find.text('远山候选框（浅色）').last, hold: 14);

        pointer.value = const _PointerState();
        await capture(count: 6);

        expect(tester.takeException(), isNull);
        // ignore: avoid_print
        print(
          'theme-editing: captured $frameIndex frames, ${hashes.length} distinct',
        );
        expect(hashes.length, greaterThan(60));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('theme-editing'));

    // 3. ai: clean 4 large words on left (联想, 纠错, 边输边译, 润色), real ShowcaseDemoScene on right
    testWidgets('ai animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _ReadmeCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.ios, core, withAi: true);
      try {
        const size = Size(720, 428);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        final allMobile = showcaseFeaturesFor(BridgePlatform.ios);
        ShowcaseFeatureSpec pick(ShowcaseDemoKind kind) =>
            allMobile.firstWhere((f) => f.demo == kind);

        final sequence = [
          (label: '联想', spec: pick(ShowcaseDemoKind.mobilePredict)),
          (label: '纠错', spec: pick(ShowcaseDemoKind.mobileCorrection)),
          (label: '边输边译', spec: pick(ShowcaseDemoKind.mobileLiveTranslate)),
          (label: '润色', spec: pick(ShowcaseDemoKind.mobileTransform)),
        ];

        final resolvedTheme = core.resolve(
          core.find('keytao.liquid-glass').source,
          false,
        );

        final state = ValueNotifier<_AiAnimState>(
          const _AiAnimState(featureIndex: 0, step: 0, progress: 0),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            scheme: UiColorSchemeDto.light,
            home: RepaintBoundary(
              key: _boundaryKey,
              child: ValueListenableBuilder<_AiAnimState>(
                valueListenable: state,
                builder: (context, s, _) => _AiShowcaseStage(
                  controller: c,
                  sequence: sequence,
                  state: s,
                  resolvedTheme: resolvedTheme,
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 4);

        const stepDuration = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/ai');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;
        const stepFrames = [10, 12, 14, 14];

        for (var fi = 0; fi < sequence.length; fi++) {
          for (var si = 0; si < 4; si++) {
            final count = stepFrames[si];
            for (var k = 0; k < count; k++) {
              state.value = _AiAnimState(
                featureIndex: fi,
                step: si,
                progress: (k + 1) / count,
              );
              await tester.pump(stepDuration);
              final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
              hashes.add(_fnv1a64(bytes));
              final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
              File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
              frameIndex++;
            }
          }
        }

        expect(tester.takeException(), isNull);
        // ignore: avoid_print
        print('ai: captured $frameIndex frames, ${hashes.length} distinct');
        expect(hashes.length, greaterThan(80));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('ai'));

    // 4. learning: record the REAL LearningPage typing words, hitting one wrong
    // key with its red hint ("按键偏了，请按 L"), recovering, and finishing words.
    testWidgets('learning animation frames', (tester) async {
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      _installChannelMocks(tester);

      final core = _ReadmeCore();
      RustLib.initMock(api: core);
      final c = _ReadmeController(BridgePlatform.macOs, core);
      try {
        const size = Size(980, 710);
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        tester.view
          ..devicePixelRatio = 1.0
          ..physicalSize = size;
        tester.platformDispatcher
          ..platformBrightnessTestValue = Brightness.light
          ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
            disableAnimations: false,
          );
        await _precacheCommonImages(tester);

        await tester.pumpWidget(
          RepaintBoundary(
            key: _boundaryKey,
            child: SizedBox(
              width: size.width,
              height: size.height,
              child: ColoredBox(
                color: const Color(0xFFF3F6FB),
                child: KeyTaoTheme(
                  platform: BridgePlatform.macOs,
                  scheme: UiColorSchemeDto.light,
                  home: LearningPage(controller: c),
                ),
              ),
            ),
          ),
        );
        await _settle(tester, 8);

        const step = Duration(milliseconds: 40); // 25 fps
        final outDir = Directory('$_outRoot/demo/learning');
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
        outDir.createSync(recursive: true);

        final hashes = <int>{};
        var frameIndex = 0;

        var wrongKeyFrameCount = 0;

        Future<void> capture({int count = 1, Duration pumpStep = step}) async {
          for (var i = 0; i < count; i++) {
            await tester.pump(pumpStep);
            if (find.textContaining('按键偏了').evaluate().isNotEmpty) {
              wrongKeyFrameCount++;
            }
            final bytes = await _capturePngBytes(tester, pixelRatio: 1.0);
            hashes.add(_fnv1a64(bytes));
            final name = 'frame_${frameIndex.toString().padLeft(4, '0')}.png';
            File('${outDir.path}/$name').writeAsBytesSync(bytes, flush: true);
            frameIndex++;
          }
        }

        Future<void> pressKey(String ch, {int afterFrames = 10}) async {
          await tester.tap(find.byKey(ValueKey('learning-key-$ch')));
          await capture(count: afterFrames);
        }

        // Hold initial state (word 1 "夜色" yese ready): 0.40 s
        await capture(count: 10);

        // Word 1 "夜色" (y, e, s, e) ~0.4 s/key -> completes word 1
        await pressKey('y', afterFrames: 10);
        await pressKey('e', afterFrames: 10);
        await pressKey('s', afterFrames: 10);
        await pressKey('e', afterFrames: 12);

        // Word 2 "落下" (l, l, x, s): press l, then ONE wrong key k held ~1.0 s
        // (24 frames x 12ms widget time < 360ms flash timer keeps the real red
        // key and "按键偏了，请按 L" message visible for ~1s in the 25fps GIF).
        await pressKey('l', afterFrames: 10);
        await tester.tap(find.byKey(const ValueKey('learning-key-k')));
        await capture(
          count: 24,
          pumpStep: const Duration(milliseconds: 12),
        );
        await capture(
          count: 1,
          pumpStep: const Duration(milliseconds: 90),
        );
        // Recover with l, x, s -> completes word 2
        await pressKey('l', afterFrames: 10);
        await pressKey('x', afterFrames: 10);
        await pressKey('s', afterFrames: 12);

        // Word 3 "来" (l, h) -> completes word 3
        await pressKey('l', afterFrames: 10);
        await pressKey('h', afterFrames: 12);

        // Word 4 "时" (e, k) -> completes word 4
        await pressKey('e', afterFrames: 10);
        await pressKey('k', afterFrames: 12);

        // Word 5 "桌前" (f, l, q, m) -> ends on a finished word (209 frames = 8.36 s)
        await pressKey('f', afterFrames: 10);
        await pressKey('l', afterFrames: 10);
        await pressKey('q', afterFrames: 10);
        await pressKey('m', afterFrames: 16);

        expect(tester.takeException(), isNull);
        expect(wrongKeyFrameCount, inInclusiveRange(22, 26));
        // ignore: avoid_print
        print(
          'learning: captured $frameIndex frames (${(frameIndex / 25).toStringAsFixed(2)}s), '
          '${hashes.length} distinct, wrongKeyFrames=$wrongKeyFrameCount',
        );
        expect(hashes.length, greaterThan(20));
        await _cleanupWidgetTree(tester);
      } finally {
        c.dispose();
        RustLib.dispose();
      }
    }, skip: !shotsEnabled || !_shouldRun('learning'));
  });
}

Map<String, dynamic> _themeWithPressFx(
  SkinCore core, {
  required String themeId,
  required bool dark,
  required String body,
  required String overlay,
  required String neighbors,
  required String accent,
}) {
  final src =
      jsonDecode(jsonEncode(core.find(themeId).source)) as Map<String, dynamic>;
  final resolved = core.resolve(src, dark);
  final key = ((resolved['mobile'] as Map)['keyboard'] as Map)['key'] as Map;
  key['pressEffect'] = body;
  key['pressOverlay'] = overlay;
  key['pressNeighbors'] = neighbors;
  key['pressDuration'] = 200;
  key['pressEffectColor'] = _hexRgba(accent);
  return resolved;
}

Map<String, int> _hexRgba(String hex) {
  final v = int.parse(hex.substring(1).padRight(8, 'F'), radix: 16);
  return {
    'red': (v >> 24) & 255,
    'green': (v >> 16) & 255,
    'blue': (v >> 8) & 255,
    'alpha': v & 255,
  };
}

double _smoothstep(double t) => t * t * (3 - 2 * t);

// ---------------------------------------------------------------------------
// Hero composition (1140 x 720 logical -> 2280 x 1440 @ 2x)
// ---------------------------------------------------------------------------

class _HeroStage extends StatelessWidget {
  const _HeroStage({
    required this.dark,
    required this.logo,
    required this.desktop,
    required this.phone,
    required this.candidate,
  });

  final bool dark;
  final ImageProvider logo;
  final ImageProvider desktop;
  final ImageProvider phone;
  final ImageProvider candidate;

  @override
  Widget build(BuildContext context) {
    final bgTop = dark ? const Color(0xFF0D1321) : const Color(0xFFF2F6FC);
    final bgMid = dark ? const Color(0xFF131D31) : const Color(0xFFE7EFFA);
    final bgBot = dark ? const Color(0xFF0E1626) : const Color(0xFFEDF2FA);
    final titleColor = dark ? const Color(0xFFF3F6FC) : const Color(0xFF0F172A);
    final subtitleColor = dark
        ? const Color(0xFF9FB0CB)
        : const Color(0xFF475569);
    final frameBorder = dark
        ? const Color(0x38CBD5E1)
        : const Color(0x280F172A);
    final shadowColor = dark
        ? const Color(0xA6000000)
        : const Color(0x260F172A);
    final glowColor = dark
        ? const Color(0x223B82F6)
        : const Color(0x1E2563EB);

    return Container(
      width: 1140,
      height: 720,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [bgTop, bgMid, bgBot],
          stops: const [0, 0.52, 1],
        ),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 160,
            top: -120,
            width: 680,
            height: 680,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [glowColor, glowColor.withValues(alpha: 0)],
                ),
              ),
            ),
          ),
          Positioned(
            right: -60,
            bottom: -140,
            width: 520,
            height: 520,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    (dark
                        ? const Color(0x1E0EA5E9)
                        : const Color(0x180284C7)),
                    const Color(0x00000000),
                  ],
                ),
              ),
            ),
          ),

          // Header wordmark (readable at 840 px GitHub width, no version number).
          Positioned(
            left: 48,
            top: 28,
            right: 48,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: [
                      BoxShadow(
                        color: shadowColor,
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Image(
                      image: logo,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'KeyTao 输入法',
                      style: TextStyle(
                        fontSize: 38,
                        height: 1.12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.4,
                        color: titleColor,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '一套输入法，五个系统',
                      style: TextStyle(
                        fontSize: 19,
                        height: 1.25,
                        fontWeight: FontWeight.w500,
                        color: subtitleColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Main desktop window raised slightly so the floating candidate panel
          // hangs cleanly at the lower edge without covering the sidebar account row.
          Positioned(
            left: 48,
            top: 116,
            width: 824,
            height: 515,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: frameBorder, width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: shadowColor,
                    blurRadius: 42,
                    offset: const Offset(0, 20),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(15),
                child: Image(
                  image: desktop,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
          ),

          // Phone overlapping the desktop window on the right.
          Positioned(
            right: 44,
            top: 96,
            width: 266,
            height: 576,
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: dark
                    ? const Color(0xFF1E2635)
                    : const Color(0xFFFFFFFF),
                borderRadius: BorderRadius.circular(32),
                border: Border.all(color: frameBorder, width: 1.4),
                boxShadow: [
                  BoxShadow(
                    color: shadowColor,
                    blurRadius: 44,
                    offset: const Offset(-6, 22),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(26),
                child: Image(
                  image: phone,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ),
          ),

          // Candidate panel hanging below the desktop window's bottom edge:
          // visible card spans x=155..786 (46 px clear of 日志/键友 and 44 px
          // clear of the phone's left edge at x=830).
          Positioned(
            left: 114,
            bottom: -18,
            height: 158,
            child: Image(
              image: candidate,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.high,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pointer overlay for real ThemeEditorPage animation
// ---------------------------------------------------------------------------

class _PointerState {
  const _PointerState({this.pos, this.pressed = false});
  final Offset? pos;
  final bool pressed;
}

class _PointerOverlay extends StatelessWidget {
  const _PointerOverlay({required this.pointer, required this.child});
  final ValueNotifier<_PointerState> pointer;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      child,
      ValueListenableBuilder<_PointerState>(
        valueListenable: pointer,
        builder: (_, p, _) {
          final pos = p.pos;
          if (pos == null) return const SizedBox.shrink();
          final r = p.pressed ? 11.0 : 14.0;
          return Positioned(
            left: pos.dx - r,
            top: pos.dy - r,
            child: IgnorePointer(
              child: Container(
                width: r * 2,
                height: r * 2,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: p.pressed
                      ? const Color(0xCCDB2777)
                      : const Color(0xAA0F172A),
                  border: Border.all(
                    color: const Color(0xFFFFFFFF),
                    width: 2.5,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x55000000),
                      blurRadius: 8,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    ],
  );
}

// ---------------------------------------------------------------------------
// Animation 1: Press effects stage (720 x 444, keyboard ~600 px wide)
// ---------------------------------------------------------------------------

class _PressDemoState {
  const _PressDemoState({
    required this.comboIndex,
    required this.themeName,
    required this.dark,
    required this.bodyLabel,
    required this.overlayLabel,
    required this.neighborsLabel,
    required this.accent,
    required this.theme,
    required this.candidates,
    required this.demoNonce,
    required this.focusedKey,
  });

  final int comboIndex;
  final String themeName;
  final bool dark;
  final String bodyLabel;
  final String overlayLabel;
  final String neighborsLabel;
  final String accent;
  final Map<String, dynamic> theme;
  final List<({String text, String comment})> candidates;
  final int demoNonce;
  final (int, int) focusedKey;
}

class _PressFxStage extends StatelessWidget {
  const _PressFxStage({
    super.key,
    required this.controller,
    required this.state,
    required this.comboCount,
  });

  final _ReadmeController controller;
  final _PressDemoState state;
  final int comboCount;

  @override
  Widget build(BuildContext context) {
    final accent = Color(
      int.parse(state.accent.substring(1), radix: 16) | 0xFF000000,
    );
    final dark = state.dark;
    final cardBg = dark ? const Color(0xFF0F172A) : const Color(0xFFF4F7FC);
    final chipBg = dark ? const Color(0xFF1E293B) : const Color(0xFFFFFFFF);
    final mutedText = dark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final dotInactive = dark
        ? const Color(0xFF334155)
        : const Color(0xFFCBD5E1);

    return Container(
      width: 720,
      height: 444,
      color: cardBg,
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
      child: Column(
          children: [
            Row(
              children: [
                _fxChip('键帽', state.bodyLabel, accent, chipBg, mutedText),
                const SizedBox(width: 7),
                _fxChip('叠加', state.overlayLabel, accent, chipBg, mutedText),
                const SizedBox(width: 7),
                _fxChip('邻键', state.neighborsLabel, accent, chipBg, mutedText),
                const SizedBox(width: 10),
                Text(
                  state.themeName,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: mutedText,
                  ),
                ),
                const Spacer(),
                Row(
                  spacing: 6,
                  children: [
                    for (var i = 0; i < comboCount; i++)
                      Container(
                        width: i == state.comboIndex ? 18 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: i == state.comboIndex ? accent : dotInactive,
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Center(
                child: SizedBox(
                  width: 604,
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: Container(
                      width: 390,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        boxShadow: [
                          BoxShadow(
                            color: dark
                                ? const Color(0x66000000)
                                : const Color(0x220F172A),
                            blurRadius: 24,
                            offset: const Offset(0, 10),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: MediaQuery(
                          data: MediaQuery.of(context).copyWith(
                            size: const Size(390, 844),
                            disableAnimations: false,
                          ),
                          child: CandidatePanelPreview(
                            userRoot: _userRoot,
                            fontCatalog: SystemFontCatalog.forController(
                              controller,
                            ),
                            theme: state.theme,
                            orientation: PanelOrientationDto.horizontal,
                            showPreedit: false,
                            candidateCount: 6,
                            candidates: state.candidates,
                            keyboard: true,
                            showKeyboardCandidates: true,
                            editorPreview: true,
                            pressFxDemoNonce: state.demoNonce,
                            focusedPreviewKey: state.focusedKey,
                            keyboardSettings: controller.androidSettings,
                            spaceVoiceAvailable: false,
                            keyboardSchemeName: '键道6',
                            keyboardLogo: SchemaLogo(
                              controller: controller,
                              size: 28,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
  }

  Widget _fxChip(
    String label,
    String value,
    Color accent,
    Color bg,
    Color muted,
  ) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: accent.withValues(alpha: 0.35)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: muted,
          ),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: accent,
          ),
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------------------
// Animation 3: AI four functions stage (720 x 428) — only 4 large words on left
// ---------------------------------------------------------------------------

class _AiAnimState {
  const _AiAnimState({
    required this.featureIndex,
    required this.step,
    required this.progress,
  });

  final int featureIndex;
  final int step;
  final double progress;
}

class _AiShowcaseStage extends StatelessWidget {
  const _AiShowcaseStage({
    required this.controller,
    required this.sequence,
    required this.state,
    required this.resolvedTheme,
  });

  final _ReadmeController controller;
  final List<({String label, ShowcaseFeatureSpec spec})> sequence;
  final _AiAnimState state;
  final Map<String, dynamic> resolvedTheme;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tokens = ShowcaseThemeTokens.fromResolved(
      resolvedTheme,
      palette: palette,
      userRoot: _userRoot,
    );
    final active = sequence[state.featureIndex];

    return Container(
      width: 720,
      height: 428,
      color: const Color(0xFFF4F7FC),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Row(
          spacing: 20,
          children: [
            // Left: only four large, crisp words (联想, 纠错, 边输边译, 润色)
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  for (var i = 0; i < sequence.length; i++)
                    _featureWord(
                      context,
                      label: sequence[i].label,
                      selected: i == state.featureIndex,
                      step: state.step,
                      progress: state.progress,
                    ),
                ],
              ),
            ),
            // Right: real ShowcaseDemoScene (390 x 386)
            Center(
              child: SizedBox(
                width: 390,
                height: 386,
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: ShowcaseDemoScene(
                    controller: controller,
                    spec: active.spec,
                    step: state.step,
                    tokens: tokens,
                    animate: true,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
  }

  Widget _featureWord(
    BuildContext context, {
    required String label,
    required bool selected,
    required int step,
    required double progress,
  }) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 15, 18, 15),
      decoration: BoxDecoration(
        color: selected ? const Color(0xFFFFFFFF) : const Color(0x66FFFFFF),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: selected
              ? palette.accentUi.withValues(alpha: 0.55)
              : const Color(0xFFE2E8F0),
          width: selected ? 1.6 : 1,
        ),
        boxShadow: selected
            ? const [
                BoxShadow(
                  color: Color(0x140F172A),
                  blurRadius: 14,
                  offset: Offset(0, 4),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Row(
            spacing: 10,
            children: [
              Container(
                width: 4,
                height: 22,
                decoration: BoxDecoration(
                  color: selected ? palette.accentUi : const Color(0x00000000),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
              Text(
                label,
                style: TextStyle(
                  fontSize: 22,
                  height: 1.2,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? const Color(0xFF0F172A)
                      : const Color(0xFF64748B),
                ),
              ),
            ],
          ),
          if (selected)
            Row(
              spacing: 5,
              children: [
                for (var s = 0; s < 4; s++)
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: SizedBox(
                        height: 3.5,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            const ColoredBox(color: Color(0xFFE2E8F0)),
                            FractionallySizedBox(
                              alignment: Alignment.centerLeft,
                              widthFactor: s < step
                                  ? 1.0
                                  : s == step
                                  ? math.max(0.08, progress)
                                  : 0.0,
                              child: ColoredBox(color: palette.accentUi),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
