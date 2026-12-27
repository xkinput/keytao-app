import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/schema_selection.dart';

import '../scheme_menu.dart' hide settle;
import 'shots.dart';

const _git = 'local-git-demo';

/// Without a network.
class _Core extends ShotCore {
  @override
  Future<ReleaseInfoDto> crateApiCoreFetchLatestRelease() async =>
      throw '无法连接到 GitHub 和 Gitee';
}

/// The App with a few schemes more, and what the dialogs read.
class _Controller extends ShotController {
  _Controller(super.platform) {
    availableVersions['txjx'] = '2026.11.29';
    schemaSwitches = [
      ...schemaSwitches,
      const SchemaSwitchDto(
        schemaId: 'keytao',
        name: 'charset',
        states: ['常用字', '通用字', '全部汉字'],
        options: ['common', 'general', 'all'],
        value: 0,
      ),
    ];
    installedPackages = [
      InstalledPackageDto(
        schemeKey: 'keytao',
        source: 'gitee',
        version: '2026.09.26',
        active: true,
        hasPackageZip: true,
        logoPath: installedPackages.first.logoPath,
      ),
      for (final package in installedPackages)
        if (package.schemeKey != 'keytao') package,
      const InstalledPackageDto(
        schemeKey: _git,
        source: 'git',
        displayName: '进化键道',
        version: '90fea1d09811',
        active: false,
        hasPackageZip: true,
        git: GitSchemeConfigDto(
          repoUrl: 'https://example.org/evo',
          mode: 'branch',
          branch: 'main',
        ),
      ),
    ];
    rimeSyncSettings = RimeSyncSettingsDto(
      installationId: 'demo',
      syncDir: '',
      effectiveSyncDir: '',
      defaultSyncDir: '',
      packageSyncDir: '',
      lastSyncAt: BigInt.from(
        DateTime(2026, 9, 28, 21, 40).millisecondsSinceEpoch,
      ),
    );
    schemas = const [
      SchemaDto(id: 'keytao', name: '键道6'),
      SchemaDto(id: 'keytao-dz', name: '键道6单字'),
    ];
    currentSchemaId = 'keytao';
    this.isolatedPackages = const [
      IsolatedPackageDto(
        packageKey: 'keytao',
        displayName: '键道6',
        active: true,
        ready: true,
        schemas: [SchemaDto(id: 'keytao', name: '键道6')],
      ),
      IsolatedPackageDto(
        packageKey: 'xmjd',
        displayName: '星猫键道',
        active: false,
        ready: false,
        schemas: [SchemaDto(id: 'xmjd6', name: '星猫键道')],
      ),
    ];
    grammarModels = GrammarModelsOverviewDto(
      available: true,
      packageModels: const {},
      models: [
        for (final model in effectiveGrammarModels)
          if (model.id == AppController.wanxiangHansModelId)
            GrammarModelItemDto(
              id: model.id,
              name: model.name,
              shortName: model.shortName,
              description: model.description,
              repoUrl: model.repoUrl,
              installed: true,
              version: 'LTS',
              size: model.size,
              parameters: _parameters,
            )
          else
            model,
      ],
    );
  }

  final availableVersions = <String, String>{};

  /// While the App starts.
  String? starting;
  @override
  String? get startupStatus => starting;

  @override
  String? latestSchemeVersionFor(String key) =>
      availableVersions[key] ?? super.latestSchemeVersionFor(key);

  @override
  bool shouldFetchRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    bool? addonInstalled,
  }) => false;

  @override
  Future<void> refreshSchemas() async {}

  @override
  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) async => const [
    PackageSchemaDto(
      id: 'keytao',
      name: '键道6',
      selected: true,
      translators: ['table_translator'],
      defaultGrammarLanguage: 'models/word',
      bundledModelFiles: {},
    ),
    PackageSchemaDto(id: 'keytao-dz', name: '键道6单字', selected: true),
    PackageSchemaDto(id: 'keytao-yjl', name: '键道6语句流', selected: false),
  ];

  @override
  Future<PackageOrphanReportDto> packageOrphanReport() async =>
      PackageOrphanReportDto(
        files: [
          for (final (path, size) in const [
            ('xmjd6/xmjd6.custom.yaml', 1024),
            ('xmjd6/opencc/emoji.txt', 40960),
            ('old_words.txt', 2048),
            ('migrations/1.2.15 #1', 0),
          ])
            PackageOrphanFileDto(
              path: path,
              sha256: path,
              size: BigInt.from(size),
            ),
        ],
        keptBackups: const [
          PackageKeptBackupDto(
            path: 'rime.lua',
            backup: '/Users/rea/Library/Rime/.keytao-rime-user-0.lua',
          ),
        ],
      );

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }
}

