import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/add_scheme.dart';
import 'package:keytao/src/ui/features/input/changelog.dart';
import 'package:keytao/src/ui/features/input/current_scheme.dart';
import 'package:keytao/src/ui/features/input/git_scheme.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/model_parameters.dart';
import 'package:keytao/src/ui/features/input/model_settings.dart';
import 'package:keytao/src/ui/features/input/package_orphans.dart';
import 'package:keytao/src/ui/features/input/schema_selection.dart';
import 'package:keytao/src/ui/features/input/schema_switches.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'scheme_menu.dart';
import 'view_fixture.dart';

const _switches = [
  SchemaSwitchDto(
    schemaId: 'keytao',
    name: 'traditional',
    states: ['简体', '繁體'],
    options: [],
    value: 0,
    title: '繁體',
    toggle: true,
  ),
  SchemaSwitchDto(
    schemaId: 'keytao',
    name: 'charset',
    states: ['常用字', '通用字', '全部汉字'],
    options: ['common', 'general', 'all'],
    value: 0,
    title: '字集',
    toggle: false,
  ),
];

const _addon = AddonStatusDto(
  installed: true,
  deployed: true,
  version: '2026.10.01',
  englishAvailable: true,
);

const _schemas = [
  PackageSchemaDto(
    id: 'keytao',
    name: '一个名字很长的输入方案',
    selected: true,
    translators: ['table_translator'],
    defaultGrammarLanguage: 'models/word',
    bundledModelFiles: {},
  ),
  PackageSchemaDto(id: 'keytao-yjl', name: '键道6语句流', selected: true),
];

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
    key: 'max_homophones',
    label: '同音候选上限',
    description: '拼音翻译器为每个音节组合保留的同音词数量。',
    min: 1,
    max: 32,
    defaultValue: 8,
  ),
  GrammarModelParameterDto(
    key: 'contextual_suggestions',
    label: '上文联想',
    description: '',
    min: 0,
    max: 1,
    defaultValue: 1,
  ),
];

/// Every dialog of the page.
final _dialogs = <String, void Function(BuildContext page, _Controller c)>{
  '添加方案': showAddScheme,
  '重新导入': (page, c) => showLocalImport(page, c, schemeKey: 'local-custom'),
  'Git': showGitSchemeDialog,
  '选择要导入的方案': (page, _) => showLocalImportSchemaSelection(
    page,
    const LocalImportInspectionDto(
      groups: [
        LocalImportGroupDto(
          primarySchemaId: 'keytao',
          displayName: '一个名字很长的输入方案',
          schemas: _schemas,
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
  ),
  '选择方案': (page, c) => showPackageSchemaSelection(page, c, 'keytao'),
  '选择转换方案': (page, c) =>
      showPackageSchemaSelection(page, c, 'keytao', convert: true),
  '语法模型': (page, c) => showModelSettings(page, c, 'keytao'),
  '参数': (page, c) => showModelParameters(
    page,
    c,
    packageKey: 'keytao',
    schema: _schemas.first,
    model: GrammarModelItemDto(
      id: AppController.wanxiangHansModelId,
      name: '万象·简体',
      shortName: '万象·简体',
      description: '',
      repoUrl: '',
      installed: true,
      version: 'LTS',
      size: BigInt.one,
      parameters: _parameters,
    ),
  ),
  '清理残留文件': showPackageOrphans,
  '更新内容': (page, c) => showChangelog(page, c),
};

class _Controller extends ViewController {
  _Controller(super.platform) {
    appUpdate = null;
    libjd = const LibjdStatusDto(available: true, installedVersion: 'v0.14.0');
    accountUser = const AccountUserDto(id: 1);
    schemaSwitches = _switches;
    installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        source: 'gitee',
        version: '2026.09.26',
        active: true,
        hasPackageZip: true,
      ),
      InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '2026.09.26',
        active: false,
        hasPackageZip: true,
      ),
      InstalledPackageDto(
        schemeKey: 'local-custom',
        source: 'local',
        displayName: '一个名字很长的本地输入方案',
        active: false,
        hasPackageZip: true,
      ),
    ];
  }

  final actions = <String>[];

  @override
  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) async {
    if (schemasError case final error?) throw error;
    return _schemas;
  }

  Object? schemasError;

  @override
  Future<PackageOrphanReportDto> packageOrphanReport() async =>
      PackageOrphanReportDto(
        files: [
          for (final path in const [
            'xmjd6/opencc/a_very_long_dictionary_name.extended.dict.yaml',
            'old_words.txt',
            'migrations/2026-10-14-package-dirs',
          ])
            PackageOrphanFileDto(
              path: path,
              sha256: path,
              size: BigInt.from(40960),
            ),
        ],
        keptBackups: const [
          PackageKeptBackupDto(
            path: 'rime.lua',
            backup: '/Users/user/Library/Rime/.keytao-rime-user-0.lua',
          ),
        ],
      );

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }

  @override
  Future<void> ensureRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    String? branch,
    bool? addonInstalled,
  }) async {}

  @override
  Future<bool> removeSchemePackage(String key) async {
    actions.add('remove:$key');
    return true;
  }

  @override
  Future<bool> saveSchemaSwitch(SchemaSwitchDto entry, int value) async {
    actions.add('${entry.name}:$value');
    return true;
  }
}

