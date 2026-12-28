import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

class SyncCore implements RustLibApi {
  final calls = <String>[];
  bool enabled = false;
  int accountId = 1;
  Map<String, dynamic>? cloudProfile;
  String? cloudUpdateAt;
  String? lastSyncAt;
  bool profileDirty = false;
  Map<String, dynamic>? savedSettings;
  final appliedThemes = <String>[];
  final syncedThemeCalls = <(String?, String?)>[];
  String? writtenAccent;
  int? writtenChangedFields;
  UiColorSchemeDto colorScheme = UiColorSchemeDto.auto;
  String activeTheme = 'keytao.blank';
  bool unchosen = false;
  final adjustments = <String, ThemeAdjustmentsDto>{};
  double? radius;
  String background = '';
  double fontSize = 24;
  PanelOrientationDto orientation = PanelOrientationDto.vertical;
  String? themePath;
  Set<String> knownThemes = const {};

  ThemeAdjustmentsDto get activeAdjustment =>
      adjustments[unchosen ? 'default' : activeTheme] ??
      const ThemeAdjustmentsDto();

  ImeUiSettingsDto get ui => ImeUiSettingsDto(
    colorScheme: colorScheme,
    effectiveColorScheme: EffectiveColorSchemeDto.dark,
    orientation: orientation,
    embeddedComposition: true,
    hideCandidatePanel: true,
    showTrayModeIndicator: true,
    effectiveEmbeddedComposition: true,
    accentColor: activeAdjustment.accentColor ?? '#4A8DF6',
    accentColorOverride: activeAdjustment.accentColor,
    fontSize: activeAdjustment.fontSize ?? fontSize,
    cornerRadius: activeAdjustment.cornerRadius ?? radius,
    backgroundColor: activeAdjustment.backgroundColor ?? background,
    themeExists: true,
    themePath: themePath,
    message: '',
  );
  final profile = <String, dynamic>{
    'version': 1,
    'active_scheme': 'keytao',
    'packages': <dynamic>[],
    'settings': <String, dynamic>{},
  };

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final method = invocation.memberName.toString();
    calls.add(method);
    if (method.contains('GetImeUiSettings')) {
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (method.contains('GetThemeAdjustments')) {
      return Future<ThemeAdjustmentsDto>.value(activeAdjustment);
    }
    if (method.contains('SetThemeAdjustment')) {
      final key = invocation.namedArguments[#key] as String;
      final valueJson = invocation.namedArguments[#valueJson] as String?;
      final decoded = valueJson == null ? null : jsonDecode(valueJson);
      final cur = activeAdjustment;
      final next = ThemeAdjustmentsDto(
        accentColor: key == 'accentColor' ? decoded as String? : cur.accentColor,
        backgroundColor: key == 'backgroundColor'
            ? decoded as String?
            : cur.backgroundColor,
        cornerRadius: key == 'cornerRadius'
            ? (decoded as num?)?.toDouble()
            : cur.cornerRadius,
        fontFamily: key == 'fontFamily' ? decoded as String? : cur.fontFamily,
        fontWeight: key == 'fontWeight' ? decoded as String? : cur.fontWeight,
        fontSize: key == 'fontSize'
            ? (decoded as num?)?.toDouble()
            : cur.fontSize,
        orientation: key == 'orientation' ? decoded as String? : cur.orientation,
      );
      adjustments[unchosen ? 'default' : activeTheme] = next;
      return Future<ThemeAdjustmentsDto>.value(next);
    }
    if (method.contains('ApplySyncedTheme')) {
      final themeId = invocation.namedArguments[#themeId] as String?;
      final adjustmentsJson =
          invocation.namedArguments[#adjustmentsJson] as String?;
      syncedThemeCalls.add((themeId, adjustmentsJson));
      final parsed = adjustmentsJson == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(adjustmentsJson) as Map);
      ThemeAdjustmentsDto fromMap(Map<String, dynamic> map) =>
          ThemeAdjustmentsDto(
            accentColor: map['accentColor'] as String?,
            backgroundColor: map['backgroundColor'] as String?,
            cornerRadius: (map['cornerRadius'] as num?)?.toDouble(),
            fontFamily: map['fontFamily'] as String?,
            fontWeight: map['fontWeight'] as String?,
            fontSize: (map['fontSize'] as num?)?.toDouble(),
            orientation: map['orientation'] as String?,
          );
      if (themeId != null && themeId.isNotEmpty) {
        if (knownThemes.isNotEmpty && !knownThemes.contains(themeId)) {
          return Future<bool>.value(false);
        }
        unchosen = false;
        activeTheme = themeId;
        appliedThemes.add(themeId);
        if (parsed != null) adjustments[themeId] = fromMap(parsed);
        return Future<bool>.value(true);
      }
      if (!unchosen) return Future<bool>.value(false);
      if (parsed != null) adjustments['default'] = fromMap(parsed);
      return Future<bool>.value(true);
    }
    if (method.contains('GetThemeLibrary')) {
      if (knownThemes.isEmpty) {
        return Future<List<ThemeSummaryDto>>.value(const []);
      }
      const p = ThemePreviewColorsDto(
        background: '#FFFFFF',
        foreground: '#111111',
        accent: '#3B73D9',
      );
      return Future<List<ThemeSummaryDto>>.value([
        for (final id in knownThemes)
          ThemeSummaryDto(
            id: id,
            name: id,
            builtIn: id.startsWith('keytao.'),
            category: 'solid',
            current: id == activeTheme,
            light: p,
            dark: p,
          ),
      ]);
    }
    if (method.contains('SetImeUiSettings')) {
      colorScheme =
          invocation.namedArguments[#colorScheme] as UiColorSchemeDto;
      writtenAccent = invocation.namedArguments[#accentColor] as String?;
      writtenChangedFields = invocation.namedArguments[#changedFields] as int?;
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (method.contains('ApplyTheme')) {
      final id = invocation.namedArguments[#id] as String;
      if (knownThemes.isNotEmpty && !knownThemes.contains(id)) {
        throw StateError('Unknown theme: $id');
      }
      unchosen = false;
      activeTheme = id;
      appliedThemes.add(id);
      return Future<void>.value();
    }
    if (method.contains('GetSchemeSyncState') ||
        method.contains('SetSchemeSyncPreferences')) {
      if (invocation.namedArguments[#settingsJson] case final String json) {
        final decoded = Map<String, dynamic>.from(jsonDecode(json) as Map);
        final metaOnly = decoded.remove('_meta_only') == true;
        final ack = decoded.remove('_ack_sync_at') as String?;
        final dirty = decoded.remove('_sync_dirty') as bool?;
        if (ack != null && ack.isNotEmpty) lastSyncAt = ack;
        if (dirty != null) profileDirty = dirty;
        if (!metaOnly) {
          savedSettings = decoded;
          if (dirty == null) profileDirty = true;
        }
      }
      return Future<String>.value(
        jsonEncode({
          'settings': savedSettings ?? <String, dynamic>{},
          'follow_account_sync': enabled,
          'synced_schemes': ['keytao'],
          'last_sync_at': lastSyncAt,
          'profile_dirty': profileDirty,
        }),
      );
    }
    if (method.contains('AccountSession')) {
      return Future<AccountUserDto?>.value(
        AccountUserDto(id: accountId, name: 'User'),
      );
    }
    if (method.contains('FetchSchemeProfile')) {
      return Future<String>.value(
        jsonEncode({
          'profile': cloudProfile,
          if (cloudUpdateAt != null) 'updateAt': cloudUpdateAt,
        }),
      );
    }
    if (method.contains('ExportSchemeProfile')) {
      return Future<String>.value(jsonEncode(profile));
    }
    if (method.contains('ApplySchemeProfile')) {
      final raw = jsonDecode(invocation.namedArguments[#profileJson] as String)
          as Map<String, dynamic>;
      final ack = raw.remove('_cloud_update_at') as String?;
      if (ack != null && ack.isNotEmpty) lastSyncAt = ack;
      profileDirty = false;
      return Future<String>.value(jsonEncode(raw));
    }
    if (method.contains('ListInstalledPackages')) {
      return Future<List<InstalledPackageDto>>.value([]);
    }
    if (method.contains('ListCloudPackages')) {
      return Future<String>.value('[]');
    }
    if (method.contains('UploadCloudPackage')) {
      return Future<String>.value('{}');
    }
    if (method.contains('UploadSchemeProfile')) {
      lastSyncAt = '2026-11-11T08:00:00Z';
      profileDirty = false;
      return Future<String>.value(
        jsonEncode({'profile': profile, 'updateAt': lastSyncAt}),
      );
    }
    throw StateError('Unexpected bridge call: $method');
  }
}

class SyncAndroidHost extends AndroidHost {
  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => {
    'granted': true,
    'writable': true,
  };

  @override
  Future<Map<String, dynamic>> voiceInputStatus() async => {
    'enabled': true,
    'ready': true,
    'recognitionAvailable': true,
    'engineInstalled': true,
    'engineSelected': true,
    'usesSystemDefault': false,
    'selectionInvalid': false,
    'selectedEngineName': 'Test Speech',
    'hasModelSettings': true,
    'permissionGranted': true,
    'permissionPermanentlyDenied': false,
    'engines': const <Map<String, dynamic>>[],
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SyncCore api;
  late AppController controller;

  setUp(() {
    api = SyncCore();
    RustLib.initMock(api: api);
    controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: 'test',
        userRoot: '/local/rime',
      ),
    );
  });

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  for (final platform in [BridgePlatform.android, BridgePlatform.ios]) {
    testWidgets(
      '$platform saves and syncs theme adjustments without forcing an accent',
      (tester) async {
        controller.dispose();
        controller = AppController(
          info: BridgeInfo(
            platform: platform,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
          android: SyncAndroidHost(),
        );
        api.activeTheme = 'keytao.blank';
        controller.activeThemeId = 'keytao.blank';
        expect(await controller.setThemeAdjustment('cornerRadius', 24), isTrue);
        expect(api.savedSettings!['ime_ui'], {
          'theme_id': 'keytao.blank',
          'color_scheme': 'auto',
          'theme_adjustments': {'cornerRadius': 24.0},
        });
        expect(
          await controller.setThemeAdjustment('accentColor', '#123456'),
          isTrue,
        );
        expect(
          await controller.setThemeAdjustment('backgroundColor', '#654321'),
          isTrue,
        );
        expect(api.savedSettings!['ime_ui']['theme_adjustments'], {
          'accentColor': '#123456',
          'backgroundColor': '#654321',
          'cornerRadius': 24.0,
        });
        expect(await controller.setThemeAdjustment('accentColor', null), isTrue);
        expect(
          (api.savedSettings!['ime_ui']['theme_adjustments'] as Map)
              .containsKey('accentColor'),
          isFalse,
        );
        controller.pendingCloudProfile = {
          ...api.profile,
          'settings': {
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'color_scheme': 'auto',
              'theme_adjustments': {'cornerRadius': 8},
            },
          },
        };
        expect(await controller.applyCloudProfile(), isTrue);
        expect(api.activeAdjustment.accentColor, isNull);
        expect(api.activeAdjustment.cornerRadius, 8.0);
      },
    );
  }

  testWidgets('account sync stays off until enabled', (tester) async {
    api.cloudProfile = {...api.profile, 'active_scheme': 'xmjd'};
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    expect(controller.pendingCloudProfile, isNull);
    controller.scheduleSchemeProfileSync(packageKey: 'keytao');
    await tester.pump(const Duration(seconds: 2));
    expect(api.calls.where((call) => call.contains('Upload')), isEmpty);
  });

  testWidgets(
    'cross-platform only fields and default switch key do not trigger cloud download popup',
    (tester) async {
      api.enabled = true;
      api.profile['settings'] = {
        'ime_ui': {'embedded_composition': true},
        'desktop_english_switch_key': 'schema',
      };
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'android': {'haptics_enabled': true},
          'ime_ui': {
            'embedded_composition': true,
            'show_tray_mode_indicator': true,
          },
        },
      };
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNull);
    },
  );

  testWidgets('integer JSON settings match doubles and allow automatic sync', (
    tester,
  ) async {
    api.enabled = true;
    api.profile['settings'] = {
      'android': {'candidate_font_scale': 1.0, 'swipe_threshold_dp': 34.0},
      'ime_ui': {
        'theme_adjustments': {'fontSize': 14.0},
      },
    };
    api.cloudProfile = {
      ...api.profile,
      'settings': {
        'android': {'candidate_font_scale': 1, 'swipe_threshold_dp': 34},
        'ime_ui': {
          'theme_adjustments': {'fontSize': 14},
        },
      },
    };
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    expect(controller.pendingCloudProfile, isNull);
    controller.scheduleSchemeProfileSync();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(
      api.calls.where((call) => call.contains('UploadSchemeProfile')),
      hasLength(1),
    );
  });

  testWidgets('different numeric settings still require a cloud decision', (
    tester,
  ) async {
    api.enabled = true;
    api.profile['settings'] = {
      'android': {'swipe_threshold_dp': 34.0},
    };
    api.cloudProfile = {
      ...api.profile,
      'settings': {
        'android': {'swipe_threshold_dp': 34.5},
      },
    };
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    expect(controller.pendingCloudProfile, api.cloudProfile);
    controller.scheduleSchemeProfileSync();
    await tester.pump(const Duration(seconds: 2));
    expect(api.calls.where((call) => call.contains('Upload')), isEmpty);
  });

  testWidgets('different cloud profile waits for one user decision', (
    tester,
  ) async {
    api.enabled = true;
    api.cloudProfile = {...api.profile, 'active_scheme': 'xmjd'};
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    controller.scheduleSchemeProfileSync(packageKey: 'keytao');
    await tester.pump(const Duration(seconds: 2));
    expect(controller.pendingCloudProfile?['active_scheme'], 'xmjd');
    expect(api.calls.where((call) => call.contains('Upload')), isEmpty);
    controller.dismissCloudProfileOffer();
    await controller.reloadAccountSession();
    expect(controller.pendingCloudProfile, isNull);
    expect(
      api.calls.where((call) => call.contains('FetchSchemeProfile')),
      hasLength(1),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  });

  testWidgets('marking a package does not upload before successful deploy', (
    tester,
  ) async {
    api.enabled = true;
    controller.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '1',
        active: true,
        hasPackageZip: true,
      ),
    ];
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    controller.scheduleSchemeProfileSync(packageKey: 'keytao');
    controller.scheduleSchemeProfileSync(packageKey: 'keytao');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(api.calls.where((call) => call.contains('Upload')).toList(), [
      'Symbol("crateApiCoreUploadSchemeProfile")',
    ]);
    await tester.pump(const Duration(seconds: 2));
    expect(
      api.calls.where((call) => call.contains('UploadSchemeProfile')),
      hasLength(1),
    );
  });

  testWidgets('queued upload cannot cross into an unchecked account', (
    tester,
  ) async {
    api.enabled = true;
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    controller.scheduleSchemeProfileSync();
    api.accountId = 2;
    await controller.reloadAccountSession(checkSchemeProfile: false);
    await tester.pump(const Duration(seconds: 2));
    expect(api.calls.where((call) => call.contains('Upload')), isEmpty);
  });

  testWidgets('successful shared deploy queues a marked co-active package once', (
    tester,
  ) async {
    api.enabled = true;
    controller.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '1',
        active: true,
        hasPackageZip: true,
      ),
      InstalledPackageDto(
        schemeKey: 'xmjd',
        version: '1',
        active: true,
        hasPackageZip: true,
      ),
    ];
    controller.local = const LocalSchemaDto(
      installed: true,
      deployed: true,
      schemas: ['xmjd6', 'keytao'],
      installedScheme: 'xmjd',
    );
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    controller.scheduleSchemeProfileSync(
      packageKey: 'keytao',
      afterSuccessfulDeploy: true,
    );
    controller.scheduleSchemeProfileSync(
      packageKey: 'keytao',
      afterSuccessfulDeploy: true,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(api.calls.where((call) => call.contains('Upload')).toList(), [
      'Symbol("crateApiCoreUploadCloudPackage")',
      'Symbol("crateApiCoreUploadSchemeProfile")',
    ]);
    await tester.pump(const Duration(seconds: 2));
    expect(
      api.calls.where((call) => call.contains('UploadCloudPackage')),
      hasLength(1),
    );
    controller.scheduleSchemeProfileSync(
      packageKey: 'keytao',
      afterSuccessfulDeploy: true,
    );
    controller.installedPackages = controller.installedPackages
        .where((package) => package.schemeKey != 'keytao')
        .toList();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(
      api.calls.where((call) => call.contains('UploadCloudPackage')),
      hasLength(1),
    );
  });

  testWidgets('switching theme records theme_id and auto-uploads to cloud', (
    tester,
  ) async {
    api.enabled = true;
    api.lastSyncAt = '2026-12-04T08:00:00Z';
    api.cloudUpdateAt = '2026-12-04T08:00:00Z';
    api.cloudProfile = {...api.profile};
    await controller.loadSchemeSyncState();
    await controller.reloadAccountSession();
    expect(controller.pendingCloudProfile, isNull);

    await controller.themeLibraryAction(
      () async {},
      refresh: true,
      appliedThemeId: 'keytao.neumorphism',
    );
    expect(api.savedSettings!['ime_ui']['theme_id'], 'keytao.neumorphism');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(
      api.calls.where((call) => call.contains('UploadSchemeProfile')),
      hasLength(1),
    );
  });

  testWidgets(
    'unfinished local edit on unchanged cloud auto-uploads without prompting on reopen',
    (tester) async {
      api.enabled = true;
      api.lastSyncAt = '2026-12-04T08:00:00Z';
      api.profileDirty = true;
      api.cloudUpdateAt = '2026-12-04T08:00:00Z';
      api.profile['settings'] = {
        'ime_ui': {'theme_id': 'keytao.neumorphism', 'color_scheme': 'dark'},
      };
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {'theme_id': 'keytao.default', 'color_scheme': 'auto'},
        },
      };

      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        api.calls.where((call) => call.contains('UploadSchemeProfile')),
        hasLength(1),
      );
      expect(controller.lastSchemeSyncAt, '2026-11-11T08:00:00Z');
    },
  );

  testWidgets(
    'newer remote update prompts once, applies theme_id, or remembers dismissal on reopen',
    (tester) async {
      api.enabled = true;
      api.lastSyncAt = '2026-12-04T08:00:00Z';
      api.cloudUpdateAt = '2026-12-04T09:30:00Z';
      api.profile['settings'] = {
        'ime_ui': {
          'theme_id': 'keytao.default',
          'theme_adjustments': <String, dynamic>{},
        },
      };
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.liquid_glass',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      };

      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(controller.lastSchemeSyncAt, '2026-12-04T08:00:00Z');

      // Dismissing records the cloud timestamp and schedules upload of local settings.
      controller.dismissCloudProfileOffer();
      expect(controller.pendingCloudProfile, isNull);
      expect(api.lastSyncAt, '2026-12-04T09:30:00Z');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        api.calls.where((call) => call.contains('UploadSchemeProfile')),
        hasLength(1),
      );

      // Applying a newer cloud profile applies its theme_id too.
      controller.dispose();
      api.appliedThemes.clear();
      api.lastSyncAt = '2026-12-04T08:00:00Z';
      api.cloudUpdateAt = '2026-12-04T10:00:00Z';
      controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.appliedThemes, ['keytao.liquid_glass']);
      expect(controller.lastSchemeSyncAt, '2026-12-04T10:00:00Z');
      expect(api.lastSyncAt, '2026-12-04T10:00:00Z');
    },
  );

