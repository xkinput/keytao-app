import 'dart:collection';
import 'dart:convert';

import 'package:keytao/src/rust/api/types.dart' show BridgePlatform;

/// Minimal Dart mirror of Rust `AppState` + `profile_parts` + `scheme_sync`
/// rules. Verified against `crates/keytao-app-core/fixtures/profile_sync_state_cases.json`.
class FakeProfileSyncState {
  static const _activeSchemeKey = 'active_scheme';
  static const _lookKey = 'look';
  static const _hiddenSchemesKey = 'setting:hidden_schemes';
  static const _packagePrefix = 'package:';
  static const _settingPrefix = 'setting:';
  static const _androidPrefix = 'android:';
  static const _imeUiPrefix = 'ime_ui:';

  int? accountId = 1;
  bool followAccountSync = false;
  final Set<String> syncedSchemes = {'keytao'};
  String? lastSyncAt;
  Map<String, dynamic>? lastCloudProfile;
  Map<String, dynamic>? lastLocalProfile;
  bool profileDirty = false;
  bool uploadWholeProfile = false;
  Map<String, dynamic>? pendingApply;
  int revision = 0;
  String? activeScheme = 'keytao';
  final Map<String, String?> installedPackages = {};
  final Map<String, String> packageSources = {};
  Map<String, dynamic> settings = {};
  bool failNextRawExport = false;

  static bool valuesEqual(Object? a, Object? b) {
    if (a is num && b is num) return a.toDouble() == b.toDouble();
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!valuesEqual(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key)) return false;
        if (!valuesEqual(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    return a == b;
  }

  static bool _optionValuesEqual(
    bool hasA,
    Object? a,
    bool hasB,
    Object? b,
  ) {
    if (!hasA && !hasB) return true;
    if (hasA != hasB) return false;
    return valuesEqual(a, b);
  }

  static List<String>? _canonicalHiddenSchemes(Object? raw) {
    if (raw is! List) return null;
    final items = <String>{
      for (final item in raw)
        if (item is String && item.isNotEmpty) item,
    }.toList()
      ..sort();
    return items.isEmpty ? null : items;
  }

  static void _insertSettingsParts(
    Map settingsMap,
    SplayTreeMap<String, Object?> out,
  ) {
    for (final entry in settingsMap.entries) {
      final key = entry.key as String;
      final value = entry.value;
      if (key == 'android') {
        if (value is Map) {
          for (final leaf in value.entries) {
            out['$_androidPrefix${leaf.key}'] = _clone(leaf.value);
          }
        }
      } else if (key == 'ime_ui') {
        if (value is Map) {
          final look = <String, Object?>{};
          for (final leaf in value.entries) {
            final k = leaf.key as String;
            if (k == 'theme_id' || k == 'theme_adjustments') {
              look[k] = _clone(leaf.value);
            } else {
              out['$_imeUiPrefix$k'] = _clone(leaf.value);
            }
          }
          if (look.isNotEmpty) {
            out[_lookKey] = look;
          }
        }
      } else if (key == 'hidden_schemes') {
        final hidden = _canonicalHiddenSchemes(value);
        if (hidden != null) {
          out[_hiddenSchemesKey] = hidden;
        }
      } else {
        out['$_settingPrefix$key'] = _clone(value);
      }
    }
  }

  static SplayTreeMap<String, Object?> parts(Map profile) {
    final out = SplayTreeMap<String, Object?>();
    final active = profile['active_scheme'];
    if (active is String && active.isNotEmpty) {
      out[_activeSchemeKey] = active;
    }
    final pkgs = profile['packages'];
    if (pkgs is List) {
      for (final pkg in pkgs) {
        if (pkg is Map &&
            pkg['scheme_key'] is String &&
            (pkg['scheme_key'] as String).isNotEmpty) {
          out['$_packagePrefix${pkg['scheme_key']}'] = _clone(pkg);
        }
      }
    }
    final s = profile['settings'];
    if (s is Map) {
      _insertSettingsParts(s, out);
    }
    return out;
  }

  static Map<String, dynamic> fromParts(Map<String, Object?> map) {
    final sorted = SplayTreeMap<String, Object?>.from(map);
    final active = sorted[_activeSchemeKey] is String
        ? sorted[_activeSchemeKey] as String
        : null;
    final packages = <dynamic>[];
    final settings = <String, dynamic>{};
    final android = <String, dynamic>{};
    final imeUi = <String, dynamic>{};

    for (final entry in sorted.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key == _activeSchemeKey) {
        continue;
      } else if (key.startsWith(_packagePrefix)) {
        packages.add(_clone(value));
      } else if (key == _lookKey) {
        if (value is Map) {
          for (final le in value.entries) {
            imeUi[le.key as String] = _clone(le.value);
          }
        }
      } else if (key.startsWith(_androidPrefix)) {
        android[key.substring(_androidPrefix.length)] = _clone(value);
      } else if (key.startsWith(_imeUiPrefix)) {
        imeUi[key.substring(_imeUiPrefix.length)] = _clone(value);
      } else if (key.startsWith(_settingPrefix)) {
        settings[key.substring(_settingPrefix.length)] = _clone(value);
      }
    }
    if (android.isNotEmpty) settings['android'] = android;
    if (imeUi.isNotEmpty) settings['ime_ui'] = imeUi;
    return {
      'version': 1,
      'active_scheme': active,
      'packages': packages,
      'settings': settings,
    };
  }

