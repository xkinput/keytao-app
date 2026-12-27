import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show SchemeLibraryTag;
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/package_view.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';

/// [SchemeCard] of a scheme from the catalog, from Git or a local import.
class SchemePackageRow extends StatelessWidget {
  const SchemePackageRow({
    super.key,
    required this.controller,
    required this.schemeKey,
    this.onActivate,
  });
  final AppController controller;
  final String schemeKey;
  final VoidCallback? onActivate;

  @override
  Widget build(BuildContext context) => SchemeCard(
    controller: controller,
    view: (context) =>
        packageView(context, controller, schemeKey, onActivate: onActivate),
  );
}

/// The card or line of one package in the library.
Finder schemeCard(String key) => find.byKey(ValueKey('scheme-package-$key'));

/// Its "…" button.
Finder schemeMore(String key) =>
    find.descendant(of: schemeCard(key), matching: find.byIcon(AppIcons.dots));

/// A button with [label] in that card (text button on pointer, icon button on
/// touch).
Finder schemeButton(String key, String label) {
  final card = schemeCard(key);
  final textButton = find.descendant(
    of: card,
    matching: find.widgetWithText(AppButton, label),
  );
  if (textButton.evaluate().isNotEmpty) return textButton;
  return find.descendant(
    of: card,
    matching: find.byWidgetPredicate(
      (widget) => widget is Pressable && widget.label.startsWith('$label，'),
    ),
  );
}

Future<void> openSchemeMenu(WidgetTester tester, String key) async {
  final more = schemeMore(key);
  if (more.evaluate().isNotEmpty) {
    await tester.ensureVisible(more);
    await settle(tester);
    await tester.tap(more);
    await settle(tester);
    return;
  }
  final card = find
      .descendant(of: schemeCard(key), matching: find.byType(Pressable))
      .first;
  await tester.ensureVisible(card);
  await settle(tester);
  final box = tester.getRect(card);
  await tester.tapAt(Offset(box.left + 24, box.center.dy));
  await settle(tester);
}

/// A menu closes on a tap beside it.
Future<void> closeMenu(WidgetTester tester) async {
  await tester.tapAt(const Offset(2, 2));
  await settle(tester);
}

/// Lets menus and dialogs come and go. A running job never settles.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// A line of the open menu, which is a sheet on a phone.
Finder menuLine(String label) => find.descendant(
  of: find.byWidgetPredicate(
    (widget) =>
        widget is Pressable &&
            widget.label == label &&
            (widget.role == SemanticsRole.menuItem ||
                widget.role == SemanticsRole.menuItemRadio) ||
        widget is SettingTile && widget.label == label,
  ),
  matching: find.text(label),
);

bool menuLineEnabled(WidgetTester tester, String label) => tester
    .widgetList<Pressable>(
      find.ancestor(of: menuLine(label), matching: find.byType(Pressable)),
    )
    .any((line) => line.onPress != null);

/// Of a line that shows a choice, in a menu.
bool menuLineChecked(WidgetTester tester, String label) => tester
    .widgetList<Pressable>(
      find.ancestor(of: menuLine(label), matching: find.byType(Pressable)),
    )
    .any((line) => line.checked == true);

Future<void> tapMenuLine(WidgetTester tester, String label) async {
  await tester.ensureVisible(menuLine(label));
  await settle(tester);
  await tester.tap(menuLine(label));
  await settle(tester);
}

/// Answers the question of `confirm` with [label].
Future<void> answer(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(
      of: find.byType(DialogPane),
      matching: find.widgetWithText(AppButton, label),
    ),
  );
  await settle(tester);
}

/// One option of a [Segmented], which keeps room for its bold label with a
/// second text.
Finder segment(String label) => find.text(label).last;

/// Checks every unchecked tag chip so all groups are shown.
Future<void> showAllSchemes(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(const ValueKey('scheme-update-button')));
  await settle(tester);
  for (final tag in SchemeLibraryTag.values) {
    final finder = find.byKey(ValueKey('scheme-tag-${tag.name}'));
    if (finder.evaluate().isEmpty) continue;
    final chip = tester.widget<AppFilterChip>(finder);
    if (!chip.selected) {
      await tester.ensureVisible(finder);
      await settle(tester);
      await tester.tap(finder);
      await settle(tester);
    }
  }
}
