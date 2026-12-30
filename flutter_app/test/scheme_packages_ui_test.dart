import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/builtin_schemes.dart';
import 'package:keytao/src/app/controller.dart'
    show AppController, DeployStep, DeployStepState, OperationKind;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart'
    show
        AddonStatusDto,
        GrammarModelItemDto,
        GrammarModelsOverviewDto,
        WanxiangGrammarStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/schema_selection.dart'
    show showLocalImportSchemaSelection;
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/features/library/cloud_transfer.dart'
    show showCloudPackageTransfer;
import 'package:keytao/src/ui/features/account/login.dart' show showAccountDialog;
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/schema_logo.dart' show SchemaLogo;
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, release;
import 'scheme_menu.dart';
import 'view_fixture.dart';

const _update = SchemeUpdateDto(
  schemeKey: 'keytao',
  installedVersion: 'v1',
  latestVersion: 'v2',
  hasUpdate: true,
);

class _SchemaSwitchCore extends FakeCore {
  @override
  String crateApiCoreResolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double fontSize,
    required bool systemDark,
    double? cornerRadius,
    required String backgroundColor,
  }) => jsonEncode(
    ViewController(BridgePlatform.macOs).resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      fontSize: fontSize,
      systemDark: systemDark,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
    ),
  );

  @override
  Future<List<SchemaSwitchDto>> crateApiCoreGetSchemaSwitches() async => const [
    SchemaSwitchDto(
      schemaId: 'JD6',
      name: 'jffh',
      states: ['简体', '繁體'],
      value: 0,
      options: [],
      title: '简繁',
      toggle: false,
    ),
  ];
}

class _PackageController extends ViewController {
  _PackageController([super.platform = BridgePlatform.macOs]) {
    appUpdate = null;
  }

  String? temporaryRoot;
  @override
  String get defaultDir => temporaryRoot ?? super.defaultDir;

  final actions = <String>[];
  Future<void> Function(String, String?, String?)? onBundledImport;
  final availableVersions = <String, String>{};
  final usage = <String, int>{};

  @override
  int schemeUsageCount(String packageKey) => usage[packageKey] ?? 0;

  @override
  bool hasSchemeUsage(String packageKey) => usage.containsKey(packageKey);

  @override
  int modelUsageCount(String modelId) => usage[modelId] ?? 0;

  @override
  String? latestSchemeVersionFor(String key) =>
      availableVersions[key] ?? super.latestSchemeVersionFor(key);

  Completer<bool>? schemaSave;

  List<PackageSchemaDto> schemasResult = const [
    PackageSchemaDto(id: 'alpha', name: 'Alpha Name', selected: true),
    PackageSchemaDto(id: 'beta', name: 'Beta Name', selected: false),
  ];

  @override
  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) async => schemasResult;

  @override
  Future<bool> setPackageSchemas(
    String key,
    List<String> ids, {
    bool activate = false,
  }) async {
    actions.add(
      activate
          ? 'schemas:$key:${ids.join(',')}:activate'
          : 'schemas:$key:${ids.join(',')}',
    );
    return await schemaSave?.future ?? true;
  }

  void rebuild() => notifyListeners();

  @override
  Future<bool> open(String value) async {
    actions.add('open:$value');
    return true;
  }

  @override
  void selectScheme(String value) {
    scheme = value;
    notifyListeners();
  }

  @override
  Future<bool> installSchemePackage(String key) async {
    actions.add('install:$key');
    return true;
  }

  @override
  Future<bool> activateSchemePackage(String key) async {
    actions.add('activate:$key');
    return true;
  }

  @override
  Future<bool> switchPackage(
    String key, {
    String? schemaId,
    bool userChoseScheme = false,
  }) =>
      activateSchemePackage(schemaId == null ? key : '$key:$schemaId');

  @override
  Future<bool> updateSchemePackage(String key) async {
    actions.add('update:$key');
    return true;
  }

  @override
  Future<bool> downloadSchemePackage(
    String key, {
    bool userChoseScheme = false,
  }) async {
    actions.add('download:$key');
    return true;
  }

  @override
  Future<bool> exportSchemeZip(String packageKey) async {
    actions.add('export:$packageKey');
    return true;
  }

  @override
  Future<bool> removeSchemePackage(String key) async {
    actions.add('remove:$key');
    return true;
  }

  @override
  Future<bool> releasePackageCache(String key, {required bool imeJd}) async {
    actions.add('release:$key:$imeJd');
    return true;
  }

  @override
  Future<bool> installAddon() async {
    actions.add('easy:true');
    return true;
  }

  @override
  Future<bool> uninstallAddon() async {
    actions.add('easy:false');
    return true;
  }

  @override
  Future<bool> manageWanxiang(bool installed) async {
    actions.add('wanxiang:$installed');
    return true;
  }

  @override
  Future<bool> manageWanxiangGrammar(bool installed) async {
    actions.add('grammar:$installed');
    return true;
  }

  @override
  Future<bool> setPackageWanxiangGrammar(String key, bool enabled) async {
    actions.add('pkg-grammar:$key:$enabled');
    return true;
  }

  @override
  Future<bool> manageRimeAddon(String id, bool installed) async {
    actions.add('$id:$installed');
    return true;
  }

  @override
  Future<bool> importLocalScheme({
    String? schemeKey,
    bool? fromArchive,
    String? bundledDirectory,
    String? bundledSchemaId,
    String? bundledDisplayName,
    Future<List<String>?> Function(LocalImportInspectionDto inspection)?
    selectSchemas,
  }) async {
    if (bundledDirectory != null) {
      await onBundledImport?.call(
        bundledDirectory,
        bundledSchemaId,
        bundledDisplayName,
      );
    }
    final kind = fromArchive == null
        ? 'either'
        : (fromArchive ? 'zip' : 'folder');
    actions.add('import:$schemeKey:$kind');
    return true;
  }

  @override
  Future<bool> setSchemeAccountSync(String key, bool enabled) async {
    actions.add('sync:$key:$enabled');
    if (enabled) {
      syncedSchemes.add(key);
    } else {
      syncedSchemes.remove(key);
    }
    notifyListeners();
    return true;
  }

  @override
  Future<Map<String, dynamic>?> previewCloudPackage(String key) async => {
    'files': ['keytao.schema.yaml'],
    'archive_size': 1024,
    'sha256': 'preview',
  };

  @override
  Future<bool> uploadCloudPackage(String key, {String? expectedSha256}) async =>
      true;

  @override
  Future<bool> downloadCloudPackage(String id) async => true;

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}

  @override
  Future<bool> dismissSchemeUpdate(SchemeUpdateDto update) async {
    actions.add('dismiss:${update.schemeKey}');
    dismissedSchemeUpdates[update.schemeKey] = update.latestVersion;
    notifyListeners();
    return true;
  }
}

class _BundledAndroidHost extends AndroidHost {
  _BundledAndroidHost(this.prepare);
  final Future<void> Function() prepare;
  int permissionRequests = 0;

  @override
  Future<void> prepareRimeData() => prepare();

  @override
  Future<void> openStoragePermissionSettings() async {
    permissionRequests++;
  }
}

class _AndroidBundleController extends _PackageController {
  _AndroidBundleController(this.root, this.host)
    : super(BridgePlatform.android);

  final String root;
  final _BundledAndroidHost host;
  @override
  AndroidHost get android => host;
  @override
  BridgeInfo get info => BridgeInfo(
    platform: BridgePlatform.android,
    userRoot: root,
    appVersion: 'test',
    bundledSchemeDirectory: '$root/rime-data',
  );
}

