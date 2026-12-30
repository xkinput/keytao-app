import 'dart:convert';
import 'dart:io';

import '../platform/android_host.dart';
import '../platform/ios_host.dart';
import '../rust/api/types.dart';

/// Compact last-known startup state stored in one small JSON file so the first
/// Flutter frame renders the complete workbench without skeletons or disabled
/// buttons while background verification runs.
class StartupSnapshot {
  const StartupSnapshot({
    this.onboardingCompleted,
    required this.inputEngine,
    required this.inputEngineEnabled,
    required this.scheme,
    this.local,
    this.currentSchemaId,
    this.schemas = const [],
    this.activeSchemaLogoPath,
    this.isolatedPackages = const [],
    this.installedPackages = const [],
    this.libjdAvailable = false,
    this.libjdInstalledVersion,
    this.uiSettings,
    this.activeThemeId,
    this.androidSettings,
    this.candidatePageSize,
    this.candidatePreviewKey,
    this.candidatePreviewTheme,
    this.storageGranted,
    this.imeEnabled,
    this.iosKeyboardEnabled,
    this.iosKeyboardFullAccess,
    this.userRoot,
  });

  static const int currentVersion = 1;
  static const String fileName = 'startup-snapshot.json';

  final bool? onboardingCompleted;
  final String inputEngine;
  final bool inputEngineEnabled;
  final String scheme;
  final LocalSchemaDto? local;
  final String? currentSchemaId;
  final List<SchemaDto> schemas;
  final String? activeSchemaLogoPath;
  final List<IsolatedPackageDto> isolatedPackages;
  final List<InstalledPackageDto> installedPackages;
  final bool libjdAvailable;
  final String? libjdInstalledVersion;
  final ImeUiSettingsDto? uiSettings;
  final String? activeThemeId;
  final AndroidImeInputSettingsDto? androidSettings;
  final int? candidatePageSize;
  final String? candidatePreviewKey;
  final Map<String, dynamic>? candidatePreviewTheme;
  final bool? storageGranted;
  final bool? imeEnabled;
  final bool? iosKeyboardEnabled;
  final bool? iosKeyboardFullAccess;
  final String? userRoot;

  String encode() => jsonEncode({
    'version': currentVersion,
    if (onboardingCompleted != null) 'onboardingCompleted': onboardingCompleted,
    'inputEngine': inputEngine,
    'inputEngineEnabled': inputEngineEnabled,
    'scheme': scheme,
    if (local case final l?) 'local': _encodeLocal(l),
    if (currentSchemaId != null) 'currentSchemaId': currentSchemaId,
    'schemas': [
      for (final s in schemas) {'id': s.id, 'name': s.name},
    ],
    if (activeSchemaLogoPath != null)
      'activeSchemaLogoPath': activeSchemaLogoPath,
    'isolatedPackages': [
      for (final p in isolatedPackages) _encodeIsolated(p),
    ],
    'installedPackages': [
      for (final p in installedPackages) _encodeInstalled(p),
    ],
    'libjdAvailable': libjdAvailable,
    if (libjdInstalledVersion != null)
      'libjdInstalledVersion': libjdInstalledVersion,
    if (uiSettings case final u?) 'uiSettings': _encodeUiSettings(u),
    if (activeThemeId != null) 'activeThemeId': activeThemeId,
    if (androidSettings case final a?)
      'androidSettings': _encodeAndroidSettings(a),
    if (candidatePageSize != null) 'candidatePageSize': candidatePageSize,
    if (candidatePreviewKey != null && candidatePreviewTheme != null) ...{
      'candidatePreviewKey': candidatePreviewKey,
      'candidatePreviewTheme': candidatePreviewTheme,
    },
    if (storageGranted != null) 'storageGranted': storageGranted,
    if (imeEnabled != null) 'imeEnabled': imeEnabled,
    if (iosKeyboardEnabled != null) 'iosKeyboardEnabled': iosKeyboardEnabled,
    if (iosKeyboardFullAccess != null)
      'iosKeyboardFullAccess': iosKeyboardFullAccess,
    if (userRoot != null && userRoot!.isNotEmpty) 'userRoot': userRoot,
  });

