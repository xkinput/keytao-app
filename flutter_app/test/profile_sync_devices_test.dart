import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/ios_host.dart';
import 'package:keytao/src/rust/api/core.dart'
    show DesktopEnglishSwitchKeyDto, DesktopSwitcherHotkeyDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

import 'scheme_sync_test.dart' show AccountCloud, SyncAndroidHost, SyncCore;

class SyncIosHost extends IosHost {
  const SyncIosHost();

  @override
  Future<Map<String, dynamic>> keyboardStatus() async => {
    'enabled': true,
    'fullAccess': true,
  };

  @override
  Future<Map<String, dynamic>> voiceStatus() async => {'enabled': false};
}

class Device extends SyncCore {
  Device(
    this.name,
    this.platform,
    AccountCloud cloud, {
    List<Map<String, Object?>> packages = const [],
    String active = 'keytao',
  }) {
    enabled = true;
    exportFromSavedSettings = true;
    syncPlatform = platform;
    cloudsByAccount[1] = cloud;
    knownThemes = {'keytao.blank', 'keytao.macos', 'keytao.windows'};
    profile['packages'] = [
      for (final p in packages) Map<String, Object?>.from(p),
    ];
    profile['active_scheme'] = active;
    sync.activeScheme = active;
    if (platform == BridgePlatform.android || platform == BridgePlatform.ios) {
      androidInput = SyncCore.defaultAndroidInput;
    }
  }

  final String name;
  final BridgePlatform platform;
  bool embeddedComposition = true;
  bool hideCandidatePanel = true;
  bool showTrayModeIndicator = true;
  double? candidatePanelMaxWidth;
  EnglishModeDto desktopEnglishMode = EnglishModeDto.ascii;
  String desktopEnglishSwitchKey = 'shift';
  String desktopSwitcherHotkey = 'F4';
  int popups = 0;

  @override
  ImeUiSettingsDto get ui => ImeUiSettingsDto(
    colorScheme: colorScheme,
    effectiveColorScheme: EffectiveColorSchemeDto.dark,
    orientation: orientation,
    embeddedComposition: embeddedComposition,
    hideCandidatePanel: hideCandidatePanel,
    showTrayModeIndicator: showTrayModeIndicator,
    effectiveEmbeddedComposition: embeddedComposition,
    candidatePanelMaxWidth: candidatePanelMaxWidth,
    accentColor: activeAdjustment.accentColor ?? '#4A8DF6',
    accentColorOverride: activeAdjustment.accentColor,
    fontSize: activeAdjustment.fontSize ?? fontSize,
    cornerRadius: activeAdjustment.cornerRadius ?? radius,
    backgroundColor: activeAdjustment.backgroundColor ?? background,
    themeExists: !unchosen,
    themePath: themePath,
    message: '',
  );