// The texts of the core, crates/keytao-app-core/src/grammar_models.
const _parameters = [
  GrammarModelParameterDto(
    key: 'collocation_max_length',
    label: '搭配查询长度',
    description: '控制每次搭配查询向前后取字的范围，数值越大，能利用的上下文越长。',
    min: 2,
    max: 9,
    defaultValue: 6,
  ),
  GrammarModelParameterDto(
    key: 'collocation_penalty',
    label: '搭配分',
    description: '命中常规搭配时加到模型得分的数值。越接近零，越倾向选用这类搭配。',
    min: -100,
    max: 0,
    defaultValue: -14,
  ),
  GrammarModelParameterDto(
    key: 'max_homophones',
    label: '同音候选上限',
    description: '拼音翻译器为每个音节组合保留的同音词数量。增加上限可比较更多组句组合。',
    min: 1,
    max: 32,
    defaultValue: 8,
  ),
  GrammarModelParameterDto(
    key: 'contextual_suggestions',
    label: '上文联想',
    description: '设为 1 时，翻译器会参考之前输入的文字。设为 0 时关闭上文联想。',
    min: 0,
    max: 1,
    defaultValue: 1,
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
  await s.shoot('input');
  await s.shootFull('input-full');
  await page((c) => c.schemeLibraryTags.clear());
  await s.shootFull('input-empty');
  await page((c) {
    _none(c);
    c.local = null;
    c.starting = '正在检查方案部署';
  });
  await s.shootFull('input-start');
  await page((c) {
    _none(c);
    c.startupError = '读取本机配置失败：没有写入用户目录的权限';
  });
  await s.shoot('input-error');
  await page((c) => c.startupError = '部署方案失败：磁盘空间不足');
  await s.shootFull('input-error-installed');
  await page((c) => c.migrationError = '方案目录迁移失败：权限不足');
  await s.shoot('input-migrate');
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
    c.deployingSchemeKey = 'keytao';
    c.progress = AppStrings.deployingLibrime;
    c.deploySteps
      ..clear()
      ..addAll(const [
        DeployStep('正在合并 default.custom.yaml', DeployStepState.ok),
        DeployStep('正在编译词库', DeployStepState.neutral),
      ]);
  });
  await s.shoot('input-deploying');
  await page((c) {
    c.busy = true;
    c.operation = OperationKind.install;
    c.installingSchemeKey = 'txjx';
    c.installProgress = const InstallProgressDto(
      stage: 'downloading',
      percent: 42,
      message: '正在下载方案',
    );
    c.schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: 'xmjd',
        installedVersion: '2026.09.26',
        latestVersion: '2026.11.04',
        hasUpdate: true,
      ),
    ];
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
          '缺少构建产物 build/keytao.schema.yaml',
          DeployStepState.failed,
        ),
      );
    c.migrationBackupDir = '/Users/rea/Library/Rime/migrations/1';
    c.installError = '方案下载失败：压缩包损坏';
    c.schemaSwitchError = '方案开关读取失败';
  });
  await s.shootFull('input-states');

  // Its menus.
  await page();
  await s.tap(find.byKey(const ValueKey('current-schema-selector')));
  await s.shoot('input-scheme-menu');
  await page();
  await openSchemeMenu(s.tester, 'keytao');
  await s.shoot('input-card-menu');
  await page((c) => c.schemeLibraryTags.addAll(SchemeLibraryTag.values));
  await openSchemeMenu(s.tester, _git);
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
    const LocalImportInspectionDto(
      groups: [
        LocalImportGroupDto(
          primarySchemaId: 'keytao',
          displayName: '键道6',
          schemas: [
            PackageSchemaDto(id: 'keytao', name: '键道6', selected: true),
            PackageSchemaDto(id: 'keytao-dz', name: '键道6单字', selected: false),
          ],
        ),
        LocalImportGroupDto(
          primarySchemaId: 'flypy',
          displayName: '小鹤双拼',
          schemas: [
            PackageSchemaDto(id: 'flypy', name: '小鹤双拼', selected: true),
          ],
        ),
      ],
      totalSchemas: 3,
    ),
  );
  await s.shoot('input-import');
  for (final (line, name) in const [
    (AppStrings.selectSchemas, 'schemas'),
    (AppStrings.grammarModelMenu, 'models'),
    (AppStrings.changelog, 'changelog'),
  ]) {
    await page();
    await menu('keytao', line);
    await s.shoot('input-$name');
    if (name != 'models') continue;
    await s.tap(
      find.byKey(
        const ValueKey('model-parameters-${AppController.wanxiangHansModelId}'),
      ),
    );
    await s.shoot('input-params');
  }
  await page((c) => c.scheme = 'xmjd');
  await menu('keytao', AppStrings.changelog);
  await s.shoot('input-changelog-error');
  await page();
  await menu('xmjd', AppStrings.uninstall);
  await s.shoot('input-uninstall');
  await page();
  await s.tap(add);
  await s.tap(find.text('清理残留文件'));
  await s.shoot('input-orphans');
}, core: _Core.new);
