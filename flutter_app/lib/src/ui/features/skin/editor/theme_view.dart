import 'dart:convert';

typedef Json = Map<String, dynamic>;

/// Reads `a.b.c`. Null when a part is missing.
Object? jsonAt(Object? value, String path) {
  for (final part in path.split('.')) {
    value = value is Map ? value[part] : null;
  }
  return value;
}

/// A colour of a theme as #RRGGBBAA. Empty for the default.
String themeHex(Object? color) => switch (color) {
  final String hex when hex.startsWith('#') =>
    '#${hex.substring(1).padRight(8, 'F').toUpperCase()}',
  'transparent' => '#00000000',
  {
    'red': final int red,
    'green': final int green,
    'blue': final int blue,
    'alpha': final int alpha,
  } =>
    '#${[red, green, blue, alpha].map((part) => part.toRadixString(16).padLeft(2, '0')).join().toUpperCase()}',
  _ => '',
};

const _editableGradients = {
  'mobile.keyboard.backgroundGradient',
  'mobile.keyboard.key.backgroundGradient',
};

/// Which appearances in [source] carry a weight override.
List<String> themeWeightOverrideTargets(Object? source) => [
  for (final target in const ['light', 'dark'])
    if (jsonAt(source, '$target.common.font.weight') != null ||
        jsonAt(source, '$target.mobile.keyboard.key.fontWeight') != null)
      target,
];

/// Whether an editor snapshot carries a weight override in either appearance.
bool hasThemeWeightOverride(Object? snapshot) =>
    themeWeightOverrideTargets(jsonAt(snapshot, 'source')).isNotEmpty;

/// Writes [value] into the light or dark layer of [source], as the core does.
/// Null takes the value out of this layer and out of the common one, with the
/// parts that are empty then: an empty part is not the same as none.
void editThemeSource(Json source, String target, String path, Object? value) {
  final names = path.split('.');
  if (value == null) {
    if (path == 'common.font.weight') {
      final hasTarget =
          jsonAt(source[target], path) != null ||
          jsonAt(source[target], 'mobile.keyboard.key.fontWeight') != null;
      if (hasTarget) {
        _remove(source, [target, ...names]);
        _remove(source, [
          target,
          'mobile',
          'keyboard',
          'key',
          'fontWeight',
        ]);
        return;
      }
      _remove(source, names);
      return;
    }
    _remove(source, names);
    _remove(source, [target, ...names]);
    return;
  }
  var layer = source;
  for (final name in [target, ...names.take(names.length - 1)]) {
    layer = (layer[name] ??= <String, dynamic>{}) as Json;
  }
  layer[names.last] = value;
  if (path == 'common.font.weight') {
    var keyLayer = source;
    for (final name in [target, 'mobile', 'keyboard', 'key']) {
      keyLayer = (keyLayer[name] ??= <String, dynamic>{}) as Json;
    }
    keyLayer['fontWeight'] = value;
  }
  // A solid color picked over a gradient without a control of its own replaces
  // it, matching `crates/keytao-theme/src/editor.rs` (`edit_theme_source_field`).
  final gradient = '${path}Gradient';
  bool hasStops(Object? root) {
    final stops = jsonAt(root, gradient);
    return stops is List && stops.isNotEmpty;
  }

  if (!_editableGradients.contains(gradient) &&
      (hasStops(source[target]) || hasStops(source))) {
    layer['${names.last}Gradient'] = const <String>[];
  }
}

void _remove(Json layer, List<String> names) {
  final child = layer[names.first];
  if (names.length > 1) {
    if (child is! Json) return;
    _remove(child, names.sublist(1));
    if (child.isNotEmpty) return;
  }
  layer.remove(names.first);
}

Json copyJson(Json value) => jsonDecode(jsonEncode(value)) as Json;

/// A theme source in one appearance, with the values that its fields show.
class ThemeView {
  ThemeView(
    this.source,
    this.target,
    Json Function({required Json source, required bool dark}) resolve,
  ) : look = resolve(source: source, dark: target == 'dark') {
    // The look scales every size with the font and mixes the opacity into the
    // colours. The fields edit the values before that.
    final plain = copyJson(source);
    var changed = false;
    for (final layer in [plain, plain[target]]) {
      for (final (path, name) in const [
        ('pc.font', 'size'),
        ('mobile.keyboard', 'backgroundOpacity'),
      ]) {
        final section = jsonAt(layer, path);
        if (section is Map && section.remove(name) != null) changed = true;
      }
    }
    _plain = changed ? resolve(source: plain, dark: target == 'dark') : look;
  }

  final Json source;

  /// `light` or `dark`.
  final String target;

  /// The resolved theme for the previews.
  final Json look;
  late final Json _plain;

  /// What the theme says itself, without its defaults.
  Object? own(String path) =>
      jsonAt(source[target], path) ?? jsonAt(source, path);

  /// What the field at [path] shows. [mobile] is the platform being edited.
  Object? value(String path, {required bool mobile}) {
    switch (path) {
      case 'common.accentColor':
        return jsonAt(_plain, 'ui.accentColor');
      case 'common.backgroundColor':
        return own(path) ??
            jsonAt(
              _plain,
              mobile ? 'mobile.keyboard.background' : 'panel.background',
            );
      case 'common.cornerRadius':
        return own(path) ?? jsonAt(_plain, 'panel.cornerRadius');
      case 'pc.font.size':
        return jsonAt(look, 'font.size');
      case 'mobile.keyboard.backgroundOpacity':
        return own(path) ?? jsonAt(look, path) ?? 1.0;
    }
    // The look keeps the stops as colours, and an empty list for none.
    if (path.endsWith('.backgroundGradient')) return own(path) ?? const [];
    if (path.startsWith('common.')) {
      return jsonAt(_plain, path.substring('common.'.length));
    }
    final value = jsonAt(
      _plain,
      path.startsWith('pc.') ? path.substring('pc.'.length) : path,
    );
    if (value != null) return value;
    if (path == 'mobile.candidateBar.commentFontSize') {
      return 12 * (jsonAt(_plain, 'mobile.candidateBar.fontScale') as num);
    }
    if (!path.startsWith('mobile.keyboard.key')) return null;
    // A key without a style of its own looks like a letter or a function key.
    final field = path.split('.').last;
    const types = 'mobile.keyboard.keyTypes';
    final parent = switch (path.split('.')[3]) {
      'space' || 'enter' || 'backspace' => 'function',
      'shift' => 'character',
      _ => null,
    };
    return (parent == null ? null : jsonAt(_plain, '$types.$parent.$field')) ??
        jsonAt(_plain, 'mobile.keyboard.key.$field');
  }

  String color(String path, {required bool mobile}) =>
      themeHex(value(path, mobile: mobile));
}
