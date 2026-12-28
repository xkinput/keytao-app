import 'dart:convert';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'scheme_menu.dart';
import 'view_fixture.dart';

/// The Latin letters of the App. Those of the test font are twice as wide.
Future<void> _loadFont() async {
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  final fonts = manifest.firstWhere(
    (entry) => entry['family'] == 'packages/forui/Inter',
  )['fonts'] as List;
  for (final family in ['packages/forui/Inter', 'CupertinoSystemText']) {
    final loader = FontLoader(family);
    for (final font in fonts) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
}

void main() {
  setUpAll(_loadFont);

  for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
    for (final active in [false, true]) {
      testWidgets('${platform.name}: a line with both marks and the version '
          'fits, active $active', (tester) async {
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final c = ViewController(platform)
          ..installedPackages = [
            InstalledPackageDto(
              schemeKey: 'txjx',
              version: '2026.12.02',
              active: active,
              hasPackageZip: true,
            ),
          ]
          ..schemeUpdates = const [
            SchemeUpdateDto(
              schemeKey: 'txjx',
              installedVersion: '2026.12.02',
              latestVersion: '2026.12.21',
              hasUpdate: true,
            ),
          ];
        addTearDown(c.dispose);
        c.deploySteps.add(
          const DeployStep(
            '天行键 部署失败',
            DeployStepState.failed,
            packageKey: 'txjx',
          ),
        );
        for (final width in [390.0, 360.0, 320.0]) {
          for (final scale in [1.0, 1.5, 2.0]) {
            tester.view.physicalSize = Size(width, 800);
            tester.platformDispatcher.textScaleFactorTestValue = scale;
            await tester.pumpWidget(
              KeyTaoTheme(
                platform: platform,
                home: FScaffold(
                  child: Container(
                    alignment: Alignment.topCenter,
                    // As wide as on the page.
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: SchemePackageRow(controller: c, schemeKey: 'txjx'),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final reason = '$width at $scale';
            expect(tester.takeException(), isNull, reason: reason);
            final cardError = tester.renderObject<RenderParagraph>(
              find.descendant(
                of: find.text('部署失败'),
                matching: find.byType(RichText),
              ),
            );
            expect(
              cardError.size.width,
              greaterThanOrEqualTo(
                cardError.getMaxIntrinsicWidth(double.infinity),
              ),
              reason: 'card 部署失败, $reason',
            );
            await openSchemeMenu(tester, 'txjx');
            expect(tester.takeException(), isNull, reason: 'sheet $reason');
            final sheet = find.byType(DialogPane);
            for (final label in ['部署失败', '可更新', '2026.12.02 → 2026.12.21']) {
              final text = tester.renderObject<RenderParagraph>(
                find.descendant(
                  of: find.descendant(of: sheet, matching: find.text(label)),
                  matching: find.byType(RichText),
                ),
              );
              expect(
                text.didExceedMaxLines,
                isFalse,
                reason: 'sheet $label, $reason',
              );
            }
            await closeMenu(tester);
          }
        }
      });
    }
  }
}
