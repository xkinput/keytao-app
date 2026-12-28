import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Slider;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';

import '../skin_fixture.dart';
import 'shots.dart';

/// The themes that the prototype shows: its default one, the presets that it
/// had, and two of the user.
SkinCore _prototype() {
  final core = SkinCore()..current = 'keytao.standard';
  final standard = core.find('keytao.standard');
  // Match the prototype's sample defaults where the core can hold them.
  for (final look in const ['light', 'dark']) {
    final key = standard.looks[look]['mobile']['keyboard']['key'] as Map;
    key['fontScale'] = 1.0;
    key['pressEffectColor'] = standard.looks[look]['ui']['accentColor'];
    standard.looks[look]['mobile']['keyboard']['backgroundTextureColor'] = {
      'red': look == 'dark' ? 238 : 22,
      'green': look == 'dark' ? 242 : 29,
      'blue': look == 'dark' ? 252 : 46,
      'alpha': 36,
    };
    final sourceKey =
        standard.source[look]?['mobile']?['keyboard']?['key'] as Map?;
    if (sourceKey != null) sourceKey['fontScale'] = 1.0;
  }
  core.themes.removeWhere(
    (theme) => const {
      'keytao.art-dune',
      'keytao.art-moss',
      'keytao.art-pearl',
      'keytao.art-amethyst',
      'keytao.art-cyanotype',
    }.contains(theme.id),
  );
  for (final (id, name, from, accent) in const [
    ('my.celadon', '青瓷 · 夏', 'keytao.celadon', '#0B7F73'),
    ('my.night', '夜航（副本）', 'keytao.night-watch', '#D87A32'),
  ]) {
    final base = core.find(from);
    final source = jsonDecode(jsonEncode(base.source)) as Map<String, dynamic>
      ..['meta']['id'] = id;
    for (final layer in [source, source['light'], source['dark']]) {
      if (layer is! Map) continue;
      final common = Map<String, dynamic>.from(layer['common'] as Map? ?? {});
      common['accentColor'] = accent;
      if (id == 'my.celadon') {
        common['cornerRadius'] = 18;
      } else {
        common.remove('cornerRadius');
      }
      layer['common'] = common;
    }
    core.themes.add(
      SkinTheme(
        id,
        name,
        source,
        base.looks,
        builtIn: false,
      ),
    );
  }
  return core;
}

MobileKeySoundSettingsDto _sounds(bool own, {bool bell = false}) =>
    MobileKeySoundSettingsDto(
      enabled: own,
      volume: 100,
      profile: own ? 'mechanical_blue' : 'system',
      customReturn: bell ? 'builtin:typewriter:return' : null,
      library_: [
        for (final (name, size) in const [
          ('typing-soft.wav', 86),
          ('木鱼.mp3', 142),
        ])
          KeySoundLibraryItemDto(
            filename: name,
            name: name,
            sizeBytes: BigInt.from(size * 1024),
          ),
      ],
      soundsDir: '',
      message: '',
    );

/// A user directory with the pictures of the presets.
final _root = (Directory('/tmp/keytao-shots')..createSync()).path;

void main() {
  final pictures = Link('$_root/theme-backgrounds');
  setUpAll(() {
    if (pictures.existsSync()) pictures.deleteSync();
    pictures.createSync(
      Directory('../docs/themes/recipes/theme-backgrounds').absolute.path,
    );
  });
  group('page', () => _shots(_page));
  group('dialogs', () => _shots(_dialogs));
  group('states', () => _shots(_states));
  group('editor', () => _shots(_editor));
}

