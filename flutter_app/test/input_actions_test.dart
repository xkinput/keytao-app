import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _ActionsController extends ViewController {
  _ActionsController() : super(BridgePlatform.macOs);

  final calls = <String>[];

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }

  @override
  Future<bool> deploy({int? imeActionId, String? schemeKey}) async {
    calls.add('deploy');
    return true;
  }

  @override
  Future<bool> setInputEngine(String engine) async {
    calls.add('engine:$engine');
    update(() => inputEngine = engine);
    return true;
  }

  @override
  Future<bool> syncRimeUserData() async {
    calls.add('sync');
    return true;
  }

  @override
  Future<bool> openActiveSchemeDirectory() async {
    calls.add('open-directory');
    return true;
  }

  @override
  Future<bool> refreshSchemeLibrary() async {
    calls.add('refresh-library');
    return true;
  }

  @override
  Future<void> ensureRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    String? branch,
    bool? addonInstalled,
  }) async {}
}

Future<_ActionsController> _show(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1000, 800);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final c = _ActionsController();
  addTearDown(c.dispose);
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
  return c;
}

void main() {
  testWidgets(
    'input actions keep their order and invoke the original handlers',
    (tester) async {
      final c = await _show(tester);
      final card = find.byKey(const ValueKey('workbench-current-card'));
      final buttons = tester.widgetList<AppButton>(
        find.descendant(of: card, matching: find.byType(AppButton)),
      );
      expect(buttons.map((button) => button.label), ['同步', '打开目录', '部署']);
      final schema = tester.getRect(
        find.byKey(const ValueKey('current-schema-selector')),
      );
      for (final button in buttons) {
        // At the right end, on the line below the name.
        final place = tester.getRect(find.byWidget(button));
        expect(place.left, greaterThan(schema.right));
        expect(place.center.dy, greaterThan(schema.center.dy));
        expect(place.bottom, greaterThan(schema.bottom));
      }

      await tester.tap(find.byKey(const ValueKey('input-deploy-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rime-sync-button')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('input-open-directory-button')),
      );
      await tester.pumpAndSettle();
      final add = find.byKey(const ValueKey('add-scheme-button'));
      final refresh = find.byKey(const ValueKey('scheme-update-button'));
      expect(tester.getCenter(refresh).dx, lessThan(tester.getCenter(add).dx));
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(c.calls, ['deploy', 'sync', 'open-directory', 'refresh-library']);
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(SettingTile, '清理残留文件'), findsOneWidget);
      expect(
        find.descendant(of: find.byType(DialogPane), matching: refresh),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('moved input actions preserve busy and deployment guards', (
    tester,
  ) async {
    final c = await _show(tester);
    AppButton button(String key) =>
        tester.widget<AppButton>(find.byKey(ValueKey(key)));
    c.update(() => c.busy = true);
    await tester.pumpAndSettle();
    for (final key in [
      'input-deploy-button',
      'rime-sync-button',
      'input-open-directory-button',
    ]) {
      expect(button(key).onPress, isNull, reason: key);
    }
    expect(
      tester
          .widget<AppIconButton>(
            find.byKey(const ValueKey('rime-sync-settings-button')),
          )
          .onPress,
      isNull,
    );
    c.update(() {
      c.busy = false;
      c.rimeSyncLoading = true;
    });
    await tester.pumpAndSettle();
    expect(button('rime-sync-button').onPress, isNull);
    expect(
      tester
          .widget<AppIconButton>(
            find.byKey(const ValueKey('rime-sync-settings-button')),
          )
          .onPress,
      isNull,
    );
    c.update(() {
      c.rimeSyncLoading = false;
      c.inputEngine = 'libjd_engine';
    });
    await tester.pumpAndSettle();
    expect(button('input-deploy-button').onPress, isNotNull);
    await tester.tap(find.byKey(const ValueKey('input-deploy-button')));
    expect(button('rime-sync-button').onPress, isNotNull);
    expect(button('input-open-directory-button').onPress, isNotNull);
    c.update(() {
      c.inputEngine = 'rime';
      c.local = const LocalSchemaDto(
        installed: false,
        deployed: false,
        schemas: [],
      );
    });
    await tester.pumpAndSettle();
    expect(button('input-deploy-button').onPress, isNull);
    expect(c.calls, ['deploy']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the arrow of the scheme name keeps its colour during a job', (
    tester,
  ) async {
    final c = await _show(tester);
    final arrow = find.descendant(
      of: find.byKey(const ValueKey('current-schema-selector')),
      matching: find.byIcon(AppIcons.chevronDown),
    );
    c.update(() {
      c.schemas = const [SchemaDto(id: 'keytao', name: '键道6')];
      c.currentSchemaId = 'keytao';
      c.busy = true;
    });
    await tester.pumpAndSettle();
    expect(
      tester.widget<Icon>(arrow).color,
      AppPalette.of(tester.element(arrow)).ink,
    );
  });

  testWidgets('ime-jd without a scheme can go back to Rime', (tester) async {
    final c = await _show(tester);
    final engine = find.byKey(const ValueKey('current-engine-selector'));
    c.update(() {
      c.libjd = const LibjdStatusDto(available: true);
      c.inputEngine = 'libjd_engine';
      c.local = const LocalSchemaDto(
        installed: false,
        deployed: false,
        schemas: [],
      );
    });
    await tester.pumpAndSettle();
    expect(c.activeSchemeDownloaded, isFalse);
    await tester.tap(
      find.descendant(of: engine, matching: find.text('Rime')).last,
    );
    await tester.pumpAndSettle();
    expect(c.calls, ['engine:rime']);
    // As in the prototype: without a scheme there is nothing to convert.
    expect(tester.widget<Segmented<String>>(engine).onChanged, isNull);
  });

  testWidgets('ime-jd with unavailable engine can still switch back to Rime', (
    tester,
  ) async {
    final c = await _show(tester);
    final engine = find.byKey(const ValueKey('current-engine-selector'));
    c.update(() {
      c.libjd = const LibjdStatusDto(available: false);
      c.inputEngine = 'libjd_engine';
      c.local = const LocalSchemaDto(
        installed: false,
        deployed: false,
        schemas: [],
      );
    });
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: engine, matching: find.text('Rime')).last,
    );
    await tester.pumpAndSettle();
    expect(c.calls, ['engine:rime']);
    expect(c.inputEngine, 'rime');
    expect(engine, findsNothing);
  });
}
