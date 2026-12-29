import '../rust/api/types.dart' show BridgePlatform;

/// An old-writer profile (without `theme_adjustments`) can supply its theme
/// only on a fresh installation: never synced, no chosen theme, empty default
/// adjustments.
bool canAdoptOldProfileThemeFor(Map? localUi, {String? syncedAt}) {
  if ((syncedAt != null && syncedAt.isNotEmpty) || localUi == null) {
    return false;
  }
  final themeId = _nonEmptyString(localUi['theme_id']);
  if (themeId != null) return false;
  final adjustments = localUi['theme_adjustments'];
  return adjustments is! Map || adjustments.isEmpty;
}

/// Returns true iff at least one part of [offer] can be applied on [platform]
/// and differs from [local].
bool hasCloudProfileNews({
  required Map offer,
  required Map local,
  required BridgePlatform platform,
  Set<String> knownThemeIds = const {},
  String? lastSyncAt,
}) {
  final isMobile =
      platform == BridgePlatform.android || platform == BridgePlatform.ios;
  final isWindows = platform == BridgePlatform.windows;

  final offerSettings = _map(offer['settings']);
  final localSettings = _map(local['settings']);

  if (_leafHasNews(offerSettings, localSettings, 'selected_scheme')) {
    return true;
  }

  if (offerSettings != null && offerSettings.containsKey('hidden_schemes')) {
    final offerHidden = _hiddenSchemes(offerSettings);
    final localHidden = _hiddenSchemes(localSettings);
    if (!_valuesEqual(offerHidden, localHidden)) {
      return true;
    }
  }

  if (!isMobile) {
    for (final key in const [
      'desktop_english_mode',
      'desktop_english_switch_key',
      'desktop_switcher_hotkey',
    ]) {
      if (_leafHasNews(offerSettings, localSettings, key)) {
        return true;
      }
    }
  }

  if (isMobile) {
    final offerAndroid = _map(offerSettings?['android']);
    if (offerAndroid != null) {
      final localAndroid = _map(localSettings?['android']);
      for (final entry in offerAndroid.entries) {
        final key = entry.key;
        if (key is! String) continue;
        final value = entry.value;
        if (value == null) continue;
        if (key == 'key_sound_profile' &&
            (value is! String || value.isEmpty)) {
          continue;
        }
        if (_leafHasNews(offerAndroid, localAndroid, key)) {
          return true;
        }
      }
    }
  }

  final offerUi = _map(offerSettings?['ime_ui']);
  final localUi = _map(localSettings?['ime_ui']);
  if (offerUi != null) {
    if (_leafHasNews(offerUi, localUi, 'color_scheme')) {
      return true;
    }
    if (!isMobile) {
      for (final key in const [
        'embedded_composition',
        'hide_candidate_panel',
      ]) {
        if (_leafHasNews(offerUi, localUi, key)) {
          return true;
        }
      }
      if (_leafHasNews(
        offerUi,
        localUi,
        'candidate_panel_max_width',
        allowNull: true,
      )) {
        return true;
      }
    }
    if (isWindows &&
        _leafHasNews(offerUi, localUi, 'show_tray_mode_indicator')) {
      return true;
    }
    if (_lookHasNews(
      offerUi: offerUi,
      localUi: localUi,
      knownThemeIds: knownThemeIds,
      lastSyncAt: lastSyncAt,
    )) {
      return true;
    }
  }

  final localPackages = _packageKeys(local['packages'], includeLocal: true);
  final offerInstallable = _packageKeys(offer['packages'], includeLocal: false);
  for (final key in offerInstallable) {
    if (!localPackages.contains(key)) {
      return true;
    }
  }

  final offerActive = _nonEmptyString(offer['active_scheme']);
  if (offerActive != null) {
    final canTakeActive =
        localPackages.contains(offerActive) ||
        offerInstallable.contains(offerActive);
    final localActive = _nonEmptyString(local['active_scheme']);
    if (canTakeActive && offerActive != localActive) {
      return true;
    }
  }

  return false;
}

bool _lookHasNews({
  required Map offerUi,
  required Map? localUi,
  required Set<String> knownThemeIds,
  required String? lastSyncAt,
}) {
  if (!offerUi.containsKey('theme_id') &&
      !offerUi.containsKey('theme_adjustments')) {
    return false;
  }
  final offerHasAdj = offerUi['theme_adjustments'] is Map;
  final offerThemeId = _nonEmptyString(offerUi['theme_id']);
  final localThemeId = _nonEmptyString(localUi?['theme_id']);
  final offerThemeKnown =
      offerThemeId == null ||
      knownThemeIds.isEmpty ||
      knownThemeIds.contains(offerThemeId);

  if (!offerHasAdj) {
    return offerThemeId != null &&
        offerThemeKnown &&
        canAdoptOldProfileThemeFor(localUi, syncedAt: lastSyncAt);
  }

  if (offerThemeId != null && !offerThemeKnown) return false;
  if (offerThemeId == null && localThemeId != null) return false;

  final offerAdj = offerUi['theme_adjustments'] as Map;
  final localAdj = _map(localUi?['theme_adjustments']) ?? const {};
  return offerThemeId != localThemeId || !_valuesEqual(offerAdj, localAdj);
}

bool _leafHasNews(
  Map? offerMap,
  Map? localMap,
  String key, {
  bool allowNull = false,
}) {
  if (offerMap == null || !offerMap.containsKey(key)) return false;
  final offerValue = offerMap[key];
  if (!allowNull && offerValue == null) return false;
  final localValue = localMap?[key];
  return !_valuesEqual(offerValue, localValue);
}

Map? _map(Object? value) => value is Map ? value : null;

String? _nonEmptyString(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

List<String> _hiddenSchemes(Map? settings) {
  final raw = settings?['hidden_schemes'];
  if (raw is! List) return const [];
  final result = <String>{
    for (final item in raw)
      if (item is String && item.isNotEmpty) item,
  }.toList()
    ..sort();
  return result;
}

Set<String> _packageKeys(Object? raw, {required bool includeLocal}) {
  if (raw is! List) return const {};
  return {
    for (final entry in raw)
      if (entry is Map &&
          entry['scheme_key'] is String &&
          (entry['scheme_key'] as String).isNotEmpty &&
          (includeLocal || entry['source'] != 'local'))
        entry['scheme_key'] as String,
  };
}

bool _valuesEqual(Object? a, Object? b) {
  if (a is num && b is num) return a.toDouble() == b.toDouble();
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_valuesEqual(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (!_valuesEqual(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  return a == b;
}
