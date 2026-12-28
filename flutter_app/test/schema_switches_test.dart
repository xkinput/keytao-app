import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/schema_switches.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'scheme_menu.dart' show segment, settle;
import 'view_fixture.dart';

const _wanxiangAndEdgeSwitches = [
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 'emoji',
    states: ['💀', '😄'],
    options: [],
    value: 1,
  ),
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 'user_predict_off',
    states: ['关闭预测', '上下文调频', '弹出预测'],
    options: ['user_predict_off', 'user_predict_reorder', 'user_predict_post'],
    value: 1,
  ),
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 's2s',
    states: ['简体', '通繁', '港繁', '臺繁'],
    options: ['s2s', 's2t', 's2hk', 's2tw'],
    value: 1,
  ),
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 'hint_off',
    states: ['注释关', '辅助码开', '带调拼音', '无调拼音', '拆分提示'],
    options: [
      'hint_off',
      'fuzhu_hint',
      'tone_hint',
      'toneless_hint',
      'chaifen_hint',
    ],
    value: 2,
  ),
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 'long_a',
    states: ['关闭长标签候选辅助提示', '仅首字展示长标签辅助提示', '全词展示长标签辅助与声调提示'],
    options: ['long_a', 'long_b', 'long_c'],
    value: 0,
  ),
  SchemaSwitchDto(
    schemaId: 'wanxiang',
    name: 'only_one',
    states: ['仅此一项'],
    options: ['only_one'],
    value: 0,
  ),
];

class _SwitchController extends ViewController {
  _SwitchController(super.platform, List<SchemaSwitchDto> initial) {
    schemaSwitches = initial;
  }

  final saved = <String>[];

  @override
  Future<bool> saveSchemaSwitch(SchemaSwitchDto entry, int value) async {
    saved.add('${entry.name}:$value');
    schemaSwitches = [
      for (final item in schemaSwitches)
        item.name == entry.name
            ? SchemaSwitchDto(
                schemaId: item.schemaId,
                name: item.name,
                states: item.states,
                options: item.options,
                value: value,
              )
            : item,
    ];
    notifyListeners();
    return true;
  }
}