  /// Returns `null` when [raw] is missing, invalid JSON, or incompatible.
  static StartupSnapshot? tryDecode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['version'] != currentVersion) return null;
      final inputEngine = decoded['inputEngine'];
      final inputEngineEnabled = decoded['inputEngineEnabled'];
      final scheme = decoded['scheme'];
      if (inputEngine is! String ||
          (inputEngine != 'rime' && inputEngine != 'libjd_engine') ||
          inputEngineEnabled is! bool ||
          scheme is! String ||
          scheme.isEmpty) {
        return null;
      }
      final local = _decodeLocal(decoded['local']);
      if (decoded['local'] != null && local == null) return null;
      final schemas = _decodeSchemas(decoded['schemas']);
      if (schemas == null) return null;
      final isolated = _decodeIsolatedList(decoded['isolatedPackages']);
      if (isolated == null) return null;
      final installed = _decodeInstalledList(decoded['installedPackages']);
      if (installed == null) return null;
      final uiSettings = _decodeUiSettings(decoded['uiSettings']);
      if (decoded['uiSettings'] != null && uiSettings == null) return null;
      final androidSettings = _decodeAndroidSettings(
        decoded['androidSettings'],
      );
      if (decoded['androidSettings'] != null && androidSettings == null) {
        return null;
      }
      final previewThemeRaw = decoded['candidatePreviewTheme'];
      final previewTheme = previewThemeRaw is Map<String, dynamic>
          ? previewThemeRaw
          : null;
      final previewKey = decoded['candidatePreviewKey'] is String
          ? decoded['candidatePreviewKey'] as String
          : null;
      return StartupSnapshot(
        onboardingCompleted: decoded['onboardingCompleted'] as bool?,
        inputEngine: inputEngine,
        inputEngineEnabled: inputEngineEnabled,
        scheme: scheme,
        local: local,
        currentSchemaId: decoded['currentSchemaId'] as String?,
        schemas: schemas,
        activeSchemaLogoPath: decoded['activeSchemaLogoPath'] as String?,
        isolatedPackages: isolated,
        installedPackages: installed,
        libjdAvailable: decoded['libjdAvailable'] == true,
        libjdInstalledVersion: decoded['libjdInstalledVersion'] as String?,
        uiSettings: uiSettings,
        activeThemeId: decoded['activeThemeId'] as String?,
        androidSettings: androidSettings,
        candidatePageSize: (decoded['candidatePageSize'] as num?)?.toInt(),
        candidatePreviewKey: previewTheme != null ? previewKey : null,
        candidatePreviewTheme: previewKey != null ? previewTheme : null,
        storageGranted: decoded['storageGranted'] as bool?,
        imeEnabled: decoded['imeEnabled'] as bool?,
        iosKeyboardEnabled: decoded['iosKeyboardEnabled'] as bool?,
        iosKeyboardFullAccess: decoded['iosKeyboardFullAccess'] as bool?,
        userRoot: decoded['userRoot'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> _encodeLocal(LocalSchemaDto l) => {
    'installed': l.installed,
    'deployed': l.deployed,
    'buildAvailable': l.buildAvailable,
    if (l.version != null) 'version': l.version,
    'schemas': l.schemas,
    if (l.installedScheme != null) 'installedScheme': l.installedScheme,
    if (l.installedSchemeVersion != null)
      'installedSchemeVersion': l.installedSchemeVersion,
    if (l.deployWarning != null) 'deployWarning': l.deployWarning,
  };

  static LocalSchemaDto? _decodeLocal(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map<String, dynamic>) return null;
    final installed = raw['installed'];
    final deployed = raw['deployed'];
    final buildAvailable = raw['buildAvailable'];
    final schemas = raw['schemas'];
    if (installed is! bool ||
        deployed is! bool ||
        buildAvailable is! bool ||
        schemas is! List ||
        !schemas.every((e) => e is String)) {
      return null;
    }
    return LocalSchemaDto(
      installed: installed,
      deployed: deployed,
      buildAvailable: buildAvailable,
      version: raw['version'] as String?,
      schemas: schemas.cast<String>(),
      installedScheme: raw['installedScheme'] as String?,
      installedSchemeVersion: raw['installedSchemeVersion'] as String?,
      deployWarning: raw['deployWarning'] as String?,
    );
  }

  static List<SchemaDto>? _decodeSchemas(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) return null;
    final out = <SchemaDto>[];
    for (final item in raw) {
      if (item is! Map<String, dynamic>) return null;
      final id = item['id'];
      final name = item['name'];
      if (id is! String || name is! String) return null;
      out.add(SchemaDto(id: id, name: name));
    }
    return out;
  }

  static Map<String, dynamic> _encodeIsolated(IsolatedPackageDto p) => {
    'packageKey': p.packageKey,
    'displayName': p.displayName,
    'active': p.active,
    'ready': p.ready,
    'engine': p.engine,
    'schemas': [
      for (final s in p.schemas) {'id': s.id, 'name': s.name},
    ],
  };

  static List<IsolatedPackageDto>? _decodeIsolatedList(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) return null;
    final out = <IsolatedPackageDto>[];
    for (final item in raw) {
      if (item is! Map<String, dynamic>) return null;
      final key = item['packageKey'];
      final name = item['displayName'];
      final active = item['active'];
      final ready = item['ready'];
      final engine = item['engine'];
      final schemas = _decodeSchemas(item['schemas']);
      if (key is! String ||
          name is! String ||
          active is! bool ||
          ready is! bool ||
          engine is! String ||
          schemas == null) {
        return null;
      }
      out.add(
        IsolatedPackageDto(
          packageKey: key,
          displayName: name,
          active: active,
          ready: ready,
          engine: engine,
          schemas: schemas,
        ),
      );
    }
    return out;
  }

  static Map<String, dynamic> _encodeInstalled(InstalledPackageDto p) => {
    'schemeKey': p.schemeKey,
    if (p.version != null) 'version': p.version,
    'active': p.active,
    'inUse': p.inUse,
    'hasPackageZip': p.hasPackageZip,
    'supportsUserWords': p.supportsUserWords,
    if (p.source != null) 'source': p.source,
    if (p.displayName != null) 'displayName': p.displayName,
    if (p.logoPath != null) 'logoPath': p.logoPath,
    'engine': p.engine,
  };

  static List<InstalledPackageDto>? _decodeInstalledList(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) return null;
    final out = <InstalledPackageDto>[];
    for (final item in raw) {
      if (item is! Map<String, dynamic>) return null;
      final key = item['schemeKey'];
      final active = item['active'];
      final hasZip = item['hasPackageZip'];
      if (key is! String || active is! bool || hasZip is! bool) return null;
      out.add(
        InstalledPackageDto(
          schemeKey: key,
          version: item['version'] as String?,
          active: active,
          inUse: item['inUse'] as bool? ?? active,
          hasPackageZip: hasZip,
          supportsUserWords: item['supportsUserWords'] as bool? ?? true,
          source: item['source'] as String?,
          displayName: item['displayName'] as String?,
          logoPath: item['logoPath'] as String?,
          engine: item['engine'] as String? ?? 'rime',
        ),
      );
    }
    return out;
  }

  static Map<String, dynamic> _encodeUiSettings(ImeUiSettingsDto u) => {
    'colorScheme': u.colorScheme.name,
    'effectiveColorScheme': u.effectiveColorScheme.name,
    'orientation': u.orientation.name,
    'embeddedComposition': u.embeddedComposition,
    'hideCandidatePanel': u.hideCandidatePanel,
    'showTrayModeIndicator': u.showTrayModeIndicator,
    if (u.candidatePanelMaxWidth != null)
      'candidatePanelMaxWidth': u.candidatePanelMaxWidth,
    'effectiveEmbeddedComposition': u.effectiveEmbeddedComposition,
    'accentColor': u.accentColor,
    if (u.accentColorOverride != null)
      'accentColorOverride': u.accentColorOverride,
    'fontSize': u.fontSize,
    if (u.cornerRadius != null) 'cornerRadius': u.cornerRadius,
    'backgroundColor': u.backgroundColor,
    if (u.themePath != null) 'themePath': u.themePath,
    'themeExists': u.themeExists,
  };

  static ImeUiSettingsDto? _decodeUiSettings(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map<String, dynamic>) return null;
    final csName = raw['colorScheme'];
    final effName = raw['effectiveColorScheme'];
    final oriName = raw['orientation'];
    if (csName is! String || effName is! String || oriName is! String) {
      return null;
    }
    final cs = UiColorSchemeDto.values
        .where((e) => e.name == csName)
        .firstOrNull;
    final eff = EffectiveColorSchemeDto.values
        .where((e) => e.name == effName)
        .firstOrNull;
    final ori = PanelOrientationDto.values
        .where((e) => e.name == oriName)
        .firstOrNull;
    if (cs == null || eff == null || ori == null) return null;
    final fontSize = (raw['fontSize'] as num?)?.toDouble();
    final accentColor = raw['accentColor'];
    final backgroundColor = raw['backgroundColor'];
    if (fontSize == null || accentColor is! String || backgroundColor is! String) {
      return null;
    }
    return ImeUiSettingsDto(
      colorScheme: cs,
      effectiveColorScheme: eff,
      orientation: ori,
      embeddedComposition: raw['embeddedComposition'] == true,
      hideCandidatePanel: raw['hideCandidatePanel'] == true,
      showTrayModeIndicator: raw['showTrayModeIndicator'] == true,
      candidatePanelMaxWidth: (raw['candidatePanelMaxWidth'] as num?)?.toDouble(),
      effectiveEmbeddedComposition: raw['effectiveEmbeddedComposition'] == true,
      accentColor: accentColor,
      accentColorOverride: raw['accentColorOverride'] as String?,
      fontSize: fontSize,
      cornerRadius: (raw['cornerRadius'] as num?)?.toDouble(),
      backgroundColor: backgroundColor,
      themePath: raw['themePath'] as String?,
      themeExists: raw['themeExists'] == true,
      message: '',
    );
  }

  static Map<String, dynamic> _encodeAndroidSettings(
    AndroidImeInputSettingsDto a,
  ) => {
    'hapticsEnabled': a.hapticsEnabled,
    'hapticIntensity': a.hapticIntensity,
    'enterKeyBehavior': a.enterKeyBehavior,
    'keyPreviewEnabled': a.keyPreviewEnabled,
    'longPressDelayMs': a.longPressDelayMs,
    'keyboardHeightScale': a.keyboardHeightScale,
    'deleteSpeed': a.deleteSpeed,
    'englishMode': a.englishMode,
    'backspaceGestureMode': a.backspaceGestureMode,
    'keyboardHeightDp': a.keyboardHeightDp,
    'candidateBarHeightDp': a.candidateBarHeightDp,
    'swipeThresholdDp': a.swipeThresholdDp,
    'keySoundEnabled': a.keySoundEnabled,
    'keySoundVolume': a.keySoundVolume,
    'keyHintVisible': a.keyHintVisible,
    'mnemonicHintsEnabled': a.mnemonicHintsEnabled,
    'flickKeysEnabled': a.flickKeysEnabled,
    'numberRowEnabled': a.numberRowEnabled,
    'candidateFontScale': a.candidateFontScale,
    'doubleSpacePeriodEnabled': a.doubleSpacePeriodEnabled,
    'symbolAutoReturn': a.symbolAutoReturn,
    'phrases': a.phrases,
    'clipboardHistoryEnabled': a.clipboardHistoryEnabled,
    'clipboardHistoryLimit': a.clipboardHistoryLimit,
    'clipboardSuggestionEnabled': a.clipboardSuggestionEnabled,
    'clipboardSuggestionTimeoutSec': a.clipboardSuggestionTimeoutSec,
    'clipboardReturnAfterPaste': a.clipboardReturnAfterPaste,
    'clipboardHideSensitive': a.clipboardHideSensitive,
    'floatingPortraitEnabled': a.floatingPortraitEnabled,
    'floatingPortraitScale': a.floatingPortraitScale,
    'floatingLandscapeEnabled': a.floatingLandscapeEnabled,
    'floatingLandscapeScale': a.floatingLandscapeScale,
    if (a.keyboardLayoutJson != null) 'keyboardLayoutJson': a.keyboardLayoutJson,
  };

  static AndroidImeInputSettingsDto? _decodeAndroidSettings(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map<String, dynamic>) return null;
    final phrases = raw['phrases'];
    if (phrases is! List || !phrases.every((e) => e is String)) return null;
    return AndroidImeInputSettingsDto(
      hapticsEnabled: raw['hapticsEnabled'] as bool? ?? true,
      hapticIntensity: (raw['hapticIntensity'] as num?)?.toInt() ?? 42,
      enterKeyBehavior: raw['enterKeyBehavior'] as String? ?? 'system',
      keyPreviewEnabled: raw['keyPreviewEnabled'] as bool? ?? true,
      longPressDelayMs: (raw['longPressDelayMs'] as num?)?.toInt() ?? 300,
      keyboardHeightScale: (raw['keyboardHeightScale'] as num?)?.toInt() ?? 100,
      deleteSpeed: raw['deleteSpeed'] as String? ?? 'standard',
      englishMode: raw['englishMode'] as String? ?? 'schema',
      backspaceGestureMode:
          raw['backspaceGestureMode'] as String? ?? 'immediate',
      keyboardHeightDp: (raw['keyboardHeightDp'] as num?)?.toInt() ?? 238,
      candidateBarHeightDp: (raw['candidateBarHeightDp'] as num?)?.toInt() ?? 50,
      swipeThresholdDp: (raw['swipeThresholdDp'] as num?)?.toDouble() ?? 34.0,
      keySoundEnabled: raw['keySoundEnabled'] as bool? ?? false,
      keySoundVolume: (raw['keySoundVolume'] as num?)?.toInt() ?? 100,
      keyHintVisible: raw['keyHintVisible'] as bool? ?? true,
      mnemonicHintsEnabled: raw['mnemonicHintsEnabled'] as bool? ?? false,
      flickKeysEnabled: raw['flickKeysEnabled'] as bool? ?? true,
      numberRowEnabled: raw['numberRowEnabled'] as bool? ?? false,
      candidateFontScale: (raw['candidateFontScale'] as num?)?.toDouble() ?? 1.0,
      doubleSpacePeriodEnabled: raw['doubleSpacePeriodEnabled'] as bool? ?? true,
      symbolAutoReturn: raw['symbolAutoReturn'] as bool? ?? false,
      phrases: phrases.cast<String>(),
      clipboardHistoryEnabled: raw['clipboardHistoryEnabled'] as bool? ?? true,
      clipboardHistoryLimit:
          (raw['clipboardHistoryLimit'] as num?)?.toInt() ?? 50,
      clipboardSuggestionEnabled:
          raw['clipboardSuggestionEnabled'] as bool? ?? true,
      clipboardSuggestionTimeoutSec:
          (raw['clipboardSuggestionTimeoutSec'] as num?)?.toInt() ?? 30,
      clipboardReturnAfterPaste:
          raw['clipboardReturnAfterPaste'] as bool? ?? true,
      clipboardHideSensitive: raw['clipboardHideSensitive'] as bool? ?? true,
      floatingPortraitEnabled: raw['floatingPortraitEnabled'] as bool? ?? false,
      floatingPortraitScale:
          (raw['floatingPortraitScale'] as num?)?.toInt() ?? 88,
      floatingLandscapeEnabled:
          raw['floatingLandscapeEnabled'] as bool? ?? true,
      floatingLandscapeScale:
          (raw['floatingLandscapeScale'] as num?)?.toInt() ?? 72,
      keyboardLayoutJson: raw['keyboardLayoutJson'] as String?,
      message: '',
    );
  }
}

