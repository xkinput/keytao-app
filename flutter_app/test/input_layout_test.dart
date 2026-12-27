import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/current_scheme.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/schema_switches.dart';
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
  ),
  SchemaSwitchDto(
    schemaId: 'keytao',
    name: 'charset',
    states: ['常用字', '通用字', '全部汉字'],
    options: ['common', 'general', 'all'],
    value: 0,
  ),
];

class _Controller extends ViewController {
  _Controller(super.platform) {
    appUpdate = null;
    libjd = const LibjdStatusDto(available: true, installedVersion: 'v0.14.0');
    accountUser = const AccountUserDto(id: 1);
    schemaSwitches = _switches;
    installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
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
  for (final platform in [BridgePlatform.ios, BridgePlatform.macOs]) {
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
        await showAllSchemes(tester);
        expect(tester.takeException(), isNull, reason: 'all schemes');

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
          c.migrationBackupDir = '/Users/rea/Library/Rime/migrations/1';
          c.schemaSwitchError = '方案开关读取失败';
        });
        await settle(tester);
        expect(tester.takeException(), isNull, reason: 'failed');
      });
    }
  }

  testWidgets('only a deployment that is needed is the main action', (
    tester,
  ) async {
    final c = _Controller(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await _pump(tester, c);
    Iterable<AppButton> primary() => tester
        .widgetList<AppButton>(
          find.descendant(
            of: find.byType(CurrentSchemeCard),
            matching: find.byType(AppButton),
          ),
        )
        .where((button) => button.rank == ButtonRank.primary);
    expect(primary(), isEmpty);

    c.update(
      () => c.local = const LocalSchemaDto(
        installed: true,
        deployed: false,
        schemas: ['keytao'],
      ),
    );
    await settle(tester);
    expect(primary().single.label, AppStrings.deploy);

    // A failed start leaves nothing else to do.
    c.update(() => c.startupError = '无法打开方案目录');
    await settle(tester);
    expect(find.text('重试启动'), findsOneWidget);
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
