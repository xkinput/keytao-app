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
    Map<String, dynamic>? seen,
  ) {
    final out = (base != null && seen != null)
        ? mergeProfiles(rawLocal, base, seen)
        : _cloneMap(rawLocal);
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

  void _refreshBaseAtCleanAck(
    Map<String, dynamic>? oldBase, {
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    if (lastCloudProfile == null) return;
    final raw = exportRawLocalProfile(
      packagesOverride: packagesOverride,
      activeSchemeOverride: activeSchemeOverride,
      useOverride: useOverride,
    );
    if (raw == null) {
      lastLocalProfile = null;
      return;
    }
    lastLocalProfile = filterBase(raw, lastCloudProfile, oldBase);
  }

  void _updateBaseWithOfferInState(
    Map<String, dynamic>? oldBase,
    Map<String, dynamic> offer, {
    List<Map<String, Object?>>? packagesOverride,
    String? activeSchemeOverride,
    bool useOverride = false,
  }) {
    if (oldBase == null) {
      lastLocalProfile = null;
      return;
    }
    final raw = exportRawLocalProfile(
      packagesOverride: packagesOverride,
      activeSchemeOverride: activeSchemeOverride,
      useOverride: useOverride,
    );
    if (raw == null) {
      lastLocalProfile = null;
      return;
    }
    lastLocalProfile = updateBaseWithOffer(oldBase, raw, offer);
  }

  void switchAccount(int? next) {
    if (next == accountId) return;
    accountId = next;
    lastSyncAt = null;
    lastCloudProfile = null;
    lastLocalProfile = null;
    profileDirty = false;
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
  }) {
    if (installedPackages.containsKey(schemeKey) &&
        installedPackages[schemeKey] == version &&
        (source == null || packageSources[schemeKey] == source)) {
      return;
    }
    installedPackages[schemeKey] = version;
    if (source != null) packageSources[schemeKey] = source;
    profileDirty = true;
    revision++;
  }

  void removePackage(String schemeKey) {
    if (!installedPackages.containsKey(schemeKey)) return;
    installedPackages.remove(schemeKey);
    packageSources.remove(schemeKey);
    profileDirty = true;
    revision++;
  }

  ({bool dirty, bool accountChanged}) acknowledge({
    required int expectedRevision,
    required int? expectedAccount,
    String? syncAt,
    Map<String, dynamic>? seenProfile,
  }) {
    if (expectedAccount == null || accountId != expectedAccount) {
      return (dirty: profileDirty, accountChanged: true);
    }
    final trimmed = syncAt?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      lastSyncAt = trimmed;
      if (seenProfile != null) {
        lastCloudProfile = sanitizeProfile(seenProfile);
      }
    }
    if (revision == expectedRevision) {
      profileDirty = false;
    }
    return (dirty: profileDirty, accountChanged: false);
  }

  Map<String, dynamic> syncStateJson() => {
    'settings': _cloneMap(settings),
    'follow_account_sync': followAccountSync,
    'synced_schemes': syncedSchemes.toList()..sort(),
    'last_sync_at': lastSyncAt,
    'last_cloud_profile': lastCloudProfile == null
        ? null
        : _cloneMap(lastCloudProfile!),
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
    final wasDirty = profileDirty;
    final oldBase = lastLocalProfile == null ? null : _cloneMap(lastLocalProfile!);
    var acked = false;
    var applyBaseOffer = false;
    Map<String, dynamic>? baseOffer;

    if (follow != null) followAccountSync = follow;
    if (schemeKey != null && sync != null) {
      if (sync) {
        syncedSchemes.add(schemeKey);
      } else {
        syncedSchemes.remove(schemeKey);
      }
    }
    if (settingsPayload != null) {
      final copy = Map<String, dynamic>.from(settingsPayload);
      final markDirty = copy.remove('_sync_dirty') == true;
      final dropBase = copy.remove('_drop_base') == true;
      final ackSyncAt = (copy.remove('_ack_sync_at') as String?)?.trim();
      final rawAckProfile = copy.remove('_ack_profile');
      final ackProfile = rawAckProfile is Map
          ? Map<String, dynamic>.from(rawAckProfile)
          : null;
      final rawBaseOffer = copy.remove('_base_offer');
      baseOffer = rawBaseOffer is Map
          ? sanitizeProfile(Map<String, dynamic>.from(rawBaseOffer))
          : null;
      final ackRevision = (copy.remove('_ack_revision') as num?)?.toInt();
      final ackAccount = (copy.remove('_ack_account') as num?)?.toInt();
      final metaOnly = copy.remove('_meta_only') == true;
      if (metaOnly) {
        if (ackRevision != null) {
          final outcome = acknowledge(
            expectedRevision: ackRevision,
            expectedAccount: ackAccount,
            syncAt: ackSyncAt,
            seenProfile: ackProfile,
          );
          if (!outcome.accountChanged) acked = true;
        } else {
          if (ackAccount != null && accountId != ackAccount) {
            return {...syncStateJson(), 'was_dirty': wasDirty};
          }
          if (dropBase) {
            lastLocalProfile = null;
            profileDirty = true;
            revision++;
          }
          if (ackSyncAt != null && ackSyncAt.isNotEmpty && ackAccount != null) {
            lastSyncAt = ackSyncAt;
            if (ackProfile != null) {
              lastCloudProfile = sanitizeProfile(ackProfile);
            }
            acked = true;
          }
          if (markDirty) {
            profileDirty = true;
            revision++;
          }
          if (baseOffer != null && ackAccount != null && accountId == ackAccount) {
            applyBaseOffer = true;
          }
        }
      } else {
        if (ackSyncAt != null &&
            ackSyncAt.isNotEmpty &&
            ackAccount != null &&
            accountId == ackAccount) {
          lastSyncAt = ackSyncAt;
          if (ackProfile != null) {
            lastCloudProfile = sanitizeProfile(ackProfile);
          }
          acked = true;
        }
        final prevSynced = jsonEncode(
          _canonical(sanitizeProfileSettings(settings)),
        );
        final nextSynced = jsonEncode(
          _canonical(sanitizeProfileSettings(copy)),
        );
        settings = copy;
        if (nextSynced != prevSynced || markDirty) {
          profileDirty = true;
          revision++;
        }
        if (baseOffer != null && ackAccount != null && accountId == ackAccount) {
          applyBaseOffer = true;
        }
      }
    }

    if (applyBaseOffer && baseOffer != null) {
      _updateBaseWithOfferInState(
        oldBase,
        baseOffer,
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
    } else if (acked && !profileDirty) {
      _refreshBaseAtCleanAck(
        oldBase,
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
    }

    return {...syncStateJson(), 'was_dirty': wasDirty};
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
    String? cloudUpdateAt,
    bool wasDirty,
    bool packagesOnly,
  })
  beginApply(Map<String, dynamic> rawProfile) {
    final copy = _cloneMap(rawProfile);
    final cloudUpdateAt = (copy.remove('_cloud_update_at') as String?)?.trim();
    final baseRevision = (copy.remove('_base_revision') as num?)?.toInt();
    final rawOffer = copy.remove('_offer');
    final packagesOnly = copy.remove('_packages_only') == true;
    final full = sanitizeProfile(copy);
    final offer = rawOffer is Map
        ? sanitizeProfile(Map<String, dynamic>.from(rawOffer))
        : _cloneMap(full);
    final wasDirty = profileDirty;
    return (
      expectedRevision: baseRevision ?? revision,
      account: accountId,
      profile: full,
      fullProfile: full,
      offer: offer,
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
    required String? cloudUpdateAt,
    bool wasDirty = false,
    bool packagesOnly = false,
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
      final revMatches = revision == expectedRevision;
      final concurrentChange = !revMatches;
      if (!wasDirty && revMatches) {
        profileDirty = false;
      }
      return {
        'skipped': const <String>[],
        'dirty': profileDirty,
        'was_dirty': wasDirty,
        'revision': expectedRevision,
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
        'concurrent_change': false,
        'account_changed': true,
      };
    }
    final oldBase = lastLocalProfile == null ? null : _cloneMap(lastLocalProfile!);
    final firstDecision = lastCloudProfile == null;
    final revMatches = revision == expectedRevision;
    final concurrentChange = !revMatches;
    final nextSettings = overlayOfferSettings(settings, effectiveOffer);
    final prevSynced = jsonEncode(_canonical(sanitizeProfileSettings(settings)));
    final nextSynced = jsonEncode(
      _canonical(sanitizeProfileSettings(nextSettings)),
    );
    settings = nextSettings;
    if (nextSynced != prevSynced) {
      profileDirty = true;
      revision++;
    }
    final trimmed = cloudUpdateAt?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      lastSyncAt = trimmed;
      lastCloudProfile = sanitizeProfile(full);
    }
    final becameSeen = firstDecision && lastCloudProfile != null;
    if ((!wasDirty || becameSeen) && revMatches) {
      profileDirty = false;
    }
    if (!profileDirty) {
      _refreshBaseAtCleanAck(
        oldBase,
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
    } else if (wasDirty && revMatches) {
      _updateBaseWithOfferInState(
        oldBase,
        effectiveOffer,
        packagesOverride: packagesOverride,
        activeSchemeOverride: activeSchemeOverride,
        useOverride: useOverride,
      );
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
      'concurrent_change': concurrentChange,
      'account_changed': false,
    };
  }
}
