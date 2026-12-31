import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart'
    show DesktopEnglishSwitchKeyDto, DesktopSwitcherHotkeyDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

import 'profile_sync_fake.dart';

class AccountCloud {
  AccountCloud([this.prefix = '2026-12-29T06:00:']);
  final String prefix;
  Map<String, dynamic>? profile;
  String? updateAt;
  int uploads = 0;
  int _seq = 0;

  String put(Map<String, dynamic> next) {
    profile = jsonDecode(jsonEncode(next)) as Map<String, dynamic>;
    uploads++;
    _seq++;
    updateAt = '$prefix${_seq.toString().padLeft(2, '0')}Z';
    return updateAt!;
  }
}

class SyncCore implements RustLibApi {
  final sync = FakeProfileSyncState();
  final calls = <String>[];
  bool get enabled => sync.followAccountSync;
  set enabled(bool value) => sync.followAccountSync = value;
  int? get accountId => sync.accountId;
  set accountId(int? value) => sync.switchAccount(value);
  Map<String, dynamic>? cloudProfile;
  String? cloudUpdateAt;
  String? get lastSyncAt => sync.lastSyncAt;
  set lastSyncAt(String? value) => sync.lastSyncAt = value;
  bool get profileDirty => sync.profileDirty;
  set profileDirty(bool value) => sync.profileDirty = value;
  Map<String, dynamic>? get savedSettings =>
      sync.settings.isEmpty ? null : sync.settings;
  set savedSettings(Map<String, dynamic>? value) =>
      sync.settings = value ?? <String, dynamic>{};
  final Map<int, AccountCloud> cloudsByAccount = {};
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
  Completer<void>? uiSettingsStarted;
  Completer<void>? uiSettingsRelease;
  Completer<void>? uploadStarted;
  Completer<void>? uploadRelease;
  Completer<void>? applyStarted;
  Completer<void>? applyRelease;
  Completer<void>? setPreferencesStarted;
  Completer<void>? setPreferencesRelease;
  Completer<void>? applySettingsStarted;
  Completer<void>? applySettingsRelease;
  Completer<void>? cloudPredStarted;
  Completer<void>? cloudPredRelease;
  Completer<void>? listCloudPackagesStarted;
  Completer<void>? listCloudPackagesRelease;
  Completer<void>? setThemeAdjustmentStarted;
  Completer<void>? setThemeAdjustmentRelease;
  Completer<void>? setKeySoundStarted;
  Completer<void>? setKeySoundRelease;
  Completer<void>? getSyncStateStarted;
  Completer<void>? getSyncStateRelease;
  bool failNextSettingsWrite = false;
  bool failNextFetch = false;
  bool failNextUpload = false;
  bool clearSessionOnNextUploadFailure = false;
  bool failNextApply = false;
  bool forceNextApplyAccountChanged = false;
  bool clearSessionOnNextApplyFailure = false;
  String? nextApplyError;
  void Function()? onGetSyncState;
  void Function(Map<String, dynamic> raw)? onBeforeApplyProfile;
  bool failNextUploadCloudPackage = false;
  bool clearSessionOnNextUploadCloudPackageFailure = false;
  bool exportFromSavedSettings = false;
  BridgePlatform syncPlatform = BridgePlatform.macOs;
  int loginAccountId = 1;
  AndroidImeInputSettingsDto? androidInput;
  static const defaultAndroidInput = AndroidImeInputSettingsDto(
    hapticsEnabled: true,
    hapticIntensity: 42,
    enterKeyBehavior: 'system',
    keyPreviewEnabled: true,
    longPressDelayMs: 300,
    keyboardHeightScale: 100,
    deleteSpeed: 'standard',
    englishMode: 'schema',
    backspaceGestureMode: 'immediate',
    keyboardHeightDp: 238,
    candidateBarHeightDp: 50,
    swipeThresholdDp: 34.0,
    keySoundEnabled: false,
    keySoundVolume: 100,
    keyHintVisible: true,
    mnemonicHintsEnabled: false,
    flickKeysEnabled: true,
    numberRowEnabled: false,
    candidateFontScale: 1.0,
    doubleSpacePeriodEnabled: true,
    embeddedComposition: false,
    symbolAutoReturn: false,
    phrases: ['谢谢'],
    clipboardHistoryEnabled: true,
    clipboardHistoryLimit: 50,
    clipboardSuggestionEnabled: true,
    clipboardSuggestionTimeoutSec: 30,
    clipboardReturnAfterPaste: true,
    clipboardHideSensitive: true,
    floatingPortraitEnabled: false,
    floatingPortraitScale: 88,
    floatingLandscapeEnabled: true,
    floatingLandscapeScale: 72,
    message: '',
  );
  MobileKeySoundSettingsDto keySounds = const MobileKeySoundSettingsDto(
    enabled: false,
    volume: 100,
    profile: 'system',
    library_: [],
    soundsDir: '',
    message: '',
  );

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

  List<Map<String, Object?>> get _profilePackages => [
    for (final p in (profile['packages'] as List? ?? const []))
      Map<String, Object?>.from(p as Map),
  ];

  String? get _profileActiveScheme => profile['active_scheme'] as String?;

