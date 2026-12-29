import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/theme.dart';

import 'scheme_menu.dart';
import 'view_fixture.dart';

void main() {
  testWidgets(
    'scheme menu accepts touch across its whole target after scrolling',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 340);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final platform = defaultTargetPlatform == TargetPlatform.iOS
          ? BridgePlatform.ios
          : BridgePlatform.android;
      final controller = ViewController(platform);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: platform,
          home: FScaffold(
            child: SingleChildScrollView(
              child: SchemeLibrarySections(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final add = find.byKey(const ValueKey('add-scheme-button'));
      expect(tester.widget<AppIconButton>(add).label, '添加方案');
      expect(tester.getSize(add).shortestSide, greaterThanOrEqualTo(44));
      final keytao = tester.getRect(
        find.byKey(const ValueKey('shelf-scheme-keytao')),
      );
      final second = tester.getRect(
        find.byKey(const ValueKey('shelf-scheme-easy_en')),
      );
      expect(second.top, keytao.top);
      expect(second.left, greaterThan(keytao.right));
      final wubi = find.byKey(const ValueKey('shelf-scheme-local-rime-wubi86'));
      expect(wubi, findsNothing);
      await showAllSchemes(tester);
      for (final key in recommendedSchemes.keys) {
        expect(schemeButton(key, '下载'), findsOneWidget, reason: key);
      }
      for (final tag in SchemeLibraryTag.values) {
        if (!SchemeLibraryTag.recommended.contains(tag)) {
          final chip = find.byKey(ValueKey('scheme-tag-${tag.name}'));
          await tester.ensureVisible(chip);
          await tester.pumpAndSettle();
          await tester.tap(chip);
          await tester.pumpAndSettle();
        }
      }
      expect(wubi, findsNothing);
      final card = schemeCard('txjx');
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      final box = tester.getRect(card);
      final center = Offset(box.left + 24, box.center.dy);
      for (final (dy, ms) in [(0.0, 50), (0.0, 550), (-21.0, 50), (21.0, 50)]) {
        final finger = await tester.startGesture(center + Offset(0, dy));
        await tester.pump(Duration(milliseconds: ms));
        await finger.up();
        await tester.pumpAndSettle();
        expect(
          menuLine('仓库地址'),
          findsOneWidget,
          reason: 'Touch for $ms ms at vertical offset $dy',
        );
        await tester.tapAt(const Offset(3, 3));
        await tester.pumpAndSettle();
        expect(find.text('仓库地址'), findsNothing);
      }
      await tester.dragFrom(center, const Offset(0, -80));
      await tester.pumpAndSettle();
      expect(tester.getCenter(card).dy, lessThan(center.dy));
      expect(find.text('仓库地址'), findsNothing);

      final pinyin = find.byKey(const ValueKey('scheme-tag-pinyin'));
      final jiandao = find.byKey(const ValueKey('scheme-tag-jiandao'));
      for (final element
          in find
              .ancestor(of: jiandao, matching: find.byType(Scrollable))
              .evaluate()) {
        tester
            .state<ScrollableState>(find.byWidget(element.widget))
            .position
            .jumpTo(0);
      }
      await tester.pumpAndSettle();
      final finger = await tester.startGesture(tester.getCenter(pinyin));
      await tester.pump(const Duration(milliseconds: 550));
      await finger.moveTo(tester.getCenter(jiandao));
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(pinyin).dx,
        lessThan(tester.getTopLeft(jiandao).dx),
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets(
    'scheme menu sheet closes when its card disappears while open',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 340);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final platform = defaultTargetPlatform == TargetPlatform.iOS
          ? BridgePlatform.ios
          : BridgePlatform.android;
      final controller = _LiveController(platform);
      addTearDown(controller.dispose);
      const gitKey = 'local-git-moran';
      controller.installedPackages = [
        ...controller.installedPackages,
        const InstalledPackageDto(
          schemeKey: gitKey,
          source: 'git',
          displayName: '魔然',
          version: '2026.11.02',
          active: false,
          hasPackageZip: true,
          supportsUserWords: true,
          git: GitSchemeConfigDto(
            repoUrl: 'https://github.com/rimeinn/rime-moran',
            mode: 'release',
          ),
        ),
      ];
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => SingleChildScrollView(
                child: SchemeLibrarySections(controller: controller),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openSchemeMenu(tester, gitKey);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(menuLine('仓库地址'), findsOneWidget);

      controller.update(() {
        controller.installedPackages = [
          for (final p in controller.installedPackages)
            if (p.schemeKey != gitKey) p,
        ];
      });
      await tester.pumpAndSettle();
      expect(schemeCard(gitKey), findsNothing);
      expect(find.byType(DialogPane), findsNothing);
      expect(find.text('仓库地址'), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}

class _LiveController extends ViewController {
  _LiveController(super.platform);

  void update(VoidCallback change) {
    change();
    notifyListeners();
  }
}
