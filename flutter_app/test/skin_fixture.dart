import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_fields.dart';
import 'package:material_ui/material_ui.dart';

import 'screenshots/shots.dart';

/// Captured from the Rust core with an empty user directory: `exportTheme` of
/// every preset, resolved for light and dark, and `getThemeEditor`.
final _capture = jsonDecode(
  utf8.decode(
    gzip.decode(File('test/fixtures/themes.json.gz').readAsBytesSync()),
  ),
) as Map<String, dynamic>;

Map<String, dynamic> _copy(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

class SkinTheme {
  SkinTheme(
    this.id,
    this.name,
    this.source,
    this.looks, {
    this.builtIn = true,
    this.category = 'custom',
  });
  factory SkinTheme._preset(Map<String, dynamic> theme) => SkinTheme(
    theme['id'] as String,
    theme['name'] as String,
    // Every test has its own.
    _copy(theme['source'] as Map<String, dynamic>),
    {
      for (final look in const ['light', 'dark'])
        look: _copy(theme[look] as Map<String, dynamic>),
    },
    category: theme['category'] as String? ?? 'custom',
  );
  final String id;
  String name;
  final Map<String, dynamic> source;
  final Map<String, dynamic> looks;
  final bool builtIn;
  final String category;
}

/// The theme library of the core, in memory.
class SkinCore extends ShotCore {
  final themes = [
    for (final theme in _capture['themes'] as List) SkinTheme._preset(theme),
  ];

  /// The default solid theme for fixture tests.
  String current = 'keytao.blank';

  /// When true, no theme was explicitly chosen and adjustments live under `default`.
  bool unchosen = false;

  /// Per-theme quick adjustment records (`default` when unchosen).
  final adjustments = <String, ThemeAdjustmentsDto>{};

  /// Optional map of real Rust-core `adjusted()` + `resolve_theme_source()`
  /// fixtures keyed by [adjustmentFixtureKey]. When set (required for
  /// `ADJUST_SHOTS_DIR` screenshots), the Dart imitation in [adjustedSource]
  /// is bypassed and missing entries throw instead of falling back.
  Map<String, Map<String, dynamic>>? realCoreFixtures;

  static String adjustmentFixtureKey(String id, ThemeAdjustmentsDto record) {
    final map = <String, Object?>{
      if (record.accentColor != null) 'accentColor': record.accentColor,
      if (record.backgroundColor != null)
        'backgroundColor': record.backgroundColor,
      if (record.cornerRadius != null)
        'cornerRadius': record.cornerRadius!.toDouble(),
      if (record.fontFamily != null) 'fontFamily': record.fontFamily,
      if (record.fontSize != null) 'fontSize': record.fontSize!.toDouble(),
      if (record.fontWeight != null) 'fontWeight': record.fontWeight,
      'id': id,
      if (record.orientation != null) 'orientation': record.orientation,
    };
    final keys = map.keys.toList()..sort();
    return jsonEncode({for (final k in keys) k: map[k]});
  }

  String get activeAdjustmentKey => unchosen ? 'default' : current;

  ThemeAdjustmentsDto adjustmentFor(String key) =>
      adjustments[key] ?? const ThemeAdjustmentsDto();

  ThemeAdjustmentsDto get activeAdjustment => adjustmentFor(activeAdjustmentKey);

  String _adjustmentKeyForId(String id) =>
      unchosen && id == current ? 'default' : id;

  Map<String, dynamic> adjustedSource(
    SkinTheme base,
    ThemeAdjustmentsDto record,
  ) {
    if (_isEmptyAdjustment(record)) return _copy(base.source);
    if (realCoreFixtures case final fixtures?) {
      final key = adjustmentFixtureKey(base.id, record);
      final entry = fixtures[key];
      if (entry == null) {
        throw StateError(
          'Missing real-core adjusted fixture for $key (imitation disabled)',
        );
      }
      return _copy(entry['source'] as Map<String, dynamic>);
    }
    final source = _copy(base.source);
    if (record.accentColor case final String accent) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'common.accentColor', jsonEncode(accent));
      }
    }
    if (record.backgroundColor case final String bg) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'common.backgroundColor', jsonEncode(bg));
      }
    }
    if (record.cornerRadius case final double radius) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'common.cornerRadius', jsonEncode(radius));
        _write(source, look, 'pc.panel.cornerRadius', jsonEncode(radius));
      }
    }
    if (record.fontFamily case final String family) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'common.font.family', jsonEncode(family));
      }
    }
    if (record.fontWeight case final String weight) {
      for (final look in const ['light', 'dark']) {
        _write(source, look, 'common.font.weight', jsonEncode(weight));
      }
    }
    if (record.fontSize case final double size) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'pc.font.size', jsonEncode(size));
      }
    }
    if (record.orientation case final String orientation) {
      for (final look in const ['base', 'light', 'dark']) {
        _write(source, look, 'pc.panel.orientation', jsonEncode(orientation));
      }
    }
    return source;
  }

  Map<String, dynamic> resolveFor(
    SkinTheme base,
    ThemeAdjustmentsDto record,
    bool dark,
  ) {
    if (realCoreFixtures case final fixtures?) {
      final key = adjustmentFixtureKey(base.id, record);
      final entry = fixtures[key];
      if (entry != null) {
        return _copy(entry[dark ? 'dark' : 'light'] as Map<String, dynamic>);
      }
      if (!_isEmptyAdjustment(record)) {
        throw StateError(
          'Missing real-core resolved fixture for $key (imitation disabled)',
        );
      }
    }
    return resolve(adjustedSource(base, record), dark);
  }

  Map<String, dynamic> drawnSourceFor(SkinTheme base) =>
      adjustedSource(base, adjustmentFor(_adjustmentKeyForId(base.id)));

  static ThemeAdjustmentsDto _parseAdjustmentsMap(Map<String, dynamic> map) =>
      ThemeAdjustmentsDto(
        accentColor: map['accentColor'] as String?,
        backgroundColor: map['backgroundColor'] as String?,
        cornerRadius: (map['cornerRadius'] as num?)?.toDouble(),
        fontFamily: map['fontFamily'] as String?,
        fontWeight: map['fontWeight'] as String?,
        fontSize: (map['fontSize'] as num?)?.toDouble(),
        orientation: map['orientation'] as String?,
      );

  static ThemeAdjustmentsDto _withSingleAdjustment(
    ThemeAdjustmentsDto current,
    String key,
    Object? value,
  ) {
    final normalizedColor = value is String ? value.trim().toUpperCase() : null;
    return ThemeAdjustmentsDto(
      accentColor: key == 'accentColor'
          ? (normalizedColor == null || normalizedColor.isEmpty
                ? null
                : normalizedColor)
          : current.accentColor,
      backgroundColor: key == 'backgroundColor'
          ? (normalizedColor == null || normalizedColor.isEmpty
                ? null
                : normalizedColor)
          : current.backgroundColor,
      cornerRadius: key == 'cornerRadius'
          ? (value as num?)?.toDouble()
          : current.cornerRadius,
      fontFamily: key == 'fontFamily'
          ? (value is String && value.trim().isNotEmpty ? value.trim() : null)
          : current.fontFamily,
      fontWeight: key == 'fontWeight'
          ? (value as String?)
          : current.fontWeight,
      fontSize: key == 'fontSize'
          ? (value as num?)?.toDouble()
          : current.fontSize,
      orientation: key == 'orientation'
          ? (value as String?)
          : current.orientation,
    );
  }

  static bool _isEmptyAdjustment(ThemeAdjustmentsDto record) =>
      record.accentColor == null &&
      record.backgroundColor == null &&
      record.cornerRadius == null &&
      record.fontFamily == null &&
      record.fontWeight == null &&
      record.fontSize == null &&
      record.orientation == null;

  /// The calls that change a theme, such as `apply keytao.calm`.
  final calls = <String>[];

  /// Set to make the call with this name fail.
  String? failing;
  String failure = '写入失败';

  /// How many more changes succeed. Null for all.
  int? failAfter;

  /// In place of the themes, such as one that never comes.
  Future<List<ThemeSummaryDto>>? library;

  /// Whether a theme is too long to share as text.
  bool longShare = false;

  /// Whether an imported theme has the name of another one.
  bool conflict = false;

  /// Sample import payload for screenshot tests.
  String importId = 'my.import';
  String importName = '海盐';
  String? importBaseId;
  String? importAccent;
  int? importRadius;
  String? importRenamedFrom;
  List<String> importDropped = const [];
  List<String> importClamped = const ['pc.panel.cornerRadius'];
  List<String> importUnknown = const ['pc.panel.glow'];

  /// Set to keep the change of a theme waiting.
  Completer<void>? hold;

  /// What the editor shows after theme.yaml was edited by hand: a copy of the
  /// current theme that gets its file with the next write.
  SkinTheme? _handEdited;

  void editByHand(String path, Object? value) {
    final copy = fork(theme, name: '${theme.name} (copy)');
    themes.remove(copy);
    _write(copy.source, 'base', path, jsonEncode(value));
    _handEdited = copy;
  }

  void _keepHandEdits() {
    if (_handEdited case final copy?) {
      themes.add(copy);
      current = copy.id;
      _handEdited = null;
    }
  }

  SkinTheme get theme => find(current);
  SkinTheme find(String id) => themes.firstWhere((theme) => theme.id == id);

  /// Adds a theme of the user and returns it.
  SkinTheme fork(
    SkinTheme from, {
    String? name,
    Map<String, dynamic>? sourceOverride,
  }) {
    final baseId = from.id.startsWith('keytao.')
        ? 'my.${from.id.substring(7)}'
        : 'my.${themes.length}';
    var n = 2;
    var id = from.id.startsWith('keytao.') ? '$baseId-$n' : baseId;
    while (themes.any((t) => t.id == id)) {
      n++;
      id = '$baseId-$n';
    }
    final label = name ?? '${from.name}（副本）';
    final copySource = _copy(sourceOverride ?? from.source)
      ..['meta']['id'] = id
      ..['meta']['name'] = label;
    final copy = SkinTheme(
      id,
      label,
      copySource,
      {
        for (final look in const ['light', 'dark'])
          look: _copy(from.looks[look] as Map<String, dynamic>),
      },
      builtIn: false,
    );
    themes.add(copy);
    return copy;
  }

  /// Changes the current theme, in the common layer or for one [look].
  void put(String path, Object? value, {String look = 'base'}) =>
      _write(theme.source, look, path, jsonEncode(value));

  Future<T> _call<T>(String call, T Function() action) async {
    calls.add(call);
    if (call.split(' ').first == failing || failAfter == 0) {
      throw StateError(failure);
    }
    if (failAfter case final left?) failAfter = left - 1;
    if (hold case final hold?) await hold.future;
    return action();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final args = invocation.namedArguments;
    String text(Symbol name) => args[name] as String;
    switch (invocation.memberName) {
      case #crateApiCorePreviewThemeImport:
        return Future.value(
          ThemeImportPreviewDto(
            id: importId,
            name: importName,
            canOverwrite: conflict,
            conflict: conflict,
          ),
        );
      case #crateApiCoreImportTheme:
        return _call('import', () {
          final base = importBaseId != null ? find(importBaseId!) : theme;
          final created = fork(base, name: importName);
          if (importAccent != null) {
            for (final look in const ['base', 'light', 'dark']) {
              _write(
                created.source,
                look,
                'common.accentColor',
                jsonEncode(importAccent),
              );
            }
          }
          if (importRadius != null) {
            for (final look in const ['base', 'light', 'dark']) {
              _write(
                created.source,
                look,
                'common.cornerRadius',
                jsonEncode(importRadius),
              );
              _write(
                created.source,
                look,
                'pc.panel.cornerRadius',
                jsonEncode(importRadius),
              );
            }
          }
          current = created.id;
          return ThemeImportResultDto(
            id: importRenamedFrom != null ? importId : current,
            name: importName,
            disposition: 'imported',
            renamedFrom: importRenamedFrom,
            dropped: importDropped,
            clamped: importClamped,
            unknown: importUnknown,
            warnings: const [],
          );
        });
      case #crateApiCoreGetThemeLibrary:
        if (library case final library?) return library;
        return Future.value([
          for (final theme in themes)
            ThemeSummaryDto(
              id: theme.id,
              name: theme.name,
              builtIn: theme.builtIn,
              category: _category(theme),
              current: theme.id == current,
              light: _colors(
                resolveFor(
                  theme,
                  adjustmentFor(_adjustmentKeyForId(theme.id)),
                  false,
                ),
              ),
              dark: _colors(
                resolveFor(
                  theme,
                  adjustmentFor(_adjustmentKeyForId(theme.id)),
                  true,
                ),
              ),
            ),
        ]);
      case #crateApiCoreExportTheme:
        final theme = find(text(#id));
        final drawn = drawnSourceFor(theme);
        return Future.value(
          ThemeExportDto(
            id: theme.id,
            fileName: '${theme.name}.json',
            json: jsonEncode(drawn),
            shareString: 'keytao-theme:${theme.id}',
            useFile: longShare,
          ),
        );
      case #crateApiCoreGetThemeAdjustments:
        return Future.value(activeAdjustment);
      case #crateApiCoreClearThemeAdjustments:
        final id = text(#id);
        return _call('clearAdjust $id', () {
          adjustments.remove(id);
        });
      case #crateApiCoreSetThemeAdjustment:
        final key = text(#key);
        final valueJson = args[#valueJson] as String?;
        return _call('adjust $key $valueJson', () {
          final decoded = valueJson == null ? null : jsonDecode(valueJson);
          final next = _withSingleAdjustment(activeAdjustment, key, decoded);
          if (_isEmptyAdjustment(next)) {
            adjustments.remove(activeAdjustmentKey);
          } else {
            adjustments[activeAdjustmentKey] = next;
          }
          return next;
        });
      case #crateApiCoreApplySyncedTheme:
        final themeId = args[#themeId] as String?;
        final adjustmentsJson = args[#adjustmentsJson] as String?;
        return _call('syncTheme $themeId $adjustmentsJson', () {
          final parsed = adjustmentsJson == null
              ? null
              : _parseAdjustmentsMap(
                  Map<String, dynamic>.from(jsonDecode(adjustmentsJson) as Map),
                );
          if (themeId != null && themeId.trim().isNotEmpty) {
            final trimmed = themeId.trim();
            if (themes.every((t) => t.id != trimmed)) return false;
            unchosen = false;
            current = trimmed;
            if (parsed != null) {
              if (_isEmptyAdjustment(parsed)) {
                adjustments.remove(trimmed);
              } else {
                adjustments[trimmed] = parsed;
              }
            }
            return true;
          }
          if (!unchosen) return false;
          if (parsed != null) {
            if (_isEmptyAdjustment(parsed)) {
              adjustments.remove('default');
            } else {
              adjustments['default'] = parsed;
            }
          }
          return true;
        });
      case #crateApiCoreSetImeUiSettings:
        return _call('settings', () {
          final now = settings!;
          final accent = args[#accentColor] as String?;
          final bg = args[#backgroundColor] as String? ?? now.backgroundColor;
          final radius = args[#cornerRadius] as double?;
          final changedFields = args[#changedFields] as int?;
          final bgChanged =
              changedFields != null && (changedFields & 2) != 0;
          final radiusChanged =
              changedFields != null && (changedFields & 1) != 0;
          if (accent != null || bgChanged || radiusChanged) {
            if (theme.builtIn) current = fork(theme).id;
            if (accent != null) {
              for (final look in const ['base', 'light', 'dark']) {
                _write(
                  theme.source,
                  look,
                  'common.accentColor',
                  jsonEncode(accent),
                );
              }
            }
            if (bgChanged) {
              for (final look in const ['base', 'light', 'dark']) {
                _write(
                  theme.source,
                  look,
                  'common.backgroundColor',
                  bg.isEmpty ? null : jsonEncode(bg),
                );
              }
            }
            if (radiusChanged) {
              for (final look in const ['base', 'light', 'dark']) {
                _write(
                  theme.source,
                  look,
                  'common.cornerRadius',
                  radius == null ? null : jsonEncode(radius),
                );
                _write(
                  theme.source,
                  look,
                  'pc.panel.cornerRadius',
                  radius == null ? null : jsonEncode(radius),
                );
              }
            }
          }
          settings = ImeUiSettingsDto(
            colorScheme:
                args[#colorScheme] as UiColorSchemeDto? ?? now.colorScheme,
            effectiveColorScheme: now.effectiveColorScheme,
            orientation:
                args[#orientation] as PanelOrientationDto? ?? now.orientation,
            embeddedComposition: now.embeddedComposition,
            hideCandidatePanel: now.hideCandidatePanel,
            showTrayModeIndicator: now.showTrayModeIndicator,
            effectiveEmbeddedComposition: now.effectiveEmbeddedComposition,
            accentColor: accent ?? now.accentColor,
            accentColorOverride: accent ?? activeAdjustment.accentColor,
            cornerRadius: radiusChanged ? radius : now.cornerRadius,
            backgroundColor: bgChanged ? bg : now.backgroundColor,
            fontSize: args[#fontSize] as double? ?? now.fontSize,
            candidatePanelMaxWidth: now.candidatePanelMaxWidth,
            themeExists: now.themeExists,
            themePath: now.themePath,
            message: now.message,
          );
          return currentUiSettings();
        });
      case #crateApiCoreApplyTheme:
        final id = text(#id);
        return _call('apply $id', () {
          // Reads the theme before it writes anything.
          if (themes.every((theme) => theme.id != id)) {
            throw StateError('Read theme source $id.yaml: No such file');
          }
          _keepHandEdits();
          unchosen = false;
          current = id;
        });
      case #crateApiCoreDuplicateTheme:
        final id = text(#id);
        return _call('duplicate $id', () {
          final original = find(id);
          return fork(original, sourceOverride: drawnSourceFor(original)).id;
        });
      case #crateApiCoreRenameTheme:
        final id = text(#id), name = text(#name);
        return _call('rename $id $name', () {
          final theme = find(id)..name = name;
          theme.source['meta']['name'] = name;
        });
      case #crateApiCoreDeleteTheme:
        final id = text(#id);
        return _call('delete $id', () {
          themes.removeWhere((theme) => theme.id == id);
          adjustments.remove(id);
          if (current == id) {
            current = 'keytao.blank';
            unchosen = true;
          }
        });
      case #crateApiCoreGetImeUiSettings:
        // Never the same object, as from the core.
        return Future.value(currentUiSettings());
      case #crateApiCoreSystemFontPath:
        return Future<String?>.value(null);
      case #crateApiCoreGetThemeEditor:
        return Future.value(jsonEncode(editor()));
      case #crateApiCoreUpdateThemeEditor:
        final target = text(#target), path = text(#path);
        final value = args[#valueJson] as String?;
        return _call('update $target $path $value', () {
          _keepHandEdits();
          final oldKey = activeAdjustmentKey;
          final baked = drawnSourceFor(theme);
          if (theme.builtIn) {
            current = fork(theme, sourceOverride: baked).id;
            unchosen = false;
          } else {
            theme.source
              ..clear()
              ..addAll(baked);
          }
          _write(theme.source, target, path, value);
          adjustments.remove(oldKey);
          return jsonEncode(editor());
        });
      case #crateApiCoreResolveThemeEditorPreview:
        return jsonEncode(
          resolve(
            jsonDecode(text(#sourceJson)) as Map<String, dynamic>,
            args[#dark] as bool,
          ),
        );
    }
    return super.noSuchMethod(invocation);
  }

  /// Set by the controller.
  ImeUiSettingsDto? settings;

  ImeUiSettingsDto currentUiSettings() {
    final now = settings!;
    final rec = activeAdjustment;
    final resolved = resolveFor(theme, rec, false);
    final accent = switch (resolved['ui']['accentColor']) {
      null => now.accentColor,
      final value => _hex(value).substring(0, 7).toUpperCase(),
    };
    final orientation = rec.orientation != null
        ? PanelOrientationDto.values.firstWhere(
            (v) => v.name == rec.orientation,
            orElse: () => now.orientation,
          )
        : now.orientation;
    final fontSize =
        rec.fontSize ??
        ((resolved['font'] as Map?)?['size'] as num?)?.toDouble() ??
        now.fontSize;
    return ImeUiSettingsDto(
      colorScheme: now.colorScheme,
      effectiveColorScheme: now.effectiveColorScheme,
      orientation: orientation,
      embeddedComposition: now.embeddedComposition,
      hideCandidatePanel: now.hideCandidatePanel,
      showTrayModeIndicator: now.showTrayModeIndicator,
      effectiveEmbeddedComposition: now.effectiveEmbeddedComposition,
      accentColor: accent,
      accentColorOverride: rec.accentColor,
      cornerRadius: rec.cornerRadius,
      backgroundColor: rec.backgroundColor ?? '',
      fontSize: fontSize,
      candidatePanelMaxWidth: now.candidatePanelMaxWidth,
      themeExists: now.themeExists,
      themePath: now.themePath,
      message: now.message,
    );
  }

  Map<String, dynamic> editor() {
    final source = _handEdited != null
        ? _copy(_handEdited!.source)
        : drawnSourceFor(theme);
    final rec = activeAdjustment;
    return {
      // A copy, as from the core.
      'source': source,
      'resolvedLight': _handEdited != null
          ? resolve(source, false)
          : resolveFor(theme, rec, false),
      'resolvedDark': _handEdited != null
          ? resolve(source, true)
          : resolveFor(theme, rec, true),
      'colorScheme': 'auto',
      'changedControls': {
        'accent': rec.accentColor != null,
        'background': rec.backgroundColor != null,
        'cornerRadius': rec.cornerRadius != null,
        'fontFamily': rec.fontFamily != null,
        'fontWeight': rec.fontWeight != null,
        'orientation': rec.orientation != null,
        'fontSize': rec.fontSize != null,
      },
      'capabilities': phone
          ? {
              'platform': 'ios',
              'supportedFields': [
                for (final category in mobileThemeCategories)
                  for (final field in category.fields) ...field.paths,
              ],
            }
          : {
              'platform': 'macos',
              'supportedFields': [
                for (final path
                    in _capture['editor']['capabilities']['supportedFields'])
                  if (path != unsupported) path,
              ],
            },
    };
  }

  /// A setting that has no effect on this system.
  String? unsupported;

  /// Captured on macOS, where the settings of a phone have no effect.
  bool phone = false;

  /// The captured look with the colours that [source] changes.
  Map<String, dynamic> resolve(Map<String, dynamic> source, bool dark) {
    final id = (source['meta'] as Map)['id'];
    final from = themes.where((theme) => theme.id == id).firstOrNull ?? theme;
    final look = _copy(from.looks[dark ? 'dark' : 'light']);
    void apply(Object? change, Map<String, dynamic> look) {
      if (change is! Map) return;
      for (final MapEntry(:key, :value) in change.entries) {
        final k = key as String;
        if (value is Map) {
          final existing = look[k];
          if (existing is Map<String, dynamic> && existing['red'] == null) {
            apply(value, existing);
          } else {
            final nested = <String, dynamic>{};
            apply(value, nested);
            look[k] = nested;
          }
        } else if (value is List) {
          final resolved = [
            for (final item in value)
              if (item is String && item.startsWith('#'))
                _rgba(item)
              else if (item is Map)
                () {
                  final nested = <String, dynamic>{};
                  apply(item, nested);
                  return nested;
                }()
              else
                item,
          ];
          look[k] = resolved;
          if (k == 'backgroundGradient' &&
              resolved.isNotEmpty &&
              change['background'] == null) {
            look['background'] = resolved.first;
          }
        } else if (value is String && value == 'transparent') {
          look[k] = const {'red': 0, 'green': 0, 'blue': 0, 'alpha': 0};
        } else if (value is String && value.startsWith('#')) {
          look[k] = _rgba(value);
          if (k == 'background' && change['backgroundGradient'] == null) {
            look['backgroundGradient'] = const <Map<String, int>>[];
          }
        } else if (value is num || value is String || value is bool) {
          look[k] = value;
        }
      }
    }

    final baseAccent = from.looks[dark ? 'dark' : 'light']['ui']['accentColor'];
    for (final layer in [source, source[dark ? 'dark' : 'light']]) {
      if (layer is! Map) continue;
      apply(layer['pc'], look);
      apply({'mobile': layer['mobile']}, look);
      if (layer['common'] case {'accentColor': final String accent}) {
        final rgba = _rgba(accent);
        look['ui']['accentColor'] = rgba;
        final sameAsBase =
            baseAccent is Map &&
            baseAccent['red'] == rgba['red'] &&
            baseAccent['green'] == rgba['green'] &&
            baseAccent['blue'] == rgba['blue'];
        if (!sameAsBase) {
          final isStandard =
              from.id == 'keytao.standard' ||
              from.name.startsWith('KeyTao 默认');
          if (isStandard) {
            // Mirror `crates/keytao-theme/src/default_look.rs` (`layer` / `follow_controls`).
            _applyDefaultLookAccent(look, rgba, dark: dark);
          } else {
            Map<String, int> withBaseAlpha(Object? current) {
              final alpha = current is Map && current['alpha'] is int
                  ? current['alpha'] as int
                  : 255;
              return {...rgba, 'alpha': alpha};
            }

            final cand = look['candidate'];
            if (cand is Map<String, dynamic>) {
              cand['selectedBackground'] = withBaseAlpha(
                cand['selectedBackground'],
              );
              cand['selectedBackgroundGradient'] = const <Map<String, int>>[];
            }
            final bar = (look['mobile'] as Map?)?['candidateBar'];
            if (bar is Map<String, dynamic>) {
              bar['selectedBackground'] = withBaseAlpha(
                bar['selectedBackground'],
              );
              bar['selectedBackgroundGradient'] = const <Map<String, int>>[];
            }
            final enter =
                ((look['mobile'] as Map?)?['keyboard'] as Map?)?['keyTypes']
                    ?['enter'];
            if (enter is Map<String, dynamic> && enter['background'] != null) {
              enter['background'] = rgba;
              enter['backgroundGradient'] = const <Map<String, int>>[];
            }
          }
        }
      }
      if (layer['common'] case {'backgroundColor': final String bg}) {
        if (bg.isNotEmpty) {
          final rgba = _rgba(bg);
          if (look['panel'] case final Map<String, dynamic> panel) {
            panel['background'] = rgba;
            panel['backgroundGradient'] = const <Map<String, int>>[];
          }
          if ((look['mobile'] as Map?)?['keyboard']
              case final Map<String, dynamic> kb) {
            kb['background'] = rgba;
            kb['backgroundGradient'] = const <Map<String, int>>[];
          }
        }
      }
      if (layer['common'] case {'cornerRadius': final num radius}) {
        look['panel']['cornerRadius'] = radius.toDouble();
      }
      if (layer['common'] case {'font': final Map font}) {
        look['font'] = <String, dynamic>{
          ...look['font'] as Map,
          ...font.cast<String, dynamic>(),
          'effectiveFamily': font['family'],
        };
      }
    }
    return look;
  }

  static void _write(
    Map<String, dynamic> source,
    String target,
    String path,
    String? json,
  ) {
    final names = path.split('.');
    void write(Map<String, dynamic> layer, List<String> parts) {
      for (final name in parts.take(parts.length - 1)) {
        layer = (layer[name] ??= <String, dynamic>{}) as Map<String, dynamic>;
      }
      if (json == null) {
        layer.remove(parts.last);
      } else {
        layer[parts.last] = jsonDecode(json);
      }
    }

    if (path == 'common.font.weight' && target != 'base') {
      final layer = (source[target] ??= <String, dynamic>{}) as Map<String, dynamic>;
      if (json == null) {
        final hadTarget =
            (layer['common'] as Map?)?['font']?['weight'] != null ||
            ((layer['mobile'] as Map?)?['keyboard'] as Map?)?['key']
                    ?['fontWeight'] !=
                null;
        if (hadTarget) {
          write(layer, names);
          write(layer, const ['mobile', 'keyboard', 'key', 'fontWeight']);
        } else {
          write(source, names);
        }
      } else {
        write(layer, names);
        write(layer, const ['mobile', 'keyboard', 'key', 'fontWeight']);
      }
      return;
    }

    if (target == 'base' || json == null) write(source, names);
    if (target != 'base') {
      write(
        (source[target] ??= <String, dynamic>{}) as Map<String, dynamic>,
        names,
      );
    }
  }

  static String _category(SkinTheme theme) =>
      theme.builtIn ? theme.category : 'custom';

  static Map<String, int> _rgba(String hex) {
    final value = int.parse(hex.substring(1).padRight(8, 'F'), radix: 16);
    return {
      'red': value >> 24 & 255,
      'green': value >> 16 & 255,
      'blue': value >> 8 & 255,
      'alpha': value & 255,
    };
  }

  /// Applies the `keytao.standard` accent recipe from
  /// `crates/keytao-theme/src/default_look.rs` (`layer` / `follow_controls`).
  static void _applyDefaultLookAccent(
    Map<String, dynamic> look,
    Map<String, int> accent, {
    required bool dark,
  }) {
    List<double> rgb(String hex) {
      final c = _rgba(hex);
      return [c['red']!.toDouble(), c['green']!.toDouble(), c['blue']!.toDouble()];
    }

    List<double> mix(List<double> a, List<double> b, double t) => [
      for (var i = 0; i < 3; i++) (a[i] + (b[i] - a[i]) * t).roundToDouble(),
    ];

    List<double> turn(List<double> color, double degrees, double lighter) {
      final r = color[0] / 255, g = color[1] / 255, b = color[2] / 255;
      final high = math.max(r, math.max(g, b));
      final low = math.min(r, math.min(g, b));
      final delta = high - low, light0 = (high + low) / 2;
      var hue = 0.0, sat = 0.0;
      if (delta > 0) {
        sat = delta / (1 - (2 * light0 - 1).abs());
        hue =
            degrees +
            60 *
                (high == r
                    ? ((g - b) / delta + 6) % 6
                    : high == g
                    ? (b - r) / delta + 2
                    : (r - g) / delta + 4);
      }
      final light = (light0 + lighter).clamp(0.0, 1.0);
      final chroma = (1 - (2 * light - 1).abs()) * sat;
      return [
        for (final n in const [0.0, 8.0, 4.0])
          (() {
            final k = (n + hue / 30 + 12) % 12;
            final f = math.min(k - 3, 9 - k).clamp(-1.0, 1.0);
            return (255 * (light - chroma / 2 * f)).roundToDouble();
          })(),
      ];
    }

    Map<String, int> col(List<double> c, double alpha) => {
      'red': c[0].round().clamp(0, 255),
      'green': c[1].round().clamp(0, 255),
      'blue': c[2].round().clamp(0, 255),
      'alpha': (alpha * 255).round().clamp(0, 255),
    };

    double lum(List<double> c) {
      double ch(double v) {
        final s = v / 255;
        return s <= 0.03928 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4).toDouble();
      }

      return 0.2126 * ch(c[0]) + 0.7152 * ch(c[1]) + 0.0722 * ch(c[2]);
    }

    double cr(List<double> a, List<double> b) {
      final la = lum(a), lb = lum(b);
      return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
    }

    final a = [
      accent['red']!.toDouble(),
      accent['green']!.toDouble(),
      accent['blue']!.toDouble(),
    ];
    const white = [255.0, 255.0, 255.0], black = [0.0, 0.0, 0.0];
    final on = cr(white, a) >= 4.5 ? white : black;
    final away = on == white ? black : white;
    var second = turn(a, 18, 0);
    for (var step = 0; step <= 20; step++) {
      final cand = mix(second, away, step / 20);
      if (cr(on, cand) >= 4.55) {
        second = cand;
        break;
      }
    }
    final top = mix(rgb(dark ? '#171B28' : '#EDF1F9'), a, dark ? 0.09 : 0.07);
    final low = mix(rgb(dark ? '#0B0E17' : '#DBE1EE'), a, dark ? 0.05 : 0.11);
    final panel = dark
        ? [mix(rgb('#252B40'), a, 0.08), mix(rgb('#181D2D'), a, 0.06)]
        : [white, mix(rgb('#F6F8FD'), a, 0.03)];
    final soft = [
      col(turn(a, -4, dark ? 0.02 : 0.1), dark ? 0.42 : 0.26),
      col(turn(a, 20, dark ? 0.04 : 0.12), dark ? 0.38 : 0.24),
    ];
    final softText = col(
      mix(a, rgb(dark ? '#FFFFFF' : '#081538'), dark ? 0.72 : 0.52),
      1,
    );
    final fn = dark
        ? [col(rgb('#BACBFF'), 0.13), col(rgb('#BACBFF'), 0.09)]
        : [
            col(mix(rgb('#5A6C94'), a, 0.6), 0.22),
            col(mix(rgb('#4C6192'), a, 0.6), 0.26),
          ];
    final enterStops = [col(a, 1), col(second, 1)];
    final onCol = col(on, 1);

    if (look['panel'] case final Map<String, dynamic> p) {
      p['backgroundGradient'] = [col(panel[0], 1), col(panel[1], 1)];
    }
    if (look['candidate'] case final Map<String, dynamic> c) {
      c['selectedBackground'] = soft[0];
      c['selectedBackgroundGradient'] = soft;
      c['selectedForeground'] = softText;
      c['selectedLabelColor'] = softText;
      c['selectedCommentColor'] = softText;
      c['pressedBackground'] = soft[0];
      c['pressedForeground'] = softText;
    }
    if (look['modeHint'] case final Map<String, dynamic> m) {
      m['foreground'] = softText;
    }
    final mobile = look['mobile'] as Map<String, dynamic>?;
    if (mobile?['candidateBar'] case final Map<String, dynamic> bar) {
      bar['selectedBackground'] = soft[0];
      bar['selectedBackgroundGradient'] = soft;
      bar['selectedForeground'] = softText;
      bar['selectedLabelColor'] = softText;
      bar['selectedCommentColor'] = softText;
      bar['expandedBackground'] = col(top, 1);
    }
    if (mobile?['keyboard'] case final Map<String, dynamic> kb) {
      kb['background'] = col(top, 1);
      kb['backgroundGradient'] = [col(top, 1), col(low, 1)];
      if (kb['toolbar'] case final Map<String, dynamic> tb) {
        tb['selectedForeground'] = softText;
        tb['selectedBackground'] = soft[0];
        tb['pressedBackground'] = soft[0];
      }
      if (kb['keyTypes'] case final Map<String, dynamic> types) {
        for (final name in const ['function', 'shift']) {
          if (types[name] case final Map<String, dynamic> style) {
            style['background'] = fn[0];
            style['backgroundGradient'] = fn;
          }
        }
        if (types['enter'] case final Map<String, dynamic> enter) {
          enter['background'] = enterStops[0];
          enter['backgroundGradient'] = enterStops;
          enter['foreground'] = onCol;
          enter['hintForeground'] = onCol;
          enter['pressedBackground'] = col(mix(a, away, 0.26), 1);
          enter['pressedForeground'] = onCol;
        }
      }
      if ((kb['keyClasses'] as Map?)?['accent'] case final Map<String, dynamic> acc) {
        acc['background'] = fn[0];
        acc['backgroundGradient'] = fn;
      }
      if (kb['keyStates'] case final Map<String, dynamic> states) {
        for (final name in const ['selected', 'shiftOn']) {
          if (states[name] case final Map<String, dynamic> st) {
            st['background'] = soft[0];
            st['backgroundGradient'] = soft;
            st['foreground'] = softText;
          }
        }
      }
      if (dark && kb['bubble'] is Map<String, dynamic>) {
        final b = kb['bubble'] as Map<String, dynamic>;
        final b0 = mix(rgb('#46516F'), a, 0.12);
        final b1 = mix(rgb('#363F59'), a, 0.12);
        b['background'] = col(b0, 1);
        b['backgroundGradient'] = [col(b0, 1), col(b1, 1)];
      }
    }
  }

  static String _hex(dynamic rgba) => [
    '#',
    for (final channel in const ['red', 'green', 'blue', 'alpha'])
      (rgba[channel] as int).toRadixString(16).padLeft(2, '0'),
  ].join();

  static ThemePreviewColorsDto _colors(dynamic look) => ThemePreviewColorsDto(
    background: _hex(look['mobile']['keyboard']['background']),
    foreground: _hex(look['mobile']['keyboard']['key']['foreground']),
    accent: _hex(look['mobile']['candidateBar']['selectedBackground']),
  );
}

/// A control by its name for screen readers, also where it is not in view.
/// Some add their value to it.
Finder byLabel(String label) => find.byWidgetPredicate(
  (widget) => switch (widget) {
    Pressable(label: final name) || AppSwitch(label: final name) => RegExp(
      '^${RegExp.escape(label)}(\$|[，：])',
    ).hasMatch(name),
    _ => false,
  },
  description: label,
);

/// Both sliders carry the name: the one that follows the finger is inside.
Finder sliderOf(String label) => find
    .byWidgetPredicate((widget) => widget is AppSlider && widget.label == label)
    .last;

double valueOf(WidgetTester tester, String slider) => tester
    .widget<Slider>(
      find.descendant(of: sliderOf(slider), matching: find.byType(Slider)),
    )
    .value;

/// The names in a [Segmented] that end in an ellipsis.
List<String> cutSegments(WidgetTester tester) => [
  for (final text in tester.renderObjectList<RenderParagraph>(
    find.descendant(
      of: find.byWidgetPredicate((widget) => widget is Segmented),
      matching: find.byType(RichText),
    ),
  ))
    if (text.getMaxIntrinsicWidth(double.infinity) > text.size.width + .5)
      text.text.toPlainText(),
];

/// How small the smallest [Segmented] is shown. 1 is its own size.
double smallestSegments(WidgetTester tester) => [
  1.0,
  for (final element
      in find.byWidgetPredicate((widget) => widget is Segmented).evaluate())
    tester.getRect(find.byElementPredicate((e) => e == element)).height /
        element.size!.height,
].reduce(math.min);

/// The App with [core] behind its theme pages.
class SkinController extends ShotController {
  SkinController(super.platform, this.core, {String userRoot = '/nowhere'})
    : info = BridgeInfo(
        platform: platform,
        appVersion: '3.0.4',
        userRoot: userRoot,
      ) {
    core
      ..settings = uiSettings
      ..phone = isMobile;
    activeThemeId = core.current;
    themeAdjustments = core.activeAdjustment;
  }
  final SkinCore core;

  void selectTheme(String id) {
    activeThemeId = core.current = id;
    themeAdjustments = core.activeAdjustment;
    uiSettings = core.currentUiSettings();
  }

  @override
  final BridgeInfo info;

  @override
  Set<String> hiddenThemePresets() => hidden;
  final hidden = <String>{};

  final shared = <String>[];

  @override
  Future<void> shareThemeFile(ThemeExportDto theme) async =>
      shared.add(theme.fileName);

  @override
  Future<void> setThemePresetHidden(String id, {required bool hidden}) async {
    hidden ? this.hidden.add(id) : this.hidden.remove(id);
  }

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    final dark =
        colorScheme == UiColorSchemeDto.dark ||
        colorScheme == UiColorSchemeDto.auto && systemDark;
    final rec = core.activeAdjustment;
    final savedLook = core.resolveFor(core.theme, rec, dark);
    final savedAccent = switch (savedLook['ui']['accentColor']) {
      final Map value when value['red'] is int =>
        SkinCore._hex(value).substring(0, 7).toUpperCase(),
      _ => uiSettings?.accentColor ?? '',
    };
    final savedFontSize = (savedLook['font']['size'] as num?)?.toDouble();
    final uiAccent = (uiSettings?.accentColor ?? '').toUpperCase();
    final uiFontSize = uiSettings?.fontSize;
    final previewRecord = ThemeAdjustmentsDto(
      accentColor:
          accentColor.toUpperCase() != savedAccent &&
              accentColor.toUpperCase() != uiAccent
          ? accentColor.toUpperCase()
          : rec.accentColor,
      backgroundColor: backgroundColor.isEmpty
          ? null
          : backgroundColor.toUpperCase(),
      cornerRadius: cornerRadius,
      fontFamily: rec.fontFamily,
      fontWeight: rec.fontWeight,
      fontSize:
          (savedFontSize != null &&
              (fontSize - savedFontSize).abs() > 1e-6 &&
              (uiFontSize == null || (fontSize - uiFontSize).abs() > 1e-6))
          ? fontSize
          : rec.fontSize,
      orientation: rec.orientation,
    );
    if (core.realCoreFixtures != null) {
      final look = core.resolveFor(core.theme, previewRecord, dark);
      if (!isMobile) look['font']['effectiveFamily'] ??= 'packages/forui/Inter';
      return look;
    }
    final look = core.resolve(
      core.adjustedSource(core.theme, previewRecord),
      dark,
    );
    look['font']['size'] = fontSize;
    if (cornerRadius != null) {
      look['panel']['cornerRadius'] = cornerRadius;
      look['mobile']['keyboard']['key']['cornerRadius'] = cornerRadius / 2;
    }
    // Tests have no system font.
    if (!isMobile) look['font']['effectiveFamily'] ??= 'packages/forui/Inter';
    return look;
  }

  /// Whether Android gave access to the files.
  bool files = true;

  @override
  bool get storageReady => files;

  /// The desktop of Linux.
  String? desktop;

  @override
  String? get xdgCurrentDesktop => desktop;

  /// Set to make the editor fail to open.
  String? editorError;

  /// Non-null while startup is still loading.
  String? loadingStatus;

  @override
  String? get startupStatus => loadingStatus ?? super.startupStatus;

  /// Optional list of fonts for the font picker.
  List<SystemFontFamilyDto>? systemFonts;

  /// Optional files returned by [pickFontFiles] in tests.
  List<XFile> pickedFontFiles = const [];

  /// Optional handler for [importFonts] in tests.
  Future<FontImportResultDto> Function(List<String> paths)? onImportFonts;

  /// Optional handler for [loadSystemFontBytes] in tests.
  Future<Uint8List> Function(String family)? onLoadSystemFontBytes;

  @override
  Future<List<XFile>> Function() get pickFontFiles =>
      () async => pickedFontFiles;

  @override
  Future<List<SystemFontFamilyDto>> listSystemFontFamilies() async =>
      systemFonts ?? await super.listSystemFontFamilies();

  @override
  Future<Uint8List> loadSystemFontBytes({required String family}) =>
      onLoadSystemFontBytes != null
          ? onLoadSystemFontBytes!(family)
          : super.loadSystemFontBytes(family: family);

  @override
  Future<FontImportResultDto> importFonts({required List<String> paths}) =>
      onImportFonts != null
          ? onImportFonts!(paths)
          : Future.value(
              const FontImportResultDto(imported: [], failed: []),
            );

  @override
  Future<void> deleteImportedFont({required String family}) async {
    systemFonts?.removeWhere((f) => f.imported && f.family == family);
  }

  @override
  Future<Map<String, dynamic>> getThemeEditor() async =>
      editorError == null ? core.editor() : throw StateError(editorError!);

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final look = core.resolve(source, dark);
    look['font']['effectiveFamily'] ??= 'packages/forui/Inter';
    return look;
  }
}