  static Set<String> offerPartKeys(Map offer) {
    final keys = parts(offer).keys.toSet();
    final s = offer['settings'];
    if (s is Map && s.containsKey('hidden_schemes')) {
      keys.add(_hiddenSchemesKey);
    }
    return keys;
  }

  static Map<String, dynamic> mergeProfiles(
    Map local,
    Map base,
    Map seen,
  ) {
    final localParts = parts(local);
    final baseParts = parts(base);
    final seenParts = parts(seen);
    final allKeys = SplayTreeSet<String>()
      ..addAll(localParts.keys)
      ..addAll(baseParts.keys)
      ..addAll(seenParts.keys);

    final merged = SplayTreeMap<String, Object?>();
    for (final key in allKeys) {
      final hasL = localParts.containsKey(key);
      final hasB = baseParts.containsKey(key);
      if (_optionValuesEqual(hasL, localParts[key], hasB, baseParts[key])) {
        if (seenParts.containsKey(key)) {
          merged[key] = _clone(seenParts[key]);
        }
      } else if (hasL) {
        merged[key] = _clone(localParts[key]);
      }
    }

    final active = merged[_activeSchemeKey];
    if (active is String) {
      final pkgKey = '$_packagePrefix$active';
      if (!merged.containsKey(pkgKey)) {
        if (localParts.containsKey(pkgKey)) {
          merged[pkgKey] = _clone(localParts[pkgKey]);
        } else if (seenParts.containsKey(pkgKey)) {
          merged[pkgKey] = _clone(seenParts[pkgKey]);
        } else {
          if (localParts.containsKey(_activeSchemeKey)) {
            final la = localParts[_activeSchemeKey];
            merged[_activeSchemeKey] = _clone(la);
            if (la is String) {
              final laPkg = '$_packagePrefix$la';
              if (!merged.containsKey(laPkg)) {
                if (localParts.containsKey(laPkg)) {
                  merged[laPkg] = _clone(localParts[laPkg]);
                } else if (seenParts.containsKey(laPkg)) {
                  merged[laPkg] = _clone(seenParts[laPkg]);
                }
              }
            }
          } else {
            merged.remove(_activeSchemeKey);
          }
        }
      }
    }

    return fromParts(merged);
  }

  static Map<String, dynamic> buildUploadProfile(
    BridgePlatform platform,
    Map<String, dynamic> rawLocal,
    Map<String, dynamic>? base,
    Map<String, dynamic>? seen, {
    bool uploadWholeProfile = false,
  }) {
    final Map<String, dynamic> out;
    if (uploadWholeProfile) {
      out = _cloneMap(rawLocal);
    } else if (base != null && seen != null) {
      out = mergeProfiles(rawLocal, base, seen);
    } else if (seen == null) {
      out = _cloneMap(rawLocal);
    } else {
      out = _cloneMap(seen);
    }
    final s = out['settings'] is Map
        ? Map<String, dynamic>.from(out['settings'] as Map)
        : <String, dynamic>{};
    out['settings'] = fillForeignSettings(platform, s, seen);
    return out;
  }

  static Map<String, dynamic> computeOffer(
    Map cloud,
    Map? seen,
  ) {
    final cloudParts = parts(cloud);
    if (seen == null) return fromParts(cloudParts);
    final seenParts = parts(seen);
    final offerParts = SplayTreeMap<String, Object?>();
    for (final entry in cloudParts.entries) {
      if (!_optionValuesEqual(
        true,
        entry.value,
        seenParts.containsKey(entry.key),
        seenParts[entry.key],
      )) {
        offerParts[entry.key] = _clone(entry.value);
      }
    }
    if (!cloudParts.containsKey(_hiddenSchemesKey) &&
        seenParts.containsKey(_hiddenSchemesKey)) {
      offerParts[_hiddenSchemesKey] = <String>[];
    }
    return fromParts(offerParts);
  }

  static Map<String, dynamic> filterBase(
    Map rawLocal,
    Map? newSeen,
    Map? oldBase,
  ) {
    final localParts = parts(rawLocal);
    final seenParts = newSeen == null ? const <String, Object?>{} : parts(newSeen);
    final oldBaseParts =
        oldBase == null ? const <String, Object?>{} : parts(oldBase);
    final filtered = SplayTreeMap<String, Object?>();
    for (final entry in localParts.entries) {
      if (seenParts.containsKey(entry.key) ||
          oldBaseParts.containsKey(entry.key)) {
        filtered[entry.key] = _clone(entry.value);
      }
    }
    return fromParts(filtered);
  }