void _shots(Future<void> Function(_Skin skin) body) => shots((s) async {
  // The keyboard preview is as wide as a phone only outside of phones.
  debugDefaultTargetPlatformOverride = s.phone
      ? TargetPlatform.iOS
      : TargetPlatform.macOS;
  // What is read in the test zone never ends.
  await s.tester.pumpWidget(const SizedBox());
  await s.tester.runAsync(() async {
    final context = s.tester.element(find.byType(SizedBox));
    for (final id in themeBackgroundPresets.keys) {
      final image = themeBackgroundImage(_root, id)!;
      await precacheImage(image, context);
      if (context.mounted) {
        await precacheImage(ResizeImage(image, width: 320), context);
      }
    }
  });
  await body(_Skin(s));
  debugDefaultTargetPlatformOverride = null;
});

class _Skin {
  _Skin(this.s);
  final Shots s;
  late SkinController app;

  WidgetTester get tester => s.tester;
  bool get wide => s.size.width >= 840;

  /// Starts the App anew on [tab].
  Future<SkinController> open({
    SkinTab tab = SkinTab.theme,
    void Function(SkinController app)? setUp,
    BridgePlatform? platform,
  }) async {
    RustLib.dispose();
    final core = _prototype();
    if (s.phone) {
      // On iOS, keytao.system follows the iOS look rather than macOS.
      final system = core.find('keytao.system');
      final ios = core.find('keytao.ios');
      system.source
        ..clear()
        ..addAll(jsonDecode(jsonEncode(ios.source)) as Map<String, dynamic>)
        ..['meta'] = {'id': 'keytao.system', 'name': '系统默认'};
      for (final look in const ['light', 'dark']) {
        system.looks[look] = jsonDecode(jsonEncode(ios.looks[look]));
      }
    }
    RustLib.initMock(api: core);
    app = SkinController(platform ?? s.platform, core, userRoot: _root);
    app.candidatePageSize = 5;
    app.mobileKeySounds = _sounds(false);
    final thirty = app.keyboards.firstWhere(
      (board) => board.id == 'keytao.keytao30',
    );
    app.keyboards = [
      ...app.keyboards,
      KeyboardSummaryDto(
        id: 'custom.1',
        name: '键道6 分号键盘（自定义）',
        description: thirty.description,
        builtIn: false,
        current: false,
        hasMnemonics: thirty.hasMnemonics,
        recommendedSchemas: const [],
        previewLayoutJson: thirty.previewLayoutJson,
      ),
    ];
    setUp?.call(app);
    openSkin(app, tab);
    await s.open(app, page: AppPage.skin);
    return app;
  }

  Future<void> press(String label) => tap(byLabel(label));
  Future<void> text(String text) => tap(find.text(text));

  /// A pinned preview may cover what [Shots.tap] scrolls to the top.
  Future<void> tap(Finder finder) async {
    final shown = finder.hitTestable();
    if (shown.evaluate().isEmpty) return s.tap(finder.last);
    await tester.tap(shown.last);
    await s.settle();
  }

  Future<void> menu(String label, String entry) async {
    await press(label);
    await text(entry);
  }

  Future<void> editor({
    void Function(SkinController app)? setUp,
    bool pcCandidates = false,
  }) async {
    await open(
      setUp: (app) {
        final standard = app.core.find('keytao.standard');
        // The prototype editor shows the first gradient stop (#FFFFFF) of panel.fill.
        standard.looks['light']['panel']['background'] = {
          'red': 255,
          'green': 255,
          'blue': 255,
          'alpha': 255,
        };
        (standard.source['light']['pc']['panel'] as Map)['background'] =
            '#FFFFFFFF';
        if (pcCandidates) {
          app.candidatePreviewCandidates = const [
            (text: '只能', comment: '~a'),
            (text: '支持', comment: '~i'),
            (text: '这', comment: ''),
          ];
        }
        setUp?.call(app);
      },
    );
    await press('编辑主题');
  }

  /// Opens a category of the editor.
  Future<void> category(String name) async {
    if (wide) return text(name);
    await press('设置分类');
    await text(name);
  }
}