/// The labels of a [Segmented] that are shown with "…". One that does not fill
/// the width is as wide as its labels need; the wide Latin letters of the test
/// font would not fit there.
List<String> _cut(WidgetTester tester) => [
  for (final text in tester.renderObjectList<RenderParagraph>(
    find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is Segmented && widget.full,
      ),
      matching: find.byType(RichText),
    ),
  ))
    if (text.size.width < text.getMaxIntrinsicWidth(double.infinity))
      text.text.toPlainText(),
];

Future<void> _pump(
  WidgetTester tester,
  _Controller c, {
  Size size = const Size(1200, 1000),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: FScaffold(
        childPad: false,
        child: ListenableBuilder(
          listenable: c,
          builder: (_, _) => InputPage(controller: c),
        ),
      ),
    ),
  );
  await settle(tester);
}

void main() {
  for (final platform in [
    BridgePlatform.ios,
    BridgePlatform.android,
    BridgePlatform.macOs,
  ]) {
    for (final width in [320.0, 390.0, 700.0, 1000.0, 1440.0]) {
      testWidgets('${platform.name} fits in $width with large text', (
        tester,
      ) async {
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final c = _Controller(platform);
        addTearDown(c.dispose);
        // As high as the whole page, so that all of it is laid out.
        await _pump(tester, c, size: Size(width, 9000));
        expect(tester.takeException(), isNull, reason: 'normal');
        expect(_cut(tester), isEmpty);
        await showAllSchemes(tester);
        expect(tester.takeException(), isNull, reason: 'all schemes');
        expect(find.textContaining(RegExp('来自|来源|Gitee')), findsNothing);

        c.update(() {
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
              latestVersion: '2026.10.26',
              hasUpdate: true,
            ),
          ];
        });
        await settle(tester);
        expect(tester.takeException(), isNull, reason: 'downloading');

        c.update(() {
          c.busy = false;
          c.operation = null;
          c.installingSchemeKey = null;
          c.installProgress = null;
          c.installError = '方案下载失败：压缩包损坏，请检查网络后重试';
          c.deploySteps
            ..clear()
            ..add(const DeployStep('缺少构建产物', DeployStepState.failed));
          c.migrationBackupDir = '/Users/user/Library/Rime/migrations/1';
          c.schemaSwitchError = '方案开关读取失败';
        });
        await settle(tester);
        expect(tester.takeException(), isNull, reason: 'failed');
      });
    }
  }

  for (final (platform, width) in [
    (BridgePlatform.ios, 320.0),
    (BridgePlatform.windows, 390.0),
    (BridgePlatform.macOs, 1000.0),
  ]) {
    testWidgets('dialogs of ${platform.name} fit in $width with large text', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final c = _Controller(platform);
      addTearDown(c.dispose);
      for (final MapEntry(key: name, value: open) in _dialogs.entries) {
        await _pump(tester, c, size: Size(width, 640));
        open(tester.element(find.byType(InputPage)), c);
        await settle(tester);
        expect(find.byType(DialogPane), findsOneWidget, reason: name);
        expect(tester.takeException(), isNull, reason: name);
        expect(_cut(tester), isEmpty, reason: name);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  testWidgets('one card is marked, the one 当前方案 is about', (tester) async {
    final c = _Controller(BridgePlatform.macOs)..wanxiang = _addon;
    addTearDown(c.dispose);
    await _pump(tester, c);
    List<String> marked() => [
      for (final card in tester.widgetList<SchemeCard>(find.byType(SchemeCard)))
        if (tester
                .widget<AppCard>(
                  find.descendant(
                    of: find.byWidget(card),
                    matching: find.byType(AppCard),
                  ),
                )
                .look ==
            CardLook.selected)
          (card.key! as ValueKey<String>).value,
    ];
    expect(marked(), ['shelf-scheme-keytao']);

    c.update(
      () => c.local = const LocalSchemaDto(
        installed: true,
        deployed: false,
        schemas: ['keytao'],
      ),
    );
    await settle(tester);
    expect(marked(), ['shelf-scheme-keytao'], reason: 'not deployed');

    // The record of 键道6 still says active.
    c.update(() {
      c.local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        installedScheme: 'wanxiang',
        schemas: ['wanxiang'],
      );
      c.isolatedPackages = const [
        IsolatedPackageDto(
          packageKey: 'wanxiang',
          displayName: '万象拼音',
          active: true,
          ready: true,
          schemas: [SchemaDto(id: 'wanxiang', name: '万象拼音')],
        ),
      ];
    });
    await settle(tester);
    expect(marked(), ['shelf-scheme-wanxiang'], reason: 'an add-on');
  });

  testWidgets('the current scheme has one main action', (tester) async {
    final c = _Controller(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await _pump(tester, c);
    Finder part(Finder of) =>
        find.descendant(of: find.byType(CurrentSchemeCard), matching: of);
    Iterable<String> primary() => tester
        .widgetList<AppButton>(part(find.byType(AppButton)))
        .where((button) => button.rank == ButtonRank.primary)
        .map((button) => button.label);
    expect(primary(), isEmpty);

    c.update(() => c.migrationError = '方案目录迁移失败');
    await settle(tester);
    expect(primary(), ['重试迁移']);

    c.update(
      () => c.local = const LocalSchemaDto(
        installed: true,
        deployed: false,
        schemas: ['keytao'],
      ),
    );
    await settle(tester);
    expect(part(find.text('重试迁移')), findsOneWidget);
    expect(primary(), [AppStrings.deploy]);

    // After a failed start the folder of a known scheme can still be opened.
    c.update(() {
      c.migrationError = null;
      c.startupError = '无法打开方案目录';
    });
    await settle(tester);
    await openSchemeMenu(tester, 'keytao');
    expect(menuLineEnabled(tester, '打开方案目录'), isTrue);
    expect(menuLineEnabled(tester, AppStrings.uninstall), isFalse);
    await closeMenu(tester);

    // Without one there is nothing else to do.
    c.update(() {
      c.local = null;
      c.schemas = const [];
      c.installedPackages = const [];
    });
    await settle(tester);
    expect(part(find.text('启动失败')), findsOneWidget);
    expect(primary(), ['重试启动']);
    expect(find.byType(SchemeLibrarySections), findsNothing);
  });

  testWidgets('schema switches save what is chosen', (tester) async {
    final c = _Controller(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await _pump(tester, c);
    Finder part(Finder of) =>
        find.descendant(of: find.byType(SchemaSwitchesSection), matching: of);
    final toggle = part(find.byType(AppSwitch));
    await tester.ensureVisible(toggle);
    await settle(tester);
    await tester.tap(toggle);
    await tester.tap(part(segment('通用字')));
    await settle(tester);
    expect(c.actions, ['traditional:1', 'charset:1']);
  });

  testWidgets('switches that do not fit side by side take more lines', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final c = _Controller(BridgePlatform.ios);
    addTearDown(c.dispose);
    await _pump(tester, c, size: const Size(320, 9000));
    Finder option(String name) => find.descendant(
      of: find.byType(SchemaSwitchesSection),
      matching: segment(name),
    );
    expect(
      tester.getCenter(option('全部汉字')).dy,
      greaterThan(tester.getCenter(option('常用字')).dy),
    );
    await tester.tap(option('全部汉字'));
    await settle(tester);
    expect(c.actions, ['charset:2']);
  });

  for (final platform in const [BridgePlatform.ios, BridgePlatform.android]) {
    testWidgets('${platform.name} has 44 to touch', (tester) async {
      final semantics = tester.ensureSemantics();
      final c = _Controller(platform)
        ..wanxiangGrammar = WanxiangGrammarStatusDto(
          available: true,
          installed: false,
          version: '',
          size: BigInt.zero,
          enabledPackages: const [],
        );
      addTearDown(c.dispose);
      await _pump(tester, c, size: const Size(390, 9000));
      await showAllSchemes(tester);
      final versions = find.byWidgetPredicate(
        (widget) => widget is Pressable && widget.label.startsWith('切换版本，'),
      );
      // The two grammar models with variants live on the page.
      expect(versions, findsNWidgets(2));
      for (final version in versions.evaluate()) {
        expect(version.size!.height, greaterThanOrEqualTo(44));
        expect(
          tester
              .getSemantics(find.byElementPredicate((e) => e == version))
              .rect
              .height,
          greaterThanOrEqualTo(44),
        );
      }
      // 星猫键道 and 万象拼音 show their variant menu inside their sheet.
      for (final key in const ['xmjd', 'wanxiang']) {
        await openSchemeMenu(tester, key);
        final sheetVersion = find.descendant(
          of: find.byType(DialogPane),
          matching: versions,
        );
        expect(sheetVersion, findsOneWidget, reason: key);
        expect(
          tester.getSize(sheetVersion).height,
          greaterThanOrEqualTo(44),
          reason: key,
        );
        expect(
          tester.getSemantics(sheetVersion).rect.height,
          greaterThanOrEqualTo(44),
          reason: key,
        );
        await closeMenu(tester);
      }

      final fieldFinder = find.byKey(const ValueKey('workbench-trial-input'));
      final field = tester.getRect(fieldFinder);
      expect(field.height, 44);
      expect(
        tester.getSemantics(fieldFinder).rect.height,
        greaterThanOrEqualTo(44),
      );
      await tester.tapAt(field.topCenter + const Offset(0, .5));
      await settle(tester);
      expect(tester.testTextInput.isVisible, isTrue);
      semantics.dispose();
    });
  }

  testWidgets('the model settings load again after an error', (tester) async {
    final c = _Controller(BridgePlatform.macOs)..schemasError = '读取失败';
    addTearDown(c.dispose);
    await _pump(tester, c);
    showModelSettings(tester.element(find.byType(InputPage)), c, 'keytao');
    await settle(tester);
    expect(find.text('读取失败'), findsOneWidget);
    c.schemasError = null;
    await tester.tap(find.text('重试'));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('读取失败'), findsNothing);
    expect(find.byKey(const ValueKey('model-schema-selector')), findsOneWidget);
  });

  testWidgets('every orphan file is read out with its folder', (tester) async {
    final semantics = tester.ensureSemantics();
    final c = _Controller(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await _pump(tester, c);
    showPackageOrphans(tester.element(find.byType(InputPage)), c);
    await settle(tester);
    for (final folder in ['xmjd6/', 'xmjd6/opencc/']) {
      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is AppIconButton && widget.label == '展开 $folder',
        ),
      );
      await settle(tester);
    }
    for (final path in [
      'xmjd6/opencc/a_very_long_dictionary_name.extended.dict.yaml',
      'old_words.txt',
    ]) {
      expect(
        find.bySemanticsLabel(RegExp('^选择 ${RegExp.escape(path)}')),
        findsOneWidget,
      );
    }
    semantics.dispose();
  });

  testWidgets('a job that starts during the question keeps the scheme', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await _pump(tester, c);
    await openSchemeMenu(tester, 'xmjd');
    await tapMenuLine(tester, AppStrings.uninstall);
    c.update(() => c.busy = true);
    await answer(tester, AppStrings.uninstall);
    expect(c.actions, isEmpty);

    c.update(() => c.busy = false);
    await openSchemeMenu(tester, 'xmjd');
    await tapMenuLine(tester, AppStrings.uninstall);
    await answer(tester, AppStrings.uninstall);
    expect(c.actions, ['remove:xmjd']);
  });

  testWidgets('an open menu on a phone follows the running job', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.ios);
    addTearDown(c.dispose);
    await _pump(tester, c, size: const Size(390, 844));
    await openSchemeMenu(tester, 'xmjd');
    bool enabled() => tester
        .widget<SettingTile>(
          find.byWidgetPredicate(
            (widget) =>
                widget is SettingTile && widget.label == AppStrings.uninstall,
          ),
        )
        .enabled;
    expect(enabled(), isTrue);
    c.update(() => c.busy = true);
    await settle(tester);
    expect(enabled(), isFalse);
  });
}
