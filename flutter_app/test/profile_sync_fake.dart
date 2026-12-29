import 'dart:convert';

/// Minimal Dart mirror of Rust `AppState` + `scheme_sync` revision/acknowledge rules.
/// Verified against `crates/keytao-app-core/fixtures/profile_sync_state_cases.json`.
class FakeProfileSyncState {
  int? accountId = 1;
  bool followAccountSync = false;
  final Set<String> syncedSchemes = {'keytao'};
  String? lastSyncAt;
  bool profileDirty = false;
  int revision = 0;
  String? activeScheme = 'keytao';
  final Map<String, String?> installedPackages = {};
  Map<String, dynamic> settings = {};

  static Map<String, dynamic> sanitizeProfileSettings(Map<String, dynamic> input) {
    final copy = jsonDecode(jsonEncode(input)) as Map<String, dynamic>;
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

  void switchAccount(int? next) {
    if (next == accountId) return;
    accountId = next;
    lastSyncAt = null;
    profileDirty = false;
    revision++;
  }

  void setActiveScheme(String? next) {
    if (next == activeScheme) return;
    activeScheme = next;
    profileDirty = true;
    revision++;
  }

  void installPackage(String schemeKey, String? version) {
    if (installedPackages.containsKey(schemeKey) &&
        installedPackages[schemeKey] == version) {
      return;
    }
    installedPackages[schemeKey] = version;
    profileDirty = true;
    revision++;
  }

  ({bool dirty, bool accountChanged}) acknowledge({
    required int expectedRevision,
    required int? expectedAccount,
    String? syncAt,
  }) {
    if (expectedAccount == null || accountId != expectedAccount) {
      return (dirty: profileDirty, accountChanged: true);
    }
    final trimmed = syncAt?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      lastSyncAt = trimmed;
    }
    if (revision == expectedRevision) {
      profileDirty = false;
    }
    return (dirty: profileDirty, accountChanged: false);
  }

  Map<String, dynamic> syncStateJson() => {
    'settings': jsonDecode(jsonEncode(settings)),
    'follow_account_sync': followAccountSync,
    'synced_schemes': syncedSchemes.toList()..sort(),
    'last_sync_at': lastSyncAt,
    'profile_dirty': profileDirty,
    'revision': revision,
  };

  Map<String, dynamic> setPreferences({
    bool? follow,
    String? schemeKey,
    bool? sync,
    Map<String, dynamic>? settingsPayload,
  }) {
    final wasDirty = profileDirty;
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
      final ackSyncAt = (copy.remove('_ack_sync_at') as String?)?.trim();
      final ackRevision = (copy.remove('_ack_revision') as num?)?.toInt();
      final ackAccount = (copy.remove('_ack_account') as num?)?.toInt();
      final metaOnly = copy.remove('_meta_only') == true;
      if (metaOnly) {
        if (ackRevision != null) {
          acknowledge(
            expectedRevision: ackRevision,
            expectedAccount: ackAccount,
            syncAt: ackSyncAt,
          );
        } else {
          if (ackAccount != null && accountId != ackAccount) {
            return {...syncStateJson(), 'was_dirty': wasDirty};
          }
          if (ackSyncAt != null && ackSyncAt.isNotEmpty) {
            lastSyncAt = ackSyncAt;
          }
          if (markDirty) {
            profileDirty = true;
            revision++;
          }
        }
      } else {
        if (ackSyncAt != null &&
            ackSyncAt.isNotEmpty &&
            (ackAccount == null || accountId == ackAccount)) {
          lastSyncAt = ackSyncAt;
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
      }
    }
    return {...syncStateJson(), 'was_dirty': wasDirty};
  }

  ({int revision, int? account}) snapshot() =>
      (revision: revision, account: accountId);

  Map<String, dynamic> finishUpload({
    required int expectedRevision,
    required int? expectedAccount,
    required Map<String, dynamic> exported,
    required String? updateAt,
  }) {
    final ack = acknowledge(
      expectedRevision: expectedRevision,
      expectedAccount: expectedAccount,
      syncAt: updateAt,
    );
    return {
      'profile': exported,
      'updateAt': updateAt,
      'dirty': ack.dirty,
      'account_changed': ack.accountChanged,
    };
  }

  ({int expectedRevision, int? account, Map<String, dynamic> profile, String? cloudUpdateAt})
  beginApply(Map<String, dynamic> rawProfile) {
    final copy = jsonDecode(jsonEncode(rawProfile)) as Map<String, dynamic>;
    final cloudUpdateAt = (copy.remove('_cloud_update_at') as String?)?.trim();
    final baseRevision = (copy.remove('_base_revision') as num?)?.toInt();
    final incomingSettings = Map<String, dynamic>.from(
      copy['settings'] as Map? ?? const {},
    );
    final sanitized = sanitizeProfileSettings(incomingSettings);
    for (final key in const ['custom_git_schemes', 'scheme_library']) {
      if (settings.containsKey(key)) sanitized[key] = settings[key];
    }
    final prevSynced = jsonEncode(_canonical(sanitizeProfileSettings(settings)));
    final nextSynced = jsonEncode(_canonical(sanitizeProfileSettings(sanitized)));
    final beforeRev = revision;
    settings = sanitized;
    if (nextSynced != prevSynced) {
      profileDirty = true;
      revision++;
    }
    final settingsDelta = revision - beforeRev;
    copy['settings'] = sanitized;
    return (
      expectedRevision:
          baseRevision != null ? baseRevision + settingsDelta : revision,
      account: accountId,
      profile: copy,
      cloudUpdateAt: cloudUpdateAt,
    );
  }

  Map<String, dynamic> finishApply({
    required int expectedRevision,
    required int? expectedAccount,
    required Map<String, dynamic> profile,
    required String? cloudUpdateAt,
  }) {
    final ack = acknowledge(
      expectedRevision: expectedRevision,
      expectedAccount: expectedAccount,
      syncAt: cloudUpdateAt,
    );
    return {
      'active_scheme': profile['active_scheme'],
      'settings': profile['settings'],
      'skipped': const <String>[],
      'dirty': ack.dirty,
      'account_changed': ack.accountChanged,
    };
  }
}