Future<void> _page(_Skin skin) async {
  final s = skin.s;
  await skin.open();
  await s.shoot('skin');
  await s.shootFull('skin-full');
  if (!s.phone) {
    await skin.open(
      tab: SkinTab.candidate,
      setUp: (app) {
        app.candidatePageSize = 9;
        final current = app.uiSettings!;
        app.uiSettings = ImeUiSettingsDto(
          colorScheme: current.colorScheme,
          effectiveColorScheme: current.effectiveColorScheme,
          orientation: PanelOrientationDto.vertical,
          embeddedComposition: current.embeddedComposition,
          hideCandidatePanel: current.hideCandidatePanel,
          showTrayModeIndicator: current.showTrayModeIndicator,
          effectiveEmbeddedComposition: current.effectiveEmbeddedComposition,
          accentColor: current.accentColor,
          accentColorOverride: current.accentColorOverride,
          fontSize: current.fontSize,
          cornerRadius: current.cornerRadius,
          backgroundColor: current.backgroundColor,
          candidatePanelMaxWidth: current.candidatePanelMaxWidth,
          themeExists: current.themeExists,
          themePath: current.themePath,
          message: current.message,
        );
        app.core.settings = app.uiSettings;
      },
    );
    await s.shoot('skin-candidates');
    await s.shootFull('skin-candidates-full');
  }
  if (!s.phone && !skin.wide) {
    // One preview for both.
    await skin.open();
    await skin.text('移动端键盘');
    await s.shoot('skin-see-keyboard');
    await skin.text('双端预览');
    await s.shoot('skin-see-both');
  }
  await skin.open(tab: SkinTab.keyboard);
  await s.shoot('skin-keyboard');
  await s.shootFull('skin-keyboard-full');
  await skin.open(tab: SkinTab.keyboard, setUp: _keydo);
  await s.shootFull('skin-nine');
  if (skin.wide) {
    await skin.open();
    if (s.brightness == Brightness.light) {
      await skin.press('预览深色');
    }
    await s.shoot('skin-dark-half');
  }
  if (!s.phone) return;
  await skin.open(
    tab: SkinTab.feedback,
    setUp: (app) => app
      ..mobileKeySounds = _sounds(true, bell: true)
      ..androidSettings = patchAndroidSettings(app.androidSettings!, const {
        'keySoundEnabled': true,
      }),
  );
  await s.shoot('skin-sound');
  await s.shootFull('skin-sound-full');
  await skin.open(
    tab: SkinTab.feedback,
    setUp: (app) => app.mobileKeySounds = _sounds(true),
  );
  await skin.press('退格键音效');
  await s.shoot('skin-slot');
  await skin.open(tab: SkinTab.keyboard);
  await skin.text('恢复移动端键盘默认设置');
  await s.shoot('skin-reset');
}

/// 键道·我流 with everything that a key can show.
void _keydo(SkinController app) {
  app
    ..keyboards = [
      for (final keyboard in app.keyboards)
        KeyboardSummaryDto(
          id: keyboard.id,
          name: keyboard.name,
          description: keyboard.description,
          builtIn: keyboard.builtIn,
          current: keyboard.id == 'keytao.keydo30',
          hasMnemonics: keyboard.hasMnemonics,
          recommendedSchemas: keyboard.recommendedSchemas,
          previewLayoutJson: keyboard.previewLayoutJson,
        ),
    ]
    ..androidSettings = patchAndroidSettings(app.androidSettings!, const {
      'mnemonicHintsEnabled': true,
      'numberRowEnabled': true,
    });
}