  testWidgets(
    'sync sends theme_id only when chosen and theme_adjustments always, never legacy keys',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-unchosen-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: dark\n');

      api
        ..themePath = themeFile.path
        ..unchosen = true
        ..activeTheme = 'keytao.blank';
      controller.activeThemeId = 'keytao.blank';

      // Unchosen theme.yaml (no themeId) omits theme_id and sends theme_adjustments: {}.
      expect(await controller.saveUi(colorScheme: UiColorSchemeDto.dark), isTrue);
      final unchosenUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(unchosenUi.containsKey('theme_id'), isFalse);
      expect(unchosenUi['theme_adjustments'], <String, dynamic>{});
      for (final key in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        expect(unchosenUi.containsKey(key), isFalse, reason: 'unchosen omits $key');
      }
      expect(unchosenUi['color_scheme'], 'dark');

      // Built-in theme exports theme_id and its adjustment record.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: dark\n',
      );
      api.unchosen = false;
      api.activeTheme = 'keytao.blank';
      controller.activeThemeId = 'keytao.blank';
      expect(
        await controller.setThemeAdjustment('backgroundColor', '#F9F9F9'),
        isTrue,
      );
      final builtInUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(builtInUi['theme_id'], 'keytao.blank');
      expect(builtInUi['theme_adjustments'], {'backgroundColor': '#F9F9F9'});
      for (final key in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
        'style_choices_only',
      ]) {
        expect(builtInUi.containsKey(key), isFalse, reason: 'built-in omits $key');
      }
    },
  );

  testWidgets(
    'receiving sync ignores legacy look keys and never paints onto unknown or mismatched themes',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-recv-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
      api
        ..themePath = themeFile.path
        ..unchosen = true
        ..knownThemes = {'keytao.blank', 'keytao.peach'}
        ..radius = 14
        ..background = '#EFEFEF'
        ..fontSize = 14.0
        ..orientation = PanelOrientationDto.horizontal;
      controller.activeThemeId = 'keytao.blank';

      // 1. Old profile without theme_adjustments: ignores all 6 legacy keys.
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'color_scheme': 'dark',
            'accent_color': '#D87A32',
            'corner_radius': 15.0,
            'background_color': '#F9F9F9',
            'orientation': 'vertical',
            'font_size': 17.0,
          },
        },
      };
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.writtenAccent, isNull);
      expect(api.writtenChangedFields, 0);
      expect(api.activeAdjustment, const ThemeAdjustmentsDto());
      expect(api.colorScheme, UiColorSchemeDto.dark);

      // 2. Old profile with known theme_id and legacy keys -> applies theme_id, keeps own adjustments.
      api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
        accentColor: '#16A34A',
      );
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': 'auto',
            'accent_color': '#D87A32',
            'corner_radius': 12.0,
            'background_color': '#F5F5F2',
            'orientation': 'vertical',
            'font_size': 19.0,
          },
        },
      };
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.appliedThemes, ['keytao.blank']);
      expect(api.writtenAccent, isNull);
      expect(api.writtenChangedFields, 0);
      expect(api.activeAdjustment.accentColor, '#16A34A');

      // 3. Unknown theme_id with theme_adjustments -> changes nothing.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: auto\n',
      );
      api.activeTheme = 'keytao.blank';
      controller.activeThemeId = 'keytao.blank';
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'my.unknown-other',
            'color_scheme': 'auto',
            'theme_adjustments': {'accentColor': '#D87A32'},
          },
        },
      };
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.activeTheme, 'keytao.blank');
      expect(api.activeAdjustment.accentColor, '#16A34A');
    },
  );
}
