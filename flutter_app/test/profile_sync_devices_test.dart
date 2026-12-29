import 'dart:convert';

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
      final mine = profile['packages'] as List;
      for (final p in (raw['packages'] as List? ?? const [])) {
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

  Future<({bool popup, int uploads, bool applied, String? error})> open(
    WidgetTester t, {
    bool accept = true,
    Future<void> Function(AppController c)? action,
  }) async {
    RustLib.initMock(api: this);
    final upBefore = cloudsByAccount[1]!.uploads;
    final c = createController();
    var popup = false;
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
          // Keeping local active scheme in the "启用…？" dialog writes nothing.
          c.dismissCloudActiveScheme();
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
          final uploadsAfterA = cloud.uploads;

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
            expect(b.activeTheme, 'keytao.macos');
            expect(cloud.uploads, uploadsAfterA);
          } else {
            cb.dismissCloudProfileOffer();
            await t.pump(const Duration(seconds: 3));
            await t.pump(const Duration(seconds: 3));
            // B explicitly refused while having a waiting own change -> uploads once.
            expect(cloud.uploads, uploadsAfterA + 1);
            expect(b.activeAdjustment.cornerRadius, 9.0);
          }
          cb.dispose();
          RustLib.dispose();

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
}