Future<void> _dialogs(_Skin skin) async {
  final s = skin.s, tester = skin.tester;
  await skin.open();
  await skin.press('KeyTao 默认 主题操作');
  await s.shoot('skin-menu');
  await skin.open();
  await skin.menu('KeyTao 默认 主题操作', '移出主题库');
  await s.shoot('skin-hide');
  await skin.open();
  await skin.press('主题库操作');
  await s.shoot('skin-files');
  await skin.open();
  await skin.press(AppStrings.chooseAccentColor);
  await s.shoot('skin-colour');
  final sampleFonts = [
    const SystemFontFamilyDto(
      family: 'LXGW ZhenKai',
      displayName: '霞鹜臻楷',
      weights: ['regular', 'bold'],
      imported: true,
    ),
    const SystemFontFamilyDto(
      family: 'Maple Mono',
      displayName: 'Maple Mono',
      weights: ['regular', 'bold'],
      imported: true,
    ),
    for (final (display, family) in const [
      ('苹方-简', 'PingFang SC'),
      ('黑体-简', 'Heiti SC'),
      ('宋体-简', 'Songti SC'),
      ('楷体-简', 'Kaiti SC'),
      ('圆体-简', 'Yuanti SC'),
      ('冬青黑体', 'Hiragino Sans GB'),
      ('霞鹜文楷', 'LXGW WenKai'),
      ('思源黑体', 'Noto Sans CJK SC'),
      ('思源宋体', 'Noto Serif CJK SC'),
      ('Avenir Next', 'Avenir Next'),
      ('Helvetica Neue', 'Helvetica Neue'),
      ('JetBrains Mono', 'JetBrains Mono'),
      ('Menlo', 'Menlo'),
    ])
      SystemFontFamilyDto(
        family: family,
        displayName: display,
        weights: ['regular', 'medium', 'semibold', 'bold'],
      ),
  ];
  final badFontDir = Directory.systemTemp.createTempSync('keytao-shot-font-');
  addTearDown(() => badFontDir.deleteSync(recursive: true));
  final badFontFile = File('${badFontDir.path}/说明.pdf')
    ..writeAsBytesSync([0x25, 0x50, 0x44, 0x46]);
  await skin.open(
    setUp: (app) {
      app.core.current = 'my.celadon';
      final celadon = app.core.find('my.celadon');
      celadon.source['common']['font'] = {
        'family': 'LXGW ZhenKai',
        'weight': 'regular',
      };
      for (final look in const ['light', 'dark']) {
        celadon.looks[look]['font']['family'] = 'LXGW ZhenKai';
        celadon.looks[look]['font']['effectiveFile'] = '/tmp/lxgw-zhenkai.ttf';
      }
      app.systemFonts = List.of(sampleFonts);
      app.onLoadSystemFontBytes = (_) async => Uint8List.sublistView(
        await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
      );
      app.pickedFontFiles = [XFile(badFontFile.path)];
      app.onImportFonts = (_) async => const FontImportResultDto(
        imported: [],
        failed: [FontImportFailureDto(fileName: '说明.pdf', reason: '不是字体文件')],
      );
    },
  );
  await skin.tap(find.text('字体'));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await s.settle();
  await s.shoot('skin-font');
  await skin.tap(find.bySemanticsLabel('删除霞鹜臻楷'));
  await s.shoot('skin-font-delete');
  await skin.text('取消');
  await skin.tap(find.text('导入字体'));
  for (
    var i = 0;
    i < 10 && find.text('「说明.pdf」不是字体文件').evaluate().isEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await s.settle();
  }
  await s.shoot('skin-font-error');

  void clipboard(SkinController app) =>
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': 'theme'} : null,
      );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  await skin.open(
    setUp: (app) {
      clipboard(app);
      app.core
        ..importId = 'rain-sky-2'
        ..importName = '雨过天青'
        ..importBaseId = 'keytao.celadon'
        ..importAccent = '#0284C7'
        ..importRadius = 12
        ..importRenamedFrom = 'rain-sky'
        ..importDropped = const ['candidate.shadowBlur']
        ..importClamped = const ['圆角']
        ..importUnknown = const ['keyboard.glow'];
    },
  );
  await skin.menu('主题库操作', '粘贴导入');
  await s.shoot('skin-imported');
  await skin.open(
    setUp: (app) {
      clipboard(app);
      app.core
        ..conflict = true
        ..importId = 'my.celadon'
        ..importName = '青瓷 · 夏';
    },
  );
  await skin.menu('主题库操作', '粘贴导入');
  await s.shoot('skin-clash');
  await skin.open();
  await skin.text('我的 2');
  await skin.menu('夜航（副本） 主题操作', '删除');
  await s.shoot('skin-remove');
  await skin.open();
  await skin.text('我的 2');
  await skin.menu('夜航（副本） 主题操作', '重命名');
  await s.shoot('skin-rename');
}

