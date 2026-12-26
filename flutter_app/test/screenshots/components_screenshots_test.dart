import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/app_icons.dart';

import '../component_gallery.dart';

final _directory =
    Platform.environment['SCREENSHOTS_DIR'] ?? '../target/ui-shots';
final _enabled = Platform.environment['SCREENSHOTS'] == '1';
const _capture = ValueKey('components-screenshot');

Future<void> _load(String family, List<String> paths) async {
  final file = paths.map(File.new).firstWhere((file) => file.existsSync());
  final bytes = await file.readAsBytes();
  await (FontLoader(
    family,
  )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
}

Future<void> _loadFonts() async {
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest) {
    final loader = FontLoader(entry['family'] as String);
    for (final font in entry['fonts'] as List) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
  // The name that the App theme falls back to on iOS and macOS.
  await _load('PingFang SC', [
    '/System/Library/Fonts/PingFang.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
}

Future<void> _shoot(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_capture),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    image.dispose();
    await File('$_directory/$name.png').writeAsBytes(png.buffer.asUint8List());
  });
}

void main() {
  setUpAll(() async {
    if (!_enabled) return;
    await _loadFonts();
    await Directory(_directory).create(recursive: true);
  });

  for (final (device, view, full) in const [
    ('phone', Size(390, 844), Size(390, 3430)),
    ('desktop', Size(1200, 820), Size(1200, 1872)),
  ]) {
    for (final brightness in Brightness.values) {
      final phone = device == 'phone';
      testWidgets('$device ${brightness.name}', (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final name = '$device-${brightness.name}';
        // Skeleton and progress never settle.
        Future<void> settle() async {
          for (var i = 0; i < 8; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        Future<ComponentGalleryState> open(
          Size size, {
          bool glass = true,
        }) async {
          tester.view.physicalSize = size;
          await tester.pumpWidget(const SizedBox());
          await tester.pumpWidget(
            RepaintBoundary(
              key: _capture,
              child: galleryApp(
                phone: phone,
                brightness: brightness,
                glass: glass,
              ),
            ),
          );
          await settle();
          return tester.state(find.byType(ComponentGallery));
        }

        await open(full);
        await _shoot(tester, name);
        await open(view, glass: false);
        await _shoot(tester, '$name-solid');
        await open(view);
        await _shoot(tester, '$name-view');

        final page = tester.state<ScrollableState>(
          find.byType(Scrollable).first,
        );
        page.position.jumpTo(900);
        await settle();
        page.position.jumpTo(760);
        await settle();
        await _shoot(tester, '$name-scrolled');

        await open(view);
        final more = find.byIcon(AppIcons.dots).first;
        await tester.ensureVisible(more);
        await settle();
        await tester.tap(more);
        await settle();
        await _shoot(tester, '$name-menu');

        start((await open(view)).dialog());
        await settle();
        await _shoot(tester, '$name-dialog');
        start((await open(view)).ask());
        await settle();
        await _shoot(tester, '$name-confirm');
        (await open(view)).toast();
        await settle();
        await _shoot(tester, '$name-toast');

        await open(view);
        await tester.ensureVisible(find.text('6 个'));
        await settle();
        await tester.tap(find.text('6 个'));
        await settle();
        await _shoot(tester, '$name-select');

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        debugDisableShadows = true;
      }, skip: !_enabled);
    }
  }
}