  static Map<String, dynamic>? updateBaseWithOffer(
    Map? oldBase,
    Map rawLocal,
    Map offer,
  ) {
    if (oldBase == null) return null;
    final baseParts = parts(oldBase);
    final localParts = parts(rawLocal);
    for (final key in offerPartKeys(offer)) {
      if (localParts.containsKey(key)) {
        baseParts[key] = _clone(localParts[key]);
      } else {
        baseParts.remove(key);
      }
    }
    return fromParts(baseParts);
  }

  static bool _partMatchesOffered(
    String key,
    bool hasDev,
    Object? dev,
    bool hasOff,
    Object? off,
  ) {
    if (_optionValuesEqual(hasDev, dev, hasOff, off)) return true;
    if (key == _lookKey &&
        hasDev &&
        hasOff &&
        dev is Map &&
        off is Map &&
        !off.containsKey('theme_adjustments')) {
      final devAdj = dev['theme_adjustments'];
      return _optionValuesEqual(
            dev.containsKey('theme_id'),
            dev['theme_id'],
            off.containsKey('theme_id'),
            off['theme_id'],
          ) &&
          (devAdj is! Map || devAdj.isEmpty);
    }
    return false;
  }

  static ({bool hasOwnChange, Map<String, dynamic>? base})
  reconcilePendingSettings(
    Map<String, dynamic> savedSettings,
    Map<String, dynamic> deviceSettings,
    Map offer,
    Map<String, dynamic>? base,
  ) {
    final savedParts = SplayTreeMap<String, Object?>();
    _insertSettingsParts(sanitizeProfileSettings(savedSettings), savedParts);
    final deviceParts = SplayTreeMap<String, Object?>();
    _insertSettingsParts(sanitizeProfileSettings(deviceSettings), deviceParts);
    final rawOfferSettings = offer['settings'];
    final offerSettings = rawOfferSettings is Map
        ? sanitizeProfileSettings(Map<String, dynamic>.from(rawOfferSettings))
        : <String, dynamic>{};
    final offerHasHidden = offerSettings.containsKey('hidden_schemes');
    final offerParts = SplayTreeMap<String, Object?>();
    _insertSettingsParts(offerSettings, offerParts);

    final allKeys = SplayTreeSet<String>()
      ..addAll(savedParts.keys)
      ..addAll(deviceParts.keys);
    final adopted = <(String, bool, Object?)>[];
    var hasOwnChange = false;
    for (final key in allKeys) {
      final hasS = savedParts.containsKey(key);
      final hasD = deviceParts.containsKey(key);
      if (_optionValuesEqual(hasD, deviceParts[key], hasS, savedParts[key])) {
        continue;
      }
      final offered =
          offerParts.containsKey(key) ||
          (key == _hiddenSchemesKey && offerHasHidden);
      if (offered &&
          _partMatchesOffered(
            key,
            hasD,
            deviceParts[key],
            offerParts.containsKey(key),
            offerParts[key],
          )) {
        adopted.add((key, hasD, deviceParts[key]));
      } else {
        hasOwnChange = true;
      }
    }
    var nextBase = base;
    if (adopted.isNotEmpty && base != null) {
      final baseParts = parts(base);
      for (final (key, hasVal, val) in adopted) {
        if (hasVal) {
          baseParts[key] = _clone(val);
        } else {
          baseParts.remove(key);
        }
      }
      nextBase = fromParts(baseParts);
    }
    return (hasOwnChange: hasOwnChange, base: nextBase);
  }

  static Map<String, dynamic> overlayOfferSettings(
    Map<String, dynamic> localSettings,
    Map offer,
  ) {
    final localSanitized = sanitizeProfileSettings(localSettings);
    final merged = SplayTreeMap<String, Object?>();
    _insertSettingsParts(localSanitized, merged);
    final rawOfferSettings = offer['settings'];
    final offerSettings = rawOfferSettings is Map
        ? sanitizeProfileSettings(Map<String, dynamic>.from(rawOfferSettings))
        : <String, dynamic>{};
    final offerHasHidden = offerSettings.containsKey('hidden_schemes');
    final offerParts = SplayTreeMap<String, Object?>();
    _insertSettingsParts(offerSettings, offerParts);
    merged.addAll(offerParts);
    if (offerHasHidden) {
      final rawHidden = offerSettings['hidden_schemes'];
      if (rawHidden is List && rawHidden.isEmpty) {
        merged[_hiddenSchemesKey] = <String>[];
      }
    }
    final out = Map<String, dynamic>.from(
      fromParts(merged)['settings'] as Map? ?? const {},
    );
    for (final key in const ['custom_git_schemes', 'scheme_library']) {
      if (localSettings.containsKey(key)) {
        out[key] = _clone(localSettings[key]);
      }
    }
    return out;
  }

  static Object? _clone(Object? v) => jsonDecode(jsonEncode(v));
  static Map<String, dynamic> _cloneMap(Map v) =>
      jsonDecode(jsonEncode(v)) as Map<String, dynamic>;