Future<void> _states(_Skin skin) async {
  final s = skin.s;
  await skin.open();
  await skin.tap(find.textContaining(RegExp(r'^内置 \d')));
  await s.shootFull('skin-builtin');
  await skin.open(
    setUp: (app) => app.core.themes.removeWhere((theme) => !theme.builtIn),
  );
  await skin.text('我的 0');
  await s.shootFull('skin-empty');
  await skin.open(
    setUp: (app) => app.selectTheme('my.night'),
  );
  await skin.text('我的 2');
  await s.shootFull('skin-mine');
  await skin.open();
  await skin.press('草绿 #16A34A');
  await s.shootFull('skin-tweaked');
  await skin.open(
    setUp: (app) => app.core
      ..failing = 'import'
      ..failure = '主题文件超过大小上限',
  );
  skin.tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async =>
        call.method == 'Clipboard.getData' ? {'text': 'theme'} : null,
  );
  await skin.menu('主题库操作', '粘贴导入');
  skin.tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    null,
  );
  await s.shootFull('skin-big');
  await skin.open(setUp: (app) => app.core.failing = 'apply');
  await skin.tap(find.textContaining(RegExp(r'^内置 \d')));
  await skin.press('应用主题 青瓷');
  await s.shoot('skin-error');
  await skin.open(
    setUp: (app) => app
      ..loadingStatus = '加载中'
      ..core.library = Completer<List<ThemeSummaryDto>>().future,
  );
  await s.shoot('skin-load');
  await skin.open(
    setUp: (app) => app
      ..uiSettings = null
      ..imeUiError = 'theme.yaml 第 12 行格式不正确',
  );
  await s.shoot('skin-fail');
  if (s.phone) {
    await skin.open(
      platform: BridgePlatform.android,
      setUp: (app) => app.files = false,
    );
    await s.shoot('skin-storage');
  } else {
    await skin.open(
      platform: BridgePlatform.linux,
      setUp: (app) => app.desktop = 'GNOME',
    );
    await s.shoot('skin-ibus');
  }
}