void _size(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpRow(
  WidgetTester tester,
  _PackageController controller,
  String key,
) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) =>
              SchemePackageRow(controller: controller, schemeKey: key),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpAddons(
  WidgetTester tester,
  _PackageController controller,
) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: SingleChildScrollView(
          child: SchemeLibrarySections(controller: controller),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpInputPage(
  WidgetTester tester,
  AppController controller, {
  bool settle = true,
}) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => InputPage(controller: controller),
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

Future<void> _pumpLibraryPage(WidgetTester tester, AppController controller) =>
    _pumpInputPage(tester, controller);

Future<void> _openAddSchemes(WidgetTester tester) async {
  final button = find.byKey(const ValueKey('add-scheme-button'));
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

/// The lines of the open menu that can be pressed.
List<String> _enabledLines(WidgetTester tester) => [
  for (final line in tester.widgetList<Pressable>(
    find.byWidgetPredicate(
      (widget) =>
          widget is Pressable &&
          (widget.role == SemanticsRole.menuItem ||
              widget.role == SemanticsRole.menuItemRadio),
    ),
  ))
    if (line.onPress != null) line.label,
];

Iterable<AppButton> _buttons(WidgetTester tester, Finder of) =>
    tester.widgetList<AppButton>(
      find.descendant(of: of, matching: find.byType(AppButton)),
    );

void main() {
  test(
    'Android discovers bundled schemas on first launch after extraction',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'keytao-bundled-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      final host = _BundledAndroidHost(() async {
        final shared = await Directory('${root.path}/rime-data').create();
        await File('${shared.path}/luna_pinyin.schema.yaml')
            .writeAsString('schema: {}');
      });
      final c = _AndroidBundleController(root.path, host);
      addTearDown(c.dispose);
      expect((await c.listBundledSchemes()).map((s) => s.id), ['luna_pinyin']);
      await File('${root.path}/rime-data/luna_pinyin.dict.yaml')
          .writeAsString('bundled-dictionary');
      final nineKey = (await c.listBundledSchemes()).singleWhere(
        (choice) => choice.id == 'keytao_pinyin_t9',
      );
      var imported = false;
      c.onBundledImport = (path, id, name) async {
        expect(id, nineKey.id);
        expect(name, '九键拼音');
        final schema = await File('$path/$id.schema.yaml').readAsString();
        expect(schema, contains('schema_id: keytao_pinyin_t9'));
        expect(schema, contains('dictionary: luna_pinyin'));
        expect(
          await File('$path/luna_pinyin.dict.yaml').readAsString(),
          'bundled-dictionary',
        );
        imported = true;
      };
      await c.addBundledScheme(nineKey);
      expect(imported, isTrue);
      expect(host.permissionRequests, 0);
    },
  );

  testWidgets(
    'Android library waits for access and retries preparation on demand',
    (tester) async {
      _size(tester, const Size(1200, 900));
      var attempts = 0;
      final host = _BundledAndroidHost(() async {
        attempts++;
        throw StateError('fixture preparation failed');
      });
      final c = _AndroidBundleController('/fixture', host)
        ..storage = {'granted': false, 'writable': false};
      addTearDown(c.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: FScaffold(
            child: SingleChildScrollView(
              child: SchemeLibrarySections(controller: c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(attempts, 0);
      expect(host.permissionRequests, 0);

      c.storage = {'granted': true, 'writable': true};
      c.rebuild();
      await tester.pumpAndSettle();
      expect(attempts, 1);
      final retry = find.byKey(const ValueKey('retry-bundled-schemes'));
      expect(retry, findsOneWidget);
      expect(find.byKey(const ValueKey('add-scheme-button')), findsOneWidget);
      c.rebuild();
      await tester.pumpAndSettle();
      expect(attempts, 1);
      await tester.ensureVisible(retry);
      await tester.pump();
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(host.permissionRequests, 0);
    },
  );

  testWidgets('package cache menu shows sizes and requires confirmation', (
    tester,
  ) async {
    const key = 'local-custom';
    final c = _PackageController();
    addTearDown(c.dispose);
    _size(tester, const Size(720, 844));
    InstalledPackageDto package({bool active = false}) => InstalledPackageDto(
      schemeKey: key,
      source: 'local',
      displayName: 'Custom scheme',
      active: active,
      hasPackageZip: true,
      buildCacheBytes: BigInt.from(2 * 1024 * 1024),
      imeJdCacheBytes: BigInt.from(1024 * 1024),
    );
    const buildCache = '释放编译缓存 (2.0 MB)';
    const imeJdCache = '释放 ime-jd 词典 (1.0 MB)';

    c.installedPackages = [package()];
    await _pumpRow(tester, c, key);
    expect(find.textContaining('可释放'), findsNothing);
    await openSchemeMenu(tester, key);
    expect(menuLine(imeJdCache), findsOneWidget);
    await tapMenuLine(tester, buildCache);
    expect(find.byType(DialogPane), findsOneWidget);
    expect(find.textContaining('可释放 2.0 MB'), findsOneWidget);
    await answer(tester, AppStrings.cancel);
    expect(c.actions, isEmpty);

    await openSchemeMenu(tester, key);
    await tapMenuLine(tester, buildCache);
    await answer(tester, '确认释放');
    expect(c.actions, ['release:$key:false']);

    c.installedPackages = [package(active: true)];
    await _pumpRow(tester, c, key);
    await openSchemeMenu(tester, key);
    expect(menuLine(buildCache), findsNothing);
    await tapMenuLine(tester, imeJdCache);
    await answer(tester, '确认释放');
    expect(c.actions, ['release:$key:false', 'release:$key:true']);

    c.inputEngine = 'libjd_engine';
    await _pumpRow(tester, c, key);
    await openSchemeMenu(tester, key);
    expect(menuLine('仓库地址'), findsNothing);
    expect(menuLine('重新导入'), findsOneWidget);
    expect(menuLine(imeJdCache), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'every installed card selects named schemas and confirms deployment',
    (tester) async {
      final c = _PackageController();
      addTearDown(c.dispose);
      _size(tester, const Size(1100, 1200));
      Future<void> select(String key) async {
        await openSchemeMenu(tester, key);
        await tapMenuLine(tester, AppStrings.selectSchemas);
        expect(find.text('Alpha Name'), findsOneWidget);
        expect(find.text('alpha'), findsOneWidget);
        expect(find.text('Beta Name'), findsOneWidget);
        final boxes = find.byType(AppCheckbox);
        AppCheckbox box(int index) => tester.widget(boxes.at(index));
        expect(box(0).value, isTrue);
        expect(box(0).onChanged, isNull);
        expect(box(1).value, isFalse);
        await tester.tap(boxes.at(1));
        await tester.pumpAndSettle();
        await tester.tap(boxes.at(0));
        await tester.pumpAndSettle();
        expect(box(1).onChanged, isNull);
        await answer(tester, AppStrings.deploy);
        expect(c.actions.last, 'schemas:$key:beta');
        expect(find.byType(DialogPane), findsNothing);
        expect(tester.takeException(), isNull);
      }

      for (final key in [
        'keytao',
        'xmjd',
        'txjx',
        'keydo',
        'snow_jiandao',
        'local-demo',
      ]) {
        c.installedPackages = [
          InstalledPackageDto(
            schemeKey: key,
            active: true,
            hasPackageZip: true,
            source: key.startsWith('local-') ? 'local' : 'official',
          ),
        ];
        await _pumpRow(tester, c, key);
        await select(key);
      }
      const installed = AddonStatusDto(
        installed: true,
        deployed: true,
        version: 'v1',
        englishAvailable: false,
      );
      c.addon = c.wanxiang = installed;
      for (final slot in c.rimeAddons.values) {
        slot.status = installed;
      }
      await _pumpAddons(tester, c);
      await select('rime_ice');
      await _pumpLibraryPage(tester, c);
      for (final key in [
        'wanxiang',
        'rime_mint',
        'rime_frost',
        'triple_pinyin_lssp',
      ]) {
        await select(key);
      }
    },
  );

  for (final platform in [
    BridgePlatform.windows,
    BridgePlatform.macOs,
    BridgePlatform.linux,
  ]) {
    testWidgets(
      '${platform.name} missing scheme prompt follows platform flow',
      (tester) async {
        final c = _PackageController(platform)
          ..installedPackages = []
          ..local = const LocalSchemaDto(
            installed: false,
            deployed: false,
            schemas: [],
          );
        addTearDown(c.dispose);
        _size(tester, const Size(1200, 1000));
        await tester.pumpWidget(
          KeyTaoApp(
            controller: c,
            initialOnboarding: const OnboardingDto(completed: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(InputPage), findsOneWidget);
        expect(find.text('方案库'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final (installed, deployed, latest, label) in [
    (false, false, '2', '下载'),
    (true, true, '1', null),
    (true, false, '1', null),
    (true, true, '2', AppStrings.update),
    (true, false, '2', AppStrings.update),
  ]) {
    testWidgets(
      'remote addon actions for installed=$installed deployed=$deployed latest=$latest',
      (tester) async {
        final c = _PackageController();
        addTearDown(c.dispose);
        _size(tester, const Size(1200, 1200));
        final status = AddonStatusDto(
          installed: installed,
          deployed: deployed,
          version: '1',
          englishAvailable: false,
        );
        c.addon = c.wanxiang = status;
        c.addonLatestVersion = c.wanxiangLatestVersion = latest;
        for (final slot in c.rimeAddons.values) {
          slot.status = status;
          slot.latestVersion = latest;
        }
        await _pumpLibraryPage(tester, c);
        await showAllSchemes(tester);
        const addons = {
          'easy_en': 'easy',
          'wanxiang': 'wanxiang',
          'rime_mint': 'rime_mint',
          'rime_frost': 'rime_frost',
          'triple_pinyin_lssp': 'triple_pinyin_lssp',
        };
        for (final MapEntry(key: key, value: name) in addons.entries) {
          expect(
            _buttons(tester, schemeCard(key)).map((button) => button.label),
            [?label, if (installed) '使用'],
            reason: key,
          );
          if (label != null) {
            final install = schemeButton(key, label);
            await tester.ensureVisible(install);
            await tester.pump();
            await tester.tap(install);
            await tester.pump(const Duration(seconds: 1));
            expect(c.actions.last, '$name:true');
          }
          await openSchemeMenu(tester, key);
          expect(
            menuLine(AppStrings.uninstall),
            installed ? findsOneWidget : findsNothing,
          );
          expect(
            menuLine('导出方案 ZIP'),
            installed ? findsOneWidget : findsNothing,
          );
          if (!installed) {
            await closeMenu(tester);
            continue;
          }
          if (key == 'easy_en') {
            await tapMenuLine(tester, '导出方案 ZIP');
            expect(c.actions.last, 'export:easy_en');
            final use = schemeButton(key, '使用');
            await tester.ensureVisible(use);
            await tester.pump();
            await tester.tap(use);
            await tester.pumpAndSettle();
            expect(c.actions.last, 'activate:easy_en');
            await openSchemeMenu(tester, key);
          }
          // Removing asks first.
          c.actions.clear();
          await tapMenuLine(tester, AppStrings.uninstall);
          await answer(tester, AppStrings.cancel);
          expect(c.actions, isEmpty);
          await openSchemeMenu(tester, key);
          await tapMenuLine(tester, AppStrings.uninstall);
          await answer(tester, AppStrings.uninstall);
          expect(c.actions, ['$name:false']);
        }
        c.busy = true;
        c.rebuild();
        await tester.pumpAndSettle();
        for (final key in addons.keys) {
          expect(
            _buttons(tester, schemeCard(key)).map((button) => button.onPress),
            everyElement(isNull),
          );
        }
        expect(
          tester
              .widget<Pressable>(
                find.byKey(const ValueKey('wanxiang-variant-title')),
              )
              .onPress,
          isNull,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('add-on repository menus open by button and secondary tap', (
    tester,
  ) async {
    final c = _PackageController();
    addTearDown(c.dispose);
    _size(tester, const Size(1000, 1200));
    const installed = AddonStatusDto(
      installed: true,
      deployed: true,
      version: '1',
      englishAvailable: false,
    );
    c.wanxiang = installed;
    for (final slot in c.rimeAddons.values) {
      slot.status = installed;
    }
    await _pumpInputPage(tester, c);
    final variants = find.byKey(const ValueKey('wanxiang-variant-title'));
    await tester.ensureVisible(variants);
    await tester.pump();
    await tester.tap(variants);
    await tester.pumpAndSettle();
    expect(menuLineChecked(tester, '基础版'), isTrue);
    expect(menuLineChecked(tester, '小鹤'), isFalse);
    await tapMenuLine(tester, '小鹤');
    expect(find.text('万象拼音·小鹤'), findsOneWidget);
    c.selectWanxiangVariant('base');
    for (final busy in [false, true]) {
      c.busy = busy;
      await _pumpInputPage(tester, c);
      for (final (key, title, url) in const [
        ('wanxiang', '万象拼音·基础版', 'https://github.com/amzxyz/rime-wanxiang'),
        ('rime_mint', '薄荷拼音', 'https://github.com/Mintimate/oh-my-rime'),
        ('rime_frost', '白霜拼音', 'https://github.com/gaboolic/rime-frost'),
        (
          'triple_pinyin_lssp',
          AppStrings.rimeLssp,
          'https://github.com/arsenali/rime-triple-pinyin-lssp',
        ),
      ]) {
        c.actions.clear();
        await openSchemeMenu(tester, key);
        final repository = menuLine('仓库地址');
        expect(repository, findsOneWidget, reason: '$key busy=$busy');
        await tapMenuLine(tester, '仓库地址');
        expect(c.actions, ['open:$url']);

        c.actions.clear();
        final heading = find.descendant(
          of: schemeCard(key),
          matching: find.text(title),
        );
        await tester.ensureVisible(heading);
        await tester.pump();
        await tester.tap(
          heading,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(repository, findsOneWidget);
        expect(c.actions, isEmpty);
        await tester.tap(repository);
        await tester.pumpAndSettle();
        expect(c.actions, ['open:$url']);
      }
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('scheme card secondary tap opens its menu without activation', (
    tester,
  ) async {
    final c = _PackageController()
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'local-custom',
          source: 'local',
          displayName: 'Custom scheme',
          active: false,
          hasPackageZip: true,
        ),
      ];
    addTearDown(c.dispose);
    _size(tester, const Size(1000, 1200));
    for (final busy in [false, true]) {
      c.busy = busy;
      for (final key in {...schemes.keys, 'xmjd-feiding', 'local-custom'}) {
        await _pumpRow(tester, c, key);
        final selected = c.scheme;
        final title = key == 'local-custom'
            ? 'Custom scheme'
            : key.startsWith('xmjd')
            ? (key == 'xmjd' ? '星猫键道·顶功' : '星猫键道·非顶')
            : schemeDisplayName(key);
        await tester.tap(
          find.text(title),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingTile), findsNothing);
        expect(
          menuLine('仓库地址'),
          key == 'local-custom' ? findsNothing : findsOneWidget,
          reason: '$key busy=$busy',
        );
        final export = menuLine('导出方案 ZIP');
        expect(export, key == 'local-custom' ? findsOneWidget : findsNothing);
        if (key == 'local-custom') {
          expect(menuLineEnabled(tester, '导出方案 ZIP'), !busy);
        }
        expect(c.scheme, selected);
        expect(c.actions, isEmpty);
        if (key == 'local-custom' && !busy) {
          await tester.tap(export);
          expect(c.actions, ['export:local-custom']);
          c.actions.clear();
        } else {
          await tester.tap(find.byIcon(AppIcons.dots));
        }
        await tester.pumpAndSettle();
        expect(export, findsNothing);
        expect(menuLine('仓库地址'), findsNothing);
      }
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final latest in ['1', '2']) {
    testWidgets('Wanxiang variant replacement with latest=$latest', (
      tester,
    ) async {
      final c = _PackageController()
        ..wanxiang = const AddonStatusDto(
          installed: true,
          deployed: true,
          version: '1',
          variant: 'base',
          englishAvailable: false,
        )
        ..wanxiangLatestVersion = latest;
      addTearDown(c.dispose);
      _size(tester, const Size(1000, 1200));
      c.selectWanxiangVariant('pure');
      await _pumpAddons(tester, c);
      expect(schemeButton('wanxiang', '下载'), findsOneWidget);
      expect(find.widgetWithText(AppButton, AppStrings.update), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('add-on install controls work without a main scheme', (
    tester,
  ) async {
    final c = _PackageController()
      ..local = const LocalSchemaDto(
        installed: false,
        deployed: false,
        schemas: [],
      );
    c.addon = c.wanxiang;
    addTearDown(c.dispose);
    c.schemeLibraryTags.addAll(SchemeLibraryTag.values);
    await _pumpAddons(tester, c);
    expect(find.text(AppStrings.rimeMint), findsOneWidget);
    expect(find.text(AppStrings.rimeFrost), findsOneWidget);
    expect(find.text(AppStrings.rimeLssp), findsOneWidget);
    expect(find.text(AppStrings.bopomofo), findsOneWidget);
    expect(find.text(AppStrings.kagiroi), findsOneWidget);
    expect(find.text(AppStrings.jaroomaji), findsOneWidget);
    final installs = [
      for (final key in ['easy_en', 'wanxiang', ...c.rimeAddons.keys])
        ...tester.widgetList<AppButton>(schemeButton(key, '下载')),
    ];
    expect(installs, hasLength(9));
    expect(installs.every((button) => button.onPress != null), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'input hero identifies built-in packages and standalone add-ons',
    (tester) async {
      final c = _PackageController();
      addTearDown(c.dispose);
      _size(tester, const Size(1200, 1000));
      for (final (schema, name) in [
        ('easy_en', 'Easy English'),
        ('wanxiang', AppStrings.wanxiang),
        ('snow_jiandao', AppStrings.rimeSnow),
        ('triple_pinyin_lssp', AppStrings.rimeLssp),
      ]) {
        c.local = LocalSchemaDto(
          installed: true,
          deployed: true,
          schemas: [schema],
        );
        c.installedPackages = [
          if (schema == 'snow_jiandao')
            InstalledPackageDto(
              schemeKey: schema,
              active: true,
              hasPackageZip: true,
              version: 'standalone',
            ),
        ];
        const status = AddonStatusDto(
          installed: true,
          deployed: true,
          englishAvailable: true,
          version: 'standalone',
        );
        c.addon = status;
        c.wanxiang = status;
        c.rimeAddons['triple_pinyin_lssp']!.status = status;
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: c.info.platform,
            home: FScaffold(child: InputPage(controller: c)),
          ),
        );
        await tester.pumpAndSettle();
        expect(c.activeSchemeKey, schema);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('current-schema-selector')),
            matching: find.text(name),
          ),
          findsOneWidget,
        );
        expect(find.text('vstandalone'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      c.local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        schemas: ['wanxiang', 'keytao', 'easy_en'],
      );
      c.installedPackages = [];
      expect(c.activeSchemeKey, 'keytao');
    },
  );

  testWidgets(
    'empty schemes render the app and first-run setup on all platforms',
    (tester) async {
      _size(tester, const Size(1200, 1000));
      for (final platform in [
        BridgePlatform.macOs,
        BridgePlatform.android,
        BridgePlatform.ios,
      ]) {
        final c = _PackageController(platform)
          ..installedPackages = []
          ..local = const LocalSchemaDto(
            installed: false,
            deployed: false,
            schemas: [],
          );
        c.addon = c.wanxiang;
        if (c.isAndroid) c.storage = {'granted': false, 'writable': false};
        addTearDown(c.dispose);
        for (final completed in [true, false]) {
          await tester.pumpWidget(
            KeyTaoApp(
              key: ValueKey('${platform.name}-$completed'),
              controller: c,
              initialOnboarding: OnboardingDto(completed: completed),
            ),
          );
          await tester.pumpAndSettle();
          expect(c.setupReady, isFalse);
          expect(
            find.byType(OnboardingPage),
            completed ? findsNothing : findsOneWidget,
          );
          if (completed) {
            expect(
              find.descendant(
                of: find.byKey(const ValueKey('current-schema-selector')),
                matching: find.text(AppStrings.schemeMissing),
              ),
              findsOneWidget,
            );
          }
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        }
      }
    },
  );

  testWidgets('scheme page avoids overflow above a tall landscape keyboard', (
    tester,
  ) async {
    final c = _PackageController(BridgePlatform.ios)
      ..activePage = AppPage.input;
    addTearDown(c.dispose);
    _size(tester, const Size(667, 375));
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();
    final heading = find.text('输入工作台');
    expect(heading, findsOneWidget);
    final input = find.descendant(
      of: find.byKey(const ValueKey('workbench-trial-input')),
      matching: find.byType(EditableText),
    );
    await tester.ensureVisible(input);
    await tester.pump();
    await tester.showKeyboard(input);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // The header gives its room to the field.
    expect(heading, findsNothing);
    expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    final viewport = tester.getRect(
      find
          .descendant(
            of: find.byKey(const PageStorageKey('ime')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(viewport.height, greaterThan(0));
    expect(viewport.bottom, lessThanOrEqualTo(55));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(heading, findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('scheme busy transitions preserve the page scroll offset', (
    tester,
  ) async {
    final c = _PackageController(BridgePlatform.android);
    addTearDown(c.dispose);
    _size(tester, const Size(360, 800));
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: c.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: c,
            builder: (_, _) => InputPage(controller: c),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final scrollable = find
        .descendant(
          of: find.byKey(const PageStorageKey('ime')),
          matching: find.byType(Scrollable),
        )
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    final sourceButton = find.byKey(const ValueKey('add-scheme-button'));
    final icon = find.descendant(
      of: sourceButton,
      matching: find.byIcon(AppIcons.plus),
    );
    Focus.of(tester.element(icon)).requestFocus();
    await tester.pumpAndSettle();
    position.jumpTo(60);
    await tester.pumpAndSettle();
    for (final busy in [true, false, true, false]) {
      c.busy = busy;
      c.installError = busy ? '上传失败' : null;
      c.rebuild();
      await tester.pumpAndSettle();
      expect(position.pixels, closeTo(60, 0.01));
    }
    final input = find.descendant(
      of: find.byKey(const ValueKey('workbench-trial-input')),
      matching: find.byType(EditableText),
    );
    final inputFocus = tester.widget<EditableText>(input).focusNode;
    await tester.ensureVisible(input);
    await tester.pump();
    await tester.showKeyboard(input);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    position.jumpTo(60);
    await tester.pumpAndSettle();
    expect(inputFocus.hasFocus, isTrue);
    for (final busy in [true, false]) {
      c.busy = busy;
      c.rebuild();
      await tester.pumpAndSettle();
      expect(position.pixels, closeTo(60, 0.01));
    }
    final transfer = showCloudPackageTransfer(
      tester.element(find.byType(InputPage)),
      c,
      schemeKey: 'keytao',
    );
    await tester.pumpAndSettle();
    expect(position.pixels, closeTo(60, 0.01));
    expect(inputFocus.hasFocus, isFalse);
    await tester.tap(find.text('确认上传'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await transfer;
    expect(inputFocus.hasFocus, isFalse);
    expect(position.pixels, closeTo(60, 0.01));
    await tester.showKeyboard(input);
    await tester.pumpAndSettle();
    position.jumpTo(60);
    await tester.pumpAndSettle();
    final account = showAccountDialog(
      tester.element(find.byType(InputPage)),
      c,
    );
    await tester.pumpAndSettle();
    final download = showCloudPackageTransfer(
      tester.element(find.byType(DialogPane)),
      c,
      schemeKey: 'keytao',
      packageId: 'cloud-keytao',
      totalBytes: 1024,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await download;
    Navigator.of(tester.element(find.byType(DialogPane))).pop();
    await tester.pumpAndSettle();
    await account;
    expect(inputFocus.hasFocus, isFalse);
    expect(position.pixels, closeTo(60, 0.01));
    c.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        active: false,
        hasPackageZip: true,
      ),
    ];
    c.rebuild();
    await tester.pumpAndSettle();
    await tester.showKeyboard(input);
    await tester.pumpAndSettle();
    position.jumpTo(60);
    await tester.pumpAndSettle();
    final activate = find
        .byWidgetPredicate(
          (widget) =>
              (widget is AppButton && widget.label == '使用') ||
              (widget is Pressable && widget.label.startsWith('使用，')),
        )
        .first;
    await Scrollable.ensureVisible(tester.element(activate), alignment: .5);
    await tester.pumpAndSettle();
    final beforeActivation = position.pixels;
    await tester.tap(activate.hitTestable());
    await tester.pumpAndSettle();
    expect(inputFocus.hasFocus, isFalse);
    expect(position.pixels, closeTo(beforeActivation, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'an active package with an incomplete build is pending deployment',
    (tester) async {
      final c = _PackageController()
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            version: 'v1',
            active: true,
            hasPackageZip: true,
          ),
        ]
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: false,
          schemas: ['keytao'],
        );
      addTearDown(c.dispose);
      _size(tester, const Size(400, 860));
      await _pumpRow(tester, c, 'keytao');
      expect(find.text('使用中'), findsNothing);
      expect(find.text('待部署'), findsOneWidget);
      expect(find.widgetWithText(AppButton, AppStrings.deploy), findsOneWidget);
      const deployError =
          '方案 english：缺少构建产物 build/english.schema.yaml: No such file or directory';
      c.deploySteps.add(const DeployStep(deployError, DeployStepState.failed));
      await _pumpRow(tester, c, 'keytao');
      expect(find.text('使用中'), findsNothing);
      expect(find.text('部署失败'), findsOneWidget);
      expect(find.text(deployError), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'a Git scheme keeps its usable build while deployment is queued',
    (tester) async {
      const key = 'local-evo';
      final c = _PackageController(BridgePlatform.windows)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: key,
            active: true,
            hasPackageZip: true,
            source: 'local',
            version: '90fea1d09811',
            displayName: '进化键道',
            git: GitSchemeConfigDto(
              repoUrl: 'https://example.org/evo',
              mode: 'branch',
            ),
          ),
        ]
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: false,
          buildAvailable: true,
          installedScheme: key,
          schemas: ['evo'],
        );
      addTearDown(c.dispose);
      _size(tester, const Size(1200, 1000));
      await _pumpRow(tester, c, key);
      expect(find.widgetWithText(StatusBadge, '使用中'), findsOneWidget);
      expect(find.text(AppStrings.pendingDeploy), findsNothing);
      expect(find.text(AppStrings.packageDeployQueued), findsOneWidget);

      c.local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        installedScheme: key,
        schemas: ['evo'],
      );
      c.deploySteps.addAll(const [
        DeployStep(
          'Another package failed',
          DeployStepState.failed,
          packageKey: 'keytao',
        ),
        DeployStep('Deployment failed', DeployStepState.failed),
      ]);
      await _pumpRow(tester, c, key);
      expect(find.widgetWithText(StatusBadge, '使用中'), findsOneWidget);
      expect(find.text(AppStrings.deployFailed), findsNothing);

      c.local = const LocalSchemaDto(
        installed: true,
        deployed: false,
        buildAvailable: true,
        installedScheme: key,
        schemas: ['evo'],
      );
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: FScaffold(child: InputPage(controller: c)),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('workbench-current-card')),
          matching: find.text(AppStrings.packageDeployQueued),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'a dirty build automatically deploys and keeps switches available',
    (tester) async {
      final core = _SchemaSwitchCore()
        ..deployGate = Completer<void>()
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: false,
          buildAvailable: true,
          installedScheme: 'local-jd-v3-6-6',
          schemas: ['JD6'],
        );
      RustLib.initMock(api: core);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/packages',
        ),
      );
      addTearDown(() async {
        c.dispose();
        await core.events.close();
        RustLib.dispose();
      });

      await c.refreshState();
      await core.deployStarted.future;
      expect(c.isDeploying, isTrue);
      expect(c.local?.deployed, isFalse);
      expect(c.schemaSwitches.map((entry) => entry.name), ['jffh']);
      _size(tester, const Size(1000, 900));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) => InputPage(controller: c),
            ),
          ),
        ),
      );
      expect(find.text('方案开关'), findsOneWidget);
      final choice = find.byWidgetPredicate(
        (widget) => widget is Segmented<int> && widget.label == '简繁',
      );
      expect(tester.widget<Segmented<int>>(choice).onChanged, isNull);
      core.deployGate!.complete();
      await tester.pumpAndSettle();
      expect(c.local?.deployed, isTrue);
      expect(c.isDeploying, isFalse);
      expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
      expect(tester.widget<Segmented<int>>(choice).onChanged, isNotNull);
    },
  );

  testWidgets('package cards keep their own logo throughout deployment', (
    tester,
  ) async {
    final c = _PackageController()
      ..local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        schemas: ['xmjd6'],
        installedScheme: 'xmjd',
      )
      ..activeSchemaLogoPath = 'assets/logo.png';
    addTearDown(c.dispose);
    _size(tester, const Size(1200, 800));
    for (final logoPath in [File('assets/logo.png').absolute.path, null]) {
      c.installedPackages = [
        InstalledPackageDto(
          schemeKey: 'xmjd',
          active: true,
          hasPackageZip: true,
          logoPath: logoPath,
        ),
      ];
      for (final operation in [null, OperationKind.deploy, null]) {
        c.operation = operation;
        c.deployingSchemeKey = operation == OperationKind.deploy
            ? 'xmjd'
            : null;
        c.busy = operation != null;
        c.progress = AppStrings.deployingLibrime;
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: c.info.platform,
            home: FScaffold(
              child: SchemePackageRow(controller: c, schemeKey: 'xmjd'),
            ),
          ),
        );
        final deploying = operation == OperationKind.deploy;
        final button = find.widgetWithText(AppButton, AppStrings.deploying);
        expect(button, deploying ? findsOneWidget : findsNothing);
        if (deploying) expect(tester.widget<AppButton>(button).busy, isTrue);
        expect(find.widgetWithText(StatusBadge, '使用中'), findsOneWidget);
        // Deployment state stays inline on the button without expanding the card.
        expect(find.text(AppStrings.deployingLibrime), findsNothing);
        c.deployingSchemeKey = 'keytao';
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: c.info.platform,
            home: FScaffold(
              child: SchemePackageRow(controller: c, schemeKey: 'xmjd'),
            ),
          ),
        );
        expect(find.widgetWithText(StatusBadge, '使用中'), findsOneWidget);
        expect(button, findsNothing);
        expect(find.text(AppStrings.deployingLibrime), findsNothing);
        final logo = find.byType(SchemaLogo);
        expect(logo, logoPath == null ? findsNothing : findsOneWidget);
        if (logoPath != null) {
          final image = tester.widget<Image>(
            find.descendant(of: logo, matching: find.byType(Image)),
          );
          expect((image.image as FileImage).file.path, logoPath);
        }
      }
    }
  });

  testWidgets('schema logos use the global logo only without a package key', (
    tester,
  ) async {
    final c = _PackageController()
      ..local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        installedScheme: 'local-moran',
        schemas: ['moran'],
      )
      ..activeSchemaLogoPath = 'assets/logo.png'
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'local-moran',
          active: true,
          hasPackageZip: true,
        ),
      ];
    addTearDown(c.dispose);
    for (final schemeKey in ['local-moran', 'missing', null]) {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: SchemaLogo(
            controller: c,
            size: 32,
            schemeKey: schemeKey,
            appLogoFallback: false,
          ),
        ),
      );
      expect(
        find.byType(Image),
        schemeKey == null ? findsOneWidget : findsNothing,
      );
      if (schemeKey == null) {
        final image = tester.widget<Image>(find.byType(Image));
        expect((image.image as FileImage).file.path, c.activeSchemaLogoPath);
      }
    }
  });

  testWidgets('a logo replacement keeps its image element mounted', (
    tester,
  ) async {
    final c = _PackageController(BridgePlatform.windows)
      ..activeSchemaLogoPath = 'assets/logo.png';
    addTearDown(c.dispose);
    Future<void> pumpLogo() => tester.pumpWidget(
      KeyTaoTheme(
        platform: c.info.platform,
        home: SchemaLogo(controller: c, size: 32),
      ),
    );
    await pumpLogo();
    final logo = find.byType(Image);
    final element = tester.element(logo);
    c.activeSchemaLogoPath = File('assets/logo.png').absolute.path;
    await pumpLogo();

    expect(tester.element(logo), same(element));
    expect(tester.widget<Image>(logo).gaplessPlayback, isTrue);
  });

  testWidgets('uninstalled cards keep the remote version and download action', (
    tester,
  ) async {
    final c = _PackageController();
    addTearDown(c.dispose);
    c.availableVersions['txjx'] = 'v2026.11.29';
    c.availableVersions['snow_jiandao'] = 'v1.0';
    for (final width in [260.0, 550.0]) {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: FScaffold(
            child: Center(
              child: SizedBox(
                width: width,
                child: SchemePackageRow(controller: c, schemeKey: 'txjx'),
              ),
            ),
          ),
        ),
      );
      final version = find.text('v2026.11.29');
      expect(find.text('未安装'), findsNothing);
      expect(find.text('云端'), findsNothing);
      expect(version, findsOneWidget);
      expect(find.text('v1.0'), findsNothing);
      expect(find.text('下载'), findsOneWidget);
      expect(find.text('更新'), findsNothing);
    }
  });

  testWidgets('package rows expose only applicable actions', (tester) async {
    final c = _PackageController();
    addTearDown(c.dispose);
    _size(tester, const Size(720, 800));
    final cases = [
      (package: null, update: false, labels: ['下载'], calls: ['install:keytao']),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: true,
          inUse: false,
          hasPackageZip: true,
        ),
        update: false,
        labels: ['使用', '卸载'],
        calls: ['activate:keytao', 'remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: true,
          hasPackageZip: true,
        ),
        update: false,
        labels: ['卸载'],
        calls: ['remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: true,
          hasPackageZip: false,
        ),
        update: false,
        labels: ['卸载'],
        calls: ['remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: false,
          hasPackageZip: true,
        ),
        update: false,
        labels: ['使用', '卸载'],
        calls: ['activate:keytao', 'remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: false,
          hasPackageZip: false,
        ),
        update: false,
        labels: ['下载', '卸载'],
        calls: ['download:keytao', 'remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: false,
          hasPackageZip: true,
        ),
        update: true,
        labels: ['更新', '使用', '卸载'],
        calls: ['update:keytao', 'activate:keytao', 'remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: true,
          hasPackageZip: true,
        ),
        update: true,
        labels: ['更新', '卸载'],
        calls: ['update:keytao', 'remove:keytao'],
      ),
      (
        package: const InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1',
          active: true,
          hasPackageZip: false,
        ),
        update: true,
        labels: ['更新', '卸载'],
        calls: ['update:keytao', 'remove:keytao'],
      ),
    ];
    for (final entry in cases) {
      c
        ..busy = false
        ..installedPackages = [if (entry.package != null) entry.package!]
        ..schemeUpdates = [if (entry.update) _update];
      c.actions.clear();
      await _pumpRow(tester, c, 'keytao');
      final row = find.byType(SchemePackageRow);
      expect(find.text('键道6'), findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.byType(SchemaLogo)),
        findsNothing,
      );
      expect(
        _buttons(tester, row).map((button) => button.label),
        entry.labels.where((label) => label != '卸载'),
      );
      expect(find.text('自造词'), findsNothing);
      expect(find.text('卸载'), findsNothing);
      expect(
        find.widgetWithText(StatusBadge, '使用中'),
        entry.package?.active == true && entry.package!.inUse
            ? findsOneWidget
            : findsNothing,
      );
      if (entry.package != null) {
        expect(find.text(entry.update ? 'v1 → v2' : 'v1'), findsOneWidget);
      }
      for (final label in entry.labels) {
        if (label == '卸载') {
          await openSchemeMenu(tester, 'keytao');
          await tapMenuLine(tester, label);
          await answer(tester, label);
        } else {
          await tester.tap(schemeButton('keytao', label));
        }
        await tester.pumpAndSettle();
      }
      expect(c.actions, entry.calls);
      if (entry.package?.active == true) {
        await openSchemeMenu(tester, 'keytao');
        expect(menuLine('自造词'), findsOneWidget);
        expect(menuLine('卸载'), findsOneWidget);
        expect(menuLine('重新部署'), findsOneWidget);
        if (!entry.package!.hasPackageZip && !entry.update) {
          await tapMenuLine(tester, '下载');
          expect(c.actions.last, 'download:keytao');
        } else {
          expect(menuLine('下载'), findsNothing);
          await closeMenu(tester);
        }
      }
      c.busy = true;
      await _pumpRow(tester, c, 'keytao');
      expect(
        _buttons(tester, row).map((button) => button.onPress),
        everyElement(isNull),
      );
      if (entry.package != null) {
        await openSchemeMenu(tester, 'keytao');
        expect(_enabledLines(tester), [AppStrings.changelog, '打开方案目录', '仓库地址']);
        await closeMenu(tester);
      }
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final platform in [BridgePlatform.macOs, BridgePlatform.ios]) {
    testWidgets('${platform.name}: 更新内容 of 键道6 while another scheme is '
        'selected', (tester) async {
      final api = _SchemaSwitchCore()..delayReleases = true;
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final c = _PackageController(platform)
        ..scheme = 'txjx'
        ..latestRelease = null
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'txjx',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: false,
            hasPackageZip: true,
          ),
        ];
      addTearDown(c.dispose);
      _size(tester, const Size(390, 844));
      await _pumpRow(tester, c, 'keytao');
      Finder shown(Finder of) =>
          find.descendant(of: find.byType(DialogPane), matching: of);
      Future<void> openIt() async {
        await openSchemeMenu(tester, 'keytao');
        await tapMenuLine(tester, AppStrings.changelog);
      }

      await openIt();
      expect(shown(find.byType(Skeleton)), findsOneWidget);
      api.latestRequests.last.completeError('offline');
      await settle(tester);
      expect(shown(find.textContaining('offline')), findsOneWidget);
      await tester.tap(shown(find.text('重试')));
      await settle(tester);
      expect(shown(find.byType(Skeleton)), findsOneWidget);
      api.latestRequests.last.complete(release);
      await settle(tester);
      expect(shown(find.text('Release 更新内容')), findsOneWidget);
      expect(shown(find.text('Release notes')), findsOneWidget);
      await answer(tester, AppStrings.close);

      // A release may come without a text.
      await openIt();
      api.latestRequests.last.complete(
        const ReleaseInfoDto(
          version: 'v3',
          name: '',
          publishedAt: '',
          body: '',
          downloadUrl: '',
        ),
      );
      await settle(tester);
      expect(shown(find.text('v3 更新内容')), findsOneWidget);
      expect(shown(find.byType(EmptyState)), findsOneWidget);
      await answer(tester, AppStrings.close);

      expect(api.latestRequests, hasLength(3));
      expect(c.scheme, 'txjx', reason: 'reading selects nothing');

      // Also before 键道6 is installed.
      c.installedPackages = [c.installedPackages.first];
      await _pumpRow(tester, c, 'keytao');
      await openSchemeMenu(tester, 'keytao');
      expect(menuLineEnabled(tester, AppStrings.changelog), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'package menu opens when busy changes between pointer down and up',
    (tester) async {
      final c = _PackageController(BridgePlatform.windows)
        ..accountUser = const AccountUserDto(id: 1)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'local-custom',
            source: 'local',
            active: false,
            hasPackageZip: true,
            supportsUserWords: false,
          ),
        ];
      addTearDown(c.dispose);
      _size(tester, const Size(360, 800));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: c.info.platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: c,
              builder: (_, _) =>
                  SchemePackageRow(controller: c, schemeKey: 'local-custom'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(AppIcons.dots)),
      );
      c.busy = true;
      c.rebuild();
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(menuLine('导出方案 ZIP'), findsOneWidget);
      expect(menuLine(AppStrings.grammarModelMenu), findsOneWidget);
      expect(_enabledLines(tester), ['打开方案目录']);
      expect(c.actions, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('custom words action follows package support', (tester) async {
    final c = _PackageController();
    addTearDown(c.dispose);
    _size(tester, const Size(720, 800));
    for (final active in [false, true]) {
      for (final supportsUserWords in [false, true]) {
        c.installedPackages = [
          InstalledPackageDto(
            schemeKey: 'keydo',
            active: active,
            hasPackageZip: true,
            supportsUserWords: supportsUserWords,
          ),
        ];
        await _pumpRow(tester, c, 'keydo');
        await openSchemeMenu(tester, 'keydo');
        expect(find.text('仓库地址'), findsOneWidget);
        expect(
          find.text('自造词'),
          supportsUserWords ? findsOneWidget : findsNothing,
        );
        await closeMenu(tester);
        expect(tester.takeException(), isNull);
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('scheme tags filter and order shelf cards by drag', (
    tester,
  ) async {
    final c = _PackageController()
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'local-rime-wubi86',
          source: 'git',
          git: GitSchemeConfigDto(
            repoUrl: 'https://github.com/rime/rime-wubi',
            mode: 'branch',
          ),
          active: false,
          hasPackageZip: true,
        ),
      ];
    addTearDown(c.dispose);
    _size(tester, const Size(1200, 1000));
    await _pumpInputPage(tester, c);
    Finder card(String key) => find.byKey(ValueKey('shelf-scheme-$key'));
    Finder tag(String key) => find.byKey(ValueKey('scheme-tag-$key'));
    final wubi = card('local-rime-wubi86');
    void expectBefore(String first, String second) {
      final order = [
        for (final card in tester.widgetList(find.byType(SchemeCard)))
          (card.key! as ValueKey<String>).value,
      ];
      expect(
        order.indexOf('shelf-scheme-$first'),
        lessThan(order.indexOf('shelf-scheme-$second')),
      );
    }

    expect(c.schemeLibraryTags, SchemeLibraryTag.recommended);
    expect(tag('mine'), findsOneWidget);
    expect(wubi, findsNothing);
    await showAllSchemes(tester);
    expect(wubi, findsOneWidget);
    for (final extra in SchemeLibraryTag.values) {
      if (!SchemeLibraryTag.recommended.contains(extra)) {
        await tester.tap(tag(extra.name));
        await tester.pumpAndSettle();
      }
    }
    expect(c.schemeLibraryTags, SchemeLibraryTag.recommended);
    expect(wubi, findsNothing);
    await tester.tap(tag('wubi'));
    await tester.pumpAndSettle();
    expect(wubi, findsOneWidget);
    expectBefore('keytao', 'local-rime-wubi86');
    expectBefore('local-rime-wubi86', 'txjx');
    expectBefore('txjx', 'wanxiang');
    final origin = tester.getCenter(tag('pinyin'));
    final target = tester.getCenter(tag('jiandao'));
    final drag = await tester.startGesture(
      origin,
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-12, 0));
    await tester.pump();
    await drag.moveTo(target);
    await tester.pump();
    await drag.up();
    await drag.removePointer();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expectBefore('keytao', 'wanxiang');
    expectBefore('wanxiang', 'txjx');
    const importedKey = 'local-custom';
    c.installedPackages = [
      ...c.installedPackages,
      const InstalledPackageDto(
        schemeKey: importedKey,
        source: 'local',
        active: false,
        hasPackageZip: true,
      ),
    ];
    c.rebuild();
    await tester.pumpAndSettle();
    expect(tag('mine'), findsOneWidget);
    expect(
      tester.getTopLeft(tag('mine')).dx,
      lessThan(tester.getTopLeft(tag('jiandao')).dx),
    );
    expectBefore('keytao', importedKey);
    expectBefore(importedKey, 'local-rime-wubi86');
    await tester.tap(tag('mine'));
    await tester.pumpAndSettle();
    expect(card(importedKey), findsNothing);
    c.installedPackages = c.installedPackages
        .where((package) => package.schemeKey != importedKey)
        .toList();
    c.rebuild();
    await tester.pumpAndSettle();
    expect(tag('mine'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final platform in [BridgePlatform.macOs, BridgePlatform.android]) {
    testWidgets(
      '${platform.name} library lists each installed scheme once and models below',
      (tester) async {
        final c = _PackageController(platform)
          ..installedPackages = const [
            InstalledPackageDto(
              schemeKey: 'local-custom',
              active: false,
              source: 'local',
              displayName: 'Custom scheme',
              hasPackageZip: true,
            ),
            InstalledPackageDto(
              schemeKey: 'local-git',
              active: false,
              source: 'git',
              displayName: 'Git demo',
              hasPackageZip: true,
              git: GitSchemeConfigDto(
                repoUrl: 'https://github.com/acme/demo',
                mode: 'release',
              ),
            ),
          ]
          ..wanxiangGrammar = WanxiangGrammarStatusDto(
            available: true,
            installed: false,
            version: '',
            size: BigInt.zero,
            enabledPackages: const [],
          );
        c.rimeAddons['rime_mint']!.status = c.addon;
        c.grammarModels = GrammarModelsOverviewDto(
          available: true,
          models: [
            ...c.effectiveGrammarModels,
            GrammarModelItemDto(
              id: 'metasequoia-25m',
              name: '水杉 25M',
              shortName: '水杉 25M',
              description: '',
              repoUrl: '',
              installed: false,
              version: '',
              size: BigInt.zero,
            ),
          ],
          packageModels: const {},
        );
        addTearDown(c.dispose);
        _size(tester, const Size(390, 844));
        await _pumpInputPage(tester, c);
        await showAllSchemes(tester);
        final schemeShelf = find.byKey(const ValueKey('scheme-shelf'));
        final modelShelf = find.byKey(const ValueKey('model-shelf'));
        double top(String key) =>
            tester.getTopLeft(find.byKey(ValueKey(key))).dy;
        void expectSchemeBefore(String first, String second) {
          Offset position(String key) =>
              tester.getTopLeft(find.byKey(ValueKey('shelf-scheme-$key')));
          final a = position(first);
          final b = position(second);
          final sameRow = (a.dy - b.dy).abs() < 1;
          expect(
            sameRow ? a.dx < b.dx : a.dy < b.dy,
            isTrue,
            reason: '$first ($a) should precede $second ($b)',
          );
        }

        expectSchemeBefore('keytao', 'local-custom');
        expectSchemeBefore('local-custom', 'local-git');
        expectSchemeBefore('local-git', 'rime_mint');
        expectSchemeBefore('rime_mint', 'txjx');
        expect(
          top('shelf-model-wanxiang-lts-zh-hans'),
          lessThan(top('shelf-model-metasequoia-25m')),
        );
        expect(
          top('shelf-model-metasequoia-25m'),
          lessThan(top('shelf-model-zh-hans-t-essay-bgw')),
        );
        c.usage['local-git'] = 5;
        c.rebuild();
        await tester.pumpAndSettle();
        expectSchemeBefore('local-git', 'local-custom');
        for (final key in [
          ...schemes.keys,
          'local-custom',
          'local-git',
          'rime_mint',
          'easy_en',
        ]) {
          expect(
            find.descendant(
              of: schemeShelf,
              matching: find.byKey(ValueKey('shelf-scheme-$key')),
            ),
            findsOneWidget,
            reason: key,
          );
        }
        expect(
          find.descendant(of: schemeShelf, matching: schemeCard('wanxiang')),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(modelShelf).dy,
          greaterThan(tester.getBottomLeft(schemeShelf).dy),
        );
        await _openAddSchemes(tester);
        expect(find.byKey(const ValueKey('add-local-scheme')), findsOneWidget);
        expect(find.byKey(const ValueKey('add-custom-scheme')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DialogPane),
            matching: find.text('万象拼音'),
          ),
          findsNothing,
        );
        Navigator.of(tester.element(find.byType(DialogPane))).pop();
        await tester.pumpAndSettle();
        final install = schemeButton('wanxiang', '下载');
        await tester.ensureVisible(install);
        await tester.pumpAndSettle();
        await tester.tap(install);
        expect(c.actions.last, 'wanxiang:true');
        await openSchemeMenu(tester, 'local-git');
        expect(menuLine('配置 Git 来源'), findsOneWidget);
        expect(menuLine(AppStrings.checkUpdate), findsOneWidget);
        await closeMenu(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('local package menu allows deleting active packages', (
    tester,
  ) async {
    final c = _PackageController()..accountUser = const AccountUserDto(id: 1);
    addTearDown(c.dispose);
    _size(tester, const Size(720, 800));
    for (final active in [true, false]) {
      c.installedPackages = [
        InstalledPackageDto(
          schemeKey: 'local-custom',
          source: 'local',
          active: active,
          hasPackageZip: true,
        ),
      ];
      c.actions.clear();
      c.syncedSchemes.clear();
      await _pumpRow(tester, c, 'local-custom');
      expect(find.text('重新导入'), findsNothing);
      expect(find.text('随账号同步'), findsNothing);
      expect(find.text('卸载'), findsNothing);
      await openSchemeMenu(tester, 'local-custom');
      expect(find.text('上传'), active ? findsOneWidget : findsNothing);
      expect(find.text('卸载'), findsOneWidget);
      expect(menuLineChecked(tester, '随账号同步'), isFalse);
      await tapMenuLine(tester, '随账号同步');
      expect(c.actions, ['sync:local-custom:true']);
      await openSchemeMenu(tester, 'local-custom');
      expect(menuLineChecked(tester, '随账号同步'), isTrue);
      await tapMenuLine(tester, '重新导入');
      expect(find.text('重新导入本地方案'), findsOneWidget);
      expect(find.textContaining('导入后会替换现有的'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('import-local-source-button')),
      );
      await tester.pumpAndSettle();
      expect(c.actions.last, 'import:local-custom:either');
      await openSchemeMenu(tester, 'local-custom');
      await tapMenuLine(tester, '卸载');
      expect(c.actions.last, 'import:local-custom:either');
      await answer(tester, '卸载');
      expect(c.actions.last, 'remove:local-custom');
      expect(tester.takeException(), isNull);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'non-unified platform import dialog offers a folder or a ZIP or 7z archive',
    (tester) async {
      final c = _PackageController(BridgePlatform.windows);
      addTearDown(c.dispose);
      _size(tester, const Size(900, 800));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.windows,
          home: FScaffold(child: InputPage(controller: c)),
        ),
      );
      await tester.pumpAndSettle();
      await _openAddSchemes(tester);
      final add = find.byKey(const ValueKey('add-local-scheme'));
      await tester.ensureVisible(add);
      await tester.pump();
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('import-local-source-button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('import-local-source-button')),
      );
      await tester.pumpAndSettle();
      await tapMenuLine(tester, '选择 Rime 文件夹');
      expect(c.actions, ['import:null:folder']);

      await _openAddSchemes(tester);
      await tester.tap(add);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('import-local-source-button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择 ZIP 或 7z 压缩包'), findsOneWidget);
      await tapMenuLine(tester, '选择 ZIP 或 7z 压缩包');
      expect(c.actions, ['import:null:folder', 'import:null:zip']);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('installed xmjd variants share a switchable home card', (
    tester,
  ) async {
    final c = _PackageController()
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'xmjd',
          version: '20261104',
          active: true,
          hasPackageZip: true,
        ),
        InstalledPackageDto(
          schemeKey: 'xmjd-feiding',
          version: '20261103',
          active: false,
          hasPackageZip: true,
        ),
      ];
    addTearDown(c.dispose);
    _size(tester, const Size(1200, 900));
    await _pumpInputPage(tester, c);
    final catalogue = find.byKey(const ValueKey('scheme-shelf'));
    Finder title(String text) =>
        find.descendant(of: catalogue, matching: find.text(text));
    expect(title('星猫键道·顶功'), findsOneWidget);
    expect(title('星猫键道·非顶'), findsNothing);
    expect(find.text('20261104'), findsOneWidget);
    expect(find.text('20261103'), findsNothing);
    expect(find.text('非顶'), findsNothing);
    await tester.ensureVisible(title('星猫键道·顶功'));
    await tester.pump();
    await tester.tap(title('星猫键道·顶功'));
    await tester.pumpAndSettle();
    expect(find.text('顶功'), findsOneWidget);
    await tester.tap(find.text('非顶'));
    await tester.pumpAndSettle();
    expect(c.scheme, 'xmjd-feiding');
    expect(find.byKey(const ValueKey('scheme-package-xmjd')), findsNothing);
    expect(
      find.byKey(const ValueKey('scheme-package-xmjd-feiding')),
      findsOneWidget,
    );
    expect(find.text('20261104'), findsNothing);
    expect(find.text('20261103'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('scheme-package-xmjd-feiding')),
        matching: find.byIcon(AppIcons.chevronDown),
      ),
      findsOneWidget,
    );
    expect(find.text('非顶'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final size in [const Size(360, 800), const Size(1000, 760)]) {
    testWidgets('update banner and input tab indicator at $size', (
      tester,
    ) async {
      final c = _PackageController()..schemeUpdates = [_update];
      addTearDown(c.dispose);
      _size(tester, size);
      const channel = MethodChannel('ink.rea.keytao/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();
      final banner = find.byType(SchemeUpdateBanner);
      final update = find.descendant(
        of: banner,
        matching: find.widgetWithText(AppButton, '更新'),
      );
      final close = find.descendant(
        of: banner,
        matching: find.bySemanticsLabel('关闭'),
      );
      expect(banner, findsOneWidget);
      expect(
        find.descendant(of: banner, matching: find.text('键道6')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: banner, matching: find.text('→ v2')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('nav-ime')),
          matching: find.byKey(const ValueKey('scheme-update-indicator')),
        ),
        findsOneWidget,
      );
      await tester.tap(update);
      await tester.pump();
      expect(c.actions, ['update:keytao']);
      c.busy = true;
      c.rebuild();
      await tester.pumpAndSettle();
      expect(tester.widget<AppButton>(update).onPress, isNull);
      // Nobody can close it while something runs.
      expect(close, findsNothing);

      // While updating this scheme: message, percent, progress bar, cancel.
      c.operation = OperationKind.install;
      c.installingSchemeKey = 'keytao';
      c.installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 42,
        message: '正在下载键道6',
      );
      c.rebuild();
      await tester.pump();
      final progress = find.descendant(
        of: banner,
        matching: find.byType(AppProgress),
      );
      expect(update, findsNothing);
      expect(tester.widget<AppProgress>(progress).value, .42);
      for (final text in ['正在下载键道6', '42%']) {
        expect(
          find.descendant(of: banner, matching: find.text(text)),
          findsOneWidget,
        );
      }
      expect(
        find.descendant(
          of: banner,
          matching: find.widgetWithText(AppButton, '取消'),
        ),
        findsOneWidget,
      );

      // While deploying after the download: status and an endless bar.
      c.operation = OperationKind.deploy;
      c.deployingSchemeKey = 'keytao';
      c.installProgress = null;
      c.progress = '正在部署方案…';
      c.rebuild();
      await tester.pump();
      expect(tester.widget<AppProgress>(progress).value, isNull);
      expect(
        find.descendant(of: banner, matching: find.byType(AppButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: banner, matching: find.text('正在部署方案…')),
        findsOneWidget,
      );

      c.installingSchemeKey = null;
      c.deployingSchemeKey = null;
      c.operation = null;
      c.progress = '';
      c.busy = false;
      c.rebuild();
      await tester.pumpAndSettle();
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(banner, findsNothing);
      expect(c.actions.last, 'dismiss:keytao');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('nav-ime')),
          matching: find.byKey(const ValueKey('scheme-update-indicator')),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets(
    'confirming post-download schema selection closes before deployment ends',
    (tester) async {
      final schemaSave = Completer<bool>();
      final c = _PackageController()
        ..schemaSave = schemaSave
        ..schemasResult = const [
          PackageSchemaDto(id: 's1', name: '冰雪键道', selected: true),
          PackageSchemaDto(id: 's2', name: '冰雪双拼', selected: true),
          PackageSchemaDto(id: 's3', name: '冰雪三拼', selected: false),
          PackageSchemaDto(id: 's4', name: '冰雪四拼', selected: false),
        ];
      addTearDown(c.dispose);
      _size(tester, const Size(1000, 760));
      await _pumpInputPage(tester, c);

      c.requestSchemaSelectionPrompt('snow_jiandao', activateOnConfirm: true);
      await tester.pumpAndSettle();

      expect(find.text('选择方案'), findsOneWidget);
      expect(find.text('冰雪键道'), findsWidgets);
      expect(find.text('冰雪四拼'), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byType(DialogPane),
          matching: find.widgetWithText(AppButton, '部署'),
        ),
      );
      await tester.pumpAndSettle();

      expect(c.actions, ['schemas:snow_jiandao:s1,s2:activate']);
      expect(find.text('选择方案'), findsNothing);
      expect(schemaSave.isCompleted, isFalse);
      schemaSave.complete(true);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('input page opens the active isolated scheme directory', (
    tester,
  ) async {
    final c = _PackageController()
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'rime_ice',
          version: '2026.06.30',
          active: true,
          inUse: true,
          hasPackageZip: true,
        ),
      ]
      ..local = const LocalSchemaDto(
        installed: true,
        deployed: true,
        schemas: ['rime_ice'],
        installedScheme: 'rime_ice',
      );
    addTearDown(c.dispose);
    _size(tester, const Size(1000, 760));
    await _pumpInputPage(tester, c);

    expect(c.activeSchemeDir, '${c.defaultDir}/runtime/rime_ice');
    final fixture = Directory.systemTemp.createTempSync('keytao-scheme-open-');
    addTearDown(() => fixture.deleteSync(recursive: true));
    c.temporaryRoot = fixture.path;
    final target = Directory('${fixture.path}/runtime/rime_ice')
      ..createSync(recursive: true);
    final open = find.byKey(const ValueKey('input-open-directory-button'));
    await tester.ensureVisible(open);
    await tester.pump();
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(c.actions, ['open:${target.path}']);
    c.busy = true;
    c.operation = OperationKind.deploy;
    c.rebuild();
    await tester.pump();
    expect(
      tester
          .widget<AppButton>(find.byKey(const ValueKey('rime-sync-button')))
          .onPress,
      isNull,
    );
    await tester.ensureVisible(open);
    await tester.pump();
    await tester.tap(open);
    await tester.pump(const Duration(milliseconds: 120));
    expect(c.actions, ['open:${target.path}', 'open:${target.path}']);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'local import selection dialog groups same-family schemas and returns selected IDs',
    (tester) async {
      _size(tester, const Size(1000, 760));
      List<String>? picked;
      const inspection = LocalImportInspectionDto(
        groups: [
          LocalImportGroupDto(
            primarySchemaId: 'keytao',
            displayName: '键道6',
            schemas: [
              PackageSchemaDto(id: 'keytao', name: '键道6', selected: true),
              PackageSchemaDto(id: 'keytao-bj', name: '键道6并击', selected: true),
              PackageSchemaDto(id: 'keytao-dz', name: '键道6单字', selected: true),
            ],
          ),
          LocalImportGroupDto(
            primarySchemaId: 'rime_ice',
            displayName: '雾凇拼音',
            schemas: [
              PackageSchemaDto(id: 'rime_ice', name: '雾凇拼音', selected: true),
            ],
          ),
        ],
        totalSchemas: 4,
      );
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: Builder(
              builder: (context) => Center(
                child: AppButton(
                  '打开导入选择',
                  onPress: () async {
                    picked = await showLocalImportSchemaSelection(
                      context,
                      inspection,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开导入选择'));
      await tester.pumpAndSettle();

      expect(find.text('选择要导入的方案'), findsOneWidget);
      expect(find.text('3 个子方案'), findsOneWidget);
      expect(find.text('键道6并击'), findsOneWidget);
      expect(find.text('键道6单字'), findsOneWidget);
      expect(find.text('导入 (4)'), findsOneWidget);

      await tester.tap(find.text('键道6单字'));
      await tester.pumpAndSettle();
      expect(find.text('导入 (3)'), findsOneWidget);

      await tester.tap(find.text('导入 (3)'));
      await tester.pumpAndSettle();

      expect(picked, ['keytao', 'keytao-bj', 'rime_ice']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
