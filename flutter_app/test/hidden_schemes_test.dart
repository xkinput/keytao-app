import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/builtin_schemes.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show SchemeLibraryTag;
import 'package:keytao/src/app/strings.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'scheme_menu.dart';
import 'view_fixture.dart';

class _VisibilityCore implements RustLibApi {
  Map<String, dynamic> settings = {};
  int writes = 0;
  Stream<BridgeEvent>? startupEvents;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final method = invocation.memberName.toString();
    if (method.contains('CoreEvents') && startupEvents != null) {
      return startupEvents!;
    }
    if (method.contains('GetImeUiSettings') ||
        method.contains('SetImeUiSettings')) {
      final colorScheme =
          invocation.namedArguments[#colorScheme] as UiColorSchemeDto? ??
          UiColorSchemeDto.auto;
      return Future.value(
        ImeUiSettingsDto(
          colorScheme: colorScheme,
          effectiveColorScheme: EffectiveColorSchemeDto.dark,
          orientation: PanelOrientationDto.horizontal,
          embeddedComposition: false,
          hideCandidatePanel: false,
          showTrayModeIndicator: false,
          effectiveEmbeddedComposition: false,
          accentColor: '#3B73D9',
          fontSize: 18,
          backgroundColor: '',
          themeExists: true,
          message: '',
        ),
      );
    }
    if (method.contains('GetSchemeSyncState') ||
        method.contains('SetSchemeSyncPreferences')) {
      if (invocation.namedArguments[#settingsJson] case final String value) {
        settings = jsonDecode(value) as Map<String, dynamic>;
        writes++;
      }
      return Future<String>.value(
        jsonEncode({
          'settings': settings,
          'follow_account_sync': false,
          'synced_schemes': <String>[],
        }),
      );
    }
    throw StateError('Unexpected bridge call: $method');
  }
}

class _VisibilityController extends ViewController {
  _VisibilityController([super.platform = BridgePlatform.macOs]);

  final installs = <String>[];
  String? bundledDirectory;

  @override
  BridgeInfo get info => bundledDirectory == null
      ? super.info
      : BridgeInfo(
          platform: super.info.platform,
          appVersion: super.info.appVersion,
          userRoot: super.info.userRoot,
          bundledSchemeDirectory: bundledDirectory,
        );

  @override
  Future<bool> installSchemePackage(String key) async {
    installs.add(key);
    return true;
  }

