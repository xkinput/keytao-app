import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';

import 'keyboard_fixture.dart' show byKey, openApp, press, sixKeyboards;
import 'skin_fixture.dart';

const _keyboard = {'键角提示', '开启键盘助记', '常驻数字行', '按键预览气泡'};
const _feedback = {'震动', '启用按键音', '按键音量', '主音效方案', '上传音频'};
const _candidate = {
  '候选模式',
  AppStrings.candidatePanelMaxWidth,
  AppStrings.candidateFontSize,
  '托盘显示中英状态',
};
const _phonePages = ['输入与候选', '手势与删除', '键盘尺寸与布局', '工具栏、剪贴板与语音', '系统与应用'];

/// Rows that only lead to the skin page.
bool _isLink(Widget widget) =>
    widget is SettingTile &&
    widget.onPress != null &&
    (widget.value == '皮肤与键盘' ||
        // These two stand below that name, with the current values.
        const {'声音与触感', '键盘开关'}.contains(widget.label));

/// The names of everything that can be set on the page in front.
Set<String> _settings(WidgetTester tester) {
  Iterable<T> all<T extends Widget>() =>
      tester.widgetList<T>(find.byWidgetPredicate((widget) => widget is T));
  return {
    for (final widget in all<AppSwitch>()) widget.label,
    for (final widget in all<AppSlider>()) widget.label,
    for (final widget in all<AppSelect>()) widget.label,
    for (final widget in all<Segmented>()) widget.label,
    for (final widget in all<AppButton>()) widget.label,
    for (final widget in all<SettingTile>())
      if (widget.onPress != null && !_isLink(widget)) ?widget.label,
  };
}

Future<SkinController> _open(
  WidgetTester tester,
  BridgePlatform platform,
  AppPage page, {
  String? desktop,
}) async {
  final core = SkinCore();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  final c = SkinController(platform, core)
    ..desktop = desktop
    // One with mnemonics.
    ..keyboards = sixKeyboards(currentId: 'keytao.keytao26#semicolon');
  await openApp(
    tester,
    c,
    c.isMobile ? const Size(420, 4000) : const Size(1280, 4000),
    page: page,
  );
  return c;
}

void main() {
  for (final platform in BridgePlatform.values) {
    testWidgets('${platform.name}: what belongs to the skin page is set there '
        'and nowhere else', (tester) async {
      final c = await _open(tester, platform, AppPage.skin);
      final homes = {
        if (c.isMobile) ...{
          SkinTab.keyboard: _keyboard,
          SkinTab.feedback: _feedback,
        } else
          SkinTab.candidate: {..._candidate, '候选个数', AppStrings.embedded}
            ..removeWhere((name) => name == '托盘显示中英状态' && !c.isWindows),
      };
      final all = {..._keyboard, ..._feedback, ..._candidate};
      final onSkin = <String>{};
      for (final tab in SkinTab.of(c)) {
        openSkin(c, tab);
        await tester.pumpAndSettle();
        final home = homes[tab] ?? const <String>{};
        final found = _settings(tester);
        onSkin.addAll(
          found.difference(const {
            AppStrings.resetMobileKeyboard,
            'GitHub Star',
            'Star',
          }),
        );
        expect(found, containsAll(home));
        expect(found.intersection(all.difference(home)), isEmpty);
      }

      c.selectPage(AppPage.settings);
      await tester.pumpAndSettle();
      final links = <String, SkinTab>{};
      Future<void> check(Future<void> Function() open) async {
        await open();
        expect(_settings(tester).intersection(all), isEmpty);
        expect(_settings(tester).intersection(onSkin), isEmpty);
        final names = [
          for (final link in tester.widgetList<SettingTile>(
            find.byWidgetPredicate(_isLink),
          ))
            link.label!,
        ];
        for (final name in names) {
          await press(tester, find.text(name).hitTestable().last);
          expect(c.activePage, AppPage.skin);
          links[name] = tester
              .widget<Segmented<SkinTab>>(find.byType(Segmented<SkinTab>))
              .value!;
          c.selectPage(AppPage.settings);
          await tester.pumpAndSettle();
          await open();
        }
      }

      await check(() async {});
      if (c.isMobile) {
        for (final page in _phonePages) {
          await check(() => press(tester, byKey('settings-page-$page')));
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        }
      }
      expect(links, {
        '外观': SkinTab.theme,
        if (c.isMobile) ...{
          '声音与触感': SkinTab.feedback,
          '键盘开关': SkinTab.keyboard,
          '键盘方案与键盘开关': SkinTab.keyboard,
        } else
          '候选设置': SkinTab.candidate,
      });
    });
  }

  testWidgets('GNOME draws the candidates itself: only what it follows is on '
      'the skin page', (tester) async {
    final c = await _open(
      tester,
      BridgePlatform.linux,
      AppPage.settings,
      desktop: 'GNOME',
    );
    expect(_settings(tester).intersection(_candidate), isEmpty);
    await press(tester, find.text('候选设置'));
    expect(c.activePage, AppPage.skin);
    expect(_settings(tester).intersection({..._candidate, '候选个数', AppStrings.embedded}), {
      '候选模式',
      '候选个数',
      AppStrings.embedded,
    });
  });
}
