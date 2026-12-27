import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/model_parameters.dart';
import 'package:keytao/src/ui/features/input/model_settings.dart';
import 'package:keytao/src/ui/features/input/schema_selection.dart';
import 'package:keytao/src/ui/features/input/scheme_filters.dart';
import 'package:keytao/src/ui/features/library/cloud_transfer.dart';
import 'package:keytao/src/ui/menus.dart';
import 'package:keytao/src/ui/shell.dart';

import '../scheme_menu.dart' hide settle;
import 'shots.dart';

const _moran = 'local-git-moran';
const _bundledErrorDir = '/bundled-schemes-error';

class _FailingBundledFile implements File {
  @override
  Future<bool> exists() => Future.error('');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FailingBundledIo extends IOOverrides {
  _FailingBundledIo(this._previous);
  final IOOverrides? _previous;

  @override
  File createFile(String path) => path.startsWith('$_bundledErrorDir/')
      ? _FailingBundledFile()
      : _previous?.createFile(path) ?? super.createFile(path);
}

/// Without a network.
class _Core extends ShotCore {
  @override
  Future<ReleaseInfoDto> crateApiCoreFetchLatestRelease() async =>
      throw '无法连接下载服务器，请检查网络后重试';

  @override
  Future<RimeSyncSettingsDto> crateApiCoreGetRimeSyncSettings() async => _sync;
}

BigInt _mb(double size) => BigInt.from((size * 1024 * 1024).round());

final _sync = RimeSyncSettingsDto(
  installationId: '5f0c2a9e-3b41-4c57-9d1e-7a20c48b6f13',
  syncDir: '',
  effectiveSyncDir: '~/Library/Rime/sync',
  defaultSyncDir: '~/Library/Rime/sync',
  packageSyncDir: '~/Library/Rime/sync',
  lastSyncAt: BigInt.from(
    DateTime(2026, 12, 26, 21, 40).millisecondsSinceEpoch,
  ),
);

/// The App with the schemes of the prototype, and what the dialogs read.
class _Controller extends ShotController {
  _Controller(super.platform) {
    operationLogs
      ..clear()
      ..addAll(const [
        '[21:06:12] [MIGRATE] 方案目录已更新，旧文件已备份',
        '[09:12:40] [DEPLOY ERROR] 五笔 98 缺少词典 wubi98_ci',
        '[21:38:02] [DEPLOY] 正在部署 键道6（1/1）',
        '[21:38:06] [DEPLOY] 键道6 部署完成，用时 4.2 秒',
      ]);
    final logo = installedPackages.first.logoPath;
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '2026.09.26',
        active: true,
        hasPackageZip: true,
        supportsUserWords: true,
        logoPath: logo,
      ),
      InstalledPackageDto(
        schemeKey: 'local-flypy',
        source: 'local',
        displayName: '小鹤双拼',
        active: false,
        hasPackageZip: true,
        supportsUserWords: false,
        buildCacheBytes: _mb(12.6),
      ),
      const InstalledPackageDto(
        schemeKey: _moran,
        source: 'git',
        displayName: '魔然',
        version: '2026.11.02',
        active: false,
        hasPackageZip: true,
        supportsUserWords: false,
        git: GitSchemeConfigDto(
          repoUrl: 'https://github.com/rimeinn/rime-moran',
          mode: 'release',
        ),
      ),
      InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '2026.11.30',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
        buildCacheBytes: _mb(31.4),
      ),
      InstalledPackageDto(
        schemeKey: 'txjx',
        version: '2026.12.02',
        active: false,
        hasPackageZip: true,
        supportsUserWords: true,
        buildCacheBytes: _mb(28.9),
      ),
    ];
    schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: _moran,
        installedVersion: '2026.11.02',
        latestVersion: '2026.12.21',
        hasUpdate: true,
      ),
    ];
    latestRelease = ReleaseInfoDto(
      version: '2026.09.26',
      name: '2026.09.26',
      publishedAt: '',
      body: _news,
      downloadUrl: latestRelease!.downloadUrl,
    );
    addon = const AddonStatusDto(
      installed: false,
      deployed: false,
      version: '',
      englishAvailable: false,
    );
    wanxiang = addon;
    for (final slot in rimeAddons.values) {
      slot.status = addon;
    }
    rimeAddons['rime_ice']!
      ..latestVersion = '2026.12.08'
      ..status = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.12.08',
        englishAvailable: false,
      );
    rimeSyncSettings = _sync;
    schemas = const [SchemaDto(id: 'keytao', name: '键道6')];
    currentSchemaId = 'keytao';
    this.isolatedPackages = [
      for (final (key, name, schemas) in const [
        ('keytao', '键道6', [('keytao', '键道6')]),
        ('local-flypy', '小鹤双拼', [('double_pinyin_flypy', '小鹤双拼')]),
        (_moran, '魔然', _moranSchemas),
        ('xmjd', '星猫键道·顶功', [('xmjd', '星猫键道·顶功')]),
        ('txjx', '天行键', [('txjx', '天行键')]),
        ('rime_ice', '雾凇拼音', _iceSchemas),
      ])
        IsolatedPackageDto(
          packageKey: key,
          displayName: name,
          active: key == 'keytao',
          ready: true,
          schemas: [
            for (final (id, name) in schemas) SchemaDto(id: id, name: name),
          ],
        ),
    ];
    grammarModels = GrammarModelsOverviewDto(
      available: true,
      packageModels: const {},
      models: [
        for (final model in effectiveGrammarModels)
          GrammarModelItemDto(
            id: model.id,
            name: model.name,
            shortName: model.shortName,
            description: model.description,
            repoUrl: model.repoUrl,
            installed: model.id.contains('hans'),
            version: model.id.contains('hans') ? 'LTS' : '',
            size: model.size,
            parameters: model.id.startsWith('wanxiang')
                ? _parameters
                : _smallParameters,
          ),
        for (final (id, size) in const [('25m', 24.3), ('4m', 4.3)])
          GrammarModelItemDto(
            id: 'metasequoia-$id',
            name: '水杉候选重排（${id.toUpperCase()}）',
            shortName: '水杉 ${id.toUpperCase()}',
            description:
                '适合简体全拼、双拼整句。首选为自动组句时，根据上文在多个完整候选中择优。'
                '精确命中的词条保留原序。可与语法模型同时开启。',
            repoUrl: 'https://example.invalid/metasequoia',
            installed: false,
            version: '',
            size: _mb(size),
          ),
      ],
    );
  }

  /// The prototype shows the notice in a state of its own.
  @override
  List<SchemeUpdateDto> get visibleSchemeUpdates => const [];

  @override
  int get operationLogCount => 14;

  @override
  String? latestSchemeVersionFor(String key) =>
      const {
        'keytao': '2026.09.26',
        'xmjd': '2026.11.30',
        'txjx': '2026.12.02',
      }[key] ??
      super.latestSchemeVersionFor(key);

  /// Package deployment labels for the deploying screenshot.
  final Map<String, String> deployLabels = {};
  @override
  bool get hasPackageDeployProgress =>
      deployLabels.isNotEmpty || super.hasPackageDeployProgress;
  @override
  String? packageDeployLabel(String key) =>
      deployLabels[key] ?? super.packageDeployLabel(key);

  /// While the App starts.
  String? starting;
  @override
  String? get startupStatus => starting;

  bool bundledSchemesError = false;
  @override
  BridgeInfo get info => bundledSchemesError
      ? BridgeInfo(
          platform: super.info.platform,
          appVersion: super.info.appVersion,
          userRoot: super.info.userRoot,
          bundledSchemeDirectory: _bundledErrorDir,
        )
      : super.info;

  @override
  List<InstalledPackageDto> get rememberedGitSchemes => const [
    InstalledPackageDto(
      schemeKey: 'local-git-tiger',
      source: 'git',
      displayName: '虎码',
      active: false,
      inUse: false,
      hasPackageZip: false,
      git: GitSchemeConfigDto(
        repoUrl: 'https://gitee.com/rime-huma/tiger',
        mode: 'release',
      ),
    ),
  ];

  @override
  bool shouldFetchRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    bool? addonInstalled,
  }) => false;

  @override
  Future<void> refreshSchemas() async {}

  /// What the dialogs of one package say: the state of the prototype.
  String? packageCase;

  @override
  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) async {
    const essay = 'zh-hans-t-essay-bgw';
    final moran = key == _moran;
    return [
      if (packageCase != 'nothing')
        for (final (i, (id, name))
            in (moran ? _moranSchemas : _iceSchemas).indexed)
          PackageSchemaDto(
            id: id,
            name: name,
            // The dialog of the models lists the chosen ones only.
            selected: i == 0 || includeModelTranslators,
            translators: const ['script_translator'],
            defaultGrammarLanguage: moran ? essay : null,
            bundledModelFiles: {
              if (moran) ...{
                if (packageCase != 'missing') '$essay.gram': _mb(39),
                if (packageCase == null) 'zh-hant-t-essay-bgc.gram': _mb(39.5),
              },
            },
          ),
    ];
  }

  @override
  Future<bool> setSchemaModelParameters(
    String packageKey,
    String schemaId,
    String modelId,
    Map<String, int> parameters,
  ) async => false;

  /// The upload shows its files, the download breaks off.
  @override
  Future<Map<String, dynamic>?> previewCloudPackage(String key) async => {
    'archive_size': 4 * 1024 * 1024,
    'sha256': 'demo',
    'files': [
      {'name': 'keytao.schema.yaml', 'size': (9.8 * 1024).round()},
      {'name': 'keytao.dict.yaml', 'size': (1.1 * 1024).round()},
      {'name': 'keytao.phrases.dict.yaml', 'size': (3.6 * 1024 * 1024).round()},
      {'name': 'keytao.single.dict.yaml', 'size': (412.5 * 1024).round()},
      {'name': 'opencc/emoji.json', 'size': (1.4 * 1024).round()},
    ],
  };
  @override
  Future<bool> uploadCloudPackage(String key, {String? expectedSha256}) async =>
      throw '上传失败：网络连接已中断';
  @override
  Future<bool> downloadCloudPackage(String id) async => throw '下载失败：网络连接已中断';

  @override
  Future<bool> open(String url) async => false;

  @override
  Future<bool> trashPackageOrphans(
    List<PackageOrphanFileDto> files, [
    List<PackageKeptBackupDto> keptBackups = const [],
  ]) async => false;

  @override
  Future<PackageOrphanReportDto> packageOrphanReport() async =>
      PackageOrphanReportDto(
        files: [
          for (final (path, size) in const [
            ('xmjd6/xmjd6.custom.yaml', 1.2),
            ('xmjd6/xmjd6.user.yaml', .6),
            ('xmjd6/xmjd6.extended.dict.yaml', 146.4),
            ('opencc/emoji_word.txt', 20.7),
            ('opencc/emoji.json', 1.4),
            ('legacy-backup/2026-10-14 21:06', 0.0),
            ('legacy-backup/2026-09-02 08:40', 0.0),
            ('migrations/2026-10-14-package-dirs', 0.0),
          ])
            PackageOrphanFileDto(
              path: path,
              sha256: path,
              size: BigInt.from((size * 1024).round()),
            ),
        ],
        keptBackups: [
          for (final name in const ['keytao', 'default'])
            PackageKeptBackupDto(
              path: '$name.custom.yaml',
              backup: '$name.custom.yaml.bak-20261014',
            ),
        ],
      );
}