  static Map<String, dynamic> sanitizeProfile(Map<String, dynamic> raw) {
    final copy = _cloneMap(raw);
    final rawSettings = copy['settings'];
    copy['settings'] = rawSettings is Map
        ? sanitizeProfileSettings(Map<String, dynamic>.from(rawSettings))
        : <String, dynamic>{};
    return copy;
  }

  static Map<String, dynamic> fillForeignSettings(
    BridgePlatform platform,
    Map<String, dynamic> localSettings,
    Map<String, dynamic>? seenCloudProfile,
  ) {
    final out = _cloneMap(localSettings);
    final seenRaw = seenCloudProfile?['settings'];
    if (seenRaw is! Map) return out;
    final seen = sanitizeProfileSettings(Map<String, dynamic>.from(seenRaw));
    final seenUi = seen['ime_ui'] is Map
        ? Map<String, dynamic>.from(seen['ime_ui'] as Map)
        : null;
    void copyUiKeys(List<String> keys) {
      if (seenUi == null) return;
      final toCopy = <String, dynamic>{
        for (final k in keys)
          if (seenUi.containsKey(k)) k: seenUi[k],
      };
      if (toCopy.isEmpty) return;
      final ui = out['ime_ui'] is Map
          ? Map<String, dynamic>.from(out['ime_ui'] as Map)
          : <String, dynamic>{};
      ui.addAll(toCopy);
      out['ime_ui'] = ui;
    }

    switch (platform) {
      case BridgePlatform.windows:
        if (seen['android'] is Map) out['android'] = seen['android'];
      case BridgePlatform.macOs:
      case BridgePlatform.linux:
        if (seen['android'] is Map) out['android'] = seen['android'];
        copyUiKeys(const ['show_tray_mode_indicator']);
      case BridgePlatform.android:
      case BridgePlatform.ios:
        for (final k in const [
          'desktop_english_mode',
          'desktop_english_switch_key',
          'desktop_switcher_hotkey',
        ]) {
          if (seen.containsKey(k)) out[k] = seen[k];
        }
        copyUiKeys(const [
          'embedded_composition',
          'hide_candidate_panel',
          'candidate_panel_max_width',
          'show_tray_mode_indicator',
        ]);
    }
    return out;
  }

  static Map<String, dynamic> sanitizeProfileSettings(
    Map<String, dynamic> input,
  ) {
    final copy = _cloneMap(input);
    copy
      ..remove('custom_git_schemes')
      ..remove('scheme_library');
    final ui = copy['ime_ui'];
    if (ui is Map<String, dynamic>) {
      for (final key in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        ui.remove(key);
      }
    }
    return copy;
  }

