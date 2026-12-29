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

/// Returns true iff at least one part of [cloud] is present there, can be
/// applied on [platform], differs from [local], and differs from [seen] (if
/// this device has already seen a cloud profile).
bool hasCloudProfileNews({
  required Map cloud,
  required Map local,
  Map? seen,
  required BridgePlatform platform,
  Set<String> knownThemeIds = const {},
  String? lastSyncAt,
}) {
  final isMobile =
      platform == BridgePlatform.android || platform == BridgePlatform.ios;
  final isWindows = platform == BridgePlatform.windows;
  final hasSeen = seen != null;

  final cloudSettings = _map(cloud['settings']);
  final localSettings = _map(local['settings']);
  final seenSettings = _map(seen?['settings']);

  if (_leafHasNews(
    cloudSettings,
    localSettings,
    seenSettings,
    hasSeen,
    'selected_scheme',
  )) {
    return true;
  }

  final cloudHidden = _hiddenSchemes(cloudSettings);
  final localHidden = _hiddenSchemes(localSettings);
  final seenHidden = hasSeen ? _hiddenSchemes(seenSettings) : null;
  if (!_valuesEqual(cloudHidden, localHidden) &&
      (!hasSeen || !_valuesEqual(cloudHidden, seenHidden))) {
    return true;
  }

  if (!isMobile) {
    for (final key in const [
      'desktop_english_mode',
      'desktop_english_switch_key',
      'desktop_switcher_hotkey',
    ]) {
      if (_leafHasNews(cloudSettings, localSettings, seenSettings, hasSeen, key)) {
        return true;
      }
    }
  }

  if (isMobile) {
    final cloudAndroid = _map(cloudSettings?['android']);
    if (cloudAndroid != null) {
      final localAndroid = _map(localSettings?['android']);
      final seenAndroid = _map(seenSettings?['android']);
      for (final entry in cloudAndroid.entries) {
        final key = entry.key;
        if (key is! String) continue;
        final value = entry.value;
        if (value == null) continue;
        if (key == 'key_sound_profile' &&
            (value is! String || value.isEmpty)) {
          continue;
        }
        if (_leafHasNews(cloudAndroid, localAndroid, seenAndroid, hasSeen, key)) {
          return true;
        }
      }
    }
  }

  final cloudUi = _map(cloudSettings?['ime_ui']);
  final localUi = _map(localSettings?['ime_ui']);
  final seenUi = _map(seenSettings?['ime_ui']);
  if (cloudUi != null) {
    if (_leafHasNews(cloudUi, localUi, seenUi, hasSeen, 'color_scheme')) {
      return true;
    }
    if (!isMobile) {
      for (final key in const ['embedded_composition', 'hide_candidate_panel']) {
        if (_leafHasNews(cloudUi, localUi, seenUi, hasSeen, key)) {
          return true;
        }
      }
      if (_leafHasNews(
        cloudUi,
        localUi,
        seenUi,
        hasSeen,
        'candidate_panel_max_width',
        allowNull: true,
      )) {
        return true;
      }
    }
    if (isWindows &&
        _leafHasNews(
          cloudUi,
          localUi,
          seenUi,
          hasSeen,
          'show_tray_mode_indicator',
        )) {
      return true;
    }
    if (_lookHasNews(
      cloudUi: cloudUi,
      localUi: localUi,
      seenUi: seenUi,
      hasSeen: hasSeen,
      knownThemeIds: knownThemeIds,
      lastSyncAt: lastSyncAt,
    )) {
      return true;
    }
  }

  final localPackages = _packageKeys(local['packages'], includeLocal: true);
  final cloudInstallable = _packageKeys(cloud['packages'], includeLocal: false);
  final seenInstallable = hasSeen
      ? _packageKeys(seen['packages'], includeLocal: false)
      : const <String>{};
  for (final key in cloudInstallable) {
    if (!localPackages.contains(key) &&
        (!hasSeen || !seenInstallable.contains(key))) {
      return true;
    }
  }

  final cloudActive = _nonEmptyString(cloud['active_scheme']);
  if (cloudActive != null) {
    final canTakeActive =
        localPackages.contains(cloudActive) ||
        cloudInstallable.contains(cloudActive);
    final localActive = _nonEmptyString(local['active_scheme']);
    final seenActive = hasSeen ? _nonEmptyString(seen['active_scheme']) : null;
    if (canTakeActive &&
        cloudActive != localActive &&
        (!hasSeen || cloudActive != seenActive)) {
      return true;
    }
  }

  return false;
}

bool _lookHasNews({
  required Map cloudUi,
  required Map? localUi,
  required Map? seenUi,
  required bool hasSeen,
  required Set<String> knownThemeIds,
  required String? lastSyncAt,
}) {
  final cloudHasAdj = cloudUi['theme_adjustments'] is Map;
  final cloudThemeId = _nonEmptyString(cloudUi['theme_id']);
  final localThemeId = _nonEmptyString(localUi?['theme_id']);
  final cloudThemeKnown =
      cloudThemeId == null ||
      knownThemeIds.isEmpty ||
      knownThemeIds.contains(cloudThemeId);

  if (!cloudHasAdj) {
    if (cloudThemeId == null ||
        !cloudThemeKnown ||
        !canAdoptOldProfileThemeFor(localUi, syncedAt: lastSyncAt)) {
      return false;
    }
    if (hasSeen && _nonEmptyString(seenUi?['theme_id']) == cloudThemeId) {
      return false;
    }
    return true;
  }

  if (cloudThemeId != null && !cloudThemeKnown) return false;
  if (cloudThemeId == null && localThemeId != null) return false;

  final cloudAdj = cloudUi['theme_adjustments'] as Map;
  final localAdj = _map(localUi?['theme_adjustments']) ?? const {};
  if (cloudThemeId == localThemeId && _valuesEqual(cloudAdj, localAdj)) {
    return false;
  }
  if (!hasSeen) return true;

  final seenHasAdj = seenUi?['theme_adjustments'] is Map;
  final seenThemeId = _nonEmptyString(seenUi?['theme_id']);
  final seenAdj = _map(seenUi?['theme_adjustments']);
  return !seenHasAdj ||
      cloudThemeId != seenThemeId ||
      !_valuesEqual(cloudAdj, seenAdj);
}

bool _leafHasNews(
  Map? cloudMap,
  Map? localMap,
  Map? seenMap,
  bool hasSeen,
  String key, {
  bool allowNull = false,
}) {
  if (cloudMap == null || !cloudMap.containsKey(key)) return false;
  final cloudValue = cloudMap[key];
  if (!allowNull && cloudValue == null) return false;
  final localValue = localMap?[key];
  if (_valuesEqual(cloudValue, localValue)) return false;
  if (hasSeen &&
      seenMap != null &&
      seenMap.containsKey(key) &&
      _valuesEqual(cloudValue, seenMap[key])) {
    return false;
  }
  return true;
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
