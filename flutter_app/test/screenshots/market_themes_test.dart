// Pictures of theme sources for the online market, drawn by the App itself:
// the split card and the keyboard while keys are pressed.
//   cargo run -p keytao-theme --example theme_cards -- <sources> looks.json
//   SCREENSHOTS=1 LOOKS=looks.json PICTURES=<folder> OUT=<folder> flutter test <this file>
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/theme.dart';

import '../skin_fixture.dart';
import 'shots.dart';

final _out = Platform.environment['OUT'] ?? '../target/market-themes';
final _only = Platform.environment['ONLY'];
const _root = '/tmp/keytao-market-themes';
const _serif = 'Cards Songti', _mono = 'Cards Menlo';
const _frame = ValueKey('frame');

// 键道6 v1.4.10 with librime 1.19.0, the keys j m d z i.
const _strokes = <((int, int), List<({String text, String comment})>)>[
  ((1, 6), [(text: '就', comment: '⎵'), (text: '及', comment: ''), (text: '鸡', comment: ''), (text: '继续', comment: '~a'), (text: '结果', comment: '~i'), (text: '进', comment: '~b')]),
  ((2, 7), [(text: '间', comment: '⎵'), (text: '出毛病', comment: '~b'), (text: '健美操', comment: '~c'), (text: '长明灯', comment: '~d'), (text: '触摸式', comment: '~e')]),
  ((1, 2), [(text: '长明灯', comment: '⎵'), (text: '加盟店', comment: '~a'), (text: '舰队', comment: '~b'), (text: '剪掉', comment: '~c'), (text: '间谍', comment: '~d')]),
  ((2, 1), [(text: '见到', comment: ''), (text: '鸡毛掸子', comment: '~a'), (text: '键道', comment: '~i'), (text: '剪刀', comment: '~o')]),
  ((0, 7), [(text: '键道', comment: ''), (text: '尖刀', comment: '~a'), (text: '剑道', comment: '~o'), (text: '捡到', comment: '~v')]),
];

Future<ByteData> _face(String path, int index) async {
  final bytes = ByteData.sublistView(await File(path).readAsBytes());
  bytes.setUint32(12, bytes.getUint32(12 + 4 * index));
  return bytes;
}

Map<String, dynamic> _fonts(Map<String, dynamic> look) {
  final font = look['font'] as Map;
  final family = '${font['effectiveFamily'] ?? font['family'] ?? ''}';
  font['effectiveFamily'] = family.contains('Songti')
      ? _serif
      : family.contains('Menlo')
      ? _mono
      : '.AppleSystemUIFont';
  return look;
}