  @override
  Future<bool> manageRimeAddon(String key, bool installed) async {
    installs.add(key);
    return true;
  }
}

Future<void> _pumpLibrary(WidgetTester tester, AppController controller) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = controller.isMobile
      ? const Size(400, 850)
      : const Size(1200, 1000);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => SchemeLibrarySections(controller: controller),
          ),
        ),
      ),
    ),
  );
  // Its skeleton moves until the App has started.
  await settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _VisibilityCore api;
  late AppController controller;

  AppController createController({
    BridgePlatform platform = BridgePlatform.macOs,
    Future<BridgeInfo> Function()? initializeBridge,
  }) => AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/local/rime',
    ),
    initializeBridge: initializeBridge,
  );

  setUp(() {
    api = _VisibilityCore();
    RustLib.initMock(api: api);
    controller = createController();
  });

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  testWidgets('scheme library restores the all filter after restart', (
    tester,
  ) async {
    await controller.loadSchemeSyncState();
    await _pumpLibrary(tester, controller);
    await tester.tap(segment('全部'));
    await tester.pumpAndSettle();
    expect(controller.schemeLibraryTags, SchemeLibraryTag.values.toSet());

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    controller = createController();
    await controller.loadSchemeSyncState();
    expect(controller.schemeLibraryTags, SchemeLibraryTag.values.toSet());
  });

  for (final platform in [
    BridgePlatform.macOs,
    BridgePlatform.ios,
    BridgePlatform.android,
  ]) {
    testWidgets(
      'scheme library restores filters during startup on ${platform.name}',
      (tester) async {
        final tags = SchemeLibraryTag.values;
        final order = tags.reversed.toList();
        final saved = {
          'tags': tags.map((tag) => tag.name).toList(),
          'order': order.map((tag) => tag.name).toList(),
        };
        api.settings = {'scheme_library': saved};
        final gate = Completer<BridgeInfo>();
        controller.dispose();
        controller = createController(
          platform: platform,
          initializeBridge: () => gate.future,
        );
        await _pumpLibrary(tester, controller);
        final startup = controller.retryStartup();
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('scheme-tag-wubi')));
        await tester.pump();
        gate.complete(controller.info);
        await tester.pumpAndSettle();
        await startup;

        expect(controller.schemeLibraryTags, tags.toSet());
        expect(controller.schemeLibraryTagOrder, order);
        await controller.loadSchemeSyncState();
        expect(api.settings['scheme_library'], saved);
      },
    );
  }

  test(
    'appearance save during startup preserves stored scheme settings',
    () async {
      final library = {
        'tags': [SchemeLibraryTag.values.last.name],
        'order': SchemeLibraryTag.values.reversed
            .map((tag) => tag.name)
            .toList(),
      };
      final stored = {
        'scheme_library': library,
        'hidden_schemes': ['txjx'],
        'download_source': 'github',
      };
      api.settings = {...stored};
      final refreshing = Completer<void>();
      final events = StreamController<BridgeEvent>(
        onListen: refreshing.complete,
      );
      api.startupEvents = events.stream;
      controller.dispose();
      controller = createController(
        platform: BridgePlatform.ios,
        initializeBridge: () async => controller.info,
      );
      final startup = controller.retryStartup();
      await refreshing.future;
      try {
        expect(controller.bridgeReady, isTrue);
        expect(api.writes, 0);
        controller.operation = OperationKind.deploy;
        expect(
          await controller.saveUi(colorScheme: UiColorSchemeDto.dark),
          isTrue,
        );
        expect(api.settings['ime_ui']['color_scheme'], 'dark');
        for (final entry in stored.entries) {
          expect(api.settings[entry.key], entry.value, reason: entry.key);
        }
      } finally {
        controller.operation = null;
        events.addError(StateError('Startup refresh interrupted'));
        await startup;
        await events.close();
      }
    },
  );

  test(
    'hidden schemes persist and can be restored after controller restart',
    () async {
      api.settings = {
        'download_source': 'github',
        'desktop_english_mode': 'ascii',
      };
      await controller.loadSchemeSyncState();
      await controller.setSchemeHidden('txjx', true);
      await controller.setSchemeHidden('rime_mint', true);
      await controller.setSchemeHidden('xmjd-feiding', true);
      expect(api.settings['hidden_schemes'], ['rime_mint', 'txjx', 'xmjd']);
      expect(api.settings['desktop_english_mode'], 'ascii');
      controller.dispose();
      controller = createController();
      await controller.loadSchemeSyncState();
      expect(controller.isSchemeHidden('txjx'), isTrue);
      expect(controller.isSchemeHidden('rime_mint'), isTrue);
      expect(controller.isSchemeHidden('xmjd'), isTrue);
      expect(controller.isSchemeHidden('xmjd-feiding'), isTrue);
      await controller.setSchemeHidden('xmjd', false);
      expect(controller.isSchemeHidden('xmjd-feiding'), isFalse);
      expect(api.settings['hidden_schemes'], ['rime_mint', 'txjx']);
    },
  );

  test('a stored source stays for older Apps and no source is added', () async {
    for (final stored in [
      {'download_source': 'github'},
      <String, Object>{},
    ]) {
      api.settings = {...stored};
      controller.dispose();
      controller = createController();
      await controller.loadSchemeSyncState();
      await controller.setSchemeHidden('txjx', true);
      expect(api.settings['hidden_schemes'], ['txjx']);
      expect(api.settings['download_source'], stored['download_source']);
      expect(
        api.settings.containsKey('download_source'),
        stored.containsKey('download_source'),
      );
    }
  });

  test(
    'all deployed packages and xmjd variants are protected from hiding',
    () async {
      controller.isolatedPackages = const [
        IsolatedPackageDto(
          packageKey: 'builtin/txjx',
          displayName: '天行键',
          active: false,
          ready: true,
        ),
        IsolatedPackageDto(
          packageKey: 'xmjd-feiding',
          displayName: '星猫键道（非顶功）',
          active: false,
          ready: true,
          engine: 'libjd_engine',
        ),
      ];
      controller.addon = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: 'v1',
        englishAvailable: true,
      );
      controller.rimeAddons['rime_mint']!.status = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: 'v1',
        englishAvailable: false,
      );
      controller.installedPackages = const [
        InstalledPackageDto(
          schemeKey: 'local-test',
          source: 'local',
          active: false,
          hasPackageZip: true,
        ),
      ];
      for (final key in [
        'keytao',
        'txjx',
        'xmjd',
        'xmjd-feiding',
        'easy_en',
        'rime_mint',
        'local-test',
      ]) {
        expect(controller.canHideScheme(key), isFalse, reason: key);
        await controller.setSchemeHidden(key, true);
        expect(controller.isSchemeHidden(key), isFalse, reason: key);
      }
      expect(api.writes, 0);
    },
  );

  test(
    'deployed schemes remain visible even with a saved hidden preference',
    () async {
      api.settings = {
        'hidden_schemes': ['keytao', 'txjx', 'xmjd-feiding'],
      };
      controller.isolatedPackages = const [
        IsolatedPackageDto(
          packageKey: 'txjx',
          displayName: '天行键',
          active: false,
          ready: true,
        ),
        IsolatedPackageDto(
          packageKey: 'xmjd',
          displayName: '星猫键道',
          active: false,
          ready: true,
        ),
      ];
      await controller.loadSchemeSyncState();
      expect(controller.hiddenSchemes, isNot(contains('keytao')));
      expect(controller.isSchemeHidden('txjx'), isFalse);
      expect(controller.isSchemeHidden('xmjd-feiding'), isFalse);
    },
  );

  testWidgets('one remote list hides and restores schemes without installing', (
    tester,
  ) async {
    controller.dispose();
    final c = _VisibilityController(BridgePlatform.android);
    controller = c;
    await _pumpLibrary(tester, c);
    await tester.tap(segment('全部'));
    await tester.pumpAndSettle();
    final grid = find.byKey(const ValueKey('scheme-shelf'));
    expect(
      find.descendant(of: grid, matching: schemeCard('easy_en')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: grid, matching: schemeCard('rime_mint')),
      findsOneWidget,
    );

    await openSchemeMenu(tester, 'keytao');
    expect(find.textContaining('隐藏方案'), findsNothing);
    await closeMenu(tester);
    await openSchemeMenu(tester, 'easy_en');
    expect(menuLineEnabled(tester, '隐藏方案 · 已部署的方案不能隐藏'), isFalse);
    await closeMenu(tester);
    for (final key in ['txjx', 'keydo', 'local-rime-wubi86']) {
      await openSchemeMenu(tester, key);
      await tapMenuLine(tester, '隐藏方案');
    }
    expect(find.byKey(const ValueKey('scheme-package-txjx')), findsNothing);
    expect(find.byKey(const ValueKey('scheme-package-keydo')), findsNothing);
    expect(
      find.byKey(const ValueKey('shelf-scheme-local-rime-wubi86')),
      findsNothing,
    );
    final add = find.byKey(const ValueKey('add-scheme-button'));
    expect(
      tester.getBottomLeft(add).dy,
      lessThanOrEqualTo(tester.getTopLeft(grid).dy),
    );
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pumpAndSettle();
    final restore = find.byKey(const ValueKey('add-hidden-scheme-txjx'));
    expect(restore, findsOneWidget);
    expect(
      find.byKey(const ValueKey('add-hidden-scheme-keydo')),
      findsOneWidget,
    );
    await tester.tap(restore);
    await tester.pumpAndSettle();
    final restoreWubi = find.byKey(
      const ValueKey('add-hidden-scheme-local-rime-wubi86'),
    );
    expect(restoreWubi, findsOneWidget);
    await tester.tap(restoreWubi);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, AppStrings.close));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('scheme-package-txjx')), findsOneWidget);
    final wubi = find.byKey(const ValueKey('shelf-scheme-local-rime-wubi86'));
    final download = find.descendant(
      of: wubi,
      matching: find.widgetWithText(AppButton, AppStrings.download),
    );
    await tester.ensureVisible(download);
    await tester.pumpAndSettle();
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(c.installs, ['local-rime-wubi86']);
    expect(find.byKey(const ValueKey('add-custom-scheme')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop library places recommendations before bundled schemes', (
    tester,
  ) async {
    final bundle = Directory.systemTemp.createTempSync('scheme-shelf-');
    addTearDown(() => bundle.deleteSync(recursive: true));
    File('${bundle.path}/luna_pinyin.schema.yaml')
        .writeAsStringSync('schema: {}');
    controller.dispose();
    final c = _VisibilityController()..bundledDirectory = bundle.path;
    controller = c;
    await tester.runAsync(() async {
      await _pumpLibrary(tester, c);
      final bundled = tester.widget<FutureBuilder<List<BundledSchemeChoice>>>(
        find.byType(FutureBuilder<List<BundledSchemeChoice>>),
      );
      expect(await bundled.future, hasLength(1));
    });
    await tester.pumpAndSettle();
    await tester.tap(segment('全部'));
    await tester.pumpAndSettle();

    Finder card(String key) => find.byKey(ValueKey('shelf-scheme-$key'));
    const bundledKey = 'local-bundled-luna-pinyin';
    final bundled = card(bundledKey);
    List<String> order() => [
      for (final card in tester.widgetList<SchemeCard>(find.byType(SchemeCard)))
        (card.key! as ValueKey<String>).value,
    ];
    expect(
      order().indexOf('shelf-scheme-local-rime-wubi86'),
      lessThan(order().indexOf('shelf-scheme-$bundledKey')),
    );
    await openSchemeMenu(tester, bundledKey);
    await tapMenuLine(tester, '隐藏方案');
    expect(bundled, findsNothing);
    final add = find.byKey(const ValueKey('add-scheme-button'));
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pumpAndSettle();
    final restore = find.byKey(const ValueKey('add-hidden-scheme-$bundledKey'));
    expect(tester.widget<SettingTile>(restore).label, '朙月拼音');
    await tester.tap(restore);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, AppStrings.close));
    await tester.pumpAndSettle();
    expect(bundled, findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'add menu ends with the existing Git dialog and keeps local import',
    (tester) async {
      controller.dispose();
      controller = _VisibilityController();
      await _pumpLibrary(tester, controller);
      expect(find.byKey(const ValueKey('add-local-scheme')), findsNothing);
      expect(find.text('从 Git 添加'), findsNothing);
      final add = find.byKey(const ValueKey('add-scheme-button'));
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('add-local-scheme')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(DialogPane),
          matching: schemeCard('rime_mint'),
        ),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('add-custom-scheme')));
      await tester.pumpAndSettle();
      expect(find.text('从 Git 添加方案'), findsOneWidget);
      expect(find.byKey(const ValueKey('git-scheme-url')), findsOneWidget);
      expect(find.byKey(const ValueKey('add-custom-scheme')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
