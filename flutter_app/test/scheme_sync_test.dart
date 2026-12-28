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
  String? accentOverride;
  String? writtenAccent;
  int? writtenChangedFields;
  double? radius;
  String background = '';
  double fontSize = 24;
  PanelOrientationDto orientation = PanelOrientationDto.vertical;
  String? themePath;
  Set<String> knownThemes = const {};
  Map<String, bool> changedControls = {
    'accent': false,
    'background': false,
    'cornerRadius': false,
    'fontWeight': false,
    'orientation': false,
    'fontSize': false,
  };
  ImeUiSettingsDto get ui => ImeUiSettingsDto(
    colorScheme: UiColorSchemeDto.auto,
    effectiveColorScheme: EffectiveColorSchemeDto.dark,
    orientation: orientation,
    embeddedComposition: true,
    hideCandidatePanel: true,
    showTrayModeIndicator: true,
    effectiveEmbeddedComposition: true,
    accentColor: accentOverride ?? '#4A8DF6',
    accentColorOverride: accentOverride,
    fontSize: fontSize,
    cornerRadius: radius,
    backgroundColor: background,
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
    if (method.contains('GetThemeEditor')) {
      return Future<String>.value(
        jsonEncode({'changedControls': changedControls}),
      );
    }
    if (method.contains('SetImeUiSettings')) {
      writtenAccent = invocation.namedArguments[#accentColor] as String?;
      writtenChangedFields = invocation.namedArguments[#changedFields] as int?;
      final fields = writtenChangedFields;
      if (writtenAccent != null) {
        accentOverride = writtenAccent;
        changedControls = {...changedControls, 'accent': true};
      }
      if (fields == null || (fields & 1) != 0) {
        radius = invocation.namedArguments[#cornerRadius] as double?;
        changedControls = {...changedControls, 'cornerRadius': radius != null};
      }
      if (fields == null || (fields & 2) != 0) {
        background = invocation.namedArguments[#backgroundColor] as String;
        changedControls = {
          ...changedControls,
          'background': background.isNotEmpty,
        };
      }
      if (fields == null || (fields & 4) != 0) {
        orientation =
            invocation.namedArguments[#orientation] as PanelOrientationDto;
        changedControls = {...changedControls, 'orientation': true};
      }
      if (fields == null || (fields & 8) != 0) {
        fontSize = invocation.namedArguments[#fontSize] as double;
        changedControls = {...changedControls, 'fontSize': true};
      }
      return Future<ImeUiSettingsDto>.value(ui);
    }
    if (method.contains('ApplyTheme')) {
      final id = invocation.namedArguments[#id] as String;
      if (knownThemes.isNotEmpty && !knownThemes.contains(id)) {
        throw StateError('Unknown theme: $id');
      }
      appliedThemes.add(id);
      if (id.startsWith('keytao.')) {
        changedControls = {
          'accent': false,
          'background': false,
          'cornerRadius': false,
          'fontWeight': false,
          'orientation': false,
          'fontSize': false,
        };
      }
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
      '$platform saves and syncs appearance without forcing an accent',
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
        controller.activeThemeId = 'my.blank-2';
        expect(await controller.saveUi(cornerRadius: 24), isTrue);
        expect(api.writtenAccent, isNull);
        expect(api.savedSettings!['ime_ui'], {
          'theme_id': 'my.blank-2',
          'color_scheme': 'auto',
          'style_choices_only': true,
          'corner_radius': 24.0,
        });
        expect(await controller.saveUi(accentColor: '#123456'), isTrue);
        expect(api.writtenAccent, '#123456');
        expect(await controller.saveUi(backgroundColor: '#654321'), isTrue);
        expect(api.writtenAccent, isNull);
        expect(api.savedSettings!['ime_ui']['accent_color'], '#123456');
        api.accentOverride = null;
        api.changedControls = {...api.changedControls, 'accent': false};
        expect(await controller.saveUi(backgroundColor: '#ABCDEF'), isTrue);
        expect(api.writtenAccent, isNull);
        expect(
          api.savedSettings!['ime_ui'].containsKey('accent_color'),
          isFalse,
        );
        controller.pendingCloudProfile = {
          ...api.profile,
          'settings': {
            'ime_ui': {'style_choices_only': true, 'corner_radius': 8},
          },
        };
        expect(await controller.applyCloudProfile(), isTrue);
        expect(api.writtenAccent, isNull);
        expect(api.accentOverride, isNull);
        expect(api.radius, 8);
      },
    );
  }

  testWidgets('desktop export sends only changed controls for own copies', (
    tester,
  ) async {
    controller.activeThemeId = 'my.macos-2';
    expect(await controller.saveUi(cornerRadius: 24), isTrue);
    expect(api.savedSettings!['ime_ui'], {
      'theme_id': 'my.macos-2',
      'color_scheme': 'auto',
      'style_choices_only': true,
      'corner_radius': 24.0,
      'embedded_composition': true,
      'hide_candidate_panel': true,
    });
    expect(
      await controller.saveUi(
        orientation: PanelOrientationDto.horizontal,
        fontSize: 20,
      ),
      isTrue,
    );
    expect(api.savedSettings!['ime_ui'], {
      'theme_id': 'my.macos-2',
      'color_scheme': 'auto',
      'style_choices_only': true,
      'corner_radius': 24.0,
      'orientation': 'horizontal',
      'font_size': 20.0,
      'embedded_composition': true,
      'hide_candidate_panel': true,
    });
  });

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
        'ime_ui': {'font_size': 20.0},
        'desktop_english_switch_key': 'schema',
      };
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'android': {'haptics_enabled': true},
          'ime_ui': {'font_size': 20, 'show_tray_mode_indicator': true},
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
      'ime_ui': {'font_size': 14.0},
    };
    api.cloudProfile = {
      ...api.profile,
      'settings': {
        'android': {'candidate_font_scale': 1, 'swipe_threshold_dp': 34},
        'ime_ui': {'font_size': 14},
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
        'ime_ui': {'theme_id': 'keytao.default'},
      };
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {'theme_id': 'keytao.liquid_glass'},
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
    'sync sends choices not looks for unchosen, built-in, and own copies',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-unchosen-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: dark\n');

      api
        ..themePath = themeFile.path
        ..radius = 15
        ..background = '#F9F9F9'
        ..fontSize = 17.0
        ..orientation = PanelOrientationDto.horizontal;
      controller.activeThemeId = 'keytao.macos';

      // Unchosen theme.yaml (no themeId) exports NONE of theme_id/accent/radius/bg/orientation/font_size.
      expect(await controller.saveUi(colorScheme: UiColorSchemeDto.dark), isTrue);
      final unchosenUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      for (final key in const [
        'theme_id',
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
      ]) {
        expect(unchosenUi.containsKey(key), isFalse, reason: 'unchosen omits $key');
      }
      expect(unchosenUi['color_scheme'], 'auto');

      // Built-in theme exports ONLY theme_id and color_scheme (+ local flags), NEVER look fields.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: dark\n',
      );
      controller.activeThemeId = 'keytao.blank';
      expect(await controller.saveUi(colorScheme: UiColorSchemeDto.dark), isTrue);
      final builtInUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(builtInUi['theme_id'], 'keytao.blank');
      for (final key in const [
        'accent_color',
        'corner_radius',
        'background_color',
        'orientation',
        'font_size',
      ]) {
        expect(builtInUi.containsKey(key), isFalse, reason: 'built-in omits $key');
      }

      // Own copy with only background changed exports theme_id + background_color only.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: my.blank-2\nui:\n  colorScheme: dark\n',
      );
      controller.activeThemeId = 'my.blank-2';
      api.changedControls = {
        'accent': false,
        'background': true,
        'cornerRadius': false,
        'fontWeight': false,
        'orientation': false,
        'fontSize': false,
      };
      expect(await controller.saveUi(colorScheme: UiColorSchemeDto.dark), isTrue);
      final ownUi = api.savedSettings!['ime_ui'] as Map<String, dynamic>;
      expect(ownUi['theme_id'], 'my.blank-2');
      expect(ownUi['background_color'], '#F9F9F9');
      expect(ownUi['style_choices_only'], isTrue);
      for (final key in const [
        'accent_color',
        'corner_radius',
        'orientation',
        'font_size',
      ]) {
        expect(ownUi.containsKey(key), isFalse, reason: 'own copy omits unchanged $key');
      }
    },
  );

  testWidgets(
    'receiving sync ignores look fields on built-in/old profiles and never forks an unchosen device',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-sync-recv-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
      api
        ..themePath = themeFile.path
        ..knownThemes = {'keytao.blank', 'keytao.macos', 'keytao.windows'}
        ..radius = 14
        ..background = '#EFEFEF'
        ..fontSize = 14.0
        ..orientation = PanelOrientationDto.horizontal;
      controller.activeThemeId = 'keytao.windows';

      // 1. Old unchosen macOS device sends font_size: 17, orientation: horizontal, bg, radius ->
      //    unchosen Windows ignores all style overrides and is never turned into a copy.
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'color_scheme': 'auto',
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
      expect(api.fontSize, 14.0);
      expect(api.background, '#EFEFEF');

      // 2. Old device sends built-in theme_id with look fields -> applies theme_id, ignores look fields.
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

      // 3. Old device sends unknown custom theme_id with accent + look fields ->
      //    on a device with an explicit theme choice, keeps ONLY accent_color and ignores look fields.
      themeFile.writeAsStringSync(
        'version: 2\nthemeId: keytao.blank\nui:\n  colorScheme: auto\n',
      );
      controller.activeThemeId = 'keytao.blank';
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'my.unknown-old',
            'color_scheme': 'auto',
            'accent_color': '#D87A32',
            'corner_radius': 20.0,
            'background_color': '#1A2B3C',
            'orientation': 'vertical',
            'font_size': 22.0,
          },
        },
      };
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.writtenAccent, '#D87A32');
      expect(api.writtenChangedFields, 0);
      expect(api.background, '#EFEFEF');
      expect(api.fontSize, 14.0);

      // 4. Old device sends retired built-in theme_id with accent + look fields -> ignores ALL.
      api.writtenAccent = null;
      controller.pendingCloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.calm',
            'color_scheme': 'auto',
            'accent_color': '#0F9F8F',
            'corner_radius': 14.0,
            'background_color': '#EEF3F1',
            'orientation': 'vertical',
            'font_size': 18.0,
          },
        },
      };
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.writtenAccent, isNull);
      expect(api.writtenChangedFields, 0);
    },
  );
}
