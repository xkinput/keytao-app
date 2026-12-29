import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/profile_diff.dart';
import 'package:keytao/src/rust/api/types.dart' show BridgePlatform;

Map<String, Object?> _pkg(String key, String version, [String source = 'official']) => {
  'scheme_key': key,
  'version': version,
  'source': source,
};

Map<String, Object?> _profile({
  String? activeScheme = 'keytao',
  List<Map<String, Object?>>? packages,
  Map<String, Object?> settings = const {},
}) => {
  'version': 1,
  'active_scheme': activeScheme,
  'packages': packages ?? [_pkg('keytao', '1')],
  'settings': settings,
};

void main() {
  const mac = BridgePlatform.macOs;
  const win = BridgePlatform.windows;
  const lin = BridgePlatform.linux;
  const and = BridgePlatform.android;
  const ios = BridgePlatform.ios;

  final cases =
      <
        ({
          String name,
          BridgePlatform platform,
          Map cloud,
          Map local,
          Map? seen,
          Set<String> knownThemes,
          String? lastSyncAt,
          bool expected,
        })
      >[
        // Numbers compare as doubles.
        (
          name: 'int equals double in android and theme_adjustments',
          platform: and,
          cloud: _profile(
            settings: {
              'android': {'swipe_threshold_dp': 34, 'candidate_font_scale': 1},
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': {'cornerRadius': 8, 'fontSize': 16},
              },
            },
          ),
          local: _profile(
            settings: {
              'android': {'swipe_threshold_dp': 34.0, 'candidate_font_scale': 1.0},
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': {'cornerRadius': 8.0, 'fontSize': 16.0},
              },
            },
          ),
          seen: null,
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: false,
        ),
        // settings.android leaves: phones take, desktops ignore.
        (
          name: 'android leaf differs on Android -> news',
          platform: and,
          cloud: _profile(settings: {'android': {'mnemonic_hints_enabled': true}}),
          local: _profile(settings: {'android': {'mnemonic_hints_enabled': false}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'android leaf differs on iOS -> news',
          platform: ios,
          cloud: _profile(settings: {'android': {'haptics_enabled': false}}),
          local: _profile(settings: {'android': {'haptics_enabled': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'android leaf differs on Mac -> ignored',
          platform: mac,
          cloud: _profile(settings: {'android': {'swipe_threshold_dp': 40.0}}),
          local: _profile(settings: {'android': {'swipe_threshold_dp': 34.0}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'android leaf already in seen -> no news',
          platform: and,
          cloud: _profile(settings: {'android': {'haptics_enabled': false}}),
          local: _profile(settings: {'android': {'haptics_enabled': true}}),
          seen: _profile(settings: {'android': {'haptics_enabled': false}}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        (
          name: 'android leaf changed after seen -> news',
          platform: and,
          cloud: _profile(settings: {'android': {'delete_speed': 'fast'}}),
          local: _profile(settings: {'android': {'delete_speed': 'standard'}}),
          seen: _profile(settings: {'android': {'delete_speed': 'slow'}}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        // ime_ui: color_scheme on all platforms.
        (
          name: 'color_scheme differs on Android -> news',
          platform: and,
          cloud: _profile(settings: {'ime_ui': {'color_scheme': 'dark'}}),
          local: _profile(settings: {'ime_ui': {'color_scheme': 'auto'}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        // ime_ui: desktop leaves ignored on phones, taken on desktops.
        (
          name: 'embedded_composition differs on Mac -> news',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'embedded_composition': false}}),
          local: _profile(settings: {'ime_ui': {'embedded_composition': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'embedded_composition differs on Android -> ignored',
          platform: and,
          cloud: _profile(settings: {'ime_ui': {'embedded_composition': false}}),
          local: _profile(settings: {'ime_ui': {'embedded_composition': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'hide_candidate_panel differs on Linux -> news',
          platform: lin,
          cloud: _profile(settings: {'ime_ui': {'hide_candidate_panel': true}}),
          local: _profile(settings: {'ime_ui': {'hide_candidate_panel': false}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'candidate_panel_max_width reset to null on Mac -> news',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'candidate_panel_max_width': null}}),
          local: _profile(settings: {'ime_ui': {'candidate_panel_max_width': 600.0}}),
          seen: _profile(settings: {'ime_ui': {'candidate_panel_max_width': 600.0}}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        (
          name: 'candidate_panel_max_width absent in cloud -> not news even if local set',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'color_scheme': 'auto'}}),
          local: _profile(
            settings: {
              'ime_ui': {'color_scheme': 'auto', 'candidate_panel_max_width': 600.0},
            },
          ),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'candidate_panel_max_width null equals absent on local -> not news',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'candidate_panel_max_width': null}}),
          local: _profile(settings: {'ime_ui': <String, Object?>{}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'candidate_panel_max_width on iOS -> ignored',
          platform: ios,
          cloud: _profile(settings: {'ime_ui': {'candidate_panel_max_width': 500.0}}),
          local: _profile(settings: {'ime_ui': {'candidate_panel_max_width': 600.0}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // show_tray_mode_indicator only on Windows.
        (
          name: 'show_tray_mode_indicator differs on Windows -> news',
          platform: win,
          cloud: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': false}}),
          local: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'show_tray_mode_indicator differs on Mac -> ignored',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': false}}),
          local: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'show_tray_mode_indicator differs on Linux -> ignored',
          platform: lin,
          cloud: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': false}}),
          local: _profile(settings: {'ime_ui': {'show_tray_mode_indicator': true}}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // desktop_* only on desktops.
        (
          name: 'desktop_switcher_hotkey differs on Mac -> news',
          platform: mac,
          cloud: _profile(settings: {'desktop_switcher_hotkey': 'Control+grave'}),
          local: _profile(settings: {'desktop_switcher_hotkey': 'F4'}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'desktop_switcher_hotkey differs on Android -> ignored',
          platform: and,
          cloud: _profile(settings: {'desktop_switcher_hotkey': 'Control+grave'}),
          local: _profile(settings: {'desktop_switcher_hotkey': 'F4'}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'desktop_english_mode differs on Windows -> news',
          platform: win,
          cloud: _profile(settings: {'desktop_english_mode': 'schema'}),
          local: _profile(settings: {'desktop_english_mode': 'ascii'}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'desktop_english_switch_key differs on iOS -> ignored',
          platform: ios,
          cloud: _profile(settings: {'desktop_english_switch_key': 'shift'}),
          local: _profile(settings: {'desktop_english_switch_key': 'schema'}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // hidden_schemes (missing = empty list, on both sides).
        (
          name: 'hidden_schemes missing equals empty list on both sides',
          platform: mac,
          cloud: _profile(settings: {'hidden_schemes': <String>[]}),
          local: _profile(settings: const {}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'hidden_schemes missing in cloud clears local list -> news',
          platform: mac,
          cloud: _profile(settings: const {}),
          local: _profile(settings: {'hidden_schemes': ['xmjd']}),
          seen: _profile(settings: {'hidden_schemes': ['xmjd']}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        (
          name: 'hidden_schemes missing in cloud already seen as empty -> no news',
          platform: mac,
          cloud: _profile(settings: const {}),
          local: _profile(settings: {'hidden_schemes': ['xmjd']}),
          seen: _profile(settings: const {}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        // selected_scheme.
        (
          name: 'selected_scheme differs -> news',
          platform: mac,
          cloud: _profile(settings: {'selected_scheme': 'xmjd'}),
          local: _profile(settings: {'selected_scheme': 'keytao'}),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        // Look: theme_id + theme_adjustments together.
        (
          name: 'old profile without theme_adjustments adopted on fresh install',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'theme_id': 'keytao.macos'}}),
          local: _profile(settings: {'ime_ui': {'theme_adjustments': <String, Object?>{}}}),
          seen: null,
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'old profile without theme_adjustments ignored when already synced',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'theme_id': 'keytao.macos'}}),
          local: _profile(settings: {'ime_ui': {'theme_adjustments': <String, Object?>{}}}),
          seen: null,
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        (
          name: 'old profile without theme_adjustments ignored when local chose theme',
          platform: mac,
          cloud: _profile(settings: {'ime_ui': {'theme_id': 'keytao.macos'}}),
          local: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.blank', 'theme_adjustments': <String, Object?>{}},
            },
          ),
          seen: null,
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'unknown theme with adjustments ignored',
          platform: mac,
          cloud: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'my.custom-only-on-other',
                'theme_adjustments': {'cornerRadius': 10.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.blank', 'theme_adjustments': <String, Object?>{}},
            },
          ),
          seen: null,
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'cloud without theme_id ignored when local has chosen theme',
          platform: mac,
          cloud: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': {'cornerRadius': 10.0}},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.blank', 'theme_adjustments': <String, Object?>{}},
            },
          ),
          seen: null,
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'cloud without theme_id travels to local without chosen theme',
          platform: mac,
          cloud: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': {'cornerRadius': 10.0}},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': <String, Object?>{}},
            },
          ),
          seen: null,
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'theme_adjustments change after seen -> news',
          platform: mac,
          cloud: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.macos',
                'theme_adjustments': {'cornerRadius': 12.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.blank', 'theme_adjustments': <String, Object?>{}},
            },
          ),
          seen: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.macos', 'theme_adjustments': <String, Object?>{}},
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        // Packages: version, source, local-source, extra local packages never count.
        (
          name: 'different package version never counts',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '2')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'different package source never counts when installed',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1', 'cloud:5')]),
          local: _profile(packages: [_pkg('keytao', '1', 'official')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'uninstalled local-source package never counts',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1'), _pkg('local-own', '1', 'local')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'additional local package never counts',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1')]),
          local: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'new official package not installed -> news',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'refused official package already in seen -> no news',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          seen: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        (
          name: 'local package later uploaded to cloud -> news',
          platform: mac,
          cloud: _profile(packages: [_pkg('keytao', '1'), _pkg('local-own', '1', 'cloud:7')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          seen: _profile(packages: [_pkg('keytao', '1'), _pkg('local-own', '1', 'local')]),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        // active_scheme.
        (
          name: 'active_scheme differs and installed locally -> news',
          platform: mac,
          cloud: _profile(
            activeScheme: 'xmjd',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          local: _profile(
            activeScheme: 'keytao',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'active_scheme differs and would be installed -> news',
          platform: mac,
          cloud: _profile(
            activeScheme: 'xmjd',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1', 'official')],
          ),
          local: _profile(activeScheme: 'keytao', packages: [_pkg('keytao', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'active_scheme is unuploaded local package not installed -> ignored',
          platform: mac,
          cloud: _profile(
            activeScheme: 'local-own',
            packages: [_pkg('keytao', '1'), _pkg('local-own', '1', 'local')],
          ),
          local: _profile(activeScheme: 'keytao', packages: [_pkg('keytao', '1')]),
          seen: null,
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'active_scheme differs but already seen (kept local) -> no news',
          platform: mac,
          cloud: _profile(
            activeScheme: 'xmjd',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          local: _profile(
            activeScheme: 'keytao',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          seen: _profile(
            activeScheme: 'xmjd',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
      ];

  for (final c in cases) {
    test(c.name, () {
      expect(
        hasCloudProfileNews(
          cloud: c.cloud,
          local: c.local,
          seen: c.seen,
          platform: c.platform,
          knownThemeIds: c.knownThemes,
          lastSyncAt: c.lastSyncAt,
        ),
        c.expected,
      );
    });
  }
}