  Map<String, dynamic> _rawLocalProfile() => exportFromSavedSettings
      ? <String, dynamic>{
          'version': 1,
          'active_scheme': _profileActiveScheme,
          'packages': _profilePackages,
          'settings': FakeProfileSyncState.sanitizeProfileSettings(
            sync.settings,
          ),
        }
      : jsonDecode(jsonEncode(profile)) as Map<String, dynamic>;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final method = invocation.memberName.toString();
    calls.add(method);
    if (method.contains('GetImeUiSettings')) {
      if (uiSettingsRelease != null) {
        final started = uiSettingsStarted;
        final release = uiSettingsRelease!;
        uiSettingsStarted = null;
        uiSettingsRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return ui;
        }();
      }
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
      if (setThemeAdjustmentRelease != null) {
        final started = setThemeAdjustmentStarted;
        final release = setThemeAdjustmentRelease!;
        setThemeAdjustmentStarted = null;
        setThemeAdjustmentRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return next;
        }();
      }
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
      if (applySettingsRelease != null) {
        final started = applySettingsStarted;
        final release = applySettingsRelease!;
        applySettingsStarted = null;
        applySettingsRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return ui;
        }();
      }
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
    if (method.contains('GetSchemeSyncState')) {
      onGetSyncState?.call();
      final snapshot = jsonEncode(sync.syncStateJson());
      if (getSyncStateRelease != null) {
        final started = getSyncStateStarted;
        final release = getSyncStateRelease!;
        getSyncStateStarted = null;
        getSyncStateRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return snapshot;
        }();
      }
      return Future<String>.value(snapshot);
    }
    if (method.contains('SetSchemeSyncPreferences')) {
      final rawJson = invocation.namedArguments[#settingsJson] as String?;
      final decoded = rawJson == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(rawJson) as Map);
      final follow = invocation.namedArguments[#followAccountSync] as bool?;
      final schemeKey = invocation.namedArguments[#schemeKey] as String?;
      final syncArg = invocation.namedArguments[#sync_] as bool?;
      final shouldFail = failNextSettingsWrite;
      if (shouldFail) failNextSettingsWrite = false;
      Future<String> finish() async {
        if (shouldFail) throw StateError('disk write failed');
        final next = sync.setPreferences(
          follow: follow,
          schemeKey: schemeKey,
          sync: syncArg,
          settingsPayload: decoded,
          packagesOverride: _profilePackages,
          activeSchemeOverride: _profileActiveScheme,
          useOverride: exportFromSavedSettings,
        );
        return jsonEncode(next);
      }
      if (setPreferencesRelease != null) {
        final started = setPreferencesStarted;
        final release = setPreferencesRelease!;
        setPreferencesStarted = null;
        setPreferencesRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return finish();
        }();
      }
      return finish();
    }
    if (method.contains('AccountLogin')) {
      sync.switchAccount(loginAccountId);
      return Future<AccountUserDto>.value(
        AccountUserDto(id: loginAccountId, name: 'User$loginAccountId'),
      );
    }
    if (method.contains('AccountLogout')) {
      sync.switchAccount(null);
      return Future<void>.value();
    }
    if (method.contains('AccountSession')) {
      final id = sync.accountId;
      return Future<AccountUserDto?>.value(
        id == null ? null : AccountUserDto(id: id, name: 'User$id'),
      );
    }
    if (method.contains('AccountRefreshProfile')) {
      final id = sync.accountId;
      return Future<AccountUserDto?>.value(
        id == null ? null : AccountUserDto(id: id, name: 'User$id'),
      );
    }
    if (method.contains('AccountRefresh')) {
      return Future<void>.value();
    }
    if (method.contains('FetchSchemeProfile')) {
      if (failNextFetch) {
        failNextFetch = false;
        return Future<String>.error(StateError('fetch failed'));
      }
      final cloud = sync.accountId == null ? null : cloudsByAccount[sync.accountId];
      final remote = cloud?.profile ?? cloudProfile;
      final ts = cloud?.updateAt ?? cloudUpdateAt;
      final offer = remote == null
          ? null
          : FakeProfileSyncState.computeOffer(remote, sync.lastCloudProfile);
      return Future<String>.value(
        jsonEncode({
          'profile': remote,
          'offer': offer,
          'updateAt': ?ts,
        }),
      );
    }
    if (method.contains('ExportSchemeProfile')) {
      final exported = exportFromSavedSettings
          ? <String, dynamic>{
              ...profile,
              'settings': FakeProfileSyncState.fillForeignSettings(
                syncPlatform,
                FakeProfileSyncState.sanitizeProfileSettings(sync.settings),
                sync.lastCloudProfile,
              ),
            }
          : profile;
      return Future<String>.value(jsonEncode(exported));
    }
    if (method.contains('ApplySchemeProfile')) {
      final raw = jsonDecode(invocation.namedArguments[#profileJson] as String)
          as Map<String, dynamic>;
      final isPackagesOnly = raw['_packages_only'] == true;
      calls.add(isPackagesOnly ? 'ApplySchemeProfile:packages' : 'ApplySchemeProfile:commit');
      onBeforeApplyProfile?.call(raw);
      final shouldFail = failNextApply;
      final forceAccountChanged = forceNextApplyAccountChanged;
      final clearSession = clearSessionOnNextApplyFailure;
      final errorMessage = nextApplyError ?? '请先登录 KeyTao 账号';
      if (shouldFail) failNextApply = false;
      if (forceAccountChanged) forceNextApplyAccountChanged = false;
      if (clearSession) clearSessionOnNextApplyFailure = false;
      nextApplyError = null;
      final begun = shouldFail ? null : sync.beginApply(raw);
      Future<String> finish() async {
        if (shouldFail) {
          if (clearSession) sync.switchAccount(null);
          throw StateError(errorMessage);
        }
        if (forceAccountChanged) {
          return jsonEncode({
            'active_scheme': isPackagesOnly ? null : begun!.offer['active_scheme'],
            'settings': begun!.offer['settings'],
            'skipped': const <String>[],
            'dirty': sync.profileDirty,
            'was_dirty': begun.wasDirty,
            if (isPackagesOnly) 'revision': begun.expectedRevision,
            'concurrent_change': false,
            'account_changed': true,
          });
        }
        var pkgDelta = 0;
        if (isPackagesOnly) {
          final offerPkgs = begun!.offer['packages'];
          if (offerPkgs is List) {
            for (final entry in offerPkgs) {
              if (entry is Map &&
                  entry['scheme_key'] is String &&
                  entry['source'] != 'local' &&
                  !sync.installedPackages.containsKey(entry['scheme_key'])) {
                final revBefore = sync.revision;
                sync.installPackage(
                  entry['scheme_key'] as String,
                  entry['version'] as String?,
                  source: entry['source'] as String?,
                  fromSync: true,
                );
                pkgDelta += sync.revision - revBefore;
              }
            }
          }
        }
        return jsonEncode(
          sync.finishApply(
            expectedRevision: begun!.expectedRevision,
            expectedAccount: begun.account,
            fullProfile: begun.fullProfile,
            offer: begun.offer,
            localSettings: begun.localSettings,
            cloudUpdateAt: begun.cloudUpdateAt,
            wasDirty: begun.wasDirty,
            packagesOnly: begun.packagesOnly,
            packageRevisionDelta: pkgDelta,
            packagesOverride: _profilePackages,
            activeSchemeOverride: _profileActiveScheme,
            useOverride: exportFromSavedSettings,
          ),
        );
      }
      if (applyRelease != null) {
        final started = applyStarted;
        final release = applyRelease!;
        applyStarted = null;
        applyRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return finish();
        }();
      }
      return finish();
    }
    if (method.contains('ListInstalledPackages')) {
      return Future<List<InstalledPackageDto>>.value([]);
    }
    if (method.contains('ListCloudPackages')) {
      if (listCloudPackagesRelease != null) {
        final started = listCloudPackagesStarted;
        final release = listCloudPackagesRelease!;
        listCloudPackagesStarted = null;
        listCloudPackagesRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return '[]';
        }();
      }
      return Future<String>.value('[]');
    }
    if (method.contains('UploadCloudPackage')) {
      final shouldFail = failNextUploadCloudPackage;
      final clearSession = clearSessionOnNextUploadCloudPackageFailure;
      if (shouldFail) failNextUploadCloudPackage = false;
      if (clearSession) clearSessionOnNextUploadCloudPackageFailure = false;
      Future<String> finish() async {
        if (shouldFail) {
          if (clearSession) sync.switchAccount(null);
          throw StateError('请先登录 KeyTao 账号');
        }
        return '{}';
      }
      if (uploadRelease != null) {
        final started = uploadStarted;
        final release = uploadRelease!;
        uploadStarted = null;
        uploadRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return finish();
        }();
      }
      return finish();
    }
    if (method.contains('UploadSchemeProfile')) {
      final snap = sync.snapshot();
      final shouldFail = failNextUpload;
      final clearSession = clearSessionOnNextUploadFailure;
      if (shouldFail) failNextUpload = false;
      if (clearSession) clearSessionOnNextUploadFailure = false;
      final rawLocal = _rawLocalProfile();
      final wasWhole = sync.uploadWholeProfile;
      final merged = FakeProfileSyncState.buildUploadProfile(
        syncPlatform,
        rawLocal,
        sync.lastLocalProfile,
        sync.lastCloudProfile,
        uploadWholeProfile: wasWhole,
      );
      final targetCloud =
          snap.account == null ? null : cloudsByAccount[snap.account];
      Future<String> finish() async {
        if (shouldFail) {
          if (clearSession) sync.switchAccount(null);
          throw StateError('请先登录 KeyTao 账号');
        }
        final ts = targetCloud?.put(merged) ?? '2026-11-11T08:00:00Z';
        return jsonEncode(
          sync.finishUpload(
            expectedRevision: snap.revision,
            expectedAccount: snap.account,
            rawLocal: rawLocal,
            merged: merged,
            updateAt: ts,
            wasWhole: wasWhole,
          ),
        );
      }
      if (uploadRelease != null) {
        final started = uploadStarted;
        final release = uploadRelease!;
        uploadStarted = null;
        uploadRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return finish();
        }();
      }
      return finish();
    }
    if (method.contains('DeleteImportedFont')) {
      return Future<void>.value();
    }
    if (method.contains('ImportKeyboard')) {
      return Future<KeyboardImportResultDto>.value(
        const KeyboardImportResultDto(
          id: 'kb1',
          name: 'kb1',
          disposition: 'imported',
          warnings: [],
        ),
      );
    }
    if (method.contains('GetCloudPredictionSettings')) {
      const dto = CloudPredictionSettingsDto(
        enabled: true,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 300,
        digitSelect: false,
        contextChars: 4,
      );
      if (cloudPredRelease != null) {
        final started = cloudPredStarted;
        final release = cloudPredRelease!;
        cloudPredStarted = null;
        cloudPredRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          return dto;
        }();
      }
      return Future<CloudPredictionSettingsDto>.value(dto);
    }
    if (method.contains('GetAndroidImeInputSettings') && androidInput != null) {
      return Future<AndroidImeInputSettingsDto>.value(androidInput!);
    }
    if (method.contains('SetAndroidImeInputSettings') && androidInput != null) {
      androidInput =
          invocation.namedArguments[#settings] as AndroidImeInputSettingsDto;
      return Future<AndroidImeInputSettingsDto>.value(androidInput!);
    }
    if (method.contains('SetMobileKeySoundSettings')) {
      final next = MobileKeySoundSettingsDto(
        enabled: invocation.namedArguments[#enabled] as bool,
        volume: invocation.namedArguments[#volume] as int,
        profile: invocation.namedArguments[#profile] as String,
        library_: const [],
        soundsDir: '',
        message: '',
      );
      if (setKeySoundRelease != null) {
        final started = setKeySoundStarted;
        final release = setKeySoundRelease!;
        setKeySoundStarted = null;
        setKeySoundRelease = null;
        return () async {
          if (started != null && !started.isCompleted) started.complete();
          await release.future;
          keySounds = next;
          return next;
        }();
      }
      keySounds = next;
      return Future<MobileKeySoundSettingsDto>.value(keySounds);
    }
    if (method.contains('GetMobileKeySoundSettings')) {
      return Future<MobileKeySoundSettingsDto>.value(keySounds);
    }
    if (method.contains('GetDesktopEnglishSwitchKey')) {
      return Future<DesktopEnglishSwitchKeyDto>.value(
        const DesktopEnglishSwitchKeyDto(key: 'shift', schemaKeys: []),
      );
    }
    if (method.contains('GetDesktopSwitcherHotkey')) {
      return Future<DesktopSwitcherHotkeyDto>.value(
        const DesktopSwitcherHotkeyDto(key: 'F4', schemaKeys: []),
      );
    }
    if (method.contains('GetKeyboardLibrary')) {
      return Future<List<KeyboardSummaryDto>>.value(const []);
    }
    throw StateError('Unexpected bridge call: $method');
  }
}

class SyncAndroidHost extends AndroidHost {
  bool granted = true;
  bool writable = true;

  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => {
    'granted': granted,
    'writable': writable,
  };

  @override
  Future<Map<String, dynamic>> imeStatus() async => {
    'enabled': true,
    'selected': true,
  };

  @override
  Future<bool> syncSystemPalette() async => false;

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
    await controller.readStateForTest();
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
      await controller.readStateForTest();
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
    await controller.readStateForTest();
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
    controller.dispose();
    controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.android,
        appVersion: 'test',
        userRoot: '/local/rime',
      ),
      android: SyncAndroidHost(),
    );
    api
      ..enabled = true
      ..syncPlatform = BridgePlatform.android
      ..androidInput = SyncCore.defaultAndroidInput;
    api.profile['settings'] = {
      'android': {'swipe_threshold_dp': 34.0},
    };
    api.cloudProfile = {
      ...api.profile,
      'settings': {
        'android': {'swipe_threshold_dp': 34.5},
      },
    };
    await controller.readStateForTest();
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
    api.cloudProfile = {
      ...api.profile,
      'active_scheme': 'xmjd',
      'packages': [
        {'scheme_key': 'xmjd', 'version': '1', 'source': 'official'},
      ],
    };
    await controller.readStateForTest();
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
    await controller.readStateForTest();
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
    await controller.readStateForTest();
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
    await controller.readStateForTest();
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
    await controller.readStateForTest();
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

      await controller.readStateForTest();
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

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(controller.lastSchemeSyncAt, '2026-12-04T08:00:00Z');

      // Dismissing records the cloud timestamp and seen profile without uploading.
      controller.dismissCloudProfileOffer();
      expect(controller.pendingCloudProfile, isNull);
      expect(api.lastSyncAt, '2026-12-04T09:30:00Z');
      expect(api.sync.lastCloudProfile, isNotNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        api.calls.where((call) => call.contains('UploadSchemeProfile')),
        isEmpty,
      );

      // Reopening with the same refused cloud profile does not prompt again.
      controller.dispose();
      api.cloudUpdateAt = '2026-12-04T09:45:00Z';
      controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNull);

      // Applying a newer cloud profile with a different theme prompts and applies its theme_id.
      controller.dispose();
      api.appliedThemes.clear();
      api.cloudUpdateAt = '2026-12-04T10:00:00Z';
      api.cloudProfile = {
        ...api.profile,
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      };
      controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(await controller.applyCloudProfile(), isTrue);
      expect(api.appliedThemes, ['keytao.macos']);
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

  test('FakeProfileSyncState matches Rust core on shared JSON cases', () {
    final raw = File(
      '../crates/keytao-app-core/fixtures/profile_sync_state_cases.json',
    ).readAsStringSync();
    final cases = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
    expect(cases, isNotEmpty);
    for (final testCase in cases) {
      final name = testCase['name'] as String;
      final fake = FakeProfileSyncState()..activeScheme = null;
      final initAccount = (testCase['initial'] as Map)['account'] as int?;
      fake.accountId = initAccount;
      final snaps = <String, ({int revision, int? account})>{};
      final uploads =
          <
            String,
            ({
              int revision,
              int? account,
              Map<String, dynamic> rawLocal,
              Map<String, dynamic> merged,
              bool wasWhole,
            })
          >{};
      final steps = (testCase['steps'] as List).cast<Map<String, dynamic>>();
      for (var i = 0; i < steps.length; i++) {
        final step = steps[i];
        final ctx = '$name step $i ($step)';
        switch (step['op'] as String) {
          case 'snapshot':
            snaps[step['save_as'] as String] = fake.snapshot();
          case 'set_follow':
            fake.setPreferences(follow: step['follow'] as bool);
          case 'corrupt_package_meta':
            fake.failNextRawExport = true;
          case 'set_settings':
            final payload = Map<String, dynamic>.from(step['settings'] as Map);
            if (step.containsKey('sync_dirty')) {
              payload['_sync_dirty'] = step['sync_dirty'];
            }
            if (step['ack_sync_at'] case final String ts) {
              payload['_ack_sync_at'] = ts;
            }
            if (step['ack_account'] case final int acc) {
              payload['_ack_account'] = acc;
            }
            if (step['ack_profile'] case final Map prof) {
              payload['_ack_profile'] = prof;
            }
            if (step['ack_kind'] case final String kind) {
              payload['_ack_kind'] = kind;
            }
            if (step['expect_error'] == true) {
              expect(
                () => fake.setPreferences(settingsPayload: payload),
                throwsStateError,
                reason: ctx,
              );
            } else {
              final res = fake.setPreferences(settingsPayload: payload);
              if (step.containsKey('expect_was_dirty')) {
                expect(res['was_dirty'], step['expect_was_dirty'], reason: ctx);
              }
            }
          case 'meta':
            final payload = <String, dynamic>{'_meta_only': true};
            if (step.containsKey('sync_dirty')) {
              payload['_sync_dirty'] = step['sync_dirty'];
            }
            if (step['upload_whole'] == true) {
              payload['_upload_whole'] = true;
            }
            if (step['ack_sync_at'] case final String ts) {
              payload['_ack_sync_at'] = ts;
            }
            if (step['ack_account'] case final int acc) {
              payload['_ack_account'] = acc;
            }
            if (step['ack_profile'] case final Map prof) {
              payload['_ack_profile'] = prof;
            }
            if (step['ack_kind'] case final String kind) {
              payload['_ack_kind'] = kind;
            }
            if (step['expect_error'] == true) {
              expect(
                () => fake.setPreferences(settingsPayload: payload),
                throwsStateError,
                reason: ctx,
              );
            } else {
              final res = fake.setPreferences(settingsPayload: payload);
              if (step.containsKey('expect_was_dirty')) {
                expect(res['was_dirty'], step['expect_was_dirty'], reason: ctx);
              }
            }
          case 'change_active_scheme':
            fake.setActiveScheme(step['scheme'] as String?);
          case 'install_package':
            fake.installPackage(
              step['scheme_key'] as String,
              step['version'] as String?,
              fromSync: step['from_sync'] == true,
            );
          case 'switch_account':
            fake.switchAccount(step['account'] as int?);
          case 'logout':
            fake.switchAccount(null);
          case 'ack':
            final snap = snaps[step['from'] as String]!;
            final omitAccount = step['omit_account'] == true;
            final payload = <String, dynamic>{
              '_meta_only': true,
              '_ack_revision': snap.revision,
              if (step['sync_at'] case final String ts) '_ack_sync_at': ts,
              if (step['ack_profile'] case final Map prof) '_ack_profile': prof,
              if (!omitAccount && snap.account != null)
                '_ack_account': snap.account,
            };
            final res = fake.setPreferences(settingsPayload: payload);
            if (step.containsKey('expect_was_dirty')) {
              expect(res['was_dirty'], step['expect_was_dirty'], reason: ctx);
            }
          case 'upload_begin':
            final snap = fake.snapshot();
            final rawLocal = fake.exportRawLocalProfile()!;
            final wasWhole = fake.uploadWholeProfile;
            final merged = FakeProfileSyncState.buildUploadProfile(
              BridgePlatform.macOs,
              rawLocal,
              fake.lastLocalProfile,
              fake.lastCloudProfile,
              uploadWholeProfile: wasWhole,
            );
            uploads[step['save_as'] as String] = (
              revision: snap.revision,
              account: snap.account,
              rawLocal: rawLocal,
              merged: merged,
              wasWhole: wasWhole,
            );
          case 'upload_finish':
            final u = uploads[step['from'] as String]!;
            fake.finishUpload(
              expectedRevision: u.revision,
              expectedAccount: u.account,
              rawLocal: u.rawLocal,
              merged: u.merged,
              updateAt: step['sync_at'] as String?,
              wasWhole: u.wasWhole,
            );
          case 'apply':
            final rawProfile = <String, dynamic>{
              'version': 1,
              'active_scheme': step['active_scheme'],
              'packages': step['packages'] ?? const <dynamic>[],
              'settings': Map<String, dynamic>.from(step['settings'] as Map),
              if (step['offer'] case final Map off) '_offer': off,
              if (step['base_from'] case final String tag)
                '_base_revision': snaps[tag]!.revision,
              if (step['sync_at'] case final String ts) '_cloud_update_at': ts,
              if (step['packages_only'] == true) '_packages_only': true,
            };
            final begun = fake.beginApply(rawProfile);
            fake.finishApply(
              expectedRevision: begun.expectedRevision,
              expectedAccount: begun.account,
              fullProfile: begun.fullProfile,
              offer: begun.offer,
              localSettings: begun.localSettings,
              cloudUpdateAt: begun.cloudUpdateAt,
              wasDirty: begun.wasDirty,
              packagesOnly: begun.packagesOnly,
            );
          case 'assert':
            final state = fake.syncStateJson();
            expect(
              fake.lastCloudProfile != null,
              fake.lastLocalProfile != null,
              reason: '$ctx: invariant seen iff base violated',
            );
            expect(state['profile_dirty'], step['dirty'], reason: ctx);
            expect(state['last_sync_at'], step['last_sync_at'], reason: ctx);
            if (step.containsKey('upload_whole_profile')) {
              expect(
                fake.uploadWholeProfile,
                step['upload_whole_profile'],
                reason: ctx,
              );
            }
            if (step.containsKey('pending_apply')) {
              expect(
                state['pending_apply'],
                step['pending_apply'],
                reason: ctx,
              );
            }
            if (step.containsKey('last_cloud_profile')) {
              expect(
                state['last_cloud_profile'],
                step['last_cloud_profile'],
                reason: ctx,
              );
            }
            if (step.containsKey('last_local_profile')) {
              expect(
                fake.lastLocalProfile,
                step['last_local_profile'],
                reason: ctx,
              );
            }
            if (step.containsKey('settings')) {
              expect(state['settings'], step['settings'], reason: ctx);
            }
            final rev = state['revision'] as int;
            if (step['revision_gt'] case final String tag) {
              expect(rev, greaterThan(snaps[tag]!.revision), reason: ctx);
            }
            if (step['revision_eq'] case final String tag) {
              expect(rev, snaps[tag]!.revision, reason: ctx);
            }
          default:
            fail('Unknown op in $ctx');
        }
      }
    }
  });

  testWidgets(
    'login before _readState ends waits and runs check once local state is read',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-early-login-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync(
          'version: 2\nthemeId: keytao.peach\nui:\n  colorScheme: auto\n',
        );
      final uiStarted = Completer<void>();
      final uiRelease = Completer<void>();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..themePath = themeFile.path
        ..unchosen = false
        ..activeTheme = 'keytao.peach'
        ..knownThemes = {'keytao.blank', 'keytao.peach', 'keytao.macos'}
        ..uiSettingsStarted = uiStarted
        ..uiSettingsRelease = uiRelease
        ..cloudUpdateAt = '2026-12-29T05:00:00Z'
        ..cloudProfile = {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.macos',
              'color_scheme': 'auto',
              'embedded_composition': true,
              'hide_candidate_panel': true,
            },
          },
        };
      api.sync.accountId = null;

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      try {
        // Start reading local state, pause mid-flight before uiSettings/theme load.
        final readFuture = c.readStateForTest();
        await uiStarted.future;

        // User logs in before _readState finishes: must NOT fetch or compare yet.
        expect(await c.login('user', 'pass'), isTrue);
        expect(
          api.calls.where((c) => c.contains('FetchSchemeProfile')),
          isEmpty,
        );
        expect(c.pendingCloudProfile, isNull);

        // Finish _readState: check runs automatically with real local keytao.peach,
        // so old-writer keytao.macos is ignored (no false fresh-install prompt!).
        uiRelease.complete();
        await readFuture;
        await tester.pump(const Duration(seconds: 2));
        expect(
          api.calls.where((c) => c.contains('FetchSchemeProfile')),
          hasLength(1),
        );
        expect(c.pendingCloudProfile, isNull);
        expect(api.activeTheme, 'keytao.peach');
        expect(
          api.calls.where((c) => c.contains('UploadSchemeProfile')),
          isEmpty,
        );
      } finally {
        c.dispose();
      }
    },
  );

  testWidgets(
    'Android without storage permission defers cloud check until storage is ready',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('keytao-android-perm-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final themeFile = File('${dir.path}/theme.yaml')
        ..writeAsStringSync('version: 2\nui:\n  colorScheme: auto\n');
      final androidHost = SyncAndroidHost()
        ..granted = false
        ..writable = false;
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
        android: androidHost,
      );
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..themePath = themeFile.path
        ..unchosen = true
        ..activeTheme = 'keytao.blank'
        ..adjustments['default'] = const ThemeAdjustmentsDto(
          accentColor: '#D87A32',
        )
        ..knownThemes = {'keytao.blank', 'keytao.macos'}
        ..cloudUpdateAt = '2026-12-29T05:00:00Z'
        ..cloudProfile = {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': <dynamic>[],
          'settings': {
            'selected_scheme': 'keytao',
            'ime_ui': {
              'theme_id': 'keytao.macos',
              'color_scheme': 'auto',
            },
          },
        };
      api.sync.accountId = null;

      try {
        await c.readStateForTest();
        expect(c.storageReady, isFalse);
        expect(c.uiSettings, isNull);

        // Login while storage permission is denied -> must NOT compare or mark checked.
        expect(await c.login('user', 'pass'), isTrue);
        expect(
          api.calls.where((c) => c.contains('FetchSchemeProfile')),
          isEmpty,
        );
        expect(c.pendingCloudProfile, isNull);

        // User grants storage permission -> _readState reads real theme + default #D87A32,
        // then cloud check runs automatically and sees non-empty default (NOT fresh install!).
        androidHost
          ..granted = true
          ..writable = true;
        await c.readStateForTest();
        await tester.pump(const Duration(seconds: 2));
        expect(c.storageReady, isTrue);
        expect(
          api.calls.where((c) => c.contains('FetchSchemeProfile')),
          hasLength(1),
        );
        expect(c.pendingCloudProfile, isNull);
        expect(api.activeAdjustment.accentColor, '#D87A32');
        expect(
          api.calls.where((c) => c.contains('UploadSchemeProfile')),
          isEmpty,
        );
      } finally {
        c.dispose();
      }
    },
  );

  testWidgets(
    'account A to B during upload of A writes nothing to B and uploads nothing to B cloud',
    (tester) async {
      final cloudA = AccountCloud('2026-12-29T06:00:');
      final cloudB = AccountCloud('2026-12-29T07:00:');
      final bSyncedProfile = {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
            'embedded_composition': true,
            'hide_candidate_panel': true,
          },
        },
      };
      final tB = cloudB.put(bSyncedProfile);
      final uploadsBBefore = cloudB.uploads;

      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloudA
        ..cloudsByAccount[2] = cloudB
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      // Pause Account A's upload in flight.
      final uploadStarted = Completer<void>();
      final uploadRelease = Completer<void>();
      api
        ..uploadStarted = uploadStarted
        ..uploadRelease = uploadRelease;

      controller.scheduleSchemeProfileSync();
      await tester.pump(const Duration(milliseconds: 850));
      await uploadStarted.future;

      // While Account A's upload is in flight, switch to Account B (already clean).
      api.sync.switchAccount(2);
      api.sync.lastSyncAt = tB;
      await controller.reloadAccountSession(checkSchemeProfile: false);
      expect(controller.accountUser?.id, 2);
      expect(controller.lastSchemeSyncAt, tB);

      // Account A's upload finishes now!
      uploadRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));

      expect(cloudA.uploads, 1);
      expect(cloudB.uploads, uploadsBBefore);
      expect(api.sync.lastSyncAt, tB);
      expect(api.sync.profileDirty, isFalse);
      expect(controller.lastSchemeSyncAt, tB);
    },
  );

  testWidgets('five consecutive starts without a change perform zero uploads', (
    tester,
  ) async {
    final cloud = AccountCloud();
    api
      ..enabled = true
      ..exportFromSavedSettings = true
      ..cloudsByAccount[1] = cloud
      ..knownThemes = {'keytao.blank'};
    api.sync.accountId = 1;
    final initial = {
      'version': 1,
      'active_scheme': 'keytao',
      'packages': <dynamic>[],
      'settings': {
        'selected_scheme': 'keytao',
        'desktop_english_switch_key': 'shift',
        'desktop_switcher_hotkey': 'F4',
        'ime_ui': {
          'theme_id': 'keytao.blank',
          'color_scheme': 'auto',
          'theme_adjustments': <String, dynamic>{},
          'embedded_composition': true,
          'hide_candidate_panel': true,
        },
      },
    };
    api.sync.lastSyncAt = cloud.put(initial);
    final baselineUploads = cloud.uploads;

    for (var start = 0; start < 5; start++) {
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      try {
        await c.readStateForTest();
        await c.loadSchemeSyncState();
        await c.reloadAccountSession();
        await tester.pump(const Duration(seconds: 2));
        expect(c.pendingCloudProfile, isNull, reason: 'start $start');
        expect(api.sync.profileDirty, isFalse, reason: 'start $start');
      } finally {
        c.dispose();
      }
    }
    expect(cloud.uploads, baselineUploads);
  });

  testWidgets(
    'failed _persistSchemeSettings stops upload with error and retries on next change or restart',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..androidInput = SyncCore.defaultAndroidInput
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      expect(await controller.setThemeAdjustment('accentColor', '#D87A32'), isTrue);
      expect(api.sync.profileDirty, isTrue);

      // Fail the settings write inside uploadSchemeProfile -> upload MUST abort with error
      // and NEVER call core.uploadSchemeProfile with stale settings.
      api.failNextSettingsWrite = true;
      expect(await controller.uploadSchemeProfile(), isFalse);
      expect(controller.schemeSyncError, isNotNull);
      expect(cloud.uploads, 0);
      expect(api.sync.profileDirty, isTrue);

      // Restarting sees profile_dirty == true from core and uploads cleanly.
      controller.dispose();
      controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(cloud.uploads, 1);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'non-theme change during applyCloudProfile schedules a follow-up upload',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      final remote = {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      };
      cloud.put(remote);
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      final applying = controller.applyCloudProfile();
      await applyStarted.future;

      // Non-theme change while applyCloudProfile is in flight.
      controller.scheduleSchemeProfileSync();
      await tester.pump();

      applyRelease.complete();
      expect(await applying, isTrue);
      expect(api.sync.profileDirty, isTrue);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(cloud.uploads, uploadsBefore + 1);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'scheduleSchemeProfileSync during _applyCloudSettings keeps dirty via _base_revision',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final settingsStarted = Completer<void>();
      final settingsRelease = Completer<void>();
      api
        ..applySettingsStarted = settingsStarted
        ..applySettingsRelease = settingsRelease;

      final applying = controller.applyCloudProfile();
      await settingsStarted.future;

      // Foreign mark arrives during _applyCloudSettings (BEFORE core.applySchemeProfile).
      controller.scheduleSchemeProfileSync();
      await tester.pump();

      settingsRelease.complete();
      expect(await applying, isTrue);
      expect(api.sync.profileDirty, isTrue);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(cloud.uploads, uploadsBefore + 1);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'edits during applyCloudProfile: setSchemeHidden and key sounds refused, library filters wait and persist',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      api.sync.settings = {
        'hidden_schemes': ['xmjd'],
      };
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'hidden_schemes': ['xmjd'],
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(controller.hiddenSchemes, contains('xmjd'));

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      final applying = controller.applyCloudProfile();
      await applyStarted.future;

      // 1. Unhiding during applyCloudProfile must be refused (never shown as done then lost).
      await controller.setSchemeHidden('xmjd', false);
      expect(controller.hiddenSchemes, contains('xmjd'));

      // 2. Key sounds during applyCloudProfile must be refused.
      expect(
        await controller.saveMobileKeySounds(
          enabled: true,
          volume: 80,
          profile: 'mechanical_blue',
        ),
        isFalse,
      );
      expect(api.keySounds.profile, 'system');

      // 3. Library filter edit waits for applyCloudProfile to finish and writes on top.
      controller.schemeLibraryTags
        ..clear()
        ..add(SchemeLibraryTag.mine);
      final saveFilters = controller.saveSchemeLibraryPreferences();
      await tester.pump();

      applyRelease.complete();
      expect(await applying, isTrue);
      await saveFilters;

      expect(controller.hiddenSchemes, contains('xmjd'));
      expect(api.sync.settings['hidden_schemes'], ['xmjd']);
      expect(
        (api.sync.settings['scheme_library'] as Map?)?['tags'],
        ['mine'],
      );
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'checkCloudProfileAfterLogin uses hydrating write was_dirty so queued edit is not cleared',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.macos'};
      api.sync.accountId = 1;
      // Old-writer cloud profile (no theme_adjustments) already synced at same timestamp (upgrade case).
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'color_scheme': 'auto',
            'embedded_composition': true,
            'hide_candidate_panel': true,
          },
        },
      });
      api.sync.lastSyncAt = cloud.updateAt;
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      // Hold Write 1 (library prefs) in _schemeSettingsWrite.
      final write1Started = Completer<void>();
      final write1Release = Completer<void>();
      api
        ..setPreferencesStarted = write1Started
        ..setPreferencesRelease = write1Release;
      final write1 = controller.saveSchemeLibraryPreferences();
      await write1Started.future;

      // Queue Write 2 (theme adjustment) behind Write 1 before login check runs.
      final write2 = controller.setThemeAdjustment('accentColor', '#D87A32');
      await tester.pump();

      // Start login check while Write 1 still holds the queue (core is still clean!).
      final check = controller.reloadAccountSession();
      await tester.pump();

      // Release Write 1 -> Write 2 marks core dirty -> Write 3 hydrates and sees was_dirty=true.
      write1Release.complete();
      await Future.wait([write1, write2, check]);

      expect(api.sync.profileDirty, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(cloud.uploads, uploadsBefore + 1);
      expect(api.sync.profileDirty, isFalse);
      expect(
        ((api.sync.settings['ime_ui'] as Map?)?['theme_adjustments']
            as Map?)?['accentColor'],
        '#D87A32',
      );
    },
  );

  testWidgets(
    '_schemeCloudAction does not leak error onto another account after switch',
    (tester) async {
      final cloudA = AccountCloud();
      final cloudB = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloudA
        ..cloudsByAccount[2] = cloudB
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      // 1. Non-modal upload fails after A -> B switch: B must see schemeSyncError == null.
      final uploadStarted = Completer<void>();
      final uploadRelease = Completer<void>();
      api
        ..failNextUpload = true
        ..uploadStarted = uploadStarted
        ..uploadRelease = uploadRelease;
      final uploading = controller.uploadSchemeProfile();
      await uploadStarted.future;

      api.sync.switchAccount(2);
      await controller.reloadAccountSession(checkSchemeProfile: false);
      expect(controller.accountUser?.id, 2);

      uploadRelease.complete();
      expect(await uploading, isFalse);
      expect(controller.accountUser?.id, 2);
      expect(controller.schemeSyncError, isNull);

      // 2. Modal uploadCloudPackage fails after B -> A switch: A must see cloudTransferError == null.
      final modalStarted = Completer<void>();
      final modalRelease = Completer<void>();
      api
        ..failNextUploadCloudPackage = true
        ..uploadStarted = modalStarted
        ..uploadRelease = modalRelease;
      final uploadingPkg = controller.uploadCloudPackage('xmjd');
      await modalStarted.future;

      api.sync.switchAccount(1);
      await controller.reloadAccountSession(checkSchemeProfile: false);
      expect(controller.accountUser?.id, 1);

      modalRelease.complete();
      expect(await uploadingPkg, isFalse);
      expect(controller.accountUser?.id, 1);
      expect(controller.cloudTransferError, isNull);
    },
  );

  testWidgets(
    'checkCloudProfileAfterLogin reads followAccountSync from core when _readState wins race with login',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      api.sync.accountId = null;

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      try {
        // Pause login() right after _setAccountUser (before loadSchemeSyncState()),
        // while c.followAccountSync is still false in memory (true in core).
        // Also hold ListCloudPackages so _readState's checkCloudProfileAfterLogin
        // holds _checkingSchemeSyncAccount while login() runs loadSchemeSyncState + check.
        final predStarted = Completer<void>();
        final predRelease = Completer<void>();
        final listStarted = Completer<void>();
        final listRelease = Completer<void>();
        api
          ..cloudPredStarted = predStarted
          ..cloudPredRelease = predRelease
          ..listCloudPackagesStarted = listStarted
          ..listCloudPackagesRelease = listRelease;

        final loginFuture = c.login('user', 'pass');
        await predStarted.future;
        expect(c.accountUser?.id, 1);
        expect(c.followAccountSync, isFalse);

        // _readState finishes while login() is paused -> starts checkCloudProfileAfterLogin().
        await c.readStateForTest();
        await listStarted.future;

        // Now login() resumes, runs loadSchemeSyncState() + checkCloudProfileAfterLogin()
        // while _readState's check still holds _checkingSchemeSyncAccount!
        predRelease.complete();
        expect(await loginFuture, isTrue);

        listRelease.complete();
        await tester.pump();

        expect(c.followAccountSync, isTrue);
        expect(
          api.calls.where((m) => m.contains('FetchSchemeProfile')),
          hasLength(1),
        );
        expect(c.pendingCloudProfile, isNotNull);
      } finally {
        c.dispose();
      }
    },
  );

  testWidgets(
    'failed write in _enqueueSchemeWrite does not block the next queued write',
    (tester) async {
      api
        ..enabled = false
        ..exportFromSavedSettings = true
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      // Pause a failing setFollowAccountSync (calls _enqueueSchemeWrite directly).
      final firstStarted = Completer<void>();
      final firstRelease = Completer<void>();
      api
        ..failNextSettingsWrite = true
        ..setPreferencesStarted = firstStarted
        ..setPreferencesRelease = firstRelease;

      final firstWrite = controller.setFollowAccountSync(true);
      await firstStarted.future;

      // Queue a second write behind the failing first write while it is still in flight.
      controller.schemeLibraryTags
        ..clear()
        ..add(SchemeLibraryTag.mine);
      final secondWrite = controller.saveSchemeLibraryPreferences();
      await tester.pump();

      // First write fails; second write MUST still run and persist.
      firstRelease.complete();
      expect(await firstWrite, isFalse);
      await secondWrite;

      expect(
        (api.sync.settings['scheme_library'] as Map?)?['tags'],
        ['mine'],
      );
    },
  );

  testWidgets(
    'P1B: applyCloudProfile is refused while saveMobileKeySounds is in flight',
    (tester) async {
      controller.dispose();
      controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
        android: SyncAndroidHost(),
      );
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..androidInput = SyncCore.defaultAndroidInput
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'android': {
            'key_sound_enabled': true,
            'key_sound_volume': 70,
            'key_sound_profile': 'waterdrop',
          },
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': 'auto',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final ksStarted = Completer<void>();
      final ksRelease = Completer<void>();
      api
        ..setKeySoundStarted = ksStarted
        ..setKeySoundRelease = ksRelease;

      final ksFuture = controller.saveMobileKeySounds(
        enabled: true,
        volume: 80,
        profile: 'mechanical_blue',
      );
      await ksStarted.future;
      expect(controller.mobileKeySoundBusy, isTrue);

      // Must be refused while mobileKeySoundBusy (same as savingTheme).
      expect(await controller.applyCloudProfile(), isFalse);
      expect(controller.pendingCloudProfile, isNotNull);

      ksRelease.complete();
      expect(await ksFuture, isTrue);
      expect(controller.mobileKeySounds?.profile, 'mechanical_blue');
      expect(
        (api.sync.settings['android'] as Map?)?['key_sound_profile'],
        'mechanical_blue',
      );
      expect(api.sync.profileDirty, isTrue);
    },
  );

  testWidgets(
    'P1E (loaded & unloaded): saveSchemeLibraryPreferences started before applyCloudProfile persists with 0 uploads',
    (tester) async {
      for (final preloaded in [true, false]) {
        final cloud = AccountCloud();
        final c = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.macOs,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
        );
        try {
          api = SyncCore()
            ..enabled = true
            ..exportFromSavedSettings = true
            ..cloudsByAccount[1] = cloud
            ..knownThemes = {'keytao.blank', 'keytao.peach'};
          api.sync.accountId = 1;
          api.sync.settings = {
            'scheme_library': {
              'tags': ['mine', 'jiandao', 'pinyin'],
              'order': ['mine', 'jiandao', 'pinyin'],
            },
          };
          cloud.put({
            'version': 1,
            'active_scheme': 'keytao',
            'packages': <dynamic>[],
            'settings': {
              'selected_scheme': 'keytao',
              'ime_ui': {
                'theme_id': 'keytao.peach',
                'color_scheme': 'dark',
                'theme_adjustments': <String, dynamic>{},
              },
            },
          });
          final uploadsBefore = cloud.uploads;
          RustLib.dispose();
          RustLib.initMock(api: api);

          await c.readStateForTest();
          if (preloaded) {
            await c.loadSchemeSyncState();
            await c.reloadAccountSession();
          } else {
            await c.reloadAccountSession(checkSchemeProfile: false);
            await c.fetchCloudProfile();
          }
          expect(c.pendingCloudProfile, isNotNull);

          final blockStarted = Completer<void>();
          final blockRelease = Completer<void>();
          Future<void>? blockingOp;
          if (preloaded) {
            // Queue saveSchemeLibraryPreferences behind an in-flight write.
            api
              ..setPreferencesStarted = blockStarted
              ..setPreferencesRelease = blockRelease;
            blockingOp = c.saveSchemeLibraryPreferences();
            await blockStarted.future;
          } else {
            // Hold _loadLocalSchemeSettings inside saveSchemeLibraryPreferences.
            api
              ..getSyncStateStarted = blockStarted
              ..getSyncStateRelease = blockRelease;
          }

          c.schemeLibraryTags
            ..clear()
            ..add(SchemeLibraryTag.mine);
          final saveLib = c.saveSchemeLibraryPreferences();
          if (!preloaded) {
            await blockStarted.future;
          } else {
            await tester.pump();
          }

          final applying = c.applyCloudProfile();
          await tester.pump();
          blockRelease.complete();
          if (blockingOp != null) await blockingOp;
          await saveLib;
          expect(await applying, isTrue);

          await tester.pump(const Duration(seconds: 2));
          expect(
            c.schemeLibraryTags,
            {SchemeLibraryTag.mine},
            reason: 'preloaded=$preloaded',
          );
          expect(
            (api.sync.settings['scheme_library'] as Map?)?['tags'],
            ['mine'],
            reason: 'preloaded=$preloaded',
          );
          expect(cloud.uploads, uploadsBefore, reason: 'preloaded=$preloaded');
          expect(api.sync.profileDirty, isFalse, reason: 'preloaded=$preloaded');
        } finally {
          c.dispose();
        }
      }
    },
  );

  testWidgets(
    'P4B: enabling followAccountSync while checkCloudProfileAfterLogin awaits listCloudPackages reruns check once',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = false
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });

      await controller.reloadAccountSession(checkSchemeProfile: false);
      final listStarted = Completer<void>();
      final listRelease = Completer<void>();
      api
        ..listCloudPackagesStarted = listStarted
        ..listCloudPackagesRelease = listRelease;

      await controller.readStateForTest();
      await listStarted.future;

      final enableFuture = controller.setFollowAccountSync(true);
      await tester.pump();
      expect(controller.followAccountSync, isTrue);

      listRelease.complete();
      expect(await enableFuture, isTrue);
      await tester.pump();

      expect(
        api.calls.where((m) => m.contains('FetchSchemeProfile')),
        hasLength(1),
      );
      expect(controller.pendingCloudProfile, isNotNull);

      // No repeat when followAccountSync stays false.
      api.calls.clear();
      api.enabled = false;
      final c2 = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      try {
        await c2.reloadAccountSession(checkSchemeProfile: false);
        await c2.readStateForTest();
        await tester.pump();
        expect(
          api.calls.where((m) => m.contains('ListCloudPackages')),
          hasLength(1),
        );
        expect(
          api.calls.where((m) => m.contains('FetchSchemeProfile')),
          isEmpty,
        );
      } finally {
        c2.dispose();
      }
    },
  );

  testWidgets(
    'P5D: _schemeCloudAction keeps error when 401 clears session to accountUser == null (modal & non-modal)',
    (tester) async {
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      // 1. Non-modal action fails with 401 and clears session.
      api
        ..failNextUpload = true
        ..clearSessionOnNextUploadFailure = true;
      expect(await controller.uploadSchemeProfile(), isFalse);
      expect(controller.accountUser, isNull);
      expect(controller.schemeSyncError, contains('请先登录'));

      // Log back in and test modal action.
      api.sync.switchAccount(1);
      await controller.reloadAccountSession(checkSchemeProfile: false);
      expect(controller.accountUser?.id, 1);

      // 2. Modal action fails with 401 and clears session.
      api
        ..failNextUploadCloudPackage = true
        ..clearSessionOnNextUploadCloudPackageFailure = true;
      expect(await controller.uploadCloudPackage('xmjd'), isFalse);
      expect(controller.accountUser, isNull);
      expect(controller.cloudTransferError, contains('请先登录'));
    },
  );

  testWidgets(
    'P6D: disposing controller while applyCloudProfile is suspended never blocks saveSchemeLibraryPreferences',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      var disposed = false;
      try {
        await c.readStateForTest();
        await c.loadSchemeSyncState();
        await c.reloadAccountSession();
        expect(c.pendingCloudProfile, isNotNull);

        final applyStarted = Completer<void>();
        final applyRelease = Completer<void>();
        api
          ..applyStarted = applyStarted
          ..applyRelease = applyRelease;

        final applying = c.applyCloudProfile();
        await applyStarted.future;

        c.schemeLibraryTags
          ..clear()
          ..add(SchemeLibraryTag.mine);
        var saveCompleted = false;
        final saveFuture = c.saveSchemeLibraryPreferences().then((_) {
          saveCompleted = true;
        });
        await tester.pump();

        disposed = true;
        c.dispose();
        await tester.pump();
        expect(saveCompleted, isTrue);
        await saveFuture;

        // Completing the suspended apply after dispose exits cleanly.
        applyRelease.complete();
        await applying;
        expect(cloud.uploads, 1);
      } finally {
        if (!disposed) c.dispose();
      }
    },
  );

  testWidgets(
    'plain applyCloudProfile owes nothing and triggers 0 uploads',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      expect(await controller.applyCloudProfile(), isTrue);
      await tester.pump(const Duration(seconds: 2));

      expect(controller.activeThemeId, 'keytao.peach');
      expect(
        (api.sync.settings['ime_ui'] as Map?)?['theme_id'],
        'keytao.peach',
      );
      expect(cloud.uploads, uploadsBefore);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'pre-apply setThemeAdjustment stays on disk when applyCloudProfile fails, with 0 uploads',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.macos'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'color_scheme': 'dark',
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      final adjStarted = Completer<void>();
      final adjRelease = Completer<void>();
      api
        ..setThemeAdjustmentStarted = adjStarted
        ..setThemeAdjustmentRelease = adjRelease
        ..failNextApply = true;

      final adjFuture = controller.setThemeAdjustment('accentColor', '#654321');
      await adjStarted.future;
      final applyFuture = controller.applyCloudProfile();
      await tester.pump();
      adjRelease.complete();

      expect(await adjFuture, isTrue);
      expect(await applyFuture, isFalse);
      await tester.pump(const Duration(seconds: 2));

      expect(controller.schemeSyncError, isNotNull);
      expect(controller.pendingCloudProfile, isNotNull);
      expect(controller.themeAdjustments.accentColor, '#654321');
      expect(
        ((api.sync.settings['ime_ui'] as Map?)?['theme_adjustments']
            as Map?)?['accentColor'],
        '#654321',
      );
      expect(api.sync.profileDirty, isTrue);
      expect(cloud.uploads, uploadsBefore);
    },
  );

  testWidgets(
    'account switch during applyCloudProfile never dirties or uploads to new account',
    (tester) async {
      final cloudA = AccountCloud();
      final cloudB = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloudA
        ..cloudsByAccount[2] = cloudB
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloudA.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBBefore = cloudB.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      final applying = controller.applyCloudProfile();
      await applyStarted.future;

      controller.schemeLibraryTags
        ..clear()
        ..add(SchemeLibraryTag.mine);
      final saveLib = controller.saveSchemeLibraryPreferences();
      await tester.pump();

      api.sync.switchAccount(2);
      await controller.reloadAccountSession(checkSchemeProfile: false);
      expect(controller.accountUser?.id, 2);

      applyRelease.complete();
      await applying;
      await saveLib;
      await tester.pump(const Duration(seconds: 2));

      expect(api.sync.profileDirty, isFalse);
      expect(cloudB.uploads, uploadsBBefore);
    },
  );

  testWidgets(
    'scheduleSchemeProfileSync during last refresh of applyCloudProfile still schedules upload',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      final refreshStarted = Completer<void>();
      final refreshRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      final applying = controller.applyCloudProfile();
      await applyStarted.future;

      api
        ..getSyncStateStarted = refreshStarted
        ..getSyncStateRelease = refreshRelease;
      applyRelease.complete();
      await refreshStarted.future;

      // Package mark arrives during the final refresh of applyCloudProfile.
      controller.scheduleSchemeProfileSync();
      await tester.pump();

      refreshRelease.complete();
      expect(await applying, isTrue);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();

      expect(cloud.uploads, uploadsBefore + 1);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'other-code writes during applyCloudProfile wait for apply to end and build from post-apply fields',
    (tester) async {
      const phases = ['applyCloudSettings', 'applySchemeProfile', 'lastRefresh'];
      const ops = ['packageMark', 'libraryFilters'];

      for (final op in ops) {
        for (final phase in phases) {
          final row = '$op x $phase';
          final cloud = AccountCloud();
          final rowApi = SyncCore()
            ..enabled = true
            ..exportFromSavedSettings = true
            ..cloudsByAccount[1] = cloud
            ..knownThemes = {'keytao.blank', 'keytao.peach'};
          rowApi.sync.accountId = 1;
          rowApi.sync.settings = {
            'scheme_library': {
              'tags': ['mine', 'jiandao', 'pinyin'],
              'order': ['mine', 'jiandao', 'pinyin'],
            },
          };
          cloud.put({
            'version': 1,
            'active_scheme': 'keytao',
            'packages': <dynamic>[],
            'settings': {
              'selected_scheme': 'keytao',
              'ime_ui': {
                'theme_id': 'keytao.peach',
                'color_scheme': 'dark',
                'theme_adjustments': <String, dynamic>{},
              },
            },
          });
          final uploadsBefore = cloud.uploads;
          RustLib.dispose();
          RustLib.initMock(api: rowApi);

          final c = AppController(
            info: const BridgeInfo(
              platform: BridgePlatform.macOs,
              appVersion: 'test',
              userRoot: '/local/rime',
            ),
          );
          try {
            await c.readStateForTest();
            await c.loadSchemeSyncState();
            await c.reloadAccountSession();
            expect(c.pendingCloudProfile, isNotNull, reason: row);

            final phaseStarted = Completer<void>();
            final phaseRelease = Completer<void>();
            Completer<void>? preApplyStarted;
            Completer<void>? preApplyRelease;
            if (phase == 'applyCloudSettings') {
              rowApi
                ..applySettingsStarted = phaseStarted
                ..applySettingsRelease = phaseRelease;
            } else if (phase == 'applySchemeProfile') {
              rowApi
                ..applyStarted = phaseStarted
                ..applyRelease = phaseRelease;
            } else {
              preApplyStarted = Completer<void>();
              preApplyRelease = Completer<void>();
              rowApi
                ..applyStarted = preApplyStarted
                ..applyRelease = preApplyRelease;
            }

            final applying = c.applyCloudProfile();
            if (phase == 'lastRefresh') {
              await preApplyStarted!.future;
              rowApi
                ..getSyncStateStarted = phaseStarted
                ..getSyncStateRelease = phaseRelease;
              preApplyRelease!.complete();
            }
            await phaseStarted.future;

            Future<void>? pendingWrite;
            var completedEarly = false;
            if (op == 'packageMark') {
              c.scheduleSchemeProfileSync();
            } else {
              c.schemeLibraryTags
                ..clear()
                ..add(SchemeLibraryTag.mine);
              pendingWrite = c.saveSchemeLibraryPreferences().then((_) {
                completedEarly = true;
              });
            }
            await tester.pump();
            expect(completedEarly, isFalse, reason: row);

            phaseRelease.complete();
            expect(await applying, isTrue, reason: row);
            if (pendingWrite != null) await pendingWrite;

            await tester.pump(const Duration(seconds: 2));
            await tester.pump();

            expect(c.activeThemeId, 'keytao.peach', reason: row);
            expect(
              (rowApi.sync.settings['ime_ui'] as Map?)?['theme_id'],
              'keytao.peach',
              reason: row,
            );
            expect(
              (rowApi.sync.settings['ime_ui'] as Map?)?['color_scheme'],
              'dark',
              reason: row,
            );
            if (op == 'libraryFilters') {
              expect(c.schemeLibraryTags, {SchemeLibraryTag.mine}, reason: row);
              expect(
                (rowApi.sync.settings['scheme_library'] as Map?)?['tags'],
                ['mine'],
                reason: row,
              );
            }
            final expectedUploads =
                op == 'libraryFilters' ? uploadsBefore : uploadsBefore + 1;
            expect(cloud.uploads, expectedUploads, reason: row);
            expect(rowApi.sync.profileDirty, isFalse, reason: row);
          } finally {
            c.dispose();
          }
        }
      }
    },
  );

  testWidgets(
    'FI-R2-4: scheduleSchemeProfileSync starts upload timer only after dirty mark lands',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();

      final markStarted = Completer<void>();
      final markRelease = Completer<void>();
      api
        ..setPreferencesStarted = markStarted
        ..setPreferencesRelease = markRelease;

      controller.scheduleSchemeProfileSync();
      await markStarted.future;

      // Timer must NOT have started before the dirty mark landed.
      await tester.pump(const Duration(seconds: 2));
      expect(cloud.uploads, 0);

      markRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();

      expect(cloud.uploads, 1);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'R3-1: setSchemeHidden queued before applyCloudProfile (loaded & unloaded) lands on disk before base revision is read',
    (tester) async {
      for (final preloaded in [true, false]) {
        final cloud = AccountCloud();
        final c = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.macOs,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
        );
        try {
          final caseApi = SyncCore()
            ..enabled = true
            ..exportFromSavedSettings = true
            ..cloudsByAccount[1] = cloud
            ..knownThemes = {'keytao.blank', 'keytao.peach'};
          caseApi.sync.accountId = 1;
          cloud.put({
            'version': 1,
            'active_scheme': 'keytao',
            'packages': <dynamic>[],
            'settings': {
              'selected_scheme': 'keytao',
              'ime_ui': {
                'theme_id': 'keytao.peach',
                'color_scheme': 'dark',
                'theme_adjustments': <String, dynamic>{},
              },
            },
          });
          RustLib.dispose();
          RustLib.initMock(api: caseApi);

          await c.readStateForTest();
          if (preloaded) {
            await c.loadSchemeSyncState();
            await c.reloadAccountSession();
          } else {
            await c.reloadAccountSession(checkSchemeProfile: false);
            await c.fetchCloudProfile();
          }
          expect(c.pendingCloudProfile, isNotNull, reason: 'preloaded=$preloaded');

          final blockStarted = Completer<void>();
          final blockRelease = Completer<void>();
          Future<void>? blockingOp;
          if (preloaded) {
            caseApi
              ..setPreferencesStarted = blockStarted
              ..setPreferencesRelease = blockRelease;
            blockingOp = c.saveSchemeLibraryPreferences();
            await blockStarted.future;
          } else {
            caseApi
              ..getSyncStateStarted = blockStarted
              ..getSyncStateRelease = blockRelease;
          }

          final hideFuture = c.setSchemeHidden('xmjd', true);
          if (!preloaded) {
            await blockStarted.future;
          } else {
            await tester.pump();
          }

          List<dynamic>? hiddenAtBaseRead;
          bool? dirtyAtBaseRead;
          caseApi.onGetSyncState = () {
            // Capture disk state when applyCloudProfile reads baseRevision.
            hiddenAtBaseRead =
                (caseApi.sync.settings['hidden_schemes'] as List?)?.toList();
            dirtyAtBaseRead = caseApi.sync.profileDirty;
          };
          caseApi.failNextApply = true;
          caseApi.nextApplyError = 'network failed';

          final applying = c.applyCloudProfile();
          await tester.pump();
          blockRelease.complete();
          if (blockingOp != null) await blockingOp;
          await hideFuture;
          expect(await applying, isFalse, reason: 'preloaded=$preloaded');

          expect(hiddenAtBaseRead, ['xmjd'], reason: 'preloaded=$preloaded');
          expect(dirtyAtBaseRead, isTrue, reason: 'preloaded=$preloaded');
          expect(
            caseApi.sync.settings['hidden_schemes'],
            ['xmjd'],
            reason: 'preloaded=$preloaded',
          );
          expect(c.isSchemeHidden('xmjd'), isTrue, reason: 'preloaded=$preloaded');
        } finally {
          c.dispose();
        }
      }
    },
  );

  testWidgets(
    'R3-2: setThemeAdjustment started before applyCloudProfile lands on disk before base revision is read',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.macos'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'color_scheme': 'dark',
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final adjStarted = Completer<void>();
      final adjRelease = Completer<void>();
      api
        ..setThemeAdjustmentStarted = adjStarted
        ..setThemeAdjustmentRelease = adjRelease;

      final adjFuture = controller.setThemeAdjustment('accentColor', '#112233');
      await adjStarted.future;

      String? accentAtBaseRead;
      bool? dirtyAtBaseRead;
      api.onGetSyncState = () {
        accentAtBaseRead =
            ((api.sync.settings['ime_ui'] as Map?)?['theme_adjustments']
                as Map?)?['accentColor'] as String?;
        dirtyAtBaseRead = api.sync.profileDirty;
      };
      api.failNextApply = true;
      api.nextApplyError = 'network failed';

      final applying = controller.applyCloudProfile();
      await tester.pump();
      adjRelease.complete();

      expect(await adjFuture, isTrue);
      expect(await applying, isFalse);

      expect(accentAtBaseRead, '#112233');
      expect(dirtyAtBaseRead, isTrue);
      expect(
        ((api.sync.settings['ime_ui'] as Map?)?['theme_adjustments']
            as Map?)?['accentColor'],
        '#112233',
      );
      expect(api.sync.profileDirty, isTrue);
      expect(cloud.uploads, uploadsBefore);
    },
  );

  testWidgets(
    'R3-3: setFollowAccountSync(true) during startup listCloudPackages waits for rerun and does not overwrite 3.0.4 cloud theme',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = false
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.macos'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
          'ime_ui': {
            'theme_id': 'keytao.macos',
            'color_scheme': 'auto',
            'embedded_composition': true,
            'hide_candidate_panel': true,
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.reloadAccountSession(checkSchemeProfile: false);
      final listStarted = Completer<void>();
      final listRelease = Completer<void>();
      api
        ..listCloudPackagesStarted = listStarted
        ..listCloudPackagesRelease = listRelease;

      await controller.readStateForTest();
      await listStarted.future;

      var enableCompleted = false;
      final enableFuture = controller.setFollowAccountSync(true).then((ok) {
        enableCompleted = true;
        return ok;
      });
      await tester.pump();
      expect(controller.followAccountSync, isTrue);
      expect(enableCompleted, isFalse);

      listRelease.complete();
      expect(await enableFuture, isTrue);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();

      expect(
        api.calls.where((m) => m.contains('FetchSchemeProfile')),
        hasLength(1),
      );
      expect(cloud.uploads, uploadsBefore);
      expect(
        (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
        'keytao.macos',
      );
      expect(controller.pendingCloudProfile, isNull);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'R3-4: programmatic saveSchemeLibraryPreferences during applyCloudProfile persists device-local filters even on 401 session expiry',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      api.sync.settings = {
        'scheme_library': {
          'tags': ['mine', 'jiandao', 'pinyin'],
          'order': ['mine', 'jiandao', 'pinyin'],
        },
      };
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease
        ..failNextApply = true
        ..clearSessionOnNextApplyFailure = true;

      final applying = controller.applyCloudProfile();
      await applyStarted.future;

      controller.schemeLibraryTags
        ..clear()
        ..add(SchemeLibraryTag.mine);
      final saveLib = controller.saveSchemeLibraryPreferences();
      await tester.pump();

      applyRelease.complete();
      expect(await applying, isFalse);
      await saveLib;
      await tester.pump(const Duration(seconds: 1));

      expect(controller.accountUser, isNull);
      expect(controller.schemeLibraryTags, {SchemeLibraryTag.mine});
      expect(
        (api.sync.settings['scheme_library'] as Map?)?['tags'],
        ['mine'],
      );
      expect(cloud.uploads, uploadsBefore);
      expect(api.sync.profileDirty, isFalse);
    },
  );

  testWidgets(
    'FI-2: throwing apply after account switch A->B clears controller.error',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      await controller.readStateForTest();
      controller.error = null;
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease
        ..failNextApply = true
        ..nextApplyError = 'apply failed for A';

      final future = controller.applyCloudProfile();
      await applyStarted.future;
      api.sync.switchAccount(2);
      applyRelease.complete();

      expect(await future, isFalse);
      expect(controller.accountUser?.id, 2);
      expect(controller.pendingCloudProfile, isNull);
      expect(controller.schemeSyncError, isNull);
      expect(controller.error, isNull);
    },
  );

  testWidgets(
    'FI-3: setFollowAccountSync(true) rerun with failing fetch never uploads',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = false
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();

      final listStarted = Completer<void>();
      final listRelease = Completer<void>();
      api
        ..listCloudPackagesStarted = listStarted
        ..listCloudPackagesRelease = listRelease;
      final loginCheck = controller.reloadAccountSession();
      await listStarted.future;

      api.failNextFetch = true;
      final enableFuture = controller.setFollowAccountSync(true);
      await tester.pump();
      listRelease.complete();
      await loginCheck;
      expect(await enableFuture, isTrue);

      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, 0);
      expect(api.sync.profileDirty, isFalse);
      expect(controller.schemeSyncError, isNotNull);
    },
  );

  testWidgets(
    'switching account sync on uploads the settings before the memory question is answered',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = false
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      controller.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 25,
        consent: 'ask',
        otherAccount: false,
        syncing: false,
      );

      expect(await controller.setFollowAccountSync(true), isTrue);
      expect(controller.shouldAskCloudConsent, isTrue);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, 1);
    },
  );

  testWidgets(
    'FI-6: deleteImportedFont in use marks profile_dirty and schedules upload',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank'};
      api.sync.accountId = 1;
      api.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
        fontFamily: 'CustomFont',
      );
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.themeAdjustments.fontFamily, 'CustomFont');
      expect(api.sync.profileDirty, isFalse);

      await controller.deleteImportedFont(family: 'CustomFont');
      expect(controller.themeAdjustments.fontFamily, isNull);
      expect(api.sync.profileDirty, isTrue);

      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, 1);
    },
  );

  testWidgets(
    'A1-2b & A1-3b & A1-3c: apply refuses core account mismatch, importKeyboardProfile refuses during apply, sync off drops offer',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      // A1-3b: importKeyboardProfile throws while _applyingCloudProfile is true.
      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;
      final applyFuture = controller.applyCloudProfile();
      await applyStarted.future;
      await expectLater(
        () => controller.importKeyboardProfile('{}'),
        throwsA(isA<StateError>()),
      );
      expect(api.calls.where((c) => c.contains('ImportKeyboard')), isEmpty);
      applyRelease.complete();
      expect(await applyFuture, isTrue);

      // A1-3c: switching sync off drops the offer.
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      await controller.fetchCloudProfile();
      expect(controller.pendingCloudProfile, isNotNull);
      expect(await controller.setFollowAccountSync(false), isTrue);
      expect(controller.pendingCloudProfile, isNull);

      // A1-2b: core switched to account 2 behind Dart's back -> apply never starts!
      expect(await controller.setFollowAccountSync(true), isTrue);
      expect(controller.pendingCloudProfile, isNotNull);
      api.calls.clear();
      api.sync.switchAccount(2);
      expect(await controller.applyCloudProfile(), isFalse);
      expect(api.calls.where((c) => c.contains('ApplySchemeProfile')), isEmpty);
      expect(api.calls.where((c) => c.contains('ApplySyncedTheme')), isEmpty);
      expect(controller.accountUser?.id, 2);
      expect(controller.pendingCloudProfile, isNull);
      expect(controller.error, isNull);
    },
  );

  testWidgets(
    'A3-1: applyCloudProfile runs in order a -> b -> c and writes nothing natively when step a fails',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      // 1. Step a fails -> ZERO native settings written, dialog remains, retry succeeds without extra upload.
      api.calls.clear();
      api.failNextApply = true;
      api.nextApplyError = 'package download 500';
      expect(await controller.applyCloudProfile(), isFalse);
      expect(controller.pendingCloudProfile, isNotNull);
      expect(
        api.calls.where((c) => c.contains('ApplySchemeProfile:packages')),
        hasLength(1),
      );
      expect(
        api.calls.where((c) => c.contains('ApplySchemeProfile:commit')),
        isEmpty,
      );
      expect(
        api.calls.where(
          (c) =>
              c.contains('ApplySyncedTheme') ||
              c.contains('SetImeUiSettings') ||
              c.contains('SetDesktopEnglishMode'),
        ),
        isEmpty,
        reason: 'nothing may be written natively when step a fails',
      );
      expect(api.activeTheme, isNot('keytao.peach'));
      expect(api.ui.colorScheme, isNot(UiColorSchemeDto.dark));
      expect(api.sync.profileDirty, isFalse);

      // 2. Retry succeeds in exact order: a (packages) -> b (native settings) -> c (commit).
      api.calls.clear();
      final uploadsBefore = cloud.uploads;
      expect(await controller.applyCloudProfile(), isTrue);
      final idxA = api.calls.indexOf('ApplySchemeProfile:packages');
      final idxTheme = api.calls.indexWhere((c) => c.contains('ApplySyncedTheme'));
      final idxUi = api.calls.indexWhere((c) => c.contains('SetImeUiSettings'));
      final idxC = api.calls.indexOf('ApplySchemeProfile:commit');
      expect(idxA, greaterThanOrEqualTo(0));
      expect(idxTheme, greaterThan(idxA));
      expect(idxUi, greaterThan(idxA));
      expect(idxC, greaterThan(idxTheme));
      expect(idxC, greaterThan(idxUi));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, uploadsBefore, reason: 'retry must not upload');
    },
  );

  testWidgets(
    'A3-2: first refusal with prior dirty changes clears dirty and leaves cloud unchanged',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      // Local changes made BEFORE first sync (seen is null, dirty is true).
      api.sync.setPreferences(
        settingsPayload: {
          'selected_scheme': 'xmjd',
          '_sync_dirty': true,
        },
      );
      expect(api.sync.profileDirty, isTrue);
      expect(api.sync.lastCloudProfile, isNull);

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      controller.dismissCloudProfileOffer();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(api.sync.profileDirty, isFalse);
      expect(api.sync.lastLocalProfile, isNotNull);
      expect(cloud.uploads, uploadsBefore, reason: 'first refusal must not overwrite cloud');
      expect(
        (cloud.profile!['settings'] as Map)['ime_ui']['theme_id'],
        'keytao.peach',
      );
    },
  );

  testWidgets(
    'A4-D6-FI3: Step c receives nextRevision after Step a package install bumps revision',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
          {'scheme_key': 'xmjd', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      int? stepCBaseRevision;
      int? revisionBeforeStepA;
      api.onBeforeApplyProfile = (raw) {
        if (raw['_packages_only'] == true) {
          revisionBeforeStepA = (raw['_base_revision'] as num?)?.toInt();
        } else {
          stepCBaseRevision = (raw['_base_revision'] as num?)?.toInt();
        }
      };

      expect(await controller.applyCloudProfile(), isTrue);
      expect(revisionBeforeStepA, isNotNull);
      expect(
        stepCBaseRevision,
        greaterThan(revisionBeforeStepA!),
        reason: 'Step c must receive nextRevision from Step a after package install, not stale baseRevision (D6-FI3)',
      );
      expect(api.sync.profileDirty, isFalse);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(
        cloud.uploads,
        uploadsBefore,
        reason: 'matching revision in Step c must not trigger an unwanted upload',
      );
    },
  );

  testWidgets(
    'A4-D6-FI4: failed Step a after package 1 bumps revision refreshes revision before first refusal',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
          {'scheme_key': 'xmjd', 'version': '1', 'source': 'official'},
          {'scheme_key': 'txjx', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      final uploadsBefore = cloud.uploads;

      // Prior local change before first sync (dirty=true, seen=null).
      api.sync.setPreferences(
        settingsPayload: {'selected_scheme': 'xmjd', '_sync_dirty': true},
      );
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      // Step a installs pkg 1 (bumping revision) then fails on pkg 2.
      api.failNextApply = true;
      api.nextApplyError = 'pkg2 download failed';
      api.onBeforeApplyProfile = (raw) {
        if (raw['_packages_only'] == true) {
          api.sync.installPackage('xmjd', '1', fromSync: true);
        }
      };

      expect(await controller.applyCloudProfile(), isFalse);
      expect(controller.pendingCloudProfile, isNotNull);

      // Refusal after failed Step a must use the refreshed revision from finally (D6-FI4).
      controller.dismissCloudProfileOffer();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(
        api.sync.profileDirty,
        isFalse,
        reason: 'refusal must see refreshed revision and clear dirty on first contact',
      );
      expect(
        cloud.uploads,
        uploadsBefore,
        reason: 'stale revision on refusal must not upload over cloud',
      );
    },
  );

  final libraryFilterFirst = ValueVariant({false, true});
  testWidgets(
    'A4-R5: startup finishes saved pending_apply before hydration and clears it if finishing fails',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;

      Map<String, dynamic> macProfile(String cs) => {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': cs,
            'theme_adjustments': <String, dynamic>{},
            'embedded_composition': true,
            'hide_candidate_panel': true,
            'candidate_panel_max_width': null,
          },
        },
      };
      final cloudV1 = macProfile('light');
      final cloudV2 = macProfile('dark');
      final cloudV3 = macProfile('auto');

      // Synced at v1 (light), Step a saved pending_apply(v2 dark), Step b wrote native dark, killed before Step c;
      // meanwhile cloud moved to v3 (auto).
      api.sync
        ..lastSyncAt = '2026-12-29T01:00:00Z'
        ..lastCloudProfile = cloudV1
        ..lastLocalProfile = cloudV1
        ..settings = Map<String, dynamic>.from(cloudV1['settings'] as Map)
        ..profileDirty = false
        ..pendingApply = {
          'profile': cloudV2,
          'offer': {
            'version': 1,
            'active_scheme': null,
            'packages': const <dynamic>[],
            'settings': {'ime_ui': {'color_scheme': 'dark'}},
          },
          'update_at': '2026-12-29T02:00:00Z',
        };
      api.colorScheme = UiColorSchemeDto.dark;
      cloud.put(cloudV3);
      final uploadsBefore = cloud.uploads;

      if (libraryFilterFirst.currentValue!) {
        // A choice saved before this device's settings were read settles nothing.
        await controller.loadSchemeSyncState();
        await controller.saveSchemeLibraryPreferences();
        expect(api.sync.pendingApply, isNotNull);
      }
      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      // Pending apply finished before hydration; now dialog asks for v3 (auto).
      expect(api.sync.pendingApply, isNull);
      expect(api.sync.profileDirty, isFalse);
      expect(controller.pendingCloudProfile, isNotNull);

      // Refusing v3 (auto) must NOT upload old dark over Mac's newer auto!
      controller.dismissCloudProfileOffer();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, uploadsBefore);
      expect(
        (cloud.profile!['settings'] as Map)['ime_ui']['color_scheme'],
        'auto',
      );
    },
    variant: libraryFilterFirst,
  );

  testWidgets(
    'refusing after an accept that failed halfway leaves no change to upload',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      Future<void> startApp() async {
        controller.dispose();
        controller = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.macOs,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
        );
        await controller.readStateForTest();
        await controller.loadSchemeSyncState();
        await controller.reloadAccountSession();
      }

      await startApp();
      expect(await controller.uploadSchemeProfile(), isTrue);
      expect(api.sync.profileDirty, isFalse);

      Map<String, dynamic> withScheme(String colorScheme) {
        final next =
            jsonDecode(jsonEncode(cloud.profile)) as Map<String, dynamic>;
        next['settings']['ime_ui']['color_scheme'] = colorScheme;
        return next;
      }

      cloud.put(withScheme('dark'));
      await startApp();
      expect(controller.pendingCloudProfile, isNotNull);
      // The settings are written, then saving the accept fails.
      api.onBeforeApplyProfile = (raw) =>
          api.failNextApply = raw['_packages_only'] != true;
      expect(await controller.applyCloudProfile(), isFalse);
      api.onBeforeApplyProfile = null;
      expect(api.colorScheme, UiColorSchemeDto.dark);
      expect(api.sync.pendingApply, isNotNull);
      final uploads = cloud.uploads;

      controller.dismissCloudProfileOffer();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(api.sync.pendingApply, isNull);
      expect(api.sync.profileDirty, isFalse);
      expect(cloud.uploads, uploads);

      // Another device has moved on: the half-applied value stays off the cloud.
      cloud.put(withScheme('light'));
      await startApp();
      expect(api.sync.profileDirty, isFalse);
      controller.dismissCloudProfileOffer();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(cloud.uploads, uploads + 1);
      expect(cloud.profile!['settings']['ime_ui']['color_scheme'], 'light');
    },
  );

  testWidgets(
    'A5-R2: failed hydration write keeps pending_apply intact and next start reconciles cleanly',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      Map<String, dynamic> macProfile(String cs) => {
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'desktop_english_switch_key': 'shift',
          'desktop_switcher_hotkey': 'F4',
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': cs,
            'theme_adjustments': <String, dynamic>{},
            'embedded_composition': true,
            'hide_candidate_panel': true,
            'candidate_panel_max_width': null,
          },
        },
      };
      final cloudV1 = macProfile('light');
      final cloudV2 = macProfile('dark');
      cloud.put(cloudV2);
      api.sync
        ..lastSyncAt = '2026-12-29T01:00:00Z'
        ..lastCloudProfile = cloudV1
        ..lastLocalProfile = cloudV1
        ..settings = Map<String, dynamic>.from(cloudV1['settings'] as Map)
        ..pendingApply = {
          'profile': cloudV2,
          'offer': {
            'version': 1,
            'active_scheme': null,
            'packages': const <dynamic>[],
            'settings': {'ime_ui': {'color_scheme': 'dark'}},
          },
          'update_at': cloud.updateAt,
        };
      api.colorScheme = UiColorSchemeDto.dark;
      api.failNextSettingsWrite = true;

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(
        api.sync.pendingApply,
        isNotNull,
        reason: 'failed hydration write must leave pending_apply untouched',
      );
      expect(cloud.uploads, 1, reason: 'no upload may start before comparison');

      // Retry check succeeds: adopts dark into saved+base, clears pending_apply, silent ack!
      await controller.reloadAccountSession();
      expect(api.sync.pendingApply, isNull);
      expect(api.sync.profileDirty, isFalse);
      expect(controller.pendingCloudProfile, isNull);
      expect(cloud.uploads, 1);
    },
  );

  testWidgets(
    'A5-R1..R5: interrupted accept preserves outside changes (same & different setting) and offline edits',
    (tester) async {
      // (a) Same setting changed outside to `auto` between kill and start -> never overwritten, asks again.
      {
        final cloud = AccountCloud();
        api
          ..enabled = true
          ..exportFromSavedSettings = true
          ..cloudsByAccount[1] = cloud
          ..knownThemes = {'keytao.blank'};
        api.sync.accountId = 1;
        final v1 = {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': [
            {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
          ],
          'settings': {
            'selected_scheme': 'keytao',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'color_scheme': 'light',
              'theme_adjustments': <String, dynamic>{},
            },
          },
        };
        final v2 = {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': [
            {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
          ],
          'settings': {
            'selected_scheme': 'keytao',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'color_scheme': 'dark',
              'theme_adjustments': <String, dynamic>{},
            },
          },
        };
        cloud.put(v2);
        api.sync
          ..lastSyncAt = '2026-12-29T01:00:00Z'
          ..lastCloudProfile = v1
          ..lastLocalProfile = v1
          ..settings = Map<String, dynamic>.from(v1['settings'] as Map)
          ..profileDirty = false
          ..pendingApply = {
            'profile': v2,
            'offer': {
              'version': 1,
              'active_scheme': null,
              'packages': const <dynamic>[],
              'settings': {'ime_ui': {'color_scheme': 'dark'}},
            },
            'update_at': cloud.updateAt,
          };
        api.colorScheme = UiColorSchemeDto.auto;

        await controller.readStateForTest();
        await controller.loadSchemeSyncState();
        await controller.reloadAccountSession();
        expect(api.colorScheme, UiColorSchemeDto.auto);
        expect(api.sync.pendingApply, isNull);
        expect(api.sync.profileDirty, isTrue);
        expect(controller.pendingCloudProfile, isNotNull);

        controller.dismissCloudProfileOffer();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(
          (cloud.profile!['settings'] as Map)['ime_ui']['color_scheme'],
          'auto',
        );
      }

      // (f) Offline at next start -> reconciles pending_apply without uploading;
      // user edits another setting offline -> online delivers it without losing dark.
      {
        final cloud = AccountCloud();
        final c2 = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.macOs,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
        );
        addTearDown(c2.dispose);
        Map<String, dynamic> macProfile(String cs) => {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': [
            {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
          ],
          'settings': {
            'selected_scheme': 'keytao',
            'desktop_english_switch_key': 'shift',
            'desktop_switcher_hotkey': 'F4',
            'ime_ui': {
              'theme_id': 'keytao.blank',
              'color_scheme': cs,
              'theme_adjustments': <String, dynamic>{},
              'embedded_composition': true,
              'hide_candidate_panel': true,
              'candidate_panel_max_width': null,
            },
          },
        };
        final v1 = macProfile('light');
        final v2 = macProfile('dark');
        cloud.put(v2);
        api
          ..cloudsByAccount[1] = cloud
          ..colorScheme = UiColorSchemeDto.dark
          ..failNextFetch = true;
        api.sync
          ..accountId = 1
          ..lastSyncAt = '2026-12-29T01:00:00Z'
          ..lastCloudProfile = v1
          ..lastLocalProfile = v1
          ..settings = Map<String, dynamic>.from(v1['settings'] as Map)
          ..profileDirty = false
          ..pendingApply = {
            'profile': v2,
            'offer': {
              'version': 1,
              'active_scheme': null,
              'packages': const <dynamic>[],
              'settings': {'ime_ui': {'color_scheme': 'dark'}},
            },
            'update_at': cloud.updateAt,
          };

        await c2.readStateForTest();
        await c2.loadSchemeSyncState();
        await c2.reloadAccountSession();
        expect(api.sync.pendingApply, isNull);
        expect(api.sync.profileDirty, isFalse);
        expect(cloud.uploads, 1);

        // User edits theme adjustment while still offline (before online check):
        await c2.setThemeAdjustment('accentColor', '#D87A32');
        await tester.pump(const Duration(seconds: 2));
        expect(cloud.uploads, 1, reason: 'no upload before online check completes');

        // Online check runs: dark already matches -> silent ack + auto-upload of accentColor!
        await c2.reloadAccountSession();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(c2.pendingCloudProfile, isNull);
        expect(cloud.uploads, 2);
        expect(
          ((cloud.profile!['settings'] as Map)['ime_ui']['theme_adjustments']
              as Map)['accentColor'],
          '#D87A32',
        );
        expect(
          (cloud.profile!['settings'] as Map)['ime_ui']['color_scheme'],
          'dark',
        );
      }
    },
  );

  testWidgets(
    'A4-R7: post-Step-c snapshot carries _ack_account and is refused when account switched',
    (tester) async {
      final cloud = AccountCloud();
      api
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': [
          {'scheme_key': 'keytao', 'version': '1', 'source': 'official'},
        ],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });

      await controller.readStateForTest();
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      var switchedToAccountB = false;
      api.onBeforeApplyProfile = (raw) {
        if (raw['_packages_only'] != true) {
          // Immediately after Step c finishes (before Dart post-c snapshot), core switches to account 2.
          scheduleMicrotask(() {
            if (!switchedToAccountB) {
              switchedToAccountB = true;
              api.sync.switchAccount(2);
              api.sync.settings = {'selected_scheme': 'txjx'};
            }
          });
        }
      };

      await controller.applyCloudProfile();
      // Account 2's settings must stay untouched (refused by _ack_account check).
      expect(api.sync.accountId, 2);
      expect(api.sync.settings['selected_scheme'], 'txjx');
      expect(api.sync.profileDirty, isFalse);
    },
  );

  for (final platform in [BridgePlatform.android, BridgePlatform.ios]) {
    testWidgets(
      '$platform applyCloudProfile ignores android.embedded_composition so cloud never overrides phone embedded mode',
      (tester) async {
        controller.dispose();
        api.androidInput = SyncCore.defaultAndroidInput;
        controller = AppController(
          info: BridgeInfo(
            platform: platform,
            appVersion: 'test',
            userRoot: '/local/rime',
          ),
          android: SyncAndroidHost(),
        );
        controller.pendingCloudProfile = {
          ...api.profile,
          'settings': {
            'android': {
              'haptics_enabled': false,
              'embedded_composition': true,
            },
          },
        };
        expect(await controller.applyCloudProfile(), isTrue);
        expect(controller.androidSettings?.hapticsEnabled, isFalse);
        expect(controller.androidSettings?.embeddedComposition, isFalse);
      },
    );
  }
}