/// Resolves the path to the small `startup-snapshot.json` file in `dataDir`.
Future<String?> resolveStartupSnapshotPath(
  BridgePlatform platform, {
  AndroidHost android = const AndroidHost(),
  IosHost ios = const IosHost(),
}) async {
  try {
    String? dataDir;
    switch (platform) {
      case BridgePlatform.macOs:
        final home = Platform.environment['HOME'];
        if (home != null && home.startsWith('/')) {
          dataDir = '$home/Library/Application Support/ink.rea.keytao-app';
        }
      case BridgePlatform.windows:
        final local = Platform.environment['LOCALAPPDATA'];
        if (local != null && local.isNotEmpty) {
          dataDir = '$local\\ink.rea.keytao-app';
        }
      case BridgePlatform.linux:
        final xdg = Platform.environment['XDG_DATA_HOME'];
        final home = Platform.environment['HOME'];
        if (xdg != null && xdg.startsWith('/')) {
          dataDir = '$xdg/ink.rea.keytao-app';
        } else if (home != null && home.startsWith('/')) {
          dataDir = '$home/.local/share/ink.rea.keytao-app';
        }
      case BridgePlatform.android:
        final paths = await android.paths();
        dataDir = paths['dataDir'] as String?;
      case BridgePlatform.ios:
        final paths = await ios.paths();
        dataDir = paths['dataDir'] as String?;
    }
    if (dataDir == null || dataDir.isEmpty) return null;
    return '$dataDir${Platform.pathSeparator}${StartupSnapshot.fileName}';
  } catch (_) {
    return null;
  }
}

Future<String?> readStartupSnapshotFile(String? path) async {
  if (path == null || path.isEmpty) return null;
  try {
    final file = File(path);
    if (!await file.exists()) return null;
    return await file.readAsString();
  } catch (_) {
    return null;
  }
}

Future<void> writeStartupSnapshotFile(String? path, String content) async {
  if (path == null || path.isEmpty) return;
  try {
    final file = File(path);
    await file.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(content, flush: false);
    await tmp.rename(path);
  } catch (_) {}
}
