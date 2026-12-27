import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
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
import 'package:keytao/src/ui/components/components.dart'
    show DialogPane, AppButton, AppProgress;
import 'package:keytao/src/ui/input_page.dart';
import 'package:keytao/src/ui/login.dart' show showAccountDialog;
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/onboarding.dart';
import 'package:keytao/src/ui/package_schema_selection.dart'
    show showLocalImportSchemaSelection;
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/scheme_page.dart';
import 'package:keytao/src/ui/settings.dart' show showCloudPackageTransfer;
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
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
  Future<bool> switchPackage(String key, {String? schemaId}) =>
      activateSchemePackage(schemaId == null ? key : '$key:$schemaId');

  @override
  Future<bool> updateSchemePackage(String key) async {
    actions.add('update:$key');
    return true;
  }

  @override
  Future<bool> downloadSchemePackage(String key) async {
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
        child: SchemePackageRow(controller: controller, schemeKey: key),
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

List<String> _actionLabels(WidgetTester tester) => tester
    .widgetList<ActionButton>(find.byType(ActionButton))
    .map((button) => button.label)
    .where((label) => const {'下载', '重新下载', '更新', '使用', '卸载'}.contains(label))
    .toList();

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
    final more = find.byIcon(AppIcons.dots);
    final buildCache = find.widgetWithText(FItem, '释放编译缓存');
    final imeJdCache = find.widgetWithText(FItem, '释放 ime-jd 词典');

    c.installedPackages = [package()];
    await _pumpRow(tester, c, key);
    expect(find.textContaining('可释放'), findsNothing);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: buildCache, matching: find.text('2.0 MB')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: imeJdCache, matching: find.text('1.0 MB')),
      findsOneWidget,
    );

    await tester.tap(buildCache);
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    expect(find.textContaining('可释放 2.0 MB'), findsOneWidget);
    expect(c.actions, isEmpty);
    await tester.tap(find.widgetWithText(ActionButton, AppStrings.cancel));
    await tester.pumpAndSettle();
    expect(c.actions, isEmpty);

    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(buildCache);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ActionButton, '确认释放'));
    await tester.pumpAndSettle();
    expect(c.actions, ['release:$key:false']);

    c.installedPackages = [package(active: true)];
    await _pumpRow(tester, c, key);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(buildCache, findsNothing);
    await tester.tap(imeJdCache);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ActionButton, '确认释放'));
    await tester.pumpAndSettle();
    expect(c.actions, ['release:$key:false', 'release:$key:true']);

    c.inputEngine = 'libjd_engine';
    await _pumpRow(tester, c, key);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(imeJdCache, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'every installed card selects named schemas and confirms deployment',
    (tester) async {
      final c = _PackageController();
      addTearDown(c.dispose);
      _size(tester, const Size(1100, 1200));
      Future<void> select(String key, Finder menu) async {
        await tester.ensureVisible(menu);
        await tester.pump();
        await tester.tap(menu);
        await tester.pumpAndSettle();
        final item = find.widgetWithText(FItem, AppStrings.selectSchemas);
        expect(item, findsOneWidget, reason: key);
        await tester.tap(item);
        await tester.pumpAndSettle();
        expect(find.text('Alpha Name'), findsOneWidget);
        expect(find.text('alpha'), findsOneWidget);
        expect(find.text('Beta Name'), findsOneWidget);
        final boxes = find.byType(FCheckbox);
        expect(tester.widget<FCheckbox>(boxes.at(0)).value, isTrue);
        expect(tester.widget<FCheckbox>(boxes.at(0)).enabled, isFalse);
        expect(tester.widget<FCheckbox>(boxes.at(1)).value, isFalse);
        await tester.tap(boxes.at(1));
        await tester.pumpAndSettle();
        await tester.tap(boxes.at(0));
        await tester.pumpAndSettle();
        expect(tester.widget<FCheckbox>(boxes.at(1)).enabled, isFalse);
        await tester.tap(
          find.descendant(
            of: find.byType(AppDialog),
            matching: find.widgetWithText(ActionButton, AppStrings.deploy),
          ),
        );
        await tester.pumpAndSettle();
        expect(c.actions.last, 'schemas:$key:beta');
        expect(find.byType(AppDialog), findsNothing);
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
        await select(key, find.byIcon(AppIcons.dots));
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
      await select(
        'rime_ice',
        find.descendant(
          of: find.byKey(const ValueKey('addon-rime-ice')),
          matching: find.byIcon(AppIcons.dots),
        ),
      );
      await _pumpLibraryPage(tester, c);
      for (final (card, key) in [
        ('addon-wanxiang', 'wanxiang'),
        ('addon-rime-mint', 'rime_mint'),
        ('addon-rime-frost', 'rime_frost'),
        ('addon-rime-lssp', 'triple_pinyin_lssp'),
      ]) {
        await select(
          key,
          find.descendant(
            of: find.byKey(ValueKey(card)),
            matching: find.byIcon(AppIcons.dots),
          ),
        );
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
        final all = find.byKey(const ValueKey('scheme-tag-all'));
        await tester.ensureVisible(all);
        await tester.pump();
        await tester.tap(all);
        await tester.pumpAndSettle();
        final addonCards = find.byWidgetPredicate(
          (widget) => const [
            ValueKey('addon-easy-en'),
            ValueKey('addon-wanxiang'),
            ValueKey('addon-rime-mint'),
            ValueKey('addon-rime-frost'),
            ValueKey('addon-rime-lssp'),
          ].contains(widget.key),
        );
        final buttons = tester.widgetList<ActionButton>(
          find.descendant(of: addonCards, matching: find.byType(ActionButton)),
        );
        expect(
          buttons
              .where((button) => button.primary)
              .map((button) => button.label),
          !installed
              ? isEmpty
              : [
                  for (var i = 0; i < 5; i++) ...[?label, '使用'],
                ],
        );
        expect(
          buttons.where((button) => button.label == AppStrings.uninstall),
          isEmpty,
        );
        for (final (key, name) in [
          ('addon-easy-en', 'easy'),
          ('addon-wanxiang', 'wanxiang'),
          ('addon-rime-mint', 'rime_mint'),
          ('addon-rime-frost', 'rime_frost'),
          ('addon-rime-lssp', 'triple_pinyin_lssp'),
        ]) {
          final card = find.byKey(ValueKey(key));
          if (label != null) {
            final install = find.descendant(
              of: card,
              matching: find.widgetWithText(ActionButton, label),
            );
            await tester.ensureVisible(install);
            await tester.pump();
            await tester.tap(install);
            await tester.pump(const Duration(seconds: 1));
            expect(c.actions.last, '$name:true');
          }
          if (installed) {
            if (key == 'addon-easy-en') {
              final use = find.descendant(
                of: card,
                matching: find.widgetWithText(ActionButton, '使用'),
              );
              await tester.ensureVisible(use);
              await tester.pump();
              await tester.tap(use);
              await tester.pumpAndSettle();
              expect(c.actions.last, 'activate:easy_en');
            }
            final more = find.descendant(
              of: card,
              matching: find.byIcon(AppIcons.dots),
            );
            await tester.ensureVisible(more);
            await tester.pump();
            await tester.tap(more);
            await tester.pumpAndSettle();
            final export = find.widgetWithText(FItem, '导出方案 ZIP');
            expect(export, findsOneWidget);
            if (key == 'addon-easy-en') {
              await tester.tap(export);
              await tester.pumpAndSettle();
              expect(c.actions.last, 'export:easy_en');
              await tester.tap(more);
              await tester.pumpAndSettle();
            }
            await tester.tap(find.widgetWithText(FItem, AppStrings.uninstall));
            await tester.pumpAndSettle();
            expect(c.actions.last, '$name:false');
          }
        }
        c.busy = true;
        c.rebuild();
        await tester.pumpAndSettle();
        expect(
          tester.widgetList<ActionButton>(
            find.descendant(
              of: addonCards,
              matching: find.byType(ActionButton),
            ),
          ),
          everyElement(
            isA<ActionButton>().having(
              (button) => button.onPress,
              'onPress',
              null,
            ),
          ),
        );
        final variants = find.byKey(const ValueKey('wanxiang-variant-title'));
        expect(
          tester
              .widget<FButton>(
                find.descendant(of: variants, matching: find.byType(FButton)),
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
    final base = find.byKey(const ValueKey('wanxiang-variant-base'));
    expect(tester.widget<FItem>(base).semanticsChecked, isTrue);
    await tester.tap(find.byKey(const ValueKey('wanxiang-variant-flypy')));
    await tester.pumpAndSettle();
    expect(find.text('万象拼音·小鹤'), findsOneWidget);
    c.selectWanxiangVariant('base');
    for (final busy in [false, true]) {
      c.busy = busy;
      await _pumpInputPage(tester, c);
      for (final (key, title, url) in const [
        (
          'addon-wanxiang',
          '万象拼音·基础版',
          'https://github.com/amzxyz/rime-wanxiang',
        ),
        ('addon-rime-mint', '薄荷拼音', 'https://github.com/Mintimate/oh-my-rime'),
        ('addon-rime-frost', '白霜拼音', 'https://github.com/gaboolic/rime-frost'),
        (
          'addon-rime-lssp',
          AppStrings.rimeLssp,
          'https://github.com/arsenali/rime-triple-pinyin-lssp',
        ),
      ]) {
        final card = find.byKey(ValueKey(key));
        final more = find.descendant(
          of: card,
          matching: find.byIcon(AppIcons.dots),
        );
        expect(more, findsOneWidget);
        await tester.ensureVisible(more);
        await tester.pump();
        c.actions.clear();
        await tester.tap(more);
        await tester.pumpAndSettle();
        final repository = find.widgetWithText(FItem, '仓库地址');
        expect(repository, findsOneWidget, reason: '$key busy=$busy');
        expect(tester.widget<FItem>(repository).onPress, isNotNull);
        await tester.tap(repository);
        await tester.pumpAndSettle();
        expect(c.actions, ['open:$url']);

        c.actions.clear();
        final heading = find.descendant(of: card, matching: find.text(title));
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
        expect(find.byType(FItem), findsWidgets, reason: '$key busy=$busy');
        expect(
          find.widgetWithText(FItem, '仓库地址'),
          key == 'local-custom' ? findsNothing : findsOneWidget,
        );
        final export = find.widgetWithText(FItem, '导出方案 ZIP');
        expect(export, key == 'local-custom' ? findsOneWidget : findsNothing);
        if (key == 'local-custom') {
          expect(tester.widget<FItem>(export).onPress != null, !busy);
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
        expect(find.byType(FItem), findsNothing);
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
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('addon-wanxiang')),
          matching: find.widgetWithText(ActionButton, '下载'),
        ),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(ActionButton, AppStrings.update),
        findsNothing,
      );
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
    expect(find.byKey(const ValueKey('addon-snow-jiandao')), findsNothing);
    expect(find.text(AppStrings.rimeLssp), findsOneWidget);
    final installs = tester.widgetList<ActionButton>(
      find.descendant(
        of: find.byWidgetPredicate(
          (widget) => switch (widget.key) {
            ValueKey<String>(:final value) => value.startsWith('addon-'),
            _ => false,
          },
        ),
        matching: find.widgetWithText(ActionButton, '下载'),
      ),
    );
    expect(installs, hasLength(6));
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
    await tester.tap(find.widgetWithText(ActionButton, '确认上传'));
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
        .byWidgetPredicate((widget) => widget is ActionButton && widget.label == '使用')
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
      expect(
        find.widgetWithText(ActionButton, AppStrings.deploy),
        findsOneWidget,
      );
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
      expect(find.widgetWithText(ActionButton, '使用中'), findsOneWidget);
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
      expect(find.widgetWithText(ActionButton, '使用中'), findsOneWidget);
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
          of: find.byKey(const ValueKey('current-schema-selector')),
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
      final setting = tester.widget<SwitchSetting>(
        find.widgetWithText(SwitchSetting, '繁體'),
      );
      expect(setting.onChanged, isNull);
      core.deployGate!.complete();
      await tester.pumpAndSettle();
      expect(c.local?.deployed, isTrue);
      expect(c.isDeploying, isFalse);
      expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
      expect(
        tester
            .widget<SwitchSetting>(find.widgetWithText(SwitchSetting, '繁體'))
            .onChanged,
        isNotNull,
      );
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
        final button = tester.widget<ActionButton>(
          find.widgetWithText(
            ActionButton,
            operation == OperationKind.deploy ? AppStrings.deploying : '使用中',
          ),
        );
        expect(button.onPress, isNull);
        expect(button.success, operation != OperationKind.deploy);
        expect(find.byType(AppBadge), findsNothing);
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
        expect(find.widgetWithText(ActionButton, '使用中'), findsOneWidget);
        expect(
          find.widgetWithText(ActionButton, AppStrings.deploying),
          findsNothing,
        );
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
      expect(
        tester.getBottomLeft(version).dy,
        lessThan(tester.getTopLeft(find.text(schemeDisplayName('txjx'))).dy),
      );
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
      final title = find.text('键道6');
      expect(
        tester
            .widget<FButton>(
              find.ancestor(of: title, matching: find.byType(FButton)),
            )
            .variant,
        FButtonVariant.ghost,
      );
      expect(
        find.descendant(of: row, matching: find.byType(SchemaLogo)),
        findsNothing,
      );
      expect(tester.getTopLeft(title).dx, tester.getTopLeft(row).dx);
      expect(
        find.descendant(of: row, matching: find.byType(ActionRow)),
        findsOneWidget,
      );
      expect(
        _actionLabels(tester),
        entry.labels.where((label) => label != '卸载'),
      );
      for (final button in tester.widgetList<ActionButton>(
        find.byType(ActionButton),
      )) {
        if (button.label == '下载') expect(button.primary, isFalse);
        if (button.label == '使用中') {
          expect(button.success, isTrue);
          expect(button.onPress, isNull);
        }
      }
      expect(find.text('自造词'), findsNothing);
      expect(find.text('卸载'), findsNothing);
      expect(
        find.text('使用中'),
        entry.package?.active == true && entry.package!.inUse
            ? findsOneWidget
            : findsNothing,
      );
      if (entry.package != null) {
        expect(find.text('v1'), findsOneWidget);
        expect(
          tester.getBottomLeft(find.text('v1')).dy,
          lessThan(tester.getTopLeft(title).dy),
        );
        expect(
          tester.getTopLeft(find.byType(ActionRow)).dy,
          greaterThan(tester.getBottomLeft(find.text('v1')).dy),
        );
      }
      if (entry.update) {
        expect(find.text('→ v2'), findsOneWidget);
        expect(
          tester
              .widget<ActionButton>(find.widgetWithText(ActionButton, '更新'))
              .primary,
          isTrue,
        );
      }
      for (final label in entry.labels) {
        if (label == '卸载') {
          await tester.tap(find.byIcon(AppIcons.dots));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FItem, label));
        } else {
          await tester.tap(find.widgetWithText(ActionButton, label));
        }
        await tester.pumpAndSettle();
      }
      expect(c.actions, entry.calls);
      if (entry.package?.active == true) {
        await tester.tap(find.byIcon(AppIcons.dots));
        await tester.pumpAndSettle();
        expect(find.text('自造词'), findsOneWidget);
        expect(find.text('卸载'), findsOneWidget);
        expect(find.widgetWithText(FItem, '重新部署'), findsOneWidget);
        if (!entry.package!.hasPackageZip && !entry.update) {
          expect(find.widgetWithText(FItem, '下载'), findsOneWidget);
          await tester.tap(find.widgetWithText(FItem, '下载'));
          await tester.pumpAndSettle();
          expect(c.actions.last, 'download:keytao');
        } else {
          await tester.tap(find.byIcon(AppIcons.dots));
        }
        await tester.pumpAndSettle();
      }
      c.busy = true;
      await _pumpRow(tester, c, 'keytao');
      expect(
        tester.widgetList<ActionButton>(find.byType(ActionButton)),
        everyElement(
          isA<ActionButton>().having((b) => b.onPress, 'onPress', null),
        ),
      );
      if (entry.package != null) {
        await tester.tap(find.byIcon(AppIcons.dots));
        await tester.pumpAndSettle();
        expect(tester.widgetList<FItem>(find.byType(FItem)), isNotEmpty);
        final repository = tester.widget<FItem>(
          find.widgetWithText(FItem, '仓库地址'),
        );
        final directory = tester.widget<FItem>(
          find.widgetWithText(FItem, '打开方案目录'),
        );
        expect(repository.onPress, isNotNull);
        expect(directory.onPress, isNotNull);
        final changelog = tester
            .widgetList<FItem>(find.widgetWithText(FItem, AppStrings.changelog))
            .firstOrNull;
        if (changelog != null) expect(changelog.onPress, isNotNull);
        expect(
          tester
              .widgetList<FItem>(find.byType(FItem))
              .where(
                (item) =>
                    item != repository &&
                    item != directory &&
                    item != changelog,
              ),
          everyElement(
            isA<FItem>().having((item) => item.onPress, 'onPress', isNull),
          ),
        );
        await tester.tap(find.byIcon(AppIcons.dots));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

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
      expect(find.byType(FItem), findsNothing);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(AppIcons.dots)),
      );
      c.busy = true;
      c.rebuild();
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('export-scheme-local-custom')), findsOneWidget);
      expect(find.byKey(const ValueKey('schema-model-settings-local-custom')), findsOneWidget);
      expect(find.text('打开方案目录'), findsOneWidget);
      final directory = tester.widget<FItem>(
        find.widgetWithText(FItem, '打开方案目录'),
      );
      expect(directory.onPress, isNotNull);
      expect(
        tester
            .widgetList<FItem>(find.byType(FItem))
            .where((item) => item != directory),
        everyElement(
          isA<FItem>().having((item) => item.onPress, 'onPress', isNull),
        ),
      );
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
        await tester.tap(find.byIcon(AppIcons.dots));
        await tester.pumpAndSettle();
        expect(find.text('仓库地址'), findsOneWidget);
        expect(
          find.text('自造词'),
          supportsUserWords ? findsOneWidget : findsNothing,
        );
        await tester.tap(find.byIcon(AppIcons.dots));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('scheme tags filter and order shelf cards by drag', (tester) async {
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
    final wanxiang = card('wanxiang');
    final keytao = card('keytao');
    expect(c.schemeLibraryTags, SchemeLibraryTag.recommended);
    expect(tag('mine'), findsNothing);
    expect(wubi, findsNothing);
    await tester.ensureVisible(tag('all'));
    await tester.pump();
    await tester.tap(tag('all'));
    await tester.pumpAndSettle();
    expect(wubi, findsOneWidget);
    await tester.tap(tag('recommended'));
    await tester.pumpAndSettle();
    expect(c.schemeLibraryTags, SchemeLibraryTag.recommended);
    expect(wubi, findsNothing);
    await tester.tap(tag('wubi'));
    await tester.pumpAndSettle();
    expect(wubi, findsOneWidget);
    expect(
      tester.getTopLeft(keytao).dx,
      lessThan(tester.getTopLeft(wanxiang).dx),
    );
    final origin = tester.getCenter(tag('pinyin'));
    final target = tester.getCenter(tag('jiandao'));
    final drag = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(-12, 0));
    await tester.pump();
    await drag.moveTo(target);
    await tester.pump();
    await drag.up();
    await drag.removePointer();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(wanxiang).dx,
      lessThan(tester.getTopLeft(keytao).dx),
    );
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
    expect(
      tester.getTopLeft(card(importedKey)).dx,
      lessThan(tester.getTopLeft(keytao).dx),
    );
    await tester.tap(tag('mine'));
    await tester.pumpAndSettle();
    expect(card(importedKey), findsNothing);
    c.installedPackages = c.installedPackages
        .where((package) => package.schemeKey != importedKey)
        .toList();
    c.rebuild();
    await tester.pumpAndSettle();
    expect(tag('mine'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final platform in [BridgePlatform.macOs, BridgePlatform.android]) {
    testWidgets(
      '${platform.name} workspace shelves scroll independently and list each installed scheme once',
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
        final all = find.byKey(const ValueKey('scheme-tag-all'));
        await tester.ensureVisible(all);
        await tester.pump();
        await tester.tap(all);
        await tester.pumpAndSettle();
        final schemeShelf = find.byKey(const ValueKey('scheme-shelf'));
        final modelShelf = find.byKey(const ValueKey('model-shelf'));
        double left(String key) =>
            tester.getTopLeft(find.byKey(ValueKey(key))).dx;
        void expectSchemeBefore(String first, String second) {
          Offset position(String key) => tester.getTopLeft(
            find.byKey(ValueKey('shelf-scheme-$key')),
          );
          final a = position(first);
          final b = position(second);
          expect(
            a.dx < b.dx || (a.dx == b.dx && a.dy < b.dy),
            true,
            reason: '$first should precede $second',
          );
        }
        expectSchemeBefore('local-custom', 'keytao');
        expectSchemeBefore('local-git', 'txjx');
        expectSchemeBefore('txjx', 'rime_mint');
        expect(
          left('shelf-model-wanxiang-lts-zh-hans'),
          lessThan(left('shelf-model-metasequoia-25m')),
        );
        expect(
          left('shelf-model-metasequoia-25m'),
          lessThan(left('shelf-model-zh-hans-t-essay-bgw')),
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
          find.descendant(
            of: schemeShelf,
            matching: find.byKey(const ValueKey('addon-wanxiang')),
          ),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(modelShelf).dy,
          greaterThan(tester.getBottomLeft(schemeShelf).dy),
        );
        final schemesScroll = tester
            .widget<SingleChildScrollView>(schemeShelf)
            .controller!;
        final modelsScroll = tester
            .widget<SingleChildScrollView>(modelShelf)
            .controller!;
        final next = find.byKey(const ValueKey('scheme-next'));
        await tester.ensureVisible(next);
        await tester.pump();
        await tester.tap(next);
        await tester.pumpAndSettle();
        expect(schemesScroll.offset, greaterThan(0));
        expect(modelsScroll.offset, 0);
        final previousOffset = schemesScroll.offset;
        final nextModel = find.byKey(const ValueKey('model-next'));
        await tester.ensureVisible(nextModel);
        await tester.pump();
        await tester.tap(nextModel);
        await tester.pumpAndSettle();
        expect(modelsScroll.offset, greaterThan(0));
        expect(schemesScroll.offset, previousOffset);
        await _openAddSchemes(tester);
        expect(find.byKey(const ValueKey('add-local-scheme')), findsOneWidget);
        expect(find.byKey(const ValueKey('add-custom-scheme')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AppDialog),
            matching: find.text('万象拼音'),
          ),
          findsNothing,
        );
        await tester.tap(find.widgetWithText(ActionButton, AppStrings.close));
        await tester.pumpAndSettle();
        final optional = find.descendant(
          of: schemeShelf,
          matching: find.byKey(const ValueKey('addon-wanxiang')),
        );
        final install = find.descendant(
          of: optional,
          matching: find.byIcon(AppIcons.download),
        );
        await tester.ensureVisible(install);
        await tester.pumpAndSettle();
        await tester.tap(install);
        expect(c.actions.last, 'wanxiang:true');
        final gitMenu = find.descendant(
          of: find.byKey(const ValueKey('scheme-package-local-git')),
          matching: find.byIcon(AppIcons.dots),
        );
        await tester.ensureVisible(gitMenu);
        await tester.pump();
        await tester.tap(gitMenu);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(FItem, '配置 Git 来源'), findsOneWidget);
        expect(
          find.widgetWithText(FItem, AppStrings.checkUpdate),
          findsOneWidget,
        );
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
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
      final more = find.byIcon(AppIcons.dots);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('上传'), active ? findsOneWidget : findsNothing);
      expect(find.text('卸载'), findsOneWidget);
      expect(
        tester
            .widget<FItem>(find.widgetWithText(FItem, '随账号同步'))
            .semanticsChecked,
        isFalse,
      );
      await tester.tap(find.widgetWithText(FItem, '随账号同步'));
      await tester.pumpAndSettle();
      expect(c.actions, ['sync:local-custom:true']);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FItem>(find.widgetWithText(FItem, '随账号同步'))
            .semanticsChecked,
        isTrue,
      );
      await tester.tap(find.widgetWithText(FItem, '重新导入'));
      await tester.pumpAndSettle();
      expect(find.text('重新导入本地方案'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('import-local-source-button')),
      );
      await tester.pumpAndSettle();
      expect(c.actions.last, 'import:local-custom:either');
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FItem, '卸载'));
      await tester.pumpAndSettle();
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
      await tester.tap(find.byKey(const ValueKey('import-local-folder-item')));
      await tester.pumpAndSettle();
      expect(c.actions, ['import:null:folder']);

      await _openAddSchemes(tester);
      await tester.tap(add);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('import-local-source-button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择 ZIP 或 7z 压缩包'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('import-local-zip-item')));
      await tester.pumpAndSettle();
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
    expect(
      find.descendant(
        of: catalogue,
        matching: find.byWidgetPredicate(
          (widget) => widget is Text && widget.semanticsLabel == '星猫键道 · 顶功',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: catalogue,
        matching: find.byWidgetPredicate(
          (widget) => widget is Text && widget.semanticsLabel == '星猫键道 · 非顶',
        ),
      ),
      findsNothing,
    );
    expect(find.text('20261104'), findsOneWidget);
    expect(find.text('20261103'), findsNothing);
    expect(find.text('非顶'), findsNothing);
    await tester.ensureVisible(find.text('星猫键道·顶功'));
    await tester.pump();
    await tester.tap(find.text('星猫键道·顶功'));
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
          of: find.byType(AppDialog),
          matching: find.widgetWithText(ActionButton, '部署'),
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
          .widget<ActionButton>(find.byKey(const ValueKey('rime-sync-button')))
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
                child: ActionButton(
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