  static Object? _canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => '$k').toList()..sort();
      return {for (final k in keys) k: _canonical(value[k])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }

  Map<String, dynamic>? exportRawLocalProfile({
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    if (failNextRawExport) {
      failNextRawExport = false;
      return null;
    }
    final pkgs = useOverride
        ? [
            for (final p in packagesOverride ?? const [])
              Map<String, Object?>.from(p),
          ]
        : [
            for (final key in (installedPackages.keys.toList()..sort()))
              {
                'scheme_key': key,
                'version': installedPackages[key],
                'source':
                    packageSources[key] ??
                    (key.startsWith('local-') ? 'local' : 'official'),
              },
          ];
    return {
      'version': 1,
      'active_scheme': useOverride ? activeSchemeOverride : activeScheme,
      'packages': pkgs,
      'settings': sanitizeProfileSettings(settings),
    };
  }

  static Map<String, dynamic> cloudBaseForLocal(
    Map rawLocal,
    Map cloud,
  ) {
    final localParts = parts(rawLocal);
    final cloudParts = parts(cloud);
    final filtered = SplayTreeMap<String, Object?>();
    for (final entry in cloudParts.entries) {
      if (localParts.containsKey(entry.key)) {
        filtered[entry.key] = _clone(entry.value);
      }
    }
    return fromParts(filtered);
  }

  static Map<String, dynamic>? putPartInBase(
    Map<String, dynamic>? base,
    Map rawLocal,
    String partKey,
  ) {
    if (base == null) return null;
    final baseParts = parts(base);
    final localParts = parts(rawLocal);
    if (localParts.containsKey(partKey)) {
      baseParts[partKey] = _clone(localParts[partKey]);
    }
    return fromParts(baseParts);
  }

  static bool _cloudIsNewer(String cloudAt, String syncedAt) {
    if (cloudAt == syncedAt) return false;
    final parsedCloud = DateTime.tryParse(cloudAt);
    final parsedSynced = DateTime.tryParse(syncedAt);
    return parsedCloud == null ||
        parsedSynced == null ||
        parsedCloud.isAfter(parsedSynced);
  }

  static Map<String, dynamic> _mergeAppliedLocalSettings(
    Map<String, dynamic> localSettings,
    Map<String, dynamic> overlaid,
  ) {
    final out = _cloneMap(localSettings);
    for (final key in const [
      'hidden_schemes',
      'custom_git_schemes',
      'scheme_library',
    ]) {
      if (overlaid.containsKey(key)) {
        out[key] = _clone(overlaid[key]);
      } else if (key == 'hidden_schemes') {
        out.remove(key);
      }
    }
    return out;
  }

  Map<String, dynamic> _requireRawLocal({
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    final raw = exportRawLocalProfile(
      packagesOverride: packagesOverride,
      activeSchemeOverride: activeSchemeOverride,
      useOverride: useOverride,
    );
    if (raw == null) {
      throw StateError('failed to export local profile');
    }
    return raw;
  }

  void switchAccount(int? next) {
    if (next == accountId) return;
    accountId = next;
    lastSyncAt = null;
    lastCloudProfile = null;
    lastLocalProfile = null;
    profileDirty = false;
    uploadWholeProfile = false;
    pendingApply = null;
    revision++;
  }

  void setActiveScheme(String? next) {
    if (next == activeScheme) return;
    activeScheme = next;
    profileDirty = true;
    revision++;
  }

  void installPackage(
    String schemeKey,
    String? version, {
    String? source,
    bool fromSync = false,
  }) {
    if (installedPackages.containsKey(schemeKey) &&
        installedPackages[schemeKey] == version &&
        (source == null || packageSources[schemeKey] == source)) {
      return;
    }
    final beforeDirty = profileDirty;
    installedPackages[schemeKey] = version;
    if (source != null) packageSources[schemeKey] = source;
    revision++;
    if (fromSync) {
      profileDirty = beforeDirty;
      if (lastLocalProfile != null) {
        final raw = _requireRawLocal();
        lastLocalProfile = putPartInBase(
          lastLocalProfile,
          raw,
          '$_packagePrefix$schemeKey',
        );
      }
    } else {
      profileDirty = true;
    }
  }

  void removePackage(String schemeKey) {
    if (!installedPackages.containsKey(schemeKey)) return;
    installedPackages.remove(schemeKey);
    packageSources.remove(schemeKey);
    profileDirty = true;
    revision++;
  }

  void _firstContact({
    required String? beforeSyncAt,
    required Map<String, dynamic> cloud,
    required String cloudAt,
    required String kind,
    required bool revMatches,
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    final raw = _requireRawLocal(
      packagesOverride: packagesOverride,
      activeSchemeOverride: activeSchemeOverride,
      useOverride: useOverride,
    );
    final cloudNotMoved =
        beforeSyncAt != null && !_cloudIsNewer(cloudAt, beforeSyncAt);
    final upgradeSilentDirty =
        kind == 'silent' && cloudNotMoved && profileDirty;
    lastSyncAt = cloudAt;
    lastCloudProfile = sanitizeProfile(cloud);
    pendingApply = null;
    if (upgradeSilentDirty) {
      lastLocalProfile = cloudBaseForLocal(raw, lastCloudProfile!);
      profileDirty = true;
    } else {
      lastLocalProfile = filterBase(raw, lastCloudProfile, null);
      profileDirty = uploadWholeProfile || !revMatches;
    }
  }

  void _acknowledgeState({
    required bool beforeDirty,
    required String? beforeSyncAt,
    required Map<String, dynamic>? beforeSeen,
    required Map<String, dynamic>? beforeBase,
    Map<String, dynamic>? cloud,
    String? cloudAt,
    Map<String, dynamic>? offer,
    required String kind,
    required bool revMatches,
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    if (cloud != null && cloudAt != null) {
      if (beforeSeen == null) {
        _firstContact(
          beforeSyncAt: beforeSyncAt,
          cloud: cloud,
          cloudAt: cloudAt,
          kind: kind,
          revMatches: revMatches,
          packagesOverride: packagesOverride,
          activeSchemeOverride: activeSchemeOverride,
          useOverride: useOverride,
        );
        return;
      }
      final sanitized = sanitizeProfile(cloud);
      if (kind == 'accept') {
        if (!beforeDirty && revMatches && !uploadWholeProfile) {
          final raw = _requireRawLocal(
            packagesOverride: packagesOverride,
            activeSchemeOverride: activeSchemeOverride,
            useOverride: useOverride,
          );
          lastSyncAt = cloudAt;
          lastCloudProfile = sanitized;
          pendingApply = null;
          profileDirty = false;
          lastLocalProfile = filterBase(raw, sanitized, beforeBase);
        } else {
          final nextBase = revMatches
              ? updateBaseWithOffer(
                  beforeBase,
                  _requireRawLocal(
                    packagesOverride: packagesOverride,
                    activeSchemeOverride: activeSchemeOverride,
                    useOverride: useOverride,
                  ),
                  offer ?? sanitized,
                )
              : beforeBase;
          lastSyncAt = cloudAt;
          lastCloudProfile = sanitized;
          pendingApply = null;
          profileDirty = true;
          lastLocalProfile = nextBase;
        }
      } else {
        if (uploadWholeProfile) profileDirty = true;
        final nextBase = !profileDirty
            ? filterBase(
                _requireRawLocal(
                  packagesOverride: packagesOverride,
                  activeSchemeOverride: activeSchemeOverride,
                  useOverride: useOverride,
                ),
                sanitized,
                beforeBase,
              )
            : beforeBase;
        lastSyncAt = cloudAt;
        lastCloudProfile = sanitized;
        pendingApply = null;
        lastLocalProfile = nextBase;
      }
      return;
    }
    if (kind == 'accept') {
      pendingApply = null;
      if (!beforeDirty && revMatches && !uploadWholeProfile) {
        profileDirty = false;
      }
    } else if (revMatches && !uploadWholeProfile) {
      profileDirty = false;
    }
    if (!profileDirty && lastCloudProfile != null) {
      final raw = _requireRawLocal(
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
      lastLocalProfile = filterBase(raw, lastCloudProfile, beforeBase);
    }
  }

  Map<String, dynamic> syncStateJson() => {
    'settings': _cloneMap(settings),
    'follow_account_sync': followAccountSync,
    'synced_schemes': syncedSchemes.toList()..sort(),
    'last_sync_at': lastSyncAt,
    'last_cloud_profile': lastCloudProfile == null
        ? null
        : _cloneMap(lastCloudProfile!),
    'pending_apply': pendingApply == null ? null : _cloneMap(pendingApply!),
    'profile_dirty': profileDirty,
    'revision': revision,
  };

  Map<String, dynamic> setPreferences({
    bool? follow,
    String? schemeKey,
    bool? sync,
    Map<String, dynamic>? settingsPayload,
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    final beforeDirty = profileDirty;
    final beforeSyncAt = lastSyncAt;
    final beforeSeen =
        lastCloudProfile == null ? null : _cloneMap(lastCloudProfile!);
    final beforeBase =
        lastLocalProfile == null ? null : _cloneMap(lastLocalProfile!);
    final beforeSettings = _cloneMap(settings);
    final beforeRev = revision;
    final beforeWhole = uploadWholeProfile;
    final beforePending =
        pendingApply == null ? null : _cloneMap(pendingApply!);

    final ackAccount = (settingsPayload?['_ack_account'] as num?)?.toInt();
    if (ackAccount != null && ackAccount > 0 && accountId != ackAccount) {
      return {...syncStateJson(), 'was_dirty': beforeDirty};
    }

    if (follow != null) {
      followAccountSync = follow;
      if (!follow) pendingApply = null;
    }
    if (schemeKey != null && sync != null) {
      if (sync) {
        syncedSchemes.add(schemeKey);
      } else {
        syncedSchemes.remove(schemeKey);
      }
    }
    try {
      if (settingsPayload != null) {
        final copy = Map<String, dynamic>.from(settingsPayload);
        final markDirty = copy.remove('_sync_dirty') == true;
        final uploadWhole = copy.remove('_upload_whole') == true;
        final clearPending = copy.remove('_clear_pending_apply') == true;
        final ackSyncAt = (copy.remove('_ack_sync_at') as String?)?.trim();
        final rawAckProfile = copy.remove('_ack_profile');
        final ackProfile = rawAckProfile is Map
            ? Map<String, dynamic>.from(rawAckProfile)
            : null;
        final rawBaseOffer = copy.remove('_base_offer');
        final baseOffer = rawBaseOffer is Map
            ? sanitizeProfile(Map<String, dynamic>.from(rawBaseOffer))
            : null;
        final ackRevision = (copy.remove('_ack_revision') as num?)?.toInt();
        copy.remove('_ack_account');
        final rawAckKind = copy.remove('_ack_kind') as String?;
        final ackKind = rawAckKind == 'refusal'
            ? 'refusal'
            : rawAckKind == 'silent'
                ? 'silent'
                : (ackRevision != null ? 'refusal' : 'silent');
        final metaOnly = copy.remove('_meta_only') == true;
        final accountOk = ackAccount != null &&
            ackAccount > 0 &&
            accountId == ackAccount;

        final reconcilePending =
            !metaOnly && pendingApply != null && accountId != null;
        if (!metaOnly) {
          final prevSynced = jsonEncode(
            _canonical(sanitizeProfileSettings(settings)),
          );
          final nextSynced = jsonEncode(
            _canonical(sanitizeProfileSettings(copy)),
          );
          if (reconcilePending) {
            pendingApply = null;
          }
          settings = copy;
          if (nextSynced != prevSynced) {
            profileDirty = true;
            revision++;
          }
        }
        if (uploadWhole && accountOk) {
          uploadWholeProfile = true;
          profileDirty = true;
          revision++;
        }
        if (clearPending && accountOk) {
          pendingApply = null;
        }
        if (markDirty) {
          profileDirty = true;
          revision++;
        }
        if (reconcilePending && beforePending != null) {
          final rawOffer = beforePending['offer'];
          final offerMap = rawOffer is Map ? rawOffer : const <String, dynamic>{};
          final reconciled = reconcilePendingSettings(
            beforeSettings,
            settings,
            offerMap,
            lastLocalProfile,
          );
          lastLocalProfile = reconciled.base;
          final forceDirty = markDirty || (uploadWhole && accountOk);
          if (!reconciled.hasOwnChange && !forceDirty) {
            profileDirty = beforeDirty;
            revision = beforeRev;
          } else {
            profileDirty = true;
            if (revision == beforeRev) revision++;
          }
        }

        if (baseOffer != null && accountOk) {
          if (beforeBase != null) {
            final raw = _requireRawLocal(
              packagesOverride: packagesOverride,
              activeSchemeOverride: activeSchemeOverride,
              useOverride: useOverride,
            );
            lastLocalProfile = updateBaseWithOffer(beforeBase, raw, baseOffer);
          }
        } else if (accountOk) {
          if (ackSyncAt != null && ackSyncAt.isNotEmpty && ackProfile != null) {
            final revMatches = ackRevision == null || beforeRev == ackRevision;
            _acknowledgeState(
              beforeDirty: beforeDirty,
              beforeSyncAt: beforeSyncAt,
              beforeSeen: beforeSeen,
              beforeBase: beforeBase,
              cloud: ackProfile,
              cloudAt: ackSyncAt,
              kind: ackKind,
              revMatches: revMatches,
              packagesOverride: packagesOverride,
              activeSchemeOverride: activeSchemeOverride,
              useOverride: useOverride,
            );
          } else if (ackRevision != null) {
            if (ackSyncAt != null && ackSyncAt.isNotEmpty) {
              lastSyncAt = ackSyncAt;
            }
            final revMatches =
                beforeRev == ackRevision && (metaOnly || !beforeDirty);
            _acknowledgeState(
              beforeDirty: beforeDirty,
              beforeSyncAt: beforeSyncAt,
              beforeSeen: beforeSeen,
              beforeBase: beforeBase,
              kind: ackKind,
              revMatches: revMatches,
              packagesOverride: packagesOverride,
              activeSchemeOverride: activeSchemeOverride,
              useOverride: useOverride,
            );
          } else if (ackSyncAt != null && ackSyncAt.isNotEmpty) {
            lastSyncAt = ackSyncAt;
          }
        }
      }
    } catch (_) {
      lastSyncAt = beforeSyncAt;
      lastCloudProfile = beforeSeen;
      lastLocalProfile = beforeBase;
      settings = beforeSettings;
      profileDirty = beforeDirty;
      revision = beforeRev;
      uploadWholeProfile = beforeWhole;
      pendingApply = beforePending;
      rethrow;
    }

    return {...syncStateJson(), 'was_dirty': beforeDirty};
  }

  ({int revision, int? account}) snapshot() =>
      (revision: revision, account: accountId);

  Map<String, dynamic> finishUpload({
    required int expectedRevision,
    required int? expectedAccount,
    Map<String, dynamic>? rawLocal,
    Map<String, dynamic>? merged,
    Map<String, dynamic>? exported,
    required String? updateAt,
    bool? wasWhole,
  }) {
    final sent = merged ?? exported!;
    final raw = rawLocal ?? exported ?? sent;
    if (expectedAccount == null || accountId != expectedAccount) {
      return {
        'profile': sent,
        'updateAt': updateAt,
        'dirty': profileDirty,
        'account_changed': true,
      };
    }
    if (wasWhole ?? uploadWholeProfile) {
      uploadWholeProfile = false;
    }
    pendingApply = null;
    final trimmed = updateAt?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      lastSyncAt = trimmed;
      lastCloudProfile = sanitizeProfile(sent);
      lastLocalProfile = sanitizeProfile(raw);
    }
    if (revision == expectedRevision) {
      profileDirty = false;
    }
    return {
      'profile': sent,
      'updateAt': updateAt,
      'dirty': profileDirty,
      'account_changed': false,
    };
  }

  ({
    int expectedRevision,
    int? account,
    Map<String, dynamic> profile,
    Map<String, dynamic> fullProfile,
    Map<String, dynamic> offer,
    Map<String, dynamic>? localSettings,
    String? cloudUpdateAt,
    bool wasDirty,
    bool packagesOnly,
  })
  beginApply(Map<String, dynamic> rawProfile) {
    final copy = _cloneMap(rawProfile);
    final cloudUpdateAt = (copy.remove('_cloud_update_at') as String?)?.trim();
    final baseRevision = (copy.remove('_base_revision') as num?)?.toInt();
    final rawOffer = copy.remove('_offer');
    final rawLocalSettings = copy.remove('_local_settings');
    final packagesOnly = copy.remove('_packages_only') == true;
    final full = sanitizeProfile(copy);
    final offer = rawOffer is Map
        ? sanitizeProfile(Map<String, dynamic>.from(rawOffer))
        : _cloneMap(full);
    final localSettings = rawLocalSettings is Map
        ? Map<String, dynamic>.from(rawLocalSettings)
        : null;
    final wasDirty = profileDirty;
    return (
      expectedRevision: baseRevision ?? revision,
      account: accountId,
      profile: full,
      fullProfile: full,
      offer: offer,
      localSettings: localSettings,
      cloudUpdateAt: cloudUpdateAt,
      wasDirty: wasDirty,
      packagesOnly: packagesOnly,
    );
  }

  Map<String, dynamic> finishApply({
    required int expectedRevision,
    required int? expectedAccount,
    Map<String, dynamic>? profile,
    Map<String, dynamic>? fullProfile,
    Map<String, dynamic>? offer,
    Map<String, dynamic>? localSettings,
    required String? cloudUpdateAt,
    bool wasDirty = false,
    bool packagesOnly = false,
    int packageRevisionDelta = 0,
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    final full = fullProfile ?? profile!;
    final effectiveOffer = offer ?? full;
    if (packagesOnly) {
      if (expectedAccount == null || accountId != expectedAccount) {
        return {
          'skipped': const <String>[],
          'dirty': profileDirty,
          'was_dirty': wasDirty,
          'revision': expectedRevision,
          'concurrent_change': false,
          'account_changed': true,
        };
      }
      final nextExpected = expectedRevision + packageRevisionDelta;
      final concurrentChange = revision != nextExpected;
      final trimmed = cloudUpdateAt?.trim();
      pendingApply = {
        'profile': _cloneMap(full),
        'offer': _cloneMap(effectiveOffer),
        if (trimmed != null && trimmed.isNotEmpty) 'update_at': trimmed,
      };
      return {
        'skipped': const <String>[],
        'dirty': profileDirty,
        'was_dirty': wasDirty,
        'revision': nextExpected,
        'concurrent_change': concurrentChange,
        'account_changed': false,
      };
    }
    if (expectedAccount == null || accountId != expectedAccount) {
      return {
        'active_scheme': null,
        'settings': effectiveOffer['settings'],
        'skipped': const <String>[],
        'dirty': profileDirty,
        'was_dirty': wasDirty,
        'revision': revision,
        'concurrent_change': false,
        'account_changed': true,
      };
    }
    final beforeDirty = profileDirty;
    final beforeSyncAt = lastSyncAt;
    final beforeSeen =
        lastCloudProfile == null ? null : _cloneMap(lastCloudProfile!);
    final beforeBase =
        lastLocalProfile == null ? null : _cloneMap(lastLocalProfile!);
    final beforeSettings = _cloneMap(settings);
    final beforeRev = revision;
    final beforePending =
        pendingApply == null ? null : _cloneMap(pendingApply!);
    final revMatches = revision == expectedRevision;
    final concurrentChange = !revMatches;
    try {
      final overlaid = overlayOfferSettings(settings, effectiveOffer);
      final nextSettings = revMatches && localSettings != null
          ? _mergeAppliedLocalSettings(localSettings, overlaid)
          : overlaid;
      final prevSynced =
          jsonEncode(_canonical(sanitizeProfileSettings(settings)));
      final nextSynced =
          jsonEncode(_canonical(sanitizeProfileSettings(nextSettings)));
      settings = nextSettings;
      if (nextSynced != prevSynced) {
        profileDirty = true;
        revision++;
      }
      pendingApply = null;
      final trimmed = cloudUpdateAt?.trim();
      _acknowledgeState(
        beforeDirty: beforeDirty,
        beforeSyncAt: beforeSyncAt,
        beforeSeen: beforeSeen,
        beforeBase: beforeBase,
        cloud: trimmed != null && trimmed.isNotEmpty ? full : null,
        cloudAt: trimmed != null && trimmed.isNotEmpty ? trimmed : null,
        offer: effectiveOffer,
        kind: 'accept',
        revMatches: revMatches,
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
    } catch (_) {
      lastSyncAt = beforeSyncAt;
      lastCloudProfile = beforeSeen;
      lastLocalProfile = beforeBase;
      settings = beforeSettings;
      profileDirty = beforeDirty;
      revision = beforeRev;
      pendingApply = beforePending;
      rethrow;
    }
    final installedKeys = useOverride
        ? {
            for (final p in packagesOverride ?? const [])
              if (p['scheme_key'] is String) p['scheme_key'] as String,
          }
        : installedPackages.keys.toSet();
    final rawActive = effectiveOffer['active_scheme'];
    final activeScheme = (!useOverride && installedPackages.isEmpty)
        ? rawActive
        : (rawActive is String && installedKeys.contains(rawActive)
            ? rawActive
            : null);
    return {
      'active_scheme': activeScheme,
      'settings': effectiveOffer['settings'],
      'skipped': const <String>[],
      'dirty': profileDirty,
      'was_dirty': wasDirty,
      'revision': revision,
      'concurrent_change': concurrentChange,
      'account_changed': false,
    };
  }
}
