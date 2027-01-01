import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/platform/theme_background.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(resetThemeBackgroundImageCacheForTest);

  test('background imports resize and deduplicate valid images and reject invalid data', () async {
    final root = await Directory.systemTemp.createTemp('keytao-theme-art-');
    addTearDown(() => root.delete(recursive: true));
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawColor(const ui.Color(0xff38566c), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(2400, 600);
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();
    image.dispose();
    picture.dispose();
    final id = await importThemeBackground(root.path, bytes);
    expect(id, matches(RegExp(r'^custom-[0-9a-f]{64}$')));
    final target = File.fromUri(root.uri.resolve('theme-backgrounds/$id.png'));
    final buffer = await ui.ImmutableBuffer.fromFilePath(target.path);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    expect([descriptor.width, descriptor.height], [1600, 400]);
    descriptor.dispose();
    buffer.dispose();
    expect(await importThemeBackground(root.path, bytes), id);
    expect(await target.parent.list().length, 1);
    await expectLater(
      importThemeBackground(root.path, Uint8List.fromList([1, 2, 3])),
      throwsFormatException,
    );
    expect(await target.exists(), isTrue);
    if (!Platform.isWindows) {
      final otherRoot = await root.createTemp('linked-');
      await Link.fromUri(otherRoot.uri.resolve('theme-backgrounds'))
          .create(root.path);
      await expectLater(
        importThemeBackground(otherRoot.path, bytes),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File.fromUri(root.uri.resolve('$id.png')).exists(), isFalse);
    }
  });

  test('themeBackgroundImage checks .jpg before .png for custom ids too', () async {
    final root = await Directory.systemTemp.createTemp('keytao-custom-jpg-');
    addTearDown(() => root.delete(recursive: true));
    final bgDir = Directory.fromUri(root.uri.resolve('theme-backgrounds'));
    await bgDir.create(recursive: true);
    final id = 'custom-${'a' * 64}';
    final jpg = File.fromUri(bgDir.uri.resolve('$id.jpg'));
    await jpg.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
    final img = themeBackgroundImage(root.path, id);
    expect(img, isNotNull);
    expect(img!.file.path, jpg.path);

    // Fallback cache directory lookup for market cards: finds cached picture, returns null when missing.
    final cacheDir = await Directory.systemTemp.createTemp('keytao-mkt-pic-cache-');
    addTearDown(() => cacheDir.delete(recursive: true));
    final cachedId = 'custom-${'b' * 64}';
    expect(
      themeBackgroundImage(root.path, cachedId, fallbackDirs: [cacheDir.path]),
      isNull,
    );
    final cachedJpg = File.fromUri(cacheDir.uri.resolve('$cachedId.jpg'));
    await cachedJpg.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
    final cachedImg = themeBackgroundImage(
      root.path,
      cachedId,
      fallbackDirs: [cacheDir.path],
    );
    expect(cachedImg, isNotNull);
    expect(cachedImg!.file.path, cachedJpg.path);
  });

  test('repair F11: themeBackgroundImage caches found custom files only, never misses or presets', () async {
    final root = await Directory.systemTemp.createTemp('keytao-f11-root-');
    final cacheDir = await Directory.systemTemp.createTemp('keytao-f11-cache-');
    addTearDown(() async {
      await root.delete(recursive: true);
      await cacheDir.delete(recursive: true);
    });

    // 1. Miss is NOT cached: once file appears, next call finds it.
    final customId = 'custom-${'c' * 64}';
    expect(
      themeBackgroundImage(root.path, customId, fallbackDirs: [cacheDir.path]),
      isNull,
    );
    final file = File.fromUri(cacheDir.uri.resolve('$customId.jpg'));
    await file.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
    final found = themeBackgroundImage(
      root.path,
      customId,
      fallbackDirs: [cacheDir.path],
    );
    expect(found?.file.path, file.path);

    // 2. Found custom file IS remembered (removing file on disk still returns the remembered FileImage without re-statting).
    await file.delete();
    final remembered = themeBackgroundImage(
      root.path,
      customId,
      fallbackDirs: [cacheDir.path],
    );
    expect(remembered?.file.path, file.path);

    // 3. Preset id is NOT remembered: removing preset file on disk reflects immediately.
    final bgDir = Directory.fromUri(root.uri.resolve('theme-backgrounds'));
    await bgDir.create(recursive: true);
    final presetJpg = File.fromUri(bgDir.uri.resolve('ridge-day.jpg'));
    await presetJpg.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
    expect(
      themeBackgroundImage(root.path, 'ridge-day', fallbackDirs: [cacheDir.path])
          ?.file
          .path,
      presetJpg.path,
    );
    await presetJpg.delete();
    expect(
      themeBackgroundImage(root.path, 'ridge-day', fallbackDirs: [cacheDir.path]),
      isNull,
    );
  });

  testWidgets(
    'repair2 F05: errorBuilder forgets deleted preview path so next build falls back to full dir',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('keytao-r2-f05-root-');
      final previewDir =
          Directory.systemTemp.createTempSync('keytao-r2-f05-prev-');
      final fullDir =
          Directory.systemTemp.createTempSync('keytao-r2-f05-full-');
      addTearDown(() {
        root.deleteSync(recursive: true);
        previewDir.deleteSync(recursive: true);
        fullDir.deleteSync(recursive: true);
      });

      final customId = 'custom-${'e' * 64}';
      final previewFile = File.fromUri(previewDir.uri.resolve('$customId.jpg'));
      final fullFile = File.fromUri(fullDir.uri.resolve('$customId.jpg'));
      final sampleBytes =
          File('../crates/keytao-theme/backgrounds/ridge-day.jpg')
              .readAsBytesSync();
      previewFile.writeAsBytesSync(sampleBytes);
      fullFile.writeAsBytesSync(sampleBytes);

      final dirs = [previewDir.path, fullDir.path];
      // 1. First lookup caches previewFile in _resolvedCustomBackgrounds.
      expect(
        themeBackgroundImage(root.path, customId, fallbackDirs: dirs)?.file.path,
        previewFile.path,
      );

      // 2. Evict previewFile from disk and clear Flutter's decoded image cache.
      previewFile.deleteSync();
      PaintingBinding.instance.imageCache.clear();

      // 3. Render themePreviewImage -> Image load fails on deleted previewFile -> errorBuilder runs.
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 120,
            height: 80,
            child: themePreviewImage(
              root.path,
              customId,
              const Color(0xFF334455),
              fallbackDirs: dirs,
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.pump();

      // 4. Next lookup must have forgotten the deleted previewFile and fall back to fullFile.
      expect(
        themeBackgroundImage(root.path, customId, fallbackDirs: dirs)?.file.path,
        fullFile.path,
      );
    },
  );
}