  AppController createController() => AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/local/rime',
    ),
    android: SyncAndroidHost(),
    ios: const SyncIosHost(),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final m = invocation.memberName.toString();
    if (m.contains('ListInstalledPackages')) {
      final active = profile['active_scheme'] as String?;
      final pkgs = (profile['packages'] as List).cast<Map>();
      return Future<List<InstalledPackageDto>>.value([
        for (final p in pkgs)
          InstalledPackageDto(
            schemeKey: p['scheme_key'] as String,
            version: p['version'] as String?,
            active: p['scheme_key'] == active,
            hasPackageZip: false,
          ),
      ]);
    }
    if (m.contains('ApplySchemeProfile')) {
      final raw =
          jsonDecode(invocation.namedArguments[#profileJson] as String) as Map;
      final source = (raw['_offer'] is Map ? raw['_offer'] as Map : raw);
      final mine = profile['packages'] as List;
      for (final p in (source['packages'] as List? ?? const [])) {
        if (p['source'] == 'local') continue;
        if (!mine.any((x) => x['scheme_key'] == p['scheme_key'])) {
          mine.add(Map<String, Object?>.from(p as Map));
        }
      }
      return super.noSuchMethod(invocation);
    }
    if (m.contains('SetImeEmbeddedComposition')) {
      embeddedComposition = invocation.namedArguments[#embedded] as bool;
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (m.contains('SetImeHideCandidatePanel')) {
      hideCandidatePanel = invocation.namedArguments[#hide_] as bool;
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (m.contains('SetImeShowTrayModeIndicator')) {
      showTrayModeIndicator = invocation.namedArguments[#show_] as bool;
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (m.contains('SetImeCandidatePanelMaxWidth')) {
      candidatePanelMaxWidth =
          (invocation.namedArguments[#maxWidth] as num?)?.toDouble();
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (m.contains('GetDesktopEnglishMode')) {
      return Future<EnglishModeDto>.value(desktopEnglishMode);
    }
    if (m.contains('SetDesktopEnglishMode')) {
      desktopEnglishMode = invocation.namedArguments[#mode] as EnglishModeDto;
      return Future<EnglishModeDto>.value(desktopEnglishMode);
    }
    if (m.contains('GetDesktopEnglishSwitchKey')) {
      return Future.value(
        DesktopEnglishSwitchKeyDto(
          key: desktopEnglishSwitchKey,
          schemaKeys: const [],
        ),
      );
    }
    if (m.contains('SetDesktopEnglishSwitchKey')) {
      desktopEnglishSwitchKey = invocation.namedArguments[#key] as String;
      return Future.value(
        DesktopEnglishSwitchKeyDto(
          key: desktopEnglishSwitchKey,
          schemaKeys: const [],
        ),
      );
    }
    if (m.contains('GetDesktopSwitcherHotkey')) {
      return Future.value(
        DesktopSwitcherHotkeyDto(
          key: desktopSwitcherHotkey,
          schemaKeys: const [],
        ),
      );
    }
    if (m.contains('SetDesktopSwitcherHotkey')) {
      desktopSwitcherHotkey = invocation.namedArguments[#key] as String;
      return Future.value(
        DesktopSwitcherHotkeyDto(
          key: desktopSwitcherHotkey,
          schemaKeys: const [],
        ),
      );
    }
    if (m.contains('SetAndroidImeInputSettings')) {
      androidInput =
          invocation.namedArguments[#settings] as AndroidImeInputSettingsDto;
      return Future<AndroidImeInputSettingsDto>.value(androidInput!);
    }
    if (m.contains('SetMobileKeySoundSettings')) {
      keySounds = MobileKeySoundSettingsDto(
        enabled: invocation.namedArguments[#enabled] as bool,
        volume: invocation.namedArguments[#volume] as int,
        profile: invocation.namedArguments[#profile] as String,
        library_: const [],
        soundsDir: '',
        message: '',
      );
      return Future<MobileKeySoundSettingsDto>.value(keySounds);
    }
    return super.noSuchMethod(invocation);
  }

  Future<
    ({
      bool popup,
      bool activePrompt,
      int dialogs,
      int uploads,
      bool applied,
      String? error,
    })
  >
  open(
    WidgetTester t, {
    bool accept = true,
    bool acceptActive = false,
    Future<void> Function(AppController c)? action,
  }) async {
    RustLib.initMock(api: this);
    final upBefore = cloudsByAccount[1]!.uploads;
    final c = createController();
    var popup = false;
    var activePrompt = false;
    var applied = false;
    String? err;
    try {
      await c.readStateForTest();
      await c.loadSchemeSyncState();
      await c.reloadAccountSession();
      await t.pump(const Duration(seconds: 2));
      err = c.schemeSyncError;
      if (c.pendingCloudProfile != null) {
        popup = true;
        popups++;
        if (accept) {
          applied = await c.applyCloudProfile();
          if (!applied) err = c.schemeSyncError;
          if (c.pendingCloudActiveScheme != null) {
            activePrompt = true;
            if (acceptActive) {
              profile['active_scheme'] = c.pendingCloudActiveScheme;
              sync.activeScheme = c.pendingCloudActiveScheme;
              c.dismissCloudActiveScheme();
            } else {
              // Keeping local active scheme in the "启用…？" dialog writes nothing.
              c.dismissCloudActiveScheme();
            }
          }
        } else {
          c.dismissCloudProfileOffer();
        }
      }
      if (action != null) {
        await action(c);
      }
      await t.pump(const Duration(seconds: 2));
      await t.pump(const Duration(seconds: 2));
      err ??= c.schemeSyncError;
    } finally {
      c.dispose();
      RustLib.dispose();
    }
    return (
      popup: popup,
      activePrompt: activePrompt,
      dialogs: (popup ? 1 : 0) + (activePrompt ? 1 : 0),
      uploads: cloudsByAccount[1]!.uploads - upBefore,
      applied: applied,
      error: err,
    );
  }
}

Map<String, Object?> pkg(String k, String v, [String s = 'official']) => {
  'scheme_key': k,
  'version': v,
  'source': s,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mac = BridgePlatform.macOs;
  const win = BridgePlatform.windows;
  const lin = BridgePlatform.linux;
  const and = BridgePlatform.android;
  const ios = BridgePlatform.ios;
  final base = [pkg('keytao', '1')];

  Future<({int steadyPopups, int steadyUploads})> runSixRounds(
    WidgetTester t,
    AccountCloud cloud,
    List<Device> devices, {
    bool accept = true,
    int alignRounds = 1,
  }) async {
    var steadyPopups = 0;
    var steadyUploads = 0;
    for (var round = 0; round < 6; round++) {
      for (final d in devices) {
        final r = await d.open(t, accept: accept);
        expect(r.error, isNull, reason: '${d.name} round $round');
        if (round >= alignRounds) {
          if (r.popup) steadyPopups++;
          steadyUploads += r.uploads;
        }
      }
    }
    return (steadyPopups: steadyPopups, steadyUploads: steadyUploads);
  }

  group('all platform pairs and triples are quiet over 6 rounds', () {
    final pairs = <(String, List<(String, BridgePlatform)>)>[
      ('Mac + Mac', [('A', mac), ('B', mac)]),
      ('Mac + Windows', [('mac', mac), ('win', win)]),
      ('Mac + Linux', [('mac', mac), ('lin', lin)]),
      ('Mac + Android', [('mac', mac), ('and', and)]),
      ('Mac + iPhone', [('mac', mac), ('ios', ios)]),
      ('Windows + Linux', [('win', win), ('lin', lin)]),
      ('Windows + Android', [('win', win), ('and', and)]),
      ('Windows + iPhone', [('win', win), ('ios', ios)]),
      ('Linux + Android', [('lin', lin), ('and', and)]),
      ('Linux + iPhone', [('lin', lin), ('ios', ios)]),
      ('Android + iPhone', [('and', and), ('ios', ios)]),
      ('Mac + Windows + Android', [('mac', mac), ('win', win), ('and', and)]),
      ('Windows + Linux + iPhone', [('win', win), ('lin', lin), ('ios', ios)]),
    ];

    for (final (title, specs) in pairs) {
      testWidgets('$title: 0 dialogs & 0 uploads without a change; 1 upload on change', (
        t,
      ) async {
        final cloud = AccountCloud();
        final devices = [
          for (final (name, p) in specs) Device(name, p, cloud, packages: base),
        ];
        cloud.put({...devices.first.profile, 'settings': <String, dynamic>{}});

        final quiet = await runSixRounds(t, cloud, devices);
        expect(quiet.steadyPopups, 0, reason: '$title steady popups');
        expect(quiet.steadyUploads, 0, reason: '$title steady uploads');

        // One shared own change on device 0 -> 1 upload, 1 dialog on each other device.
        final changeRes = await devices.first.open(
          t,
          action: (c) async {
            await c.saveUi(colorScheme: UiColorSchemeDto.dark);
          },
        );
        expect(changeRes.popup, isFalse);
        expect(changeRes.uploads, 1);

        for (final other in devices.skip(1)) {
          final r = await other.open(t);
          expect(r.popup, isTrue, reason: '${other.name} should see dark color_scheme');
          expect(r.uploads, 0);
          expect(other.colorScheme, UiColorSchemeDto.dark);
        }

        // Next 2 rounds are completely quiet again.
        for (var round = 0; round < 2; round++) {
          for (final d in devices) {
            final r = await d.open(t);
            expect(r.popup, isFalse);
            expect(r.uploads, 0);
          }
        }
      });
    }
  });

  group('platform-specific changes never nag other platforms and survive uploads', () {
    testWidgets('Windows show_tray_mode_indicator, Android mnemonic_hints, Mac switcher_hotkey & max_width reset', (
      t,
    ) async {
      final cloud = AccountCloud();
      final winD = Device('win', win, cloud, packages: base);
      final macD = Device('mac', mac, cloud, packages: base);
      final andD = Device('and', and, cloud, packages: base);
      final iosD = Device('ios', ios, cloud, packages: base);
      final all = [winD, macD, andD, iosD];
      cloud.put({...winD.profile, 'settings': <String, dynamic>{}});
      await runSixRounds(t, cloud, all);

      // 1. Windows toggles show_tray_mode_indicator -> 1 upload, 0 dialogs elsewhere.
      final rWin = await winD.open(
        t,
        action: (c) => c.saveShowTrayModeIndicator(false),
      );
      expect(rWin.uploads, 1);
      for (final other in [macD, andD, iosD]) {
        final r = await other.open(t);
        expect(r.popup, isFalse, reason: '${other.name} cannot take tray indicator');
        expect(r.uploads, 0);
      }

      // 2. Android toggles mnemonic_hints_enabled -> 1 upload, iOS gets dialog, desktops get 0.
      final rAnd = await andD.open(
        t,
        action: (c) async {
          await c.saveAndroid({'mnemonicHintsEnabled': true});
        },
      );
      expect(rAnd.uploads, 1);
      expect((cloud.profile!['settings'] as Map)['ime_ui']['show_tray_mode_indicator'], isFalse,
          reason: 'Android upload must preserve Windows tray indicator');
      expect((await winD.open(t)).popup, isFalse);
      expect((await macD.open(t)).popup, isFalse);
      final rIos = await iosD.open(t);
      expect(rIos.popup, isTrue);
      expect(rIos.uploads, 0);
      expect(iosD.androidInput!.mnemonicHintsEnabled, isTrue);

      // 3. Mac sets desktop_switcher_hotkey and candidate_panel_max_width -> Windows sees dialog, phones do not.
      final rMac = await macD.open(
        t,
        action: (c) async {
          await c.saveDesktopSwitcherHotkey('Control+grave');
          await c.saveCandidatePanelMaxWidth(640);
        },
      );
      expect(rMac.uploads, 1);
      expect((cloud.profile!['settings'] as Map)['android']['mnemonic_hints_enabled'], isTrue,
          reason: 'Mac upload must preserve Android settings');
      expect((cloud.profile!['settings'] as Map)['ime_ui']['show_tray_mode_indicator'], isFalse,
          reason: 'Mac upload must preserve Windows tray indicator');
      final rWin2 = await winD.open(t);
      expect(rWin2.popup, isTrue);
      expect(rWin2.uploads, 0);
      expect(winD.desktopSwitcherHotkey, 'Control+grave');
      expect(winD.candidatePanelMaxWidth, 640.0);
      expect((await andD.open(t)).popup, isFalse);
      expect((await iosD.open(t)).popup, isFalse);

      // 4. Mac resets candidate_panel_max_width to null -> travels through Android upload to Windows!
      final rMacReset = await macD.open(
        t,
        action: (c) => c.saveCandidatePanelMaxWidth(null),
      );
      expect(rMacReset.uploads, 1);
      final rAndUnrelated = await andD.open(
        t,
        action: (c) => c.saveAndroid({'hapticsEnabled': false}),
      );
      expect(rAndUnrelated.popup, isFalse);
      expect(rAndUnrelated.uploads, 1);
      final cloudUi = (cloud.profile!['settings'] as Map)['ime_ui'] as Map;
      expect(cloudUi.containsKey('candidate_panel_max_width'), isTrue);
      expect(cloudUi['candidate_panel_max_width'], isNull);
      final rWin3 = await winD.open(t);
      expect(rWin3.popup, isTrue);
      expect(winD.candidatePanelMaxWidth, isNull);
    });
  });

  group('edge cases that previously looped are quiet', () {
    testWidgets('other package version, unuploaded local package, extra official package, refused active scheme', (
      t,
    ) async {
      final scenarios = <(String, List<Device> Function(AccountCloud))>[
        (
          'other scheme version',
          (c) => [
            Device('A', mac, c, packages: base),
            Device('B', mac, c, packages: [pkg('keytao', '2')]),
          ],
        ),
        (
          'unuploaded local package',
          (c) => [
            Device('A', mac, c, packages: base),
            Device('B', mac, c, packages: [...base, pkg('local-x', '1', 'local')]),
          ],
        ),
        (
          'extra official package',
          (c) => [
            Device('A', mac, c, packages: base),
            Device('B', mac, c, packages: [...base, pkg('xmjd', '1')]),
          ],
        ),
        (
          'other active scheme kept local',
          (c) => [
            Device('A', mac, c, packages: [...base, pkg('xmjd', '1')], active: 'keytao'),
            Device('B', mac, c, packages: [...base, pkg('xmjd', '1')], active: 'xmjd'),
          ],
        ),
        (
          'mix of Windows + Android + Mac with all four',
          (c) => [
            Device('win', win, c, packages: [...base, pkg('xmjd', '1')], active: 'xmjd'),
            Device(
              'and',
              and,
              c,
              packages: [pkg('keytao', '2'), pkg('local-own', '1', 'local')],
              active: 'keytao',
            ),
            Device('mac', mac, c, packages: [...base, pkg('txjx', '1')], active: 'keytao'),
          ],
        ),
      ];

      for (final (title, make) in scenarios) {
        final cloud = AccountCloud();
        final devices = make(cloud);
        cloud.put({...devices.first.profile, 'settings': <String, dynamic>{}});
        final quiet = await runSixRounds(t, cloud, devices);
        expect(quiet.steadyPopups, 0, reason: '$title steady popups');
        expect(quiet.steadyUploads, 0, reason: '$title steady uploads');
      }
    });

    testWidgets('always refused: at most 1 dialog per device, 0 uploads; later different change asks again', (
      t,
    ) async {
      final cloud = AccountCloud();
      final winD = Device('win', win, cloud, packages: base);
      final andD = Device('and', and, cloud, packages: [pkg('keytao', '2')]);
      cloud.put({
        ...winD.profile,
        'settings': {
          'ime_ui': {'color_scheme': 'dark'},
        },
      });
      final quiet = await runSixRounds(t, cloud, [winD, andD], accept: false);
      expect(winD.popups, 1);
      expect(andD.popups, 1);
      expect(quiet.steadyPopups, 0);
      expect(quiet.steadyUploads, 0);
      expect(cloud.uploads, 1, reason: 'only initial seed, 0 uploads from refusals');

      // A newer cloud timestamp carrying only an unrelated Android change still has
      // the refused dark color_scheme -> Windows must NOT be asked again (seen profile).
      cloud.put({
        ...winD.profile,
        'settings': {
          'android': {'haptics_enabled': false},
          'ime_ui': {'color_scheme': 'dark'},
        },
      });
      final rWinNewerSameRefused = await winD.open(t, accept: false);
      expect(rWinNewerSameRefused.popup, isFalse);
      expect(rWinNewerSameRefused.uploads, 0);

      // A later different change on another device asks again.
      cloud.put({
        ...winD.profile,
        'settings': {
          'ime_ui': {'color_scheme': 'light'},
        },
      });
      final rWin = await winD.open(t, accept: false);
      expect(rWin.popup, isTrue);
      expect(rWin.uploads, 0);
      final rWinAgain = await winD.open(t, accept: false);
      expect(rWinAgain.popup, isFalse);
      expect(rWinAgain.uploads, 0);
    });

    testWidgets('cloud written by an old App (3.0.4) without theme_adjustments', (
      t,
    ) async {
      final cloud = AccountCloud();
      final macD = Device('mac', mac, cloud, packages: base);
      // Already chose keytao.blank -> old cloud theme must be ignored.
      macD.activeTheme = 'keytao.blank';
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': base,
        'settings': {
          'download_source': 'gitee',
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'color_scheme': 'auto',
          },
        },
      });
      final quiet = await runSixRounds(t, cloud, [macD]);
      expect(macD.popups, 0);
      expect(quiet.steadyUploads, 0);
      expect(macD.activeTheme, 'keytao.blank');
    });

    testWidgets('upgrade without seen profile, logout/login, and sync off/on perform 0 dialogs & 0 uploads', (
      t,
    ) async {
      final cloud = AccountCloud();
      final macD = Device('mac', mac, cloud, packages: base);
      // Simulate upgrade from alpha.2: lastSyncAt matches cloud, lastCloudProfile is null,
      // saved settings lack candidate_panel_max_width and desktop_switcher_hotkey.
      final seed = {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': base,
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_mode': 'ascii',
          'desktop_english_switch_key': 'shift',
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
            'embedded_composition': true,
            'hide_candidate_panel': true,
          },
        },
      };
      macD.sync.settings = Map<String, dynamic>.from(seed['settings'] as Map);
      macD.sync.lastSyncAt = cloud.put(seed);
      macD.sync.lastCloudProfile = null;

      // Upgrade start: 0 popups, 0 uploads, backfills lastCloudProfile.
      final up = await macD.open(t);
      expect(up.popup, isFalse);
      expect(up.uploads, 0);
      expect(macD.sync.lastCloudProfile, isNotNull);

      // Logout and login again: 0 popups, 0 uploads.
      macD.sync.switchAccount(null);
      macD.sync.switchAccount(1);
      final relogin = await macD.open(t);
      expect(relogin.popup, isFalse);
      expect(relogin.uploads, 0);

      // Switch sync off and back on: 0 popups, 0 uploads.
      final toggle = await macD.open(
        t,
        action: (c) async {
          expect(await c.setFollowAccountSync(false), isTrue);
          expect(await c.setFollowAccountSync(true), isTrue);
        },
      );
      expect(toggle.popup, isFalse);
      expect(toggle.uploads, 0);
    });
  });

  group('App left open while another device changes', () {
    for (final accept in [true, false]) {
      testWidgets(
        'A changes theme while B stays open then changes cornerRadius (accept=$accept)',
        (t) async {
          final cloud = AccountCloud();
          final a = Device('A', mac, cloud, packages: base);
          final b = Device('B', mac, cloud, packages: base);
          cloud.put({...a.profile, 'settings': <String, dynamic>{}});
          await runSixRounds(t, cloud, [a, b]);

          // Keep B open.
          RustLib.initMock(api: b);
          final cb = b.createController();
          var uploadsAfterA = 0;
          try {
            await cb.readStateForTest();
            await cb.loadSchemeSyncState();
            await cb.reloadAccountSession();
            await t.pump(const Duration(seconds: 2));
            expect(cb.pendingCloudProfile, isNull);

            // Meanwhile A changes theme to keytao.macos and uploads.
            final other = jsonDecode(jsonEncode(cloud.profile)) as Map<String, dynamic>;
            final otherSettings =
                Map<String, dynamic>.from(other['settings'] as Map? ?? const {});
            final otherUi =
                Map<String, dynamic>.from(otherSettings['ime_ui'] as Map? ?? const {});
            otherUi['theme_id'] = 'keytao.macos';
            otherUi['theme_adjustments'] = <String, dynamic>{};
            otherSettings['ime_ui'] = otherUi;
            other['settings'] = otherSettings;
            a.activeTheme = 'keytao.macos';
            a.sync.lastSyncAt = cloud.put(other);
            a.sync.lastCloudProfile = other;
            uploadsAfterA = cloud.uploads;

            // B now changes only cornerRadius -> auto-upload fetches first, sees A's news!
            expect(await cb.setThemeAdjustment('cornerRadius', 9), isTrue);
            await t.pump(const Duration(seconds: 3));
            await t.pump(const Duration(seconds: 3));

            expect(cb.pendingCloudProfile, isNotNull, reason: 'B must see the dialog');
            expect(cloud.uploads, uploadsAfterA, reason: 'B must NOT overwrite A silently');
            expect(
              (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
              'keytao.macos',
              reason: 'A theme must survive in cloud',
            );
            expect(b.sync.profileDirty, isTrue, reason: 'B own change stays dirty');

            if (accept) {
              expect(await cb.applyCloudProfile(), isTrue);
              await t.pump(const Duration(seconds: 3));
              await t.pump(const Duration(seconds: 3));
              expect(b.activeTheme, 'keytao.macos');
              // Rule 5: B was dirty before accept so auto-upload runs, keeping A's accepted theme.
              expect(cloud.uploads, uploadsAfterA + 1);
              expect(
                (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
                'keytao.macos',
              );
            } else {
              cb.dismissCloudProfileOffer();
              await t.pump(const Duration(seconds: 3));
              await t.pump(const Duration(seconds: 3));
              // B explicitly refused while having a waiting own change -> uploads once.
              expect(cloud.uploads, uploadsAfterA + 1);
              expect(b.activeAdjustment.cornerRadius, 9.0);
            }
          } finally {
            cb.dispose();
            RustLib.dispose();
          }

          if (accept) {
            final ra = await a.open(t);
            expect(ra.popup, isFalse);
            expect(a.activeTheme, 'keytao.macos');
          }
        },
      );
    }

    testWidgets('Android changes android leaf while Mac stays open then changes cornerRadius -> 0 dialogs, both survive', (
      t,
    ) async {
      final cloud = AccountCloud();
      final macD = Device('mac', mac, cloud, packages: base);
      final andD = Device('and', and, cloud, packages: base);
      cloud.put({...macD.profile, 'settings': <String, dynamic>{}});
      await runSixRounds(t, cloud, [macD, andD]);

      // Keep Mac open.
      RustLib.initMock(api: macD);
      final cMac = macD.createController();
      await cMac.readStateForTest();
      await cMac.loadSchemeSyncState();
      await cMac.reloadAccountSession();
      await t.pump(const Duration(seconds: 2));

      // Android changes haptics_enabled and uploads.
      final next = jsonDecode(jsonEncode(cloud.profile)) as Map<String, dynamic>;
      final nextSettings =
          Map<String, dynamic>.from(next['settings'] as Map? ?? const {});
      nextSettings['android'] = {'haptics_enabled': false};
      next['settings'] = nextSettings;
      cloud.put(next);
      final uploadsAfterAnd = cloud.uploads;

      // Mac changes cornerRadius -> auto-upload fetches, sees no Mac news, acks Android's profile,
      // and uploads BOTH cornerRadius AND Android's haptics_enabled!
      expect(await cMac.setThemeAdjustment('cornerRadius', 11), isTrue);
      await t.pump(const Duration(seconds: 3));
      await t.pump(const Duration(seconds: 3));

      expect(cMac.pendingCloudProfile, isNull);
      expect(cloud.uploads, uploadsAfterAnd + 1);
      final cloudSettings = cloud.profile!['settings'] as Map;
      expect(cloudSettings['ime_ui']['theme_adjustments']['cornerRadius'], 11.0);
      expect(cloudSettings['android']['haptics_enabled'], isFalse);

      cMac.dispose();
      RustLib.dispose();
    });
  });

  testWidgets('change outside the App (tray color_scheme) uploads once at next start', (
    t,
  ) async {
    final cloud = AccountCloud();
    final macA = Device('A', mac, cloud, packages: base);
    final macB = Device('B', mac, cloud, packages: base);
    cloud.put({...macA.profile, 'settings': <String, dynamic>{}});
    await runSixRounds(t, cloud, [macA, macB]);

    // Ensure steady state: A has full snapshot and seen profile.
    expect(macA.sync.lastCloudProfile, isNotNull);
    expect(macA.sync.profileDirty, isFalse);

    // Tray menu changes color_scheme outside the App while App is closed.
    macA.colorScheme = UiColorSchemeDto.dark;

    // Next start on A: hydrating write detects the external change -> uploaded once!
    final r1 = await macA.open(t);
    expect(r1.popup, isFalse);
    expect(r1.uploads, 1);
    expect((cloud.profile!['settings'] as Map)['ime_ui']['color_scheme'], 'dark');

    // Another start on A without changes -> 0 uploads.
    final r2 = await macA.open(t);
    expect(r2.popup, isFalse);
    expect(r2.uploads, 0);

    // B sees the dialog and receives dark color_scheme.
    final rB = await macB.open(t);
    expect(rB.popup, isTrue);
    expect(rB.uploads, 0);
    expect(macB.colorScheme, UiColorSchemeDto.dark);
  });

  testWidgets('applying a partial phone profile writes full desktop snapshot so next start has 0 uploads', (
    t,
  ) async {
    final cloud = AccountCloud();
    final macD = Device('mac', mac, cloud, packages: base);
    // Cloud written by Android only (no desktop_* or desktop ime_ui keys).
    cloud.put({
      'version': 1,
      'active_scheme': 'keytao',
      'packages': base,
      'settings': {
        'selected_scheme': 'keytao',
        'android': {'haptics_enabled': false},
        'ime_ui': {'color_scheme': 'dark'},
      },
    });
    final r1 = await macD.open(t, accept: true);
    expect(r1.popup, isTrue);
    expect(r1.applied, isTrue);
    expect(r1.uploads, 0);
    expect(macD.colorScheme, UiColorSchemeDto.dark);

    // Next start on Mac with no changes must NOT upload (post-apply wrote Mac's full snapshot).
    final r2 = await macD.open(t);
    expect(r2.popup, isFalse);
    expect(r2.uploads, 0);
  });

  group('Amendment 2: kept different on purpose across all platform pairs', () {
    bool isPhone(BridgePlatform p) =>
        p == BridgePlatform.android || p == BridgePlatform.ios;

    bool canTakePlatformChange(BridgePlatform sender, BridgePlatform receiver) {
      if (isPhone(sender)) return isPhone(receiver);
      return !isPhone(receiver);
    }

    Future<void> makePlatformOwnChange(
      Device d,
      AppController c,
      int day,
    ) async {
      if (isPhone(d.platform)) {
        await c.saveAndroid({'numberRowEnabled': day.isEven});
      } else {
        await c.saveUi(hideCandidatePanel: day.isOdd);
      }
    }

    final allPairs = <(String, BridgePlatform, BridgePlatform)>[
      ('Mac + Mac', mac, mac),
      ('Mac + Windows', mac, win),
      ('Mac + Linux', mac, lin),
      ('Mac + Android', mac, and),
      ('Mac + iPhone', mac, ios),
      ('Windows + Linux', win, lin),
      ('Windows + Android', win, and),
      ('Windows + iPhone', win, ios),
      ('Linux + Android', lin, and),
      ('Linux + iPhone', lin, ios),
      ('Android + iPhone', and, ios),
    ];

    final diffModes = <String>[
      'scheme',
      'theme',
      'hidden_schemes',
      'refused_package',
      'all',
    ];

    for (final (pairName, pA, pB) in allPairs) {
      testWidgets(
        '$pairName: kept different (scheme/theme/hidden/refused pkg/all) over 6 days',
        (t) async {
          for (final mode in diffModes) {
            final diffScheme = mode == 'scheme' || mode == 'all';
            final diffTheme = mode == 'theme' || mode == 'all';
            final diffHidden = mode == 'hidden_schemes' || mode == 'all';
            final diffPkg = mode == 'refused_package' || mode == 'all';

            final cloud = AccountCloud();
            final pkgsA = [
              pkg('keytao', '1'),
              pkg('xmjd', '1'),
              if (diffPkg) pkg('txjx', '1'),
            ];
            final pkgsB = [pkg('keytao', '1'), pkg('xmjd', '1')];
            final a = Device('A', pA, cloud, packages: pkgsA, active: 'keytao')
              ..activeTheme = 'keytao.blank';
            final b = Device(
              'B',
              pB,
              cloud,
              packages: pkgsB,
              active: diffScheme ? 'xmjd' : 'keytao',
            )..activeTheme = diffTheme ? 'keytao.macos' : 'keytao.blank';
            if (diffHidden) {
              a.sync.settings['hidden_schemes'] = ['rime_ice'];
              b.sync.settings['hidden_schemes'] = ['rime_mint'];
            }

            // Seed cloud with A's full state (including scheme, theme, hidden, txjx)
            // so the cloud knows all shared parts; B refuses initial offer if non-scheme diff,
            // or accepts and keeps active scheme if only scheme differs.
            cloud.put({
              'version': 1,
              'active_scheme': 'keytao',
              'packages': pkgsA,
              'settings': {
                'selected_scheme': 'keytao',
                if (diffHidden) 'hidden_schemes': ['rime_ice'],
                'ime_ui': {
                  'theme_id': 'keytao.blank',
                  'theme_adjustments': <String, dynamic>{},
                  'color_scheme': 'auto',
                  if (!isPhone(pA)) ...{
                    'embedded_composition': true,
                    'hide_candidate_panel': true,
                    'candidate_panel_max_width': null,
                  },
                  if (pA == win) 'show_tray_mode_indicator': true,
                },
                if (!isPhone(pA)) ...{
                  'desktop_english_mode': 'ascii',
                  'desktop_english_switch_key': 'shift',
                  'desktop_switcher_hotkey': 'F4',
                },
                if (isPhone(pA)) 'android': {'number_row_enabled': false},
              },
            });
            // Align both devices (B keeps its differences by refusing initial offer
            // when theme/hidden/pkg differ, or keeping active scheme in 启用 dialog).
            final initAcceptB = !diffTheme && !diffHidden && !diffPkg;
            await a.open(t, accept: true);
            await b.open(t, accept: initAcceptB);
            // If platforms differ, let B's never-known platform settings land once if needed.
            if (isPhone(pA) != isPhone(pB)) {
              await b.open(t, accept: true, action: (c) => makePlatformOwnChange(b, c, 99));
              await a.open(t, accept: true);
            }

            // 6 days of small own changes on both sides (platform-specific + shared).
            for (var day = 0; day < 6; day++) {
              final doShared = day.isOdd;
              final nextColor = day % 4 == 1
                  ? UiColorSchemeDto.dark
                  : UiColorSchemeDto.light;

              // A makes an own change.
              final ra = await a.open(
                t,
                accept: true,
                action: (c) async {
                  if (doShared) {
                    await c.saveUi(colorScheme: nextColor);
                  } else {
                    await makePlatformOwnChange(a, c, day);
                  }
                },
              );
              expect(ra.error, isNull, reason: '$pairName/$mode day $day A');
              expect(ra.dialogs, 0, reason: '$pairName/$mode day $day A open');
              expect(ra.uploads, 1, reason: '$pairName/$mode day $day A up');

              // B opens and accepts any offer (keeping local active scheme if ever asked).
              final bCanTake = doShared || canTakePlatformChange(pA, pB);
              final rb = await b.open(
                t,
                accept: true,
                action: (c) async {
                  if (!doShared) {
                    await makePlatformOwnChange(b, c, day + 1);
                  }
                },
              );
              expect(rb.error, isNull, reason: '$pairName/$mode day $day B');
              expect(
                rb.dialogs,
                bCanTake ? 1 : 0,
                reason: '$pairName/$mode day $day B dialogs (activePrompt=${rb.activePrompt})',
              );
              expect(rb.activePrompt, isFalse, reason: '$pairName/$mode day $day 启用 must NOT ask again');

              // A opens to handle B's own change (if B made one).
              if (!doShared) {
                final aCanTake = canTakePlatformChange(pB, pA);
                final ra2 = await a.open(t, accept: true);
                expect(
                  ra2.dialogs,
                  aCanTake ? 1 : 0,
                  reason: '$pairName/$mode day $day A after B',
                );
                expect(ra2.activePrompt, isFalse);
              }

              // Verify every kept difference is preserved on A, B, and in cloud!
              expect(a.profile['active_scheme'], 'keytao', reason: '$pairName/$mode A active');
              expect(
                b.profile['active_scheme'],
                diffScheme ? 'xmjd' : 'keytao',
                reason: '$pairName/$mode B active',
              );
              expect(cloud.profile!['active_scheme'], 'keytao', reason: '$pairName/$mode cloud active');
              expect(a.activeTheme, 'keytao.blank', reason: '$pairName/$mode A theme');
              expect(
                b.activeTheme,
                diffTheme ? 'keytao.macos' : 'keytao.blank',
                reason: '$pairName/$mode B theme',
              );
              expect(
                (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
                'keytao.blank',
                reason: '$pairName/$mode cloud theme',
              );
              if (diffHidden) {
                expect(a.sync.settings['hidden_schemes'], ['rime_ice']);
                expect(b.sync.settings['hidden_schemes'], ['rime_mint']);
                expect((cloud.profile!['settings'] as Map)['hidden_schemes'], ['rime_ice']);
              }
              if (diffPkg) {
                final bKeys = (b.profile['packages'] as List).map((e) => e['scheme_key']).toSet();
                final cloudKeys =
                    (cloud.profile!['packages'] as List).map((e) => e['scheme_key']).toSet();
                expect(bKeys.contains('txjx'), isFalse, reason: '$pairName/$mode refused pkg stayed off B');
                expect(cloudKeys.contains('txjx'), isTrue, reason: '$pairName/$mode pkg stayed in cloud');
              }
            }
          }
        },
      );
    }

    testWidgets('Fault 2 proof: accepting color_scheme keeps refused theme, refused pkg, active scheme, and waiting own change', (
      t,
    ) async {
      final cloud = AccountCloud();
      final a = Device(
        'A',
        mac,
        cloud,
        packages: [pkg('keytao', '1'), pkg('xmjd', '1'), pkg('txjx', '1')],
        active: 'xmjd',
      )..activeTheme = 'keytao.macos';
      final b = Device(
        'B',
        mac,
        cloud,
        packages: [pkg('keytao', '1'), pkg('xmjd', '1')],
        active: 'keytao',
      )..activeTheme = 'keytao.blank';
      cloud.put({
        'version': 1,
        'active_scheme': 'xmjd',
        'packages': a.profile['packages'],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'theme_adjustments': <String, dynamic>{},
            'color_scheme': 'auto',
            'embedded_composition': true,
            'hide_candidate_panel': true,
            'candidate_panel_max_width': null,
          },
          'desktop_english_mode': 'ascii',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
        },
      });
      await a.open(t, accept: true);
      // B refuses A's theme, active scheme xmjd, and package txjx.
      final rRefuse = await b.open(t, accept: false);
      expect(rRefuse.popup, isTrue);

      // Keep B open, make an unsent own change on B while A changes only color_scheme.
      RustLib.initMock(api: b);
      final cb = b.createController();
      try {
        await cb.readStateForTest();
        await cb.loadSchemeSyncState();
        await cb.reloadAccountSession();
        await t.pump(const Duration(seconds: 2));

        // A uploads ONLY color_scheme = dark.
        final next = jsonDecode(jsonEncode(cloud.profile)) as Map<String, dynamic>;
        (next['settings'] as Map)['ime_ui']['color_scheme'] = 'dark';
        cloud.put(next);

        // B changes hideCandidatePanel = false (auto-upload fetches and shows dialog).
        await cb.saveUi(hideCandidatePanel: false);
        await t.pump(const Duration(seconds: 3));
        await t.pump(const Duration(seconds: 3));
        expect(cb.pendingCloudProfile, isNotNull);

        // B accepts A's offer!
        expect(await cb.applyCloudProfile(), isTrue);
        expect(cb.pendingCloudActiveScheme, isNull, reason: '启用 must NOT be asked again');
        await t.pump(const Duration(seconds: 3));
        await t.pump(const Duration(seconds: 3));

        // B received dark color_scheme, kept theme blank, kept active keytao, did NOT install txjx,
        // and B's own change hideCandidatePanel=false survived on B and reached the cloud!
        expect(b.colorScheme, UiColorSchemeDto.dark);
        expect(b.activeTheme, 'keytao.blank');
        expect(b.profile['active_scheme'], 'keytao');
        expect(
          (b.profile['packages'] as List).any((p) => p['scheme_key'] == 'txjx'),
          isFalse,
        );
        expect(b.hideCandidatePanel, isFalse);
        expect(
          (cloud.profile!['settings'] as Map)['ime_ui']['hide_candidate_panel'],
          isFalse,
        );
        expect(
          (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
          'keytao.macos',
        );
        expect(cloud.profile!['active_scheme'], 'xmjd');
        expect(
          (cloud.profile!['packages'] as List).any((p) => p['scheme_key'] == 'txjx'),
          isTrue,
        );
      } finally {
        cb.dispose();
        RustLib.dispose();
      }
    });
  });

  group('Amendment 2: Mac cloud + customised phone -> second phone gets all settings', () {
    for (final acceptFirst in [true, false]) {
      testWidgets('customised phone (accept=$acceptFirst) changes one setting -> second phone gets all', (
        t,
      ) async {
        final cloud = AccountCloud();
        final macD = Device('mac', mac, cloud, packages: base)
          ..activeTheme = 'keytao.macos'
          ..colorScheme = UiColorSchemeDto.dark
          ..desktopEnglishMode = EnglishModeDto.schema;
        // Mac writes cloud (no android keys at all).
        cloud.put({
          'version': 1,
          'active_scheme': 'keytao',
          'packages': base,
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_mode': 'schema',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.macos',
              'theme_adjustments': <String, dynamic>{},
              'color_scheme': 'dark',
              'embedded_composition': true,
              'hide_candidate_panel': true,
              'candidate_panel_max_width': null,
            },
          },
        });
        await macD.open(t);

        // Customised phone 1 logs in.
        final phone1 = Device('phone1', and, cloud, packages: base)
          ..androidInput = const AndroidImeInputSettingsDto(
            hapticsEnabled: false,
            hapticIntensity: 77,
            enterKeyBehavior: 'newline',
            keyPreviewEnabled: true,
            longPressDelayMs: 420,
            keyboardHeightScale: 112,
            deleteSpeed: 'fast',
            englishMode: 'ascii',
            backspaceGestureMode: 'selectThenDelete',
            keyboardHeightDp: 260,
            candidateBarHeightDp: 60,
            swipeThresholdDp: 48.0,
            keySoundEnabled: true,
            keySoundVolume: 65,
            keyHintVisible: false,
            mnemonicHintsEnabled: true,
            flickKeysEnabled: false,
            numberRowEnabled: true,
            candidateFontScale: 1.2,
            doubleSpacePeriodEnabled: false,
            embeddedComposition: false,
            symbolAutoReturn: true,
            phrases: ['自定义'],
            clipboardHistoryEnabled: false,
            clipboardHistoryLimit: 80,
            clipboardSuggestionEnabled: false,
            clipboardSuggestionTimeoutSec: 60,
            clipboardReturnAfterPaste: false,
            clipboardHideSensitive: false,
            floatingPortraitEnabled: true,
            floatingPortraitScale: 90,
            floatingLandscapeEnabled: false,
            floatingLandscapeScale: 60,
            message: '',
          );

        final r1 = await phone1.open(
          t,
          accept: acceptFirst,
          action: (c) async {
            await c.saveAndroid({'keyPreviewEnabled': false});
          },
        );
        expect(r1.popup, isTrue);
        expect(r1.uploads, 1);

        // Mac's desktop settings survived in the cloud.
        expect((cloud.profile!['settings'] as Map)['desktop_english_mode'], 'schema');
        // Second, new phone logs in and accepts: gets ALL customised settings of phone 1.
        final phone2 = Device('phone2', and, cloud, packages: base);
        final r2 = await phone2.open(t, accept: true);
        expect(r2.popup, isTrue);
        expect(r2.applied, isTrue);
        final a2 = phone2.androidInput!;
        expect(a2.keyPreviewEnabled, isFalse);
        expect(a2.hapticsEnabled, isFalse);
        expect(a2.hapticIntensity, 77);
        expect(a2.numberRowEnabled, isTrue);
        expect(a2.mnemonicHintsEnabled, isTrue);
        expect(a2.swipeThresholdDp, 48.0);
        expect(a2.deleteSpeed, 'fast');
        expect(a2.candidateFontScale, 1.2);
        expect(a2.phrases, ['自定义']);
        expect(a2.clipboardHistoryLimit, 80);
      });
    }
  });

  group('Amendment 2: unsent own change when offer arrives (accept and refuse)', () {
    for (final accept in [true, false]) {
      testWidgets('B has own unsent change when offer arrives (accept=$accept) -> survives and reaches cloud', (
        t,
      ) async {
        final cloud = AccountCloud();
        final a = Device('A', mac, cloud, packages: base);
        final b = Device('B', mac, cloud, packages: base);
        cloud.put({
          'version': 1,
          'active_scheme': 'keytao',
          'packages': base,
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_mode': 'ascii',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'theme_adjustments': <String, dynamic>{},
              'color_scheme': 'auto',
              'embedded_composition': true,
              'hide_candidate_panel': true,
              'candidate_panel_max_width': null,
            },
          },
        });
        await a.open(t);
        await b.open(t);

        // B stays open, A changes color_scheme = dark and uploads.
        RustLib.initMock(api: b);
        final cb = b.createController();
        try {
          await cb.readStateForTest();
          await cb.loadSchemeSyncState();
          await cb.reloadAccountSession();
          await t.pump(const Duration(seconds: 2));

          final next = jsonDecode(jsonEncode(cloud.profile)) as Map<String, dynamic>;
          (next['settings'] as Map)['ime_ui']['color_scheme'] = 'dark';
          cloud.put(next);

          // B makes own change to a different part: hideCandidatePanel = false.
          await cb.saveUi(hideCandidatePanel: false);
          await t.pump(const Duration(seconds: 3));
          await t.pump(const Duration(seconds: 3));
          expect(cb.pendingCloudProfile, isNotNull);

          if (accept) {
            expect(await cb.applyCloudProfile(), isTrue);
          } else {
            cb.dismissCloudProfileOffer();
          }
          await t.pump(const Duration(seconds: 3));
          await t.pump(const Duration(seconds: 3));

          expect(b.hideCandidatePanel, isFalse);
          expect(
            b.colorScheme,
            accept ? UiColorSchemeDto.dark : UiColorSchemeDto.auto,
          );
          final cloudUi = (cloud.profile!['settings'] as Map)['ime_ui'] as Map;
          expect(cloudUi['hide_candidate_panel'], isFalse);
          expect(cloudUi['color_scheme'], 'dark');
        } finally {
          cb.dispose();
          RustLib.dispose();
        }

        // A opens next -> gets B's hide_candidate_panel=false without losing dark color_scheme!
        final ra = await a.open(t, accept: true);
        expect(ra.dialogs, 1);
        expect(a.hideCandidatePanel, isFalse);
        expect(a.colorScheme, UiColorSchemeDto.dark);
      });
    }
  });

  group('Amendment 2: manual buttons are whole (Rule 6)', () {
    testWidgets('fetchCloudProfile applies full cloud profile and uploadSchemeProfile drops base even across failure', (
      t,
    ) async {
      final cloud = AccountCloud();
      final a = Device(
        'A',
        mac,
        cloud,
        packages: [pkg('keytao', '1'), pkg('txjx', '1')],
        active: 'keytao',
      )..activeTheme = 'keytao.macos';
      final b = Device('B', mac, cloud, packages: [pkg('keytao', '1')], active: 'keytao')
        ..activeTheme = 'keytao.blank';
      cloud.put({
        'version': 1,
        'active_scheme': 'txjx',
        'packages': [pkg('keytao', '1'), pkg('txjx', '1')],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'theme_adjustments': <String, dynamic>{},
            'color_scheme': 'dark',
            'embedded_composition': true,
            'hide_candidate_panel': true,
            'candidate_panel_max_width': null,
          },
          'desktop_english_mode': 'ascii',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
        },
      });
      await a.open(t);
      // B refuses automatic offer first.
      final rRefuse = await b.open(t, accept: false);
      expect(rRefuse.popup, isTrue);
      expect(b.activeTheme, 'keytao.blank');
      expect((b.profile['packages'] as List).length, 1);

      // Manual 「从云端下载」 (fetchCloudProfile) applies the WHOLE cloud profile!
      b.sync.settings['hidden_schemes'] = ['txjx'];
      RustLib.initMock(api: b);
      final cb = b.createController();
      try {
        await cb.readStateForTest();
        await cb.loadSchemeSyncState();
        await cb.reloadAccountSession();
        await t.pump(const Duration(seconds: 2));
        expect(cb.pendingCloudProfile, isNull);

        expect(await cb.fetchCloudProfile(), isTrue);
        expect(cb.pendingCloudProfile, isNotNull);
        expect(await cb.applyCloudProfile(), isTrue);
        expect(b.activeTheme, 'keytao.macos');
        expect(b.colorScheme, UiColorSchemeDto.dark);
        expect(b.sync.settings['hidden_schemes'] ?? const [], isEmpty);
        expect(cb.pendingCloudActiveScheme, 'txjx');
        expect(
          (b.profile['packages'] as List).any((p) => p['scheme_key'] == 'txjx'),
          isTrue,
        );
        cb.dismissCloudActiveScheme();
      } finally {
        cb.dispose();
        RustLib.dispose();
      }

      // Now B keeps blank theme differently by refusing A's macos, then clicks 「上传配置」 with a failure first!
      b.activeTheme = 'keytao.blank';
      b.sync.settings['ime_ui'] = {
        'theme_id': 'keytao.blank',
        'theme_adjustments': <String, dynamic>{},
        'color_scheme': 'dark',
        'embedded_composition': true,
        'hide_candidate_panel': true,
        'candidate_panel_max_width': null,
      };
      // Re-establish base with blank while seen has macos.
      b.sync.lastLocalProfile = {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': b.profile['packages'],
        'settings': b.sync.settings,
      };
      b.sync.profileDirty = false;

      RustLib.initMock(api: b);
      final cb2 = b.createController();
      try {
        await cb2.readStateForTest();
        await cb2.loadSchemeSyncState();
        await cb2.reloadAccountSession();
        await t.pump(const Duration(seconds: 2));

        // Fail first manual upload -> _upload_whole already persisted uploadWholeProfile=true & dirty=true (base kept).
        b.failNextUpload = true;
        expect(await cb2.uploadSchemeProfile(), isFalse);
        expect(b.sync.uploadWholeProfile, isTrue);
        expect(b.sync.lastLocalProfile, isNotNull);
        expect(b.sync.profileDirty, isTrue);

        // Next start retries automatically and sends FULL local profile (keytao.blank overwrites cloud)!
      } finally {
        cb2.dispose();
        RustLib.dispose();
      }
      final retry = await b.open(t);
      expect(retry.uploads, 1);
      expect(
        (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
        'keytao.blank',
        reason: 'failed manual upload must retry in full',
      );
    });
  });

  group('Amendment 2: seeded random simulation with independent oracle', () {
    // Independent oracle built solely from the four invariant sentences;
    // never calls parts(), mergeProfiles(), computeOffer(), or hasCloudProfileNews().
    final seeds = <(int, List<(String, BridgePlatform)>)>[
      (20261229, [('mac', mac), ('win', win), ('and', and)]),
      (20261230, [('lin', lin), ('win', win), ('ios', ios)]),
      (20261231, [('mac', mac), ('and', and), ('ios', ios)]),
    ];

    for (final (seed, specs) in seeds) {
      testWidgets('seed=$seed (3 devices, open & closed, packages & settings)', (
        t,
      ) async {
        final rng = Random(seed);
        final cloud = AccountCloud();
        final devices = [
          for (final (name, p) in specs)
            Device(name, p, cloud, packages: [pkg('keytao', '1')], active: 'keytao'),
        ];

        const allParts = <String>[
          'color_scheme',
          'selected_scheme',
          'hidden_schemes',
          'look',
          'desktop_switcher_hotkey',
          'hide_candidate_panel',
          'candidate_panel_max_width',
          'show_tray_mode_indicator',
          'number_row_enabled',
          'haptics_enabled',
          'pkg:xmjd',
          'pkg:txjx',
          'active_scheme',
        ];

        bool isPhone(BridgePlatform p) => p == and || p == ios;
        bool deviceCanTake(Device d, String part) => switch (part) {
          'color_scheme' ||
          'selected_scheme' ||
          'hidden_schemes' ||
          'look' ||
          'pkg:xmjd' ||
          'pkg:txjx' ||
          'active_scheme' => true,
          'desktop_switcher_hotkey' ||
          'hide_candidate_panel' ||
          'candidate_panel_max_width' => !isPhone(d.platform),
          'show_tray_mode_indicator' => d.platform == win,
          'number_row_enabled' || 'haptics_enabled' => isPhone(d.platform),
          _ => false,
        };

        Object? readCloudPart(String part) {
          final p = cloud.profile;
          if (p == null) return null;
          final s = p['settings'] as Map? ?? const {};
          final ui = s['ime_ui'] as Map? ?? const {};
          final a = s['android'] as Map? ?? const {};
          final pkgs = (p['packages'] as List? ?? const [])
              .map((e) => (e as Map)['scheme_key'] as String)
              .toSet();
          return switch (part) {
            'color_scheme' => ui['color_scheme'],
            'selected_scheme' => s['selected_scheme'],
            'hidden_schemes' =>
              jsonEncode((s['hidden_schemes'] as List? ?? const []).toList()..sort()),
            'look' => ui.containsKey('theme_id') || ui.containsKey('theme_adjustments')
                ? jsonEncode({
                    'theme_id': ui['theme_id'],
                    'theme_adjustments': ui['theme_adjustments'],
                  })
                : null,
            'desktop_switcher_hotkey' => s['desktop_switcher_hotkey'],
            'hide_candidate_panel' => ui['hide_candidate_panel'],
            'candidate_panel_max_width' =>
              ui.containsKey('candidate_panel_max_width')
                  ? (ui['candidate_panel_max_width'] ?? '__null__')
                  : null,
            'show_tray_mode_indicator' => ui['show_tray_mode_indicator'],
            'number_row_enabled' => a['number_row_enabled'],
            'haptics_enabled' => a['haptics_enabled'],
            'pkg:xmjd' => pkgs.contains('xmjd'),
            'pkg:txjx' => pkgs.contains('txjx'),
            'active_scheme' => p['active_scheme'],
            _ => null,
          };
        }

        Object? readDevicePart(Device d, String part) {
          final pkgs = (d.profile['packages'] as List)
              .map((e) => (e as Map)['scheme_key'] as String)
              .toSet();
          return switch (part) {
            'color_scheme' => d.colorScheme.name,
            'selected_scheme' => d.sync.settings['selected_scheme'] ?? 'keytao',
            'hidden_schemes' => jsonEncode(
              (d.sync.settings['hidden_schemes'] as List? ?? const []).toList()
                ..sort(),
            ),
            'look' => jsonEncode({
              'theme_id': d.activeTheme,
              'theme_adjustments': AppController.themeAdjustmentsToJson(
                d.activeAdjustment,
              ),
            }),
            'desktop_switcher_hotkey' =>
              isPhone(d.platform) ? null : d.desktopSwitcherHotkey,
            'hide_candidate_panel' =>
              isPhone(d.platform) ? null : d.hideCandidatePanel,
            'candidate_panel_max_width' => isPhone(d.platform)
                ? null
                : (d.candidatePanelMaxWidth ?? '__null__'),
            'show_tray_mode_indicator' =>
              d.platform == win ? d.showTrayModeIndicator : null,
            'number_row_enabled' =>
              isPhone(d.platform) ? d.androidInput!.numberRowEnabled : null,
            'haptics_enabled' =>
              isPhone(d.platform) ? d.androidInput!.hapticsEnabled : null,
            'pkg:xmjd' => pkgs.contains('xmjd'),
            'pkg:txjx' => pkgs.contains('txjx'),
            'active_scheme' => d.profile['active_scheme'],
            _ => null,
          };
        }

        // Seed initial cloud with Device 0 and align all 3 devices once so every
        // device starts from a clean known state.
        cloud.put({
          'version': 1,
          'active_scheme': 'keytao',
          'packages': [pkg('keytao', '1')],
          'settings': {
            'selected_scheme': 'keytao',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'theme_adjustments': <String, dynamic>{},
              'color_scheme': 'auto',
            },
          },
        });
        for (final d in devices) {
          await d.open(t, accept: true);
        }
        // Let each device contribute its platform-native defaults once so the cloud
        // initially knows all parts of all 3 platforms (making oracle tracking exact).
        for (final d in devices) {
          await d.open(
            t,
            accept: true,
            action: (c) async {
              if (d.platform == win) {
                await c.saveShowTrayModeIndicator(true);
                await c.saveUi(hideCandidatePanel: true);
              } else if (isPhone(d.platform)) {
                await c.saveAndroid({'numberRowEnabled': false, 'hapticsEnabled': true});
              } else {
                await c.saveUi(hideCandidatePanel: true);
              }
            },
          );
        }
        for (var r = 0; r < 2; r++) {
          for (final d in devices) {
            await d.open(t, accept: true);
          }
        }

        // Oracle state (written strictly from the 4 invariant sentences).
        var stepNum = 0;
        final cloudHasPart = <String, bool>{
          for (final p in allParts) p: readCloudPart(p) != null,
        };
        final lastCloudChangeAt = <String, int>{
          for (final p in allParts) p: 0,
        };
        final lastCloudChangeBy = <String, String?>{
          for (final p in allParts) p: null,
        };
        final lastHandledCloud = <String, int>{
          for (final d in devices) d.name: 0,
        };
        final pendingOwnChanges = <String, Set<String>>{
          for (final d in devices) d.name: <String>{},
        };

        // Helper to apply one random own change to a device controller.
        Future<String> mutateRandomPart(Device d, AppController c) async {
          final choices = <String>[
            'color_scheme',
            'hidden_schemes',
            'look',
            if (!isPhone(d.platform)) 'desktop_switcher_hotkey',
            if (!isPhone(d.platform)) 'hide_candidate_panel',
            if (!isPhone(d.platform)) 'candidate_panel_max_width',
            if (d.platform == win) 'show_tray_mode_indicator',
            if (isPhone(d.platform)) 'number_row_enabled',
            if (isPhone(d.platform)) 'haptics_enabled',
            'pkg:xmjd',
            'pkg:txjx',
            'active_scheme',
          ];
          final picked = choices[rng.nextInt(choices.length)];
          switch (picked) {
            case 'color_scheme':
              final vals = UiColorSchemeDto.values;
              final next = vals.firstWhere((v) => v != d.colorScheme);
              final alt = vals[rng.nextInt(vals.length)];
              await c.saveUi(colorScheme: alt == d.colorScheme ? next : alt);
              return 'color_scheme';
            case 'hidden_schemes':
              final cur = c.hiddenSchemes;
              final target = cur.contains('rime_ice') ? false : true;
              await c.setSchemeHidden('rime_ice', target);
              return 'hidden_schemes';
            case 'look':
              final nextR = d.activeAdjustment.cornerRadius == 10.0 ? 14.0 : 10.0;
              await c.setThemeAdjustment('cornerRadius', nextR);
              return 'look';
            case 'desktop_switcher_hotkey':
              final next =
                  d.desktopSwitcherHotkey == 'F4' ? 'Control+grave' : 'F4';
              await c.saveDesktopSwitcherHotkey(next);
              return 'desktop_switcher_hotkey';
            case 'hide_candidate_panel':
              await c.saveUi(hideCandidatePanel: !d.hideCandidatePanel);
              return 'hide_candidate_panel';
            case 'candidate_panel_max_width':
              final next = d.candidatePanelMaxWidth == null ? 620.0 : null;
              await c.saveCandidatePanelMaxWidth(next);
              return 'candidate_panel_max_width';
            case 'show_tray_mode_indicator':
              await c.saveShowTrayModeIndicator(!d.showTrayModeIndicator);
              return 'show_tray_mode_indicator';
            case 'number_row_enabled':
              await c.saveAndroid({
                'numberRowEnabled': !d.androidInput!.numberRowEnabled,
              });
              return 'number_row_enabled';
            case 'haptics_enabled':
              await c.saveAndroid({
                'hapticsEnabled': !d.androidInput!.hapticsEnabled,
              });
              return 'haptics_enabled';
            case 'pkg:xmjd':
            case 'pkg:txjx':
              final key = picked.substring(4);
              final pkgs = d.profile['packages'] as List;
              final has = pkgs.any((p) => p['scheme_key'] == key);
              if (has && d.profile['active_scheme'] != key) {
                pkgs.removeWhere((p) => p['scheme_key'] == key);
                d.sync.removePackage(key);
                c.scheduleSchemeProfileSync();
              } else if (!has) {
                pkgs.add(pkg(key, '1'));
                d.sync.installPackage(key, '1', source: 'official');
                c.scheduleSchemeProfileSync();
              } else {
                // Active scheme cannot be removed without switching first; toggle color_scheme.
                final next = d.colorScheme == UiColorSchemeDto.dark
                    ? UiColorSchemeDto.light
                    : UiColorSchemeDto.dark;
                await c.saveUi(colorScheme: next);
                return 'color_scheme';
              }
              return picked;
            case 'active_scheme':
              final pkgs = d.profile['packages'] as List;
              if (!pkgs.any((p) => p['scheme_key'] == 'xmjd')) {
                pkgs.add(pkg('xmjd', '1'));
                d.sync.installPackage('xmjd', '1', source: 'official');
                c.scheduleSchemeProfileSync();
                return 'pkg:xmjd';
              }
              final next = d.profile['active_scheme'] == 'keytao' ? 'xmjd' : 'keytao';
              d.profile['active_scheme'] = next;
              d.sync.setActiveScheme(next);
              c.scheduleSchemeProfileSync();
              return 'active_scheme';
            default:
              return 'color_scheme';
          }
        }

        // Track one optionally left-open controller to exercise both open and closed apps.
        Device? openDevice;
        AppController? openCtrl;

        Future<void> closeOpen() async {
          if (openCtrl != null) {
            openCtrl!.dispose();
            RustLib.dispose();
            openCtrl = null;
            openDevice = null;
          }
        }

        try {
          for (var step = 1; step <= 24; step++) {
            stepNum = step;
            final d = devices[rng.nextInt(devices.length)];
            final accept = rng.nextBool();
            final acceptActive = rng.nextBool();
            final doChange = rng.nextInt(3) != 0; // 2/3 chance of own change
            final keepOpen = rng.nextInt(4) == 0;

            final cloudBefore = {for (final p in allParts) p: readCloudPart(p)};
            final devBefore = {for (final p in allParts) p: readDevicePart(d, p)};
            final uploadsBefore = cloud.uploads;

            var popup = false;
            var activePrompt = false;
            String? mutatedPart;

            if (openDevice == d && openCtrl != null) {
              // Device was already left open! Mutate while open -> triggers auto-upload fetch!
              final c = openCtrl!;
              if (doChange) {
                mutatedPart = await mutateRandomPart(d, c);
                pendingOwnChanges[d.name]!.add(mutatedPart);
                await t.pump(const Duration(seconds: 3));
                await t.pump(const Duration(seconds: 3));
                if (c.pendingCloudProfile != null) {
                  popup = true;
                  if (accept) {
                    expect(await c.applyCloudProfile(), isTrue);
                    if (c.pendingCloudActiveScheme != null) {
                      activePrompt = true;
                      if (acceptActive) {
                        d.profile['active_scheme'] = c.pendingCloudActiveScheme;
                        d.sync.activeScheme = c.pendingCloudActiveScheme;
                      }
                      c.dismissCloudActiveScheme();
                    }
                  } else {
                    c.dismissCloudProfileOffer();
                  }
                  await t.pump(const Duration(seconds: 3));
                  await t.pump(const Duration(seconds: 3));
                }
              }
              if (!keepOpen) await closeOpen();
            } else {
              await closeOpen();
              if (keepOpen) {
                RustLib.initMock(api: d);
                final c = d.createController();
                openDevice = d;
                openCtrl = c;
                await c.readStateForTest();
                await c.loadSchemeSyncState();
                await c.reloadAccountSession();
                await t.pump(const Duration(seconds: 2));
                if (c.pendingCloudProfile != null) {
                  popup = true;
                  if (accept) {
                    expect(await c.applyCloudProfile(), isTrue);
                    if (c.pendingCloudActiveScheme != null) {
                      activePrompt = true;
                      if (acceptActive) {
                        d.profile['active_scheme'] = c.pendingCloudActiveScheme;
                        d.sync.activeScheme = c.pendingCloudActiveScheme;
                      }
                      c.dismissCloudActiveScheme();
                    }
                  } else {
                    c.dismissCloudProfileOffer();
                  }
                }
                if (doChange) {
                  mutatedPart = await mutateRandomPart(d, c);
                  pendingOwnChanges[d.name]!.add(mutatedPart);
                }
                await t.pump(const Duration(seconds: 3));
                await t.pump(const Duration(seconds: 3));
              } else {
                final r = await d.open(
                  t,
                  accept: accept,
                  acceptActive: acceptActive,
                  action: doChange
                      ? (c) async {
                          mutatedPart = await mutateRandomPart(d, c);
                          pendingOwnChanges[d.name]!.add(mutatedPart!);
                        }
                      : null,
                );
                expect(r.error, isNull, reason: 'seed=$seed step=$step ${d.name}');
                popup = r.popup;
                activePrompt = r.activePrompt;
              }
            }

            final didUpload = cloud.uploads > uploadsBefore;
            final handledAtBefore = lastHandledCloud[d.name]!;
            final cloudChangeAtBefore = Map<String, int>.from(lastCloudChangeAt);
            final cloudChangeByBefore = Map<String, String?>.from(lastCloudChangeBy);

            // Invariant 1: a dialog appears ONLY if another device made an own change
            // to a part this device can take since this device last handled the cloud.
            if (popup) {
              final hasEligibleOtherChange = allParts.any(
                (p) =>
                    deviceCanTake(d, p) &&
                    cloudChangeAtBefore[p]! > handledAtBefore &&
                    cloudChangeByBefore[p] != d.name,
              );
              expect(
                hasEligibleOtherChange,
                isTrue,
                reason:
                    'seed=$seed step=$step ${d.name}: spurious dialog with no eligible other-device change since step $handledAtBefore',
              );
            }
            if (activePrompt) {
              expect(
                cloudChangeAtBefore['active_scheme']! > handledAtBefore &&
                    cloudChangeByBefore['active_scheme'] != d.name,
                isTrue,
                reason: 'seed=$seed step=$step ${d.name}: spurious 启用 dialog',
              );
            }

            // Invariant 2 & 3 (cloud): after an upload, cloud has d's value for every part
            // d changed; parts nobody changed never change once the cloud has them.
            final uploadedParts = didUpload
                ? Set<String>.from(pendingOwnChanges[d.name]!)
                : const <String>{};
            if (didUpload) {
              for (final p in uploadedParts) {
                final devVal = readDevicePart(d, p);
                final cloudVal = readCloudPart(p);
                final protectedActivePkg =
                    p.startsWith('pkg:') &&
                    devVal == false &&
                    readCloudPart('active_scheme') == p.substring(4);
                if (!protectedActivePkg) {
                  expect(
                    cloudVal,
                    devVal,
                    reason:
                        'seed=$seed step=$step ${d.name}: uploaded change to $p missing in cloud',
                  );
                }
                if (cloudVal != cloudBefore[p]) {
                  lastCloudChangeAt[p] = stepNum;
                  lastCloudChangeBy[p] = d.name;
                  cloudHasPart[p] = cloudVal != null;
                }
              }
              pendingOwnChanges[d.name]!.clear();
            }
            for (final p in allParts) {
              if (cloudHasPart[p]! && !uploadedParts.contains(p)) {
                final activeRequiresPkg =
                    p.startsWith('pkg:') &&
                    uploadedParts.contains('active_scheme') &&
                    readCloudPart('active_scheme') == p.substring(4) &&
                    readCloudPart(p) == true;
                if (activeRequiresPkg) {
                  if (readCloudPart(p) != cloudBefore[p]) {
                    lastCloudChangeAt[p] = stepNum;
                    lastCloudChangeBy[p] = d.name;
                  }
                  continue;
                }
                expect(
                  readCloudPart(p),
                  cloudBefore[p],
                  reason:
                      'seed=$seed step=$step ${d.name} (didUpload=$didUpload uploaded=$uploadedParts active=${readCloudPart('active_scheme')}): untouched cloud part $p changed unexpectedly',
                );
              }
            }

            // Invariant 3 (device): a part d neither changed itself nor accepted from
            // another device's change never changes on d.
            for (final p in allParts) {
              final dChanged = mutatedPart == p;
              final dAcceptedOther =
                  popup &&
                  accept &&
                  deviceCanTake(d, p) &&
                  cloudChangeAtBefore[p]! > handledAtBefore &&
                  cloudChangeByBefore[p] != d.name;
              if (!dChanged && !dAcceptedOther) {
                expect(
                  readDevicePart(d, p),
                  devBefore[p],
                  reason:
                      'seed=$seed step=$step ${d.name} (popup=$popup accept=$accept mutated=$mutatedPart handledBefore=$handledAtBefore lastAt=${cloudChangeAtBefore[p]} lastBy=${cloudChangeByBefore[p]}): untouched device part $p changed unexpectedly',
                );
              }
            }

            // Update lastHandledCloud when d opened/handled the cloud.
            if (popup || didUpload || openDevice != d || !doChange) {
              lastHandledCloud[d.name] = stepNum;
            }
          }

          await closeOpen();

          // Invariant 4: when nobody acts, all is quiet after one round.
          for (final d in devices) {
            final r = await d.open(t, accept: true);
            expect(r.error, isNull);
          }
          for (final d in devices) {
            final r = await d.open(t, accept: true);
            expect(r.error, isNull);
            expect(r.dialogs, 0, reason: 'seed=$seed ${d.name}: not quiet after one round');
            expect(r.uploads, 0, reason: 'seed=$seed ${d.name}: unexpected upload when quiet');
          }
        } finally {
          await closeOpen();
        }
      });
    }
  });
}