const _moranSchemas = [
  ('moran', '魔然'),
  ('moran_sentence', '魔然·整句'),
  ('moran_fixed', '魔然·定'),
  ('moran_aux', '魔然·辅筛'),
];
const _iceSchemas = [
  ('rime_ice', '雾凇拼音'),
  ('double_pinyin_flypy', '小鹤双拼'),
  ('double_pinyin', '自然码双拼'),
  ('t9', '九宫格'),
];
const _news = '''
## 键道6 2026.09.26

新增
- 常用词组 128 条
- 符号编码：→ ← ↑ ↓

修正
- 「重新」「重复」多音字编码
- 「兴奋」「兴趣」飞键词条

调整
- 二字词重码顺序
- 移除 42 条失效简码''';

// The texts of the core, crates/keytao-app-core/src/grammar_models.
final _parameters = _grammar(6, -14, -6, -100, 8);
final _smallParameters = _grammar(5, -12, -12, -24, 7);
List<GrammarModelParameterDto> _grammar(
  int query,
  int found,
  int none,
  int weak,
  int homophones,
) => [
  for (final (key, label, description, min, max, value) in [
    (
      'collocation_min_length',
      '强搭配最短长度',
      '搭配达到这个字数时使用常规搭配分。低于此长度的局部匹配使用弱搭配分。',
      2,
      9,
      2,
    ),
    (
      'collocation_max_length',
      '搭配查询长度',
      '控制每次搭配查询向前后取字的范围，数值越大，能利用的上下文越长。',
      2,
      9,
      query,
    ),
    (
      'collocation_penalty',
      '搭配分',
      '命中常规搭配时加到模型得分的数值。越接近零，越倾向选用这类搭配。',
      -100,
      0,
      found,
    ),
    (
      'non_collocation_penalty',
      '无搭配分',
      '找不到搭配时的基础分。数值越低，模型越偏向有搭配记录的组合。',
      -100,
      0,
      none,
    ),
    (
      'weak_collocation_penalty',
      '弱搭配分',
      '短于强搭配长度、且仅部分匹配时使用的分数。数值越低，这类组合越难排在前面。',
      -100,
      0,
      weak,
    ),
    (
      'rear_penalty',
      '句尾搭配分',
      '词语命中模型中的句尾记录时使用的分数，越接近零，句尾匹配越容易排在前面。',
      -100,
      0,
      -18,
    ),
    (
      'max_homophones',
      '同音候选上限',
      '拼音翻译器为每个音节组合保留的同音词数量。增加上限可比较更多组句组合。',
      1,
      32,
      homophones,
    ),
    (
      'max_homographs',
      '同码候选上限',
      '码表翻译器对同一编码最多比较的候选词数。数值越大，参与组句的同码词越多。',
      1,
      32,
      7,
    ),
    (
      'contextual_suggestions',
      '上文联想',
      '设为 1 时，翻译器会参考之前输入的文字。设为 0 时关闭上文联想。',
      0,
      1,
      1,
    ),
  ])
    GrammarModelParameterDto(
      key: key,
      label: label,
      description: description,
      min: min,
      max: max,
      defaultValue: value,
    ),
];

