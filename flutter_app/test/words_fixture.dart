import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:material_ui/material_ui.dart';

/// A window of [size]; the default has room for the 加词平台 card.
void useWideWindow(WidgetTester tester, [Size size = const Size(1200, 900)]) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

/// Chooses [name] in the select with [label]. Pumps for a fixed time: a page
/// with running work never settles.
Future<void> pick(WidgetTester tester, String label, String name) async {
  await tester.tap(
    find.byWidgetPredicate((w) => w is AppSelect && w.label == label),
  );
  await pumpAWhile(tester);
  await tester.tap(find.text(name).last);
  await pumpAWhile(tester);
}

/// Lets half a second pass, also on a page with running work, which never
/// settles.
Future<void> pumpAWhile(WidgetTester tester) async {
  for (var frame = 0; frame < 10; frame++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// The Chinese texts in view that end in an ellipsis, without the sidebar of
/// the App. Latin letters are far wider in the font of the tests than in the
/// App.
List<String> cutTexts(WidgetTester tester) {
  final sidebar = find
      .descendant(
        of: find.byWidgetPredicate(
          (widget) => '${widget.runtimeType}' == '_SideNavigation',
        ),
        matching: find.byType(RichText),
      )
      .evaluate()
      .map((element) => element.renderObject)
      .toSet();
  return [
    for (final text in tester.renderObjectList<RenderParagraph>(
      find.byType(RichText).hitTestable(),
    ))
      if (text.didExceedMaxLines &&
          !sidebar.contains(text) &&
          !text.text.toPlainText().contains(RegExp('[a-z]')))
        text.text.toPlainText(),
  ];
}

/// A code is no word that a phone may correct or complete. iOS looks at
/// `autocorrect` only.
void expectCodeField(WidgetTester tester, Finder field) {
  final text = tester.widget<EditableText>(
    find.descendant(of: field, matching: find.byType(EditableText)),
  );
  expect(text.autocorrect, isFalse);
  expect(text.enableSuggestions, isFalse);
  expect(text.keyboardType, TextInputType.visiblePassword);
}

AppCheckbox checkbox(WidgetTester tester) =>
    tester.widget<AppCheckbox>(find.byType(AppCheckbox));

extension CheckboxState on AppCheckbox {
  bool get enabled => onChanged != null;
}