void main() {
  final looks = shotsEnabled
      ? jsonDecode(File(Platform.environment['LOOKS']!).readAsStringSync())
            as Map<String, dynamic>
      : const <String, dynamic>{};

  setUpAll(() async {
    if (!shotsEnabled) return;
    await (FontLoader('Apple Color Emoji')..addFont(
          _face('/System/Library/Fonts/Apple Symbols.ttf', 0).then((b) => b),
        ))
        .load()
        .catchError((_) {});
    const songti = '/System/Library/Fonts/Supplemental/Songti.ttc';
    await (FontLoader(_serif)
          ..addFont(_face(songti, 6))
          ..addFont(_face(songti, 1)))
        .load();
    await (FontLoader(_mono)
          ..addFont(_face('/System/Library/Fonts/Menlo.ttc', 0))
          ..addFont(_face('/System/Library/Fonts/Menlo.ttc', 1)))
        .load();
    await loadShotFonts();
    final dir = Directory('$_root/theme-backgrounds')..createSync(recursive: true);
    for (final file in Directory(Platform.environment['PICTURES']!).listSync()) {
      File(file.path).copySync('${dir.path}/${file.uri.pathSegments.last}');
    }
  });

  for (final MapEntry(key: id, value: theme) in looks.entries) {
    if (_only != null && !_only!.split(',').contains(id)) continue;
    testWidgets(id, (tester) async {
      debugDisableShadows = false;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(tester.view.reset);
      final core = SkinCore();
      RustLib.initMock(api: core);
      final app = SkinController(BridgePlatform.ios, core, userRoot: _root);
      final sides = (
        light: _fonts(theme['light'] as Map<String, dynamic>),
        dark: _fonts(theme['dark'] as Map<String, dynamic>),
      );

      // What is read in the test zone never ends, so every size is read first.
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        PaintingBinding.instance.imageCache.maximumSizeBytes = 1 << 30;
        final context = tester.element(find.byType(SizedBox));
        final ids = {
          for (final look in [sides.light, sides.dark]) ...[
            look['panel']['backgroundImage'],
            look['mobile']['keyboard']['backgroundImage'],
          ],
        };
        for (final id in ids) {
          final image = themeBackgroundImage(_root, id)!;
          for (final width in const [320, 480, 640, 960, 1280]) {
            for (final height in const [240, 320, 480, 640, 960]) {
              if (!context.mounted) return;
              await precacheImage(
                CoverResizeImage(image, minWidth: width, minHeight: height),
                context,
              );
            }
          }
        }
      });
      Future<void> save(String path, double ratio) => tester.runAsync(() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(_frame),
        );
        final image = await boundary.toImage(pixelRatio: ratio);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        File(path)
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(data!.buffer.asUint8List());
      });
      Widget stage(Widget child) => KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _frame, child: child),
        ),
      );

      tester.view
        ..devicePixelRatio = 2
        ..physicalSize = const Size(900, 900);
      await tester.pumpWidget(
        stage(
          SizedBox(
            width: 360,
            child: ThemeThumbnail.resolved(controller: app, looks: sides),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await save('$_out/$id-card.png', 2);

      for (final (name, look) in [('day', sides.light), ('night', sides.dark)]) {
        final state = ValueNotifier((0, _strokes.first));
        await tester.pumpWidget(
          stage(
            SizedBox(
              width: 390,
              child: ValueListenableBuilder(
                valueListenable: state,
                builder: (context, s, _) => CandidatePanelPreview(
                  key: ValueKey(name),
                  userRoot: _root,
                  fontCatalog: SystemFontCatalog.forController(app),
                  theme: look,
                  orientation: PanelOrientationDto.horizontal,
                  showPreedit: false,
                  candidateCount: 6,
                  candidates: s.$2.$2,
                  keyboard: true,
                  showKeyboardCandidates: true,
                  editorPreview: true,
                  pressFxDemoNonce: s.$1,
                  focusedPreviewKey: s.$2.$1,
                  keyboardSettings: app.androidSettings,
                  keyboardSchemeName: '键道6',
                ),
              ),
            ),
          ),
        );
        await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
        await save('$_out/$id-$name.png', 2);
        var n = 0, frame = 0;
        for (final stroke in [..._strokes, ((3, 99), _strokes.last.$2)]) {
          final last = stroke.$1.$2 == 99;
          state.value = (
            ++n,
            last ? ((3, _lastKey(tester)), stroke.$2) : stroke,
          );
          await tester.pump();
          for (var t = 0; t < (last ? 22 : 8); t++) {
            await tester.pump(const Duration(milliseconds: 40));
            await save(
              '$_out/anim/$id-$name/${'${frame++}'.padLeft(3, '0')}.png',
              1.25,
            );
          }
        }
        state.dispose();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      app.dispose();
      RustLib.dispose();
      debugDefaultTargetPlatformOverride = null;
      debugDisableShadows = true;
    }, skip: !shotsEnabled);
  }

  for (final (effect, field, color) in _effects) {
    testWidgets('effect $effect', (tester) async {
      debugDisableShadows = false;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(tester.view.reset);
      tester.view
        ..devicePixelRatio = 2
        ..physicalSize = const Size(900, 900);
      final core = SkinCore();
      RustLib.initMock(api: core);
      final app = SkinController(BridgePlatform.ios, core, userRoot: _root);
      final look = _fonts(
        jsonDecode(jsonEncode(core.find('keytao.flow').looks['dark']))
            as Map<String, dynamic>,
      );
      final keyboard = look['mobile']['keyboard'] as Map<String, dynamic>;
      final argb = {
        'alpha': 255,
        'red': (color >> 16) & 255,
        'green': (color >> 8) & 255,
        'blue': color & 255,
      };
      for (final style in [
        keyboard['key'],
        ...(keyboard['keyTypes'] as Map).values,
        ...(keyboard['keyClasses'] as Map).values,
      ].cast<Map<String, dynamic>>()) {
        style
          ..['pressEffect'] = 'none'
          ..['pressOverlay'] = 'none'
          ..['pressNeighbors'] = 'none'
          ..['pressDuration'] = 180
          ..['pressEffectColor'] = argb
          ..[field] = effect;
      }
      final state = ValueNotifier((0, _strokes.first));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          home: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: _frame,
              child: SizedBox(
                width: 390,
                child: ValueListenableBuilder(
                  valueListenable: state,
                  builder: (context, s, _) => CandidatePanelPreview(
                    userRoot: _root,
                    fontCatalog: SystemFontCatalog.forController(app),
                    theme: look,
                    orientation: PanelOrientationDto.horizontal,
                    showPreedit: false,
                    candidateCount: 6,
                    candidates: s.$2.$2,
                    keyboard: true,
                    showKeyboardCandidates: true,
                    editorPreview: true,
                    pressFxDemoNonce: s.$1,
                    focusedPreviewKey: s.$2.$1,
                    keyboardSettings: app.androidSettings,
                    keyboardSchemeName: '键道6',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      var frame = 0;
      for (var i = 0; i < 3; i++) {
        state.value = (i + 1, _strokes[const [0, 2, 1][i]]);
        await tester.pump();
        for (var t = 0; t < (i == 2 ? 23 : 12); t++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            final image = await tester
                .renderObject<RenderRepaintBoundary>(find.byKey(_frame))
                .toImage(pixelRatio: 1);
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            File('$_out/fx/$effect/${'${frame++}'.padLeft(3, '0')}.png')
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(data!.buffer.asUint8List());
          });
        }
      }
      state.dispose();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      app.dispose();
      RustLib.dispose();
      debugDefaultTargetPlatformOverride = null;
      debugDisableShadows = true;
    }, skip: !shotsEnabled || _only != null);
  }
}

const _effects = [
  ('firework', 'pressOverlay', 0xFFFFD36B),
  ('snow', 'pressOverlay', 0xFFEAF5FF),
  ('petals', 'pressOverlay', 0xFFFF9DB8),
  ('hearts', 'pressOverlay', 0xFFFF6F91),
  ('coins', 'pressOverlay', 0xFFF7C860),
  ('lanterns', 'pressOverlay', 0xFFF0502F),
  ('bolt', 'pressOverlay', 0xFFDFFF4F),
  ('pixels', 'pressOverlay', 0xFF7DF9FF),
  ('shine', 'pressEffect', 0xFFFFFFFF),
  ('swing', 'pressEffect', 0xFFA3AEFF),
  ('lightWave', 'pressNeighbors', 0xFF8FB4FF),
  ('rainbowWave', 'pressNeighbors', 0xFFFFFFFF),
];

/// Column of the return key in the last row of the fixture keyboard.
int _lastKey(WidgetTester tester) => int.parse(
  Platform.environment['ENTER_COLUMN'] ?? '4',
);