/// A computer without any scheme.
void _none(_Controller c) {
  c.local = const LocalSchemaDto(
    installed: false,
    deployed: false,
    schemas: [],
  );
  c.addon = c.wanxiang = const AddonStatusDto(
    installed: false,
    deployed: false,
    version: '',
    englishAvailable: false,
  );
  c.installedPackages = [];
  c.isolatedPackages = [];
  c.schemas = [];
  c.currentSchemaId = null;
  c.schemaSwitches = [];
  c.schemeUpdates = [];
  c.rimeAddons['rime_ice']!.status = c.addon;
}

void main() => shots((s) async {
  Future<_Controller> page([void Function(_Controller c)? change]) async {
    final c = _Controller(s.platform);
    change?.call(c);
    await s.open(c);
    return c;
  }

  final add = find.byKey(const ValueKey('add-scheme-button'));
  Future<void> menu(String scheme, String line) async {
    await openSchemeMenu(s.tester, scheme);
    await tapMenuLine(s.tester, line);
  }

  // The page.
  await page();
  await s.shootFull('input');
  if (s.phone) {
    s.scroll.jumpTo(
      s.tester.getTopLeft(find.byType(SchemeFilters)).dy +
          s.scroll.pixels -
          120,
    );
    await s.shoot('input-phone-library');
  }
  await page((c) => c.schemeLibraryTags.clear());
  await s.shootFull('input-empty');
  await page((c) {
    _none(c);
    c.local = null;
    c
      ..rimeSyncSettings = null
      ..starting = '正在检查方案部署';
  });
  await s.shootFull('input-start');
  await page((c) {
    _none(c);
    c.startupError = '读取本机配置失败：没有写入用户目录的权限';
  });
  await s.shootFull('input-error');
  await page((c) => c.startupError = '部署方案失败：磁盘空间不足');
  await s.shootFull('input-error-installed');
  await page((c) => c.migrationError = '方案目录迁移失败：没有写入用户目录的权限');
  await s.shootFull('input-migrate');
  await page(_none);
  await s.shootFull('input-none');
  await page((c) {
    c.libjd = const LibjdStatusDto(
      available: true,
      installedVersion: 'v0.14.0',
    );
    c.inputEngine = 'libjd_engine';
  });
  await s.shootFull('input-ime-jd');
  await page((c) {
    c.busy = true;
    c.operation = OperationKind.deploy;
    c.deployingSchemeKey = 'xmjd';
    c.deployLabels
      ..['xmjd'] = AppStrings.packageDeploying
      ..['txjx'] = AppStrings.packageDeployQueued;
    c.progress = '正在部署 星猫键道·顶功（1/2）';
    c.deploySteps
      ..clear()
      ..addAll(const [
        DeployStep(
          '正在部署 星猫键道·顶功（1/2）',
          DeployStepState.neutral,
          packageKey: 'xmjd',
        ),
        DeployStep('天行键 等待部署', DeployStepState.neutral, packageKey: 'txjx'),
      ]);
  });
  await s.shootFull('input-deploying');
  await IOOverrides.runWithIOOverrides(() async {
    await page((c) {
      c.busy = true;
      c.operation = OperationKind.install;
      c.installingSchemeKey = 'txjx';
      c.installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 42,
        message: '正在下载方案',
      );
      c.local = const LocalSchemaDto(
        installed: true,
        deployed: false,
        version: '2026.09.26',
        schemas: ['keytao'],
      );
      c.deploySteps
        ..clear()
        ..add(
          const DeployStep(
            '小鹤双拼',
            DeployStepState.failed,
            packageKey: 'local-flypy',
            error: '缺少词典 flypy.extended',
          ),
        );
      c.migrationBackupDir = '/Users/user/Library/Rime/migrations/1';
      c.rimeSyncError = '同步失败：同步路径不可写';
      c.schemaSwitchError = '读取方案开关失败';
      const word = UserWordDto(id: 1, word: '测试词', code: 'csci');
      c.userWordsReportScheme = 'keytao';
      c.userWordsReport = const UserWordsReportDto(
        removed: [word, word, word],
        conflicts: [ShotController.conflict],
      );
      c.bundledSchemesError = true;
    });
    await s.shootFull('input-states');
  }, _FailingBundledIo(IOOverrides.current));
  final failure = _Controller(s.platform)..error = '导出方案失败：存储空间不足';
  await s.open(
    failure,
    home: AppErrorPresenter(
      controller: failure,
      child: AppShell(controller: failure),
    ),
  );
  await s.shoot('input-failure');
  await page((c) => c.pendingCloudProfile = {'active_scheme': 'txjx'});
  await s.shoot('input-cloud');

  // Its menus.
  await page();
  await s.tap(find.byKey(const ValueKey('current-schema-selector')));
  await s.shoot('input-scheme-menu');
  await page();
  if (s.phone) {
    await openSchemeMenu(s.tester, 'keytao');
  } else {
    await s.tap(schemeMore('keytao'));
  }
  await s.shoot('input-card-menu');
  await page();
  if (s.phone) {
    await openSchemeMenu(s.tester, _moran);
  } else {
    await s.tap(schemeMore(_moran));
  }
  await s.shoot('input-git-menu');

  // Its dialogs.
  await page();
  await s.tap(add);
  await s.shoot('input-add');
  await s.tap(find.byKey(const ValueKey('add-local-scheme')));
  await s.shoot('input-add-local');
  await page();
  await s.tap(add);
  await s.tap(find.byKey(const ValueKey('add-custom-scheme')));
  await s.shoot('input-git');
  await page();
  showLocalImportSchemaSelection(
    s.tester.element(find.byType(PageScaffold)),
    LocalImportInspectionDto(
      groups: [
        for (final (name, schemas) in const [
          (
            '小鹤音形',
            [
              ('flypy', '小鹤音形'),
              ('double_pinyin_flypy', '小鹤双拼'),
              ('flypyplus', '小鹤音形·挂接'),
            ],
          ),
          ('五笔画', [('stroke', '五笔画')]),
        ])
          LocalImportGroupDto(
            primarySchemaId: schemas.first.$1,
            displayName: name,
            schemas: [
              for (final (id, name) in schemas)
                PackageSchemaDto(id: id, name: name, selected: true),
            ],
          ),
      ],
      totalSchemas: 4,
    ),
  );
  await s.shoot('input-import');
  if (!s.phone) {
    await page();
    await s.tap(find.byKey(const ValueKey('rime-sync-settings-button')));
    await s.shoot('input-sync');
  }

  // The models of one scheme and the parameters of one model.
  Future<void> models(String scheme, String name, [String? packageCase]) async {
    await page((c) {
      c.packageCase = packageCase;
      if (packageCase == 'plugin') {
        c.grammarModels = GrammarModelsOverviewDto(
          available: false,
          models: c.rerankerModels.toList(),
          packageModels: const {},
        );
      } else if (packageCase == 'none') {
        c.grammarModels = const GrammarModelsOverviewDto(
          available: false,
          models: [],
          packageModels: {},
        );
      }
    });
    showModelSettings(
      s.tester.element(find.byType(PageScaffold)),
      s.tester.widget<InputPage>(find.byType(InputPage)).controller,
      scheme,
    );
    await s.shoot(name);
  }

  Future<void> openParameters(String scheme, String modelId) async {
    await page();
    final c = s.tester.widget<InputPage>(find.byType(InputPage)).controller;
    showModelParameters(
      s.tester.element(find.byType(PageScaffold)),
      c,
      packageKey: scheme,
      schema: (await c.packageSchemas(scheme)).first,
      model: c.effectiveGrammarModels.firstWhere((m) => m.id == modelId),
    );
    await s.settle();
  }

  const wanxiang = AppController.wanxiangHansModelId;
  const essay = 'zh-hans-t-essay-bgw';
  await models(_moran, 'input-models');
  await models('rime_ice', 'input-models-off');
  await openParameters('rime_ice', essay);
  await s.shoot('input-params');
  final firstSlider = find.byType(Slider).first;
  final sliderBox = s.tester.getRect(firstSlider);
  // min 2, max 9: 3 is 1/7 across the track.
  await s.tester.tapAt(
    Offset(
      sliderBox.left + 10 + (sliderBox.width - 20) / 7,
      sliderBox.center.dy,
    ),
  );
  await s.settle();
  await s.tap(find.widgetWithText(AppButton, '保存').last);
  await s.shoot('input-dialog-save');
  await openParameters('rime_ice', wanxiang);
  await s.shoot('input-params-wanxiang');
  await openParameters('rime_ice', 'wanxiang-lts-zh-hant');
  await s.shoot('input-dialog-locked');
  await models(_moran, 'input-dialog-missing', 'missing');
  await models(_moran, 'input-dialog-plugin', 'plugin');
  await models('rime_ice', 'input-dialog-none', 'none');
  await models('rime_ice', 'input-dialog-nothing', 'nothing');

  await page();
  showPackageSchemaSelection(
    s.tester.element(find.byType(PageScaffold)),
    s.tester.widget<InputPage>(find.byType(InputPage)).controller,
    'rime_ice',
  );
  await s.shoot('input-schemas');
  await page();
  await menu('keytao', AppStrings.changelog);
  await s.shoot('input-changelog');
  for (final upload in const [true, false]) {
    await page((c) {
      c.signIn();
      c.cloudPackages = [
        {'id': 'cloud', 'schemeKey': 'tiger', 'name': '虎码'},
      ];
    });
    showCloudPackageTransfer(
      s.tester.element(find.byType(PageScaffold)),
      s.tester.widget<InputPage>(find.byType(InputPage)).controller,
      schemeKey: upload ? 'keytao' : 'tiger',
      packageId: upload ? null : 'cloud',
      totalBytes: 4 * 1024 * 1024,
    );
    await s.shoot(upload ? 'input-upload' : 'input-dialog-download');
    if (!upload) continue;
    await s.tap(find.text('确认上传'));
    await s.shoot('input-dialog-upload');
  }
  await page((c) => c.scheme = 'xmjd');
  await menu('keytao', AppStrings.changelog);
  await s.shoot('input-changelog-error');
  await page();
  await menu('txjx', AppStrings.uninstall);
  await s.shoot('input-uninstall');
  await page();
  await s.tap(add);
  await s.tap(find.text('清理残留文件'));
  for (final folder in const ['xmjd6', 'opencc']) {
    await s.tap(find.bySemanticsLabel('展开 $folder/'));
  }
  await s.tap(find.text('xmjd6.custom.yaml'));
  await s.shoot('input-orphans');
  await s.tap(find.text('xmjd6.user.yaml'));
  await s.tap(find.textContaining('移到废纸篓 ('));
  await s.tap(find.text('移到废纸篓').last);
  await s.shoot('input-dialog-move');
  await page();
  await s.tap(add);
  await s.tap(find.text('清理残留文件'));
  for (final folder in const ['xmjd6', 'opencc']) {
    await s.tap(find.bySemanticsLabel('展开 $folder/'));
  }
  if (!s.phone) await s.tap(find.text('打开目录').last);
  await s.shoot('input-dialog-folder');
}, core: _Core.new);
