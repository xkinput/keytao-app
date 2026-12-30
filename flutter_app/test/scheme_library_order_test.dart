import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
import 'view_fixture.dart';

class _OrderController extends ViewController {
  _OrderController({required this.userRoot}) : super(BridgePlatform.macOs);

  final String userRoot;

  @override
  BridgeInfo get info => BridgeInfo(
    platform: BridgePlatform.macOs,
    appVersion: 'test',
    userRoot: userRoot,
  );

  void rebuild() => notifyListeners();
}

Future<void> _pumpLibrary(WidgetTester tester, AppController c) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 1200);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: FScaffold(
        child: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: c,
            builder: (_, _) => SchemeLibrarySections(controller: c),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

List<String> _cardKeys(WidgetTester tester) => [
  for (final card in tester.widgetList<SchemeCard>(find.byType(SchemeCard)))
    (card.key! as ValueKey<String>).value.replaceFirst('shelf-scheme-', ''),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late FakeCore api;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('keytao-order-test-');
    api = FakeCore();
    RustLib.initMock(api: api);
  });

  tearDown(() async {
    await api.events.close();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  Future<void> writeUsage(
    WidgetTester tester,
    AppController c,
    String json,
  ) => tester.runAsync(() async {
    await File('${root.path}/.keytao-library-usage.json').writeAsString(json);
    await c.refreshSchemas();
    // The counts are read in the background: wait for them, not for a fixed time.
    final counts =
        (jsonDecode(json) as Map<String, dynamic>)['schemes'] as Map;
    for (
      var i = 0;
      i < 200 &&
          !counts.entries.every(
            (e) =>
                c.hasSchemeUsage(e.key as String) &&
                c.schemeUsageCount(e.key as String) == e.value,
          );
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  });

  testWidgets('removes the 全部/推荐 segmented switch and keeps recommended chips', (
    tester,
  ) async {
    final c = _OrderController(userRoot: root.path);
    addTearDown(c.dispose);
    await _pumpLibrary(tester, c);
    expect(find.byKey(const ValueKey('scheme-filter-mode')), findsNothing);
    expect(find.text('全部'), findsNothing);
    expect(find.text('推荐'), findsNothing);
    expect(c.schemeLibraryTags, SchemeLibraryTag.recommended);
    for (final tag in SchemeLibraryTag.values) {
      expect(find.byKey(ValueKey('scheme-tag-${tag.name}')), findsOneWidget);
    }
  });

  testWidgets(
    'table test: orders all four levels across checked groups with strict filter',
    (tester) async {
      final c = _OrderController(userRoot: root.path);
      addTearDown(c.dispose);
      await writeUsage(
        tester,
        c,
        '{"schemes":{'
        '"local-rime-wubi86":1,'
        '"rime_ice":5,'
        '"keytao":2,'
        '"local-rime-wubi98":2,'
        '"txjx":7,'
        '"rime_mint":3,'
        '"local-rime-flypy":0,'
        '"xmjd-feiding":0'
        '},"models":{"metasequoia-4m":0}}',
      );
      c
        ..schemeLibraryTags.addAll(SchemeLibraryTag.values)
        ..schemeLibraryTagOrder.setAll(0, [
          SchemeLibraryTag.mine,
          SchemeLibraryTag.jiandao,
          SchemeLibraryTag.pinyin,
          SchemeLibraryTag.flypy,
          SchemeLibraryTag.wubi,
          SchemeLibraryTag.builtin,
          SchemeLibraryTag.japanese,
        ])
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          installedScheme: 'local-rime-wubi86',
          schemas: ['wubi86'],
        )
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'local-rime-wubi86',
            source: 'git',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: false,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'local-rime-wubi98',
            source: 'git',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..addon = const AddonStatusDto(
          installed: false,
          deployed: false,
          version: '',
          englishAvailable: false,
        )
        ..wanxiang = const AddonStatusDto(
          installed: false,
          deployed: false,
          version: '',
          englishAvailable: false,
        );
      for (final slot in c.rimeAddons.values) {
        slot.status = c.addon;
      }
      c.rimeAddons['rime_ice']!.status = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: 'v1',
        englishAvailable: false,
      );
      await _pumpLibrary(tester, c);

      final order = _cardKeys(tester);
      // Level a: in use (wubi86, even though wubi chip is near the end).
      expect(order[0], 'local-rime-wubi86');
      // Level b: downloaded now, ordered by usage desc then group chip order.
      // rime_ice (5) > keytao (2, jiandao) > local-rime-wubi98 (2, wubi).
      expect(order.sublist(1, 4), [
        'rime_ice',
        'keytao',
        'local-rime-wubi98',
      ]);
      // Level c: used before (>0) desc, then downloaded before (0) by group order.
      // txjx (7) > rime_mint (3) > xmjd (0 via xmjd-feiding, jiandao) > flypy (0, flypy).
      expect(order.sublist(4, 8), [
        'txjx',
        'rime_mint',
        'xmjd',
        'local-rime-flypy',
      ]);
      // Level d: rest by chip order (jiandao, pinyin, wubi, japanese) then catalogue order.
      expect(order.sublist(8), [
        'keydo',
        'snow_jiandao',
        'wanxiang',
        'rime_frost',
        'triple_pinyin_lssp',
        'bopomofo',
        'easy_en',
        'local-rime-wubi06',
        'kagiroi',
        'jaroomaji',
      ]);

      // Strict filter: unchecking wubi hides even the in-use wubi86 and downloaded wubi98.
      await tester.tap(find.byKey(const ValueKey('scheme-tag-wubi')));
      await tester.pumpAndSettle();
      final filtered = _cardKeys(tester);
      expect(filtered, isNot(contains('local-rime-wubi86')));
      expect(filtered, isNot(contains('local-rime-wubi98')));
      expect(filtered, isNot(contains('local-rime-wubi06')));
      expect(filtered.first, 'rime_ice');
    },
  );

  testWidgets(
    'installed wubi scheme stands before uninstalled jiandao schemes, and removal moves to level c',
    (tester) async {
      final c = _OrderController(userRoot: root.path)
        ..schemeLibraryTags.add(SchemeLibraryTag.wubi)
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'local-rime-wubi86',
            source: 'git',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..addon = const AddonStatusDto(
          installed: false,
          deployed: false,
          version: '',
          englishAvailable: false,
        );
      addTearDown(c.dispose);
      await _pumpLibrary(tester, c);

      var order = _cardKeys(tester);
      expect(order[0], 'keytao');
      expect(order[1], 'local-rime-wubi86');
      expect(
        order.indexOf('local-rime-wubi86'),
        lessThan(order.indexOf('txjx')),
      );

      // Simulate removal of local-rime-wubi86 (never used -> recorded as 0).
      await writeUsage(
        tester,
        c,
        '{"schemes":{"local-rime-wubi86":0},"models":{}}',
      );
      c
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          installedScheme: 'keytao',
          schemas: ['keytao'],
        )
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: true,
            hasPackageZip: true,
          ),
        ];
      c.rebuild();
      await tester.pumpAndSettle();

      order = _cardKeys(tester);
      expect(order[0], 'keytao');
      expect(order[1], 'local-rime-wubi86');
      expect(
        order.indexOf('local-rime-wubi86'),
        lessThan(order.indexOf('txjx')),
      );
      expect(
        order.indexOf('local-rime-wubi86'),
        lessThan(order.indexOf('local-rime-wubi98')),
      );
    },
  );

  testWidgets(
    'dragging a chip changes only level d and equal counts',
    (tester) async {
      final c = _OrderController(userRoot: root.path);
      addTearDown(c.dispose);
      await writeUsage(
        tester,
        c,
        '{"schemes":{"txjx":5,"wanxiang":2,"local-rime-wubi86":2},"models":{}}',
      );
      c
        ..schemeLibraryTags.add(SchemeLibraryTag.wubi)
        ..local = const LocalSchemaDto(
          installed: true,
          deployed: true,
          installedScheme: 'keytao',
          schemas: ['keytao'],
        )
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: 'keytao',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'txjx',
            active: false,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'local-rime-wubi86',
            source: 'git',
            active: false,
            hasPackageZip: true,
          ),
        ]
        ..addon = const AddonStatusDto(
          installed: false,
          deployed: false,
          version: '',
          englishAvailable: false,
        )
        ..wanxiang = const AddonStatusDto(
          installed: true,
          deployed: true,
          version: 'v1',
          englishAvailable: false,
        );
      await _pumpLibrary(tester, c);

      var order = _cardKeys(tester);
      // Before drag: jiandao < pinyin < wubi.
      // Downloaded: txjx (5) > wanxiang (2, pinyin) > wubi86 (2, wubi).
      // Level d: xmjd/keydo/snow (jiandao) before rime_ice/etc (pinyin) before wubi98 (wubi).
      expect(order.sublist(0, 4), [
        'keytao',
        'txjx',
        'wanxiang',
        'local-rime-wubi86',
      ]);
      expect(order.indexOf('keydo'), lessThan(order.indexOf('rime_mint')));
      expect(
        order.indexOf('rime_mint'),
        lessThan(order.indexOf('local-rime-wubi98')),
      );

      // Drag wubi chip onto jiandao chip (now wubi < jiandao < pinyin).
      final origin = tester.getCenter(
        find.byKey(const ValueKey('scheme-tag-wubi')),
      );
      final target = tester.getCenter(
        find.byKey(const ValueKey('scheme-tag-jiandao')),
      );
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

      order = _cardKeys(tester);
      // In use stays first; higher count (txjx=5) stays before equal counts (2).
      // Equal counts (wubi86=2 vs wanxiang=2) flip to match new chip order.
      expect(order.sublist(0, 4), [
        'keytao',
        'txjx',
        'local-rime-wubi86',
        'wanxiang',
      ]);
      // Level d flips: wubi98 now precedes jiandao's keydo and pinyin's rime_mint.
      expect(
        order.indexOf('local-rime-wubi98'),
        lessThan(order.indexOf('keydo')),
      );
      expect(order.indexOf('keydo'), lessThan(order.indexOf('rime_mint')));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('unknown scheme is shown under 我的 by default', (tester) async {
    final c = _OrderController(userRoot: root.path)
      ..accountUser = const AccountUserDto(
        id: 1,
        name: 'u',
        email: 'u@example.com',
      )
      ..cloudPackages = [
        const {'id': 'cloud-1', 'schemeKey': 'tiger', 'name': '虎码'},
      ];
    addTearDown(c.dispose);
    await _pumpLibrary(tester, c);

    // Default recommended tags include 我的, so unknown cloud scheme 'tiger' is shown.
    expect(find.byKey(const ValueKey('shelf-scheme-tiger')), findsOneWidget);

    // Unchecking 我的 hides it.
    await tester.tap(find.byKey(const ValueKey('scheme-tag-mine')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shelf-scheme-tiger')), findsNothing);
  });
}