Future<void> _editor(_Skin skin) async {
  final s = skin.s, tester = skin.tester;
  Future<void> other() => skin.text(s.phone ? 'PC' : '移动端');
  Future<void> pickColor(String label, String hex) async {
    await skin.tap(find.text(label));
    final input = find.descendant(
      of: find.byKey(const ValueKey('theme-color-popup')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(input, hex);
    await s.settle();
    await skin.text('应用');
  }

  Future<void> pickStop(String label, String hex) async {
    await skin.press(label);
    final input = find.descendant(
      of: find.byKey(const ValueKey('theme-color-popup')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(input, hex);
    await s.settle();
    await skin.text('应用');
  }

  Future<void> editBothModes(Future<void> Function(bool dark) body) async {
    await body(false);
    if (!skin.wide) {
      s.scroll.jumpTo(0);
      await s.settle();
    }
    await skin.text('深色');
    await body(true);
    if (!skin.wide) {
      s.scroll.jumpTo(0);
      await s.settle();
    }
    await skin.text('浅色');
  }

  await skin.editor(pcCandidates: !s.phone);
  await s.shoot('skin-theme-editor');
  await s.shootFull('skin-theme-editor-full');
  if (skin.wide) {
    // The first size of the window on macOS.
    tester.view.physicalSize = const Size(900, 680);
    await s.shoot('skin-theme-editor-window');
    tester.view.physicalSize = s.size;
    await s.settle();
  }

  if (!s.phone) await other();
  await skin.category('功能键');
  await editBothModes((dark) async {
    await pickColor('功能键底色', dark ? '#1F4F48FF' : '#CFE7E2FF');
    await pickColor('回车底色', '#0F9F8FFF');
  });
  s.scroll.jumpTo(0);
  await s.settle();
  await s.shoot('skin-editor-colours');

  await skin.editor();
  if (!s.phone) await other();
  await skin.category('背景与纹理');
  await editBothModes((dark) async {
    await skin.text('双色');
    await pickStop('键盘渐变 1', dark ? '#2A1C30' : '#FDF1E6');
    await pickStop('键盘渐变 2', dark ? '#141B33' : '#F8DCE4');
    final slider = find.descendant(
      of: sliderOf('键盘渐变方向'),
      matching: find.byType(Slider),
    );
    await tester.ensureVisible(slider);
    await s.settle();
    final box = tester.getRect(slider);
    await tester.tapAt(Offset(box.left + box.width * (160 / 360), box.center.dy));
    await s.settle();
    await skin.press('键盘纹理');
    await skin.text('点阵');
  });
  s.scroll.jumpTo(0);
  await s.settle();
  await s.shoot('skin-editor-background');
  await s.shootFull('skin-editor-background-full');

  await skin.editor();
  if (!s.phone) await other();
  await skin.category('动效与特效');
  await s.shoot('skin-editor-motion');
  await skin.category('工具栏');
  await s.shoot('skin-editor-toolbar');
  await skin.category('按键细节');
  await s.shootFull('skin-editor-key-full');
  await skin.category('字体');
  await s.shoot('skin-editor-font');

  await skin.editor(pcCandidates: true);
  if (s.phone) await other();
  await skin.category('面板');
  await editBothModes((_) => pickColor('面板边框', '#0F9F8FFF'));
  s.scroll.jumpTo(0);
  await s.settle();
  await s.shoot('skin-editor-panel');
  await skin.editor(pcCandidates: true);
  if (s.phone) await other();
  await skin.category('字体');
  await s.shoot('skin-editor-unsupported');
  await skin.category('候选');
  await s.shoot('skin-editor-candidate');
  await skin.category('翻页按钮');
  await s.shoot('skin-editor-paging');

  await skin.editor(pcCandidates: !s.phone);
  await tester.enterText(find.byType(EditableText), '圆角');
  await s.settle();
  await s.shoot('skin-editor-search');
  await tester.enterText(find.byType(EditableText), '透明度调节');
  await s.settle();
  await s.shoot('skin-editor-nothing');

  await skin.editor();
  if (!s.phone) await other();
  final enterKey = find.byWidgetPredicate(
    (widget) =>
        widget.key is ValueKey<String> &&
        const {
          'keyboard-preview-key-换行',
          'keyboard-preview-key-发送',
          'keyboard-preview-key-↵',
        }.contains((widget.key! as ValueKey<String>).value),
  );
  final enterBox = tester.getRect(enterKey.last);
  await tester.tapAt(enterBox.topLeft + const Offset(4, 4));
  await s.settle();
  await s.shoot('skin-editor-pick');

  await skin.editor();
  if (!s.phone) await other();
  await skin.category('全局与按键');
  await pickColor('强调色', '#DB2777');
  await skin.tap(find.text('强调色'));
  await s.shoot('skin-editor-colour');

  await skin.editor(setUp: (app) => app.core.failing = 'update');
  await skin.category(s.phone ? '全局与按键' : '面板');
  if (s.phone) {
    await pickColor('强调色', '#16A34A');
  } else {
    await skin.press('面板阴影');
  }
  await skin.text('保存');
  await s.shoot('skin-editor-refused');
  await skin.press('返回');
  await s.shoot('skin-editor-guard');

  await skin.editor();
  await skin.press('主题，更多');
  await s.shoot('skin-editor-more');
  await skin.text('切换主题');
  await s.shoot('skin-editor-library');

  await skin.editor(setUp: (app) => app.editorError = 'theme.yaml 第 12 行格式不正确');
  await s.shoot('skin-editor-fail');
}
