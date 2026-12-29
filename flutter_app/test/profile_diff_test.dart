import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/profile_diff.dart';
import 'package:keytao/src/rust/api/types.dart' show BridgePlatform;

Map<String, Object?> _pkg(
  String key,
  String version, [
  String source = 'official',
]) => {'scheme_key': key, 'version': version, 'source': source};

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
          Map offer,
          Map local,
          Set<String> knownThemes,
          String? lastSyncAt,
          bool expected,
        })
      >[
        // Numbers compare as doubles.
        (
          name: 'int equals double in android and theme_adjustments',
          platform: and,
          offer: _profile(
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
              'android': {
                'swipe_threshold_dp': 34.0,
                'candidate_font_scale': 1.0,
              },
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': {'cornerRadius': 8.0, 'fontSize': 16.0},
              },
            },
          ),
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: false,
        ),
        // settings.android leaves: phones take, desktops ignore.
        (
          name: 'android leaf differs on Android -> news',
          platform: and,
          offer: _profile(
            settings: {
              'android': {'mnemonic_hints_enabled': true},
            },
          ),
          local: _profile(
            settings: {
              'android': {'mnemonic_hints_enabled': false},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'android leaf differs on iOS -> news',
          platform: ios,
          offer: _profile(
            settings: {
              'android': {'haptics_enabled': false},
            },
          ),
          local: _profile(
            settings: {
              'android': {'haptics_enabled': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'android leaf differs on Mac -> ignored',
          platform: mac,
          offer: _profile(
            settings: {
              'android': {'swipe_threshold_dp': 40.0},
            },
          ),
          local: _profile(
            settings: {
              'android': {'swipe_threshold_dp': 34.0},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'empty offer -> no news even when local has values',
          platform: and,
          offer: _profile(activeScheme: null, packages: const [], settings: const {}),
          local: _profile(
            settings: {
              'android': {'haptics_enabled': true},
              'ime_ui': {'color_scheme': 'dark'},
            },
          ),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        // ime_ui: color_scheme on all platforms.
        (
          name: 'color_scheme differs on Android -> news',
          platform: and,
          offer: _profile(
            settings: {
              'ime_ui': {'color_scheme': 'dark'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'color_scheme': 'auto'},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        // ime_ui: desktop leaves ignored on phones, taken on desktops.
        (
          name: 'embedded_composition differs on Mac -> news',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'embedded_composition': false},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'embedded_composition': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'embedded_composition differs on Android -> ignored',
          platform: and,
          offer: _profile(
            settings: {
              'ime_ui': {'embedded_composition': false},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'embedded_composition': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'hide_candidate_panel differs on Linux -> news',
          platform: lin,
          offer: _profile(
            settings: {
              'ime_ui': {'hide_candidate_panel': true},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'hide_candidate_panel': false},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'candidate_panel_max_width reset to null on Mac -> news',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'candidate_panel_max_width': null},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'candidate_panel_max_width': 600.0},
            },
          ),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        (
          name: 'candidate_panel_max_width absent in offer -> not news even if local set',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'color_scheme': 'auto'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'color_scheme': 'auto',
                'candidate_panel_max_width': 600.0,
              },
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'candidate_panel_max_width null equals absent on local -> not news',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'candidate_panel_max_width': null},
            },
          ),
          local: _profile(settings: {'ime_ui': <String, Object?>{}}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'candidate_panel_max_width on iOS -> ignored',
          platform: ios,
          offer: _profile(
            settings: {
              'ime_ui': {'candidate_panel_max_width': 500.0},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'candidate_panel_max_width': 600.0},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // show_tray_mode_indicator only on Windows.
        (
          name: 'show_tray_mode_indicator differs on Windows -> news',
          platform: win,
          offer: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': false},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'show_tray_mode_indicator differs on Mac -> ignored',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': false},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'show_tray_mode_indicator differs on Linux -> ignored',
          platform: lin,
          offer: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': false},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'show_tray_mode_indicator': true},
            },
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // desktop_* only on desktops.
        (
          name: 'desktop_switcher_hotkey differs on Mac -> news',
          platform: mac,
          offer: _profile(settings: {'desktop_switcher_hotkey': 'Control+grave'}),
          local: _profile(settings: {'desktop_switcher_hotkey': 'F4'}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'desktop_switcher_hotkey differs on Android -> ignored',
          platform: and,
          offer: _profile(settings: {'desktop_switcher_hotkey': 'Control+grave'}),
          local: _profile(settings: {'desktop_switcher_hotkey': 'F4'}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'desktop_english_mode differs on Windows -> news',
          platform: win,
          offer: _profile(settings: {'desktop_english_mode': 'schema'}),
          local: _profile(settings: {'desktop_english_mode': 'ascii'}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'desktop_english_switch_key differs on iOS -> ignored',
          platform: ios,
          offer: _profile(settings: {'desktop_english_switch_key': 'shift'}),
          local: _profile(settings: {'desktop_english_switch_key': 'schema'}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        // hidden_schemes: empty list in offer clears non-empty local; absent in offer is ignored.
        (
          name: 'hidden_schemes empty list in offer equals missing local -> no news',
          platform: mac,
          offer: _profile(settings: {'hidden_schemes': <String>[]}),
          local: _profile(settings: const {}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'hidden_schemes empty list in offer clears local list -> news',
          platform: mac,
          offer: _profile(settings: {'hidden_schemes': <String>[]}),
          local: _profile(settings: {'hidden_schemes': ['xmjd']}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        (
          name: 'hidden_schemes absent in offer leaves local list alone -> no news',
          platform: mac,
          offer: _profile(settings: const {}),
          local: _profile(settings: {'hidden_schemes': ['xmjd']}),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        // selected_scheme.
        (
          name: 'selected_scheme differs -> news',
          platform: mac,
          offer: _profile(settings: {'selected_scheme': 'xmjd'}),
          local: _profile(settings: {'selected_scheme': 'keytao'}),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        // Look: theme_id + theme_adjustments together.
        (
          name: 'look absent in offer -> no news even when local has theme',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'color_scheme': 'auto'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'color_scheme': 'auto',
                'theme_id': 'keytao.blank',
                'theme_adjustments': {'cornerRadius': 8.0},
              },
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'old profile without theme_adjustments adopted on fresh install',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.macos'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': <String, Object?>{}},
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'old profile without theme_adjustments ignored when already synced',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.macos'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': <String, Object?>{}},
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: false,
        ),
        (
          name: 'old profile without theme_adjustments ignored when local chose theme',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {'theme_id': 'keytao.macos'},
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': <String, Object?>{},
              },
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'unknown theme with adjustments ignored',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'my.custom-only-on-other',
                'theme_adjustments': {'cornerRadius': 10.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': <String, Object?>{},
              },
            },
          ),
          knownThemes: const {'keytao.blank', 'keytao.macos'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'offer without theme_id ignored when local has chosen theme',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {
                'theme_adjustments': {'cornerRadius': 10.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': <String, Object?>{},
              },
            },
          ),
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'offer without theme_id travels to local without chosen theme',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {
                'theme_adjustments': {'cornerRadius': 10.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {'theme_adjustments': <String, Object?>{}},
            },
          ),
          knownThemes: const {'keytao.blank'},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'theme_adjustments differs from local -> news',
          platform: mac,
          offer: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.macos',
                'theme_adjustments': {'cornerRadius': 12.0},
              },
            },
          ),
          local: _profile(
            settings: {
              'ime_ui': {
                'theme_id': 'keytao.blank',
                'theme_adjustments': <String, Object?>{},
              },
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
          offer: _profile(packages: [_pkg('keytao', '2')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'different package source never counts when installed',
          platform: mac,
          offer: _profile(packages: [_pkg('keytao', '1', 'cloud:5')]),
          local: _profile(packages: [_pkg('keytao', '1', 'official')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'uninstalled local-source package never counts',
          platform: mac,
          offer: _profile(
            packages: [_pkg('keytao', '1'), _pkg('local-own', '1', 'local')],
          ),
          local: _profile(packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'additional local package never counts',
          platform: mac,
          offer: _profile(packages: [_pkg('keytao', '1')]),
          local: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'new official package not installed -> news',
          platform: mac,
          offer: _profile(packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'local package later uploaded to cloud -> news',
          platform: mac,
          offer: _profile(packages: [_pkg('local-own', '1', 'cloud:7')]),
          local: _profile(packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: '2026-12-29T00:00:00Z',
          expected: true,
        ),
        // active_scheme.
        (
          name: 'active_scheme differs and installed locally (empty offer packages) -> news',
          platform: mac,
          offer: _profile(activeScheme: 'xmjd', packages: const []),
          local: _profile(
            activeScheme: 'keytao',
            packages: [_pkg('keytao', '1'), _pkg('xmjd', '1')],
          ),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'active_scheme differs and would be installed -> news',
          platform: mac,
          offer: _profile(
            activeScheme: 'xmjd',
            packages: [_pkg('xmjd', '1', 'official')],
          ),
          local: _profile(activeScheme: 'keytao', packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: true,
        ),
        (
          name: 'active_scheme is unuploaded local package not installed -> ignored',
          platform: mac,
          offer: _profile(
            activeScheme: 'local-own',
            packages: [_pkg('local-own', '1', 'local')],
          ),
          local: _profile(activeScheme: 'keytao', packages: [_pkg('keytao', '1')]),
          knownThemes: const {},
          lastSyncAt: null,
          expected: false,
        ),
        (
          name: 'active_scheme absent in offer -> no news even when local differs',
          platform: mac,
          offer: _profile(activeScheme: null, packages: const []),
          local: _profile(
            activeScheme: 'keytao',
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
          offer: c.offer,
          local: c.local,
          platform: c.platform,
          knownThemeIds: c.knownThemes,
          lastSyncAt: c.lastSyncAt,
        ),
        c.expected,
      );
    });
  }
}