Future<void> _pumpSwitches(
  WidgetTester tester,
  _SwitchController controller, {
  required double width,
  required Brightness brightness,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 2400);
  addTearDown(tester.view.reset);
  tester.platformDispatcher.platformBrightnessTestValue = brightness;
  addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      scheme: brightness == Brightness.dark
          ? UiColorSchemeDto.dark
          : UiColorSchemeDto.light,
      home: FScaffold(
        childPad: false,
        child: SingleChildScrollView(
          padding: EdgeInsets.all(width < 500 ? 16 : 24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListenableBuilder(
                listenable: controller,
                builder: (_, _) =>
                    SchemaSwitchesSection(controller: controller),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await settle(tester);
}

void main() {
  for (final (width, platform) in const [
    (360.0, BridgePlatform.ios),
    (1200.0, BridgePlatform.macOs),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'renders all radio groups without dropdown or repeated label at ${width.round()} ${brightness.name}',
        (tester) async {
          final semantics = tester.ensureSemantics();
          final controller = _SwitchController(
            platform,
            _wanxiangAndEdgeSwitches,
          );
          addTearDown(controller.dispose);
          await _pumpSwitches(
            tester,
            controller,
            width: width,
            brightness: brightness,
          );
          expect(tester.takeException(), isNull);
          // Never falls back to a dropdown, even for 5+ options.
          expect(find.byType(AppSelect<int>), findsNothing);
          expect(
            find.byWidgetPredicate((w) => w.runtimeType.toString().startsWith('AppSelect')),
            findsNothing,
          );
          // No repeated joined text visible above any radio group.
          expect(
            find.text('注释关 / 辅助码开 / 带调拼音 / 无调拼音 / 拆分提示'),
            findsNothing,
          );
          expect(find.text('简体 / 通繁 / 港繁 / 臺繁'), findsNothing);
          // Accessible group names stay intact for screen readers.
          expect(
            find.bySemanticsLabel('注释关 / 辅助码开 / 带调拼音 / 无调拼音 / 拆分提示'),
            findsOneWidget,
          );
          expect(find.bySemanticsLabel('简体 / 通繁 / 港繁 / 臺繁'), findsOneWidget);
          // Every labelled option of every group is visible at once.
          for (final label in const [
            '关闭预测',
            '上下文调频',
            '弹出预测',
            '简体',
            '通繁',
            '港繁',
            '臺繁',
            '注释关',
            '辅助码开',
            '带调拼音',
            '无调拼音',
            '拆分提示',
            '关闭长标签候选辅助提示',
            '仅首字展示长标签辅助提示',
            '全词展示长标签辅助与声调提示',
            '仅此一项',
          ]) {
            expect(find.text(label), findsAtLeastNWidgets(1), reason: label);
          }
          // Every Segmented stays on a single line without cutting any label.
          for (final paragraph in tester.renderObjectList<RenderParagraph>(
            find.descendant(
              of: find.byType(Segmented<int>),
              matching: find.byType(RichText),
            ),
          )) {
            expect(
              paragraph.size.width,
              greaterThanOrEqualTo(
                paragraph.getMaxIntrinsicWidth(double.infinity) - 0.5,
              ),
              reason: 'cut label: ${paragraph.text.toPlainText()}',
            );
          }
          // Emoji toggle label renders cleanly.
          expect(find.text('😄'), findsOneWidget);
          semantics.dispose();
        },
      );
    }
  }

  testWidgets(
    'uses Segmented when fitting on one line and wraps as AppFilterChip otherwise',
    (tester) async {
      final controller = _SwitchController(
        BridgePlatform.ios,
        _wanxiangAndEdgeSwitches,
      );
      addTearDown(controller.dispose);
      await _pumpSwitches(
        tester,
        controller,
        width: 360,
        brightness: Brightness.light,
      );

      // The 5-option group does not fit on one line at 360px -> wraps as AppFilterChip.
      final fiveOptionChip = find.widgetWithText(AppFilterChip, '拆分提示');
      expect(fiveOptionChip, findsOneWidget);
      final firstChip = find.widgetWithText(AppFilterChip, '注释关');
      expect(
        tester.getCenter(fiveOptionChip).dy,
        greaterThan(tester.getCenter(firstChip).dy),
      );

      // Tapping an unselected chip saves that exact option; tapping the selected chip is a no-op.
      await tester.tap(fiveOptionChip);
      await settle(tester);
      expect(controller.saved, ['hint_off:4']);
      await tester.tap(fiveOptionChip);
      await settle(tester);
      expect(controller.saved, ['hint_off:4']);

      // At 1200px wide, short groups stay Segmented on one line and tap works.
      await _pumpSwitches(
        tester,
        controller,
        width: 1200,
        brightness: Brightness.light,
      );
      expect(
        find.descendant(
          of: find.byType(Segmented<int>),
          matching: find.text('臺繁'),
        ),
        findsAtLeastNWidgets(1),
      );
      await tester.tap(segment('臺繁'));
      await settle(tester);
      expect(controller.saved, ['hint_off:4', 's2s:3']);
    },
  );

  testWidgets('renders single-state toggle as a switch and toggles 0 <-> 1', (
    tester,
  ) async {
    final controller = _SwitchController(BridgePlatform.ios, const [
      SchemaSwitchDto(
        schemaId: 'wanxiang',
        name: 'one_label_toggle',
        states: ['仅一态'],
        value: 0,
        options: [],
      ),
    ]);
    addTearDown(controller.dispose);
    await _pumpSwitches(
      tester,
      controller,
      width: 390,
      brightness: Brightness.light,
    );
    expect(find.text('仅一态'), findsOneWidget);
    expect(find.byType(AppSwitch), findsOneWidget);
    await tester.tap(find.byType(AppSwitch));
    await settle(tester);
    expect(controller.saved, ['one_label_toggle:1']);
  });
}
