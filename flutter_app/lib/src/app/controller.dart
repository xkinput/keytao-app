import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:crypto/crypto.dart' show sha256;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../billing/billing_service.dart';
import '../platform/android_host.dart';
import '../platform/ios_host.dart';
import '../rust/api/core.dart' as core;
import '../rust/api/market.dart' show MarketKindDto;
import '../rust/api/timing.dart' show AppOperationName;
import '../rust/api/types.dart';
import '../settings/android_settings.dart';
import 'builtin_schemes.dart'
    show
        BuiltinSchemeLibrary,
        bundledSchemeName,
        isBundledSchemePackage,
        t9BundledScheme;
import 'keyboard_variants.dart'
    show
        activeVariantOf,
        keyboardBaseId,
        resolveRecommendedKeyboards,
        variantOf;
import 'operation_timing.dart';
import 'options.dart'
    show
        AppPage,
        SchemeLibraryTag,
        SetupSchemeTab,
        installPageUrl,
        keytaoWordPlatformUrl,
        recommendedSchemes,
        schemeAssets,
        schemeDisplayName,
        schemeRepositoryUrls,
        schemes,
        xmjdVariantSchemes;
import 'profile_diff.dart';
import 'strings.dart';

export '../billing/billing_service.dart' show BillingChannel;

class _ProgressNotifier extends ChangeNotifier {
  void notify() {
    if (hasListeners) notifyListeners();
  }
}

bool _jsonDeepEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) ||
          !_jsonDeepEquals(entry.value, b[entry.key])) {
        return false;
      }
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_jsonDeepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

bool _schemaSwitchEquals(SchemaSwitchDto a, SchemaSwitchDto b) =>
    a.schemaId == b.schemaId &&
    a.name == b.name &&
    a.value == b.value &&
    a.title == b.title &&
    a.toggle == b.toggle &&
    listEquals(a.states, b.states) &&
    listEquals(a.options, b.options);

bool _schemaSwitchListEquals(
  List<SchemaSwitchDto> a,
  List<SchemaSwitchDto> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!_schemaSwitchEquals(a[i], b[i])) return false;
  }
  return true;
}

bool _localSchemaEquals(LocalSchemaDto? a, LocalSchemaDto? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.installed == b.installed &&
      a.deployed == b.deployed &&
      a.buildAvailable == b.buildAvailable &&
      a.version == b.version &&
      a.installedScheme == b.installedScheme &&
      a.installedSchemeVersion == b.installedSchemeVersion &&
      a.deployWarning == b.deployWarning &&
      listEquals(a.schemas, b.schemas);
}

bool _isolatedPackageEquals(IsolatedPackageDto a, IsolatedPackageDto b) =>
    a.packageKey == b.packageKey &&
    a.displayName == b.displayName &&
    a.active == b.active &&
    a.ready == b.ready &&
    a.engine == b.engine &&
    listEquals(a.schemas, b.schemas);

bool _isolatedPackageListEquals(
  List<IsolatedPackageDto> a,
  List<IsolatedPackageDto> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!_isolatedPackageEquals(a[i], b[i])) return false;
  }
  return true;
}

bool _keyboardVariantEquals(
  KeyboardVariantSummaryDto a,
  KeyboardVariantSummaryDto b,
) =>
    a.id == b.id &&
    a.name == b.name &&
    a.current == b.current &&
    a.hasMnemonics == b.hasMnemonics &&
    a.previewLayoutJson == b.previewLayoutJson &&
    listEquals(a.recommendedSchemas, b.recommendedSchemas);

bool _keyboardSummaryEquals(KeyboardSummaryDto a, KeyboardSummaryDto b) {
  if (a.id != b.id ||
      a.name != b.name ||
      a.description != b.description ||
      a.builtIn != b.builtIn ||
      a.current != b.current ||
      a.hasMnemonics != b.hasMnemonics ||
      a.previewLayoutJson != b.previewLayoutJson ||
      !listEquals(a.recommendedSchemas, b.recommendedSchemas) ||
      a.variants.length != b.variants.length) {
    return false;
  }
  for (var i = 0; i < a.variants.length; i++) {
    if (!_keyboardVariantEquals(a.variants[i], b.variants[i])) return false;
  }
  return true;
}

bool _keyboardSummaryListEquals(
  List<KeyboardSummaryDto> a,
  List<KeyboardSummaryDto> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!_keyboardSummaryEquals(a[i], b[i])) return false;
  }
  return true;
}

enum AiSubscriptionEntryReason {
  general,
  trialExhausted,
  trialExpired,
  dailyQuotaExceeded,
  monthlyQuotaExceeded,
  subscriptionRequired;

  static AiSubscriptionEntryReason fromLink(String? value) => switch (value) {
    'TRIAL_EXHAUSTED' || 'trialExhausted' => trialExhausted,
    'TRIAL_EXPIRED' || 'trialExpired' => trialExpired,
    'DAILY_QUOTA_EXCEEDED' || 'dailyQuotaExceeded' => dailyQuotaExceeded,
    'MONTHLY_QUOTA_EXCEEDED' || 'monthlyQuotaExceeded' => monthlyQuotaExceeded,
    'SUBSCRIPTION_REQUIRED' || 'subscriptionRequired' => subscriptionRequired,
    _ => general,
  };
}

enum PendingAppRouteKind { page, voiceSettings, handwritingModel, market }

class PendingAppRoute {
  const PendingAppRoute.voiceSettings()
    : kind = PendingAppRouteKind.voiceSettings,
      page = AppPage.settings,
      marketItemId = null,
      marketKind = null;

  const PendingAppRoute.handwritingModel()
    : kind = PendingAppRouteKind.handwritingModel,
      page = AppPage.skin,
      marketItemId = null,
      marketKind = null;

  const PendingAppRoute.market({this.marketItemId, this.marketKind})
    : kind = PendingAppRouteKind.market,
      page = AppPage.market;

  const PendingAppRoute.page(this.page)
    : kind = PendingAppRouteKind.page,
      marketItemId = null,
      marketKind = null;

  final PendingAppRouteKind kind;
  final AppPage page;
  final String? marketItemId;
  final MarketKindDto? marketKind;
}

class AiWorkbenchRequest {
  const AiWorkbenchRequest({
    required this.translate,
    required this.live,
    required this.nonce,
  });

  final bool translate;
  final bool live;
  final int nonce;
}

class AiQuotaNotice {
  const AiQuotaNotice({
    required this.reason,
    required this.title,
    required this.detail,
    required this.actionLabel,
  });

  final AiSubscriptionEntryReason reason;
  final String title;
  final String detail;
  final String actionLabel;
}

class AiTransformOutcome {
  const AiTransformOutcome({
    this.result,
    this.detectedLang,
    this.error,
    this.subscriptionReason,
    this.upgradeRequired = false,
  });

  final String? result;
  final String? detectedLang;
  final String? error;
  final AiSubscriptionEntryReason? subscriptionReason;
  final bool upgradeRequired;
}

class AiEntitlementState {
  AiEntitlementState(String response)
    : data = jsonDecode(response) as Map<String, dynamic>;

  final Map<String, dynamic> data;
  bool get canClaimTrial => data['canClaimTrial'] == true;
  bool get unlimited => data['isUnlimited'] == true;
  bool get trial => data['status'] == 'TRIAL';
  bool get trialExpired => data['trialExpired'] == true;
  bool get hasUsedTrial => data['hasUsedTrial'] == true || trialExpired;
  int get trialDays => (data['trialDays'] as num?)?.toInt() ?? 3;
  bool get active => trial || data['status'] == 'ACTIVE' || unlimited;
  bool get expired => data['status'] == 'EXPIRED';
  int get dailyPredictRemaining =>
      ((usage['remaining'] as Map?)?['dailyPredict'] as num?)?.toInt() ?? 0;
  int get dailyTransformRemaining =>
      ((usage['remaining'] as Map?)?['dailyTransform'] as num?)?.toInt() ?? 0;
  int get monthlyPredictRemaining =>
      ((usage['remaining'] as Map?)?['monthlyPredict'] as num?)?.toInt() ?? 0;
  int get monthlyTransformRemaining =>
      ((usage['remaining'] as Map?)?['monthlyTransform'] as num?)?.toInt() ?? 0;
  int get dailyPredictLimit =>
      ((usage['limits'] as Map?)?['dailyPredict'] as num?)?.toInt() ?? 0;
  int get dailyTransformLimit =>
      ((usage['limits'] as Map?)?['dailyTransform'] as num?)?.toInt() ?? 0;
  int get monthlyPredictLimit =>
      ((usage['limits'] as Map?)?['monthlyPredict'] as num?)?.toInt() ?? 0;
  int get monthlyTransformLimit =>
      ((usage['limits'] as Map?)?['monthlyTransform'] as num?)?.toInt() ?? 0;
  int get bonusPredict =>
      ((usage['bonus'] as Map?)?['predict'] as num?)?.toInt() ?? 0;
  int get bonusTransform =>
      ((usage['bonus'] as Map?)?['transform'] as num?)?.toInt() ?? 0;
  int get bonusPredictUsed =>
      ((usage['bonus'] as Map?)?['predictUsed'] as num?)?.toInt() ?? 0;
  int get bonusTransformUsed =>
      ((usage['bonus'] as Map?)?['transformUsed'] as num?)?.toInt() ?? 0;
  int get bonusPredictTotal =>
      ((usage['bonus'] as Map?)?['predictTotal'] as num?)?.toInt() ??
      (bonusPredict + bonusPredictUsed);
  int get bonusTransformTotal =>
      ((usage['bonus'] as Map?)?['transformTotal'] as num?)?.toInt() ??
      (bonusTransform + bonusTransformUsed);
  bool get hasBonusQuota => bonusPredict > 0 || bonusTransform > 0;
  bool get hasBonusHistory => bonusPredictTotal > 0 || bonusTransformTotal > 0;
  int get effectiveDailyPredictPlan => active
      ? (dailyPredictRemaining < monthlyPredictRemaining
            ? dailyPredictRemaining
            : monthlyPredictRemaining)
      : 0;
  int get effectiveDailyTransformPlan => active
      ? (dailyTransformRemaining < monthlyTransformRemaining
            ? dailyTransformRemaining
            : monthlyTransformRemaining)
      : 0;
  int get todayAvailablePredict => effectiveDailyPredictPlan + bonusPredict;
  int get todayAvailableTransform => effectiveDailyTransformPlan + bonusTransform;
  int get totalAvailablePredict =>
      (active ? monthlyPredictRemaining : 0) + bonusPredict;
  int get totalAvailableTransform =>
      (active ? monthlyTransformRemaining : 0) + bonusTransform;
  bool get canUsePredict => unlimited || todayAvailablePredict > 0;
  bool get canUseTransform => unlimited || todayAvailableTransform > 0;
  AiSubscriptionEntryReason get transformBlockReason {
    if (canUseTransform) return AiSubscriptionEntryReason.general;
    if (trialExpired) return AiSubscriptionEntryReason.trialExpired;
    if (expired) {
      return data['trialExpired'] == false
          ? AiSubscriptionEntryReason.subscriptionRequired
          : AiSubscriptionEntryReason.trialExpired;
    }
    if (!active) return AiSubscriptionEntryReason.subscriptionRequired;
    if (monthlyTransformRemaining <= 0) {
      return trial
          ? AiSubscriptionEntryReason.trialExhausted
          : AiSubscriptionEntryReason.monthlyQuotaExceeded;
    }
    return AiSubscriptionEntryReason.dailyQuotaExceeded;
  }
  AiSubscriptionEntryReason get exhaustionReason {
    if (unlimited) return AiSubscriptionEntryReason.general;
    if (trialExpired) return AiSubscriptionEntryReason.trialExpired;
    if (expired) {
      return data['trialExpired'] == false
          ? AiSubscriptionEntryReason.subscriptionRequired
          : AiSubscriptionEntryReason.trialExpired;
    }
    if (!active) return AiSubscriptionEntryReason.general;
    final remaining = usage['remaining'] as Map<String, dynamic>;
    final bonus = usage['bonus'] as Map<String, dynamic>;
    bool exhausted(String period) =>
        (((remaining['${period}Predict'] as num?) ?? 0) <= 0 &&
            ((bonus['predict'] as num?) ?? 0) <= 0) ||
        (((remaining['${period}Transform'] as num?) ?? 0) <= 0 &&
            ((bonus['transform'] as num?) ?? 0) <= 0);
    if (exhausted('monthly')) {
      return trial
          ? AiSubscriptionEntryReason.trialExhausted
          : AiSubscriptionEntryReason.monthlyQuotaExceeded;
    }
    return exhausted('daily')
        ? AiSubscriptionEntryReason.dailyQuotaExceeded
        : AiSubscriptionEntryReason.general;
  }

  Map<String, dynamic> get usage => data['usage'] as Map<String, dynamic>;
  Map<String, dynamic> get channels => data['channels'] as Map<String, dynamic>;
  List<Map<String, dynamic>> get plans =>
      (data['plans'] as List).cast<Map<String, dynamic>>();
}

// Keep in sync with is_gnome in crates/keytao-linux-ime/src/main.rs.
// ponytail: Desktop-name heuristic. An IBus session without a panel or with
// KEYTAO_IME_FORCE_OVERLAY can draw KeyTao themes. Upgrade when the IME publishes
// its panel mode.
bool ibusSystemPanelDesktop(String? xdgCurrentDesktop) {
  const desktops = {'gnome', 'unity', 'budgie', 'pantheon', 'x-cinnamon'};
  final desktop = (xdgCurrentDesktop ?? '').toLowerCase();
  return desktop.split(':').any(desktops.contains);
}

enum OperationKind {
  install,
  migrate,
  libjd,
  deploy,
  addon,
  wanxiang,
  wanxiangGrammar,
  rimeIce,
  rimeMint,
  rimeFrost,
  rimeLssp,
  bopomofo,
  kagiroi,
  jaroomaji,
}

class RimeAddonSlot {
  RimeAddonSlot._(
    this.operation,
    this.title,
    this.tooltip,
    this._installedMessage,
    this._removedMessage,
    this._readStatus,
    this._manage,
  );

  final OperationKind operation;
  final String title;
  final String tooltip;
  final String _installedMessage;
  final String _removedMessage;
  final Future<core.AddonStatusDto> Function() _readStatus;
  final Future<core.AddonStatusDto> Function({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  })
  _manage;
  core.AddonStatusDto? status;
  String? error;
  InstallProgressDto? progress;
  String? latestVersion;

  bool get installed => status?.installed == true;
  bool get hasUpdate =>
      installed &&
      latestVersion != null &&
      AppController._normalizedVersion(latestVersion!) !=
          AppController._normalizedVersion(status!.version);
  bool get showInstall => !installed || status?.deployed != true || hasUpdate;
  String get buttonLabel => hasUpdate
      ? AppStrings.update
      : installed
      ? AppStrings.deploy
      : AppStrings.download;
}

enum LogLineKind { normal, error, warning, deploy, merged }

enum DeployStepState { neutral, ok, failed }

enum AppUpdateAction {
  download,
  openPackage,
  restart,
  openLink,
}

enum ImeBadgeState {
  checking,
  componentMissing,
  schemeMissing,
  pendingDeploy,
  ready,
}

class DeployStep {
  const DeployStep(this.message, this.state, {this.packageKey, this.error});
  final String message;
  final DeployStepState state;
  final String? packageKey;
  final String? error;
}

LogLineKind operationLogKind(String line) {
  if (line.contains('[DEPLOY ERROR]') || line.contains('[ERROR]')) {
    return LogLineKind.error;
  }
  if (line.contains('[WARN]')) return LogLineKind.warning;
  if (line.contains('[DEPLOY]')) return LogLineKind.deploy;
  if (line.contains('[MERGED]') || line.contains('[RENAMED]')) {
    return LogLineKind.merged;
  }
  return LogLineKind.normal;
}

({String? time, String message}) parseOperationLog(String line) {
  final match = RegExp(
    r'^\[((?:[01]\d|2[0-3]):[0-5]\d)(?::[0-5]\d)?\]\s+\[[^\]\r\n]+\]\s+(.+)$',
  ).firstMatch(line);
  return match == null
      ? (time: null, message: line)
      : (time: match[1], message: match[2]!);
}

String formatLogBytes(BigInt bytes) {
  if (bytes < BigInt.from(1024 * 1024)) {
    return '${(bytes.toDouble() / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes.toDouble() / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String formatSetupDownloadSize(BigInt bytes) {
  if (bytes < BigInt.from(950 * 1000)) {
    return '${(bytes.toDouble() / 1000).ceil().clamp(1, 999)} KB';
  }
  return '${(bytes.toDouble() / (1000 * 1000)).toStringAsFixed(1)} MB';
}

bool _commandIsHandwriting(Object? value) =>
    value is Map && value['type'] == 'handwriting';

bool _rowsHaveHandwritingKey(Object? rows) {
  if (rows is! List) return false;
  for (final row in rows) {
    final keys = row is List
        ? row
        : row is Map
        ? row['keys']
        : null;
    if (keys is! List) continue;
    for (final key in keys) {
      if (key is! Map) continue;
      if (_commandIsHandwriting(key['action']) ||
          _commandIsHandwriting(key['swipeUp']) ||
          _commandIsHandwriting(key['swipeDown']) ||
          _commandIsHandwriting(key['swipeLeft']) ||
          _commandIsHandwriting(key['swipeRight']) ||
          _commandIsHandwriting(key['longPress'])) {
        return true;
      }
    }
  }
  return false;
}

/// Returns true when a mobile keyboard layout JSON defines any `handwriting` key.
bool layoutHasHandwritingKey(String layoutJson) {
  if (layoutJson.isEmpty) return false;
  try {
    final decoded = jsonDecode(layoutJson);
    if (decoded is! Map) return false;
    if (_rowsHaveHandwritingKey(decoded['rows'])) return true;
    final layers = decoded['layers'];
    if (layers is Map) {
      for (final layer in layers.values) {
        if (_rowsHaveHandwritingKey(layer)) return true;
        if (layer is Map && _rowsHaveHandwritingKey(layer['rows'])) {
          return true;
        }
      }
    }
  } catch (_) {}
  return false;
}

String? schemeKeyFromSchemas(List<String> schemas) {
  for (final schema in schemas) {
    final name = schema.trim().toLowerCase();
    for (final entry in const {
      'xmjd6': 'xmjd',
      'txjx': 'txjx',
      'keydo': 'keydo',
      'snow_jiandao': 'snow_jiandao',
      'keytao': 'keytao',
    }.entries) {
      if (name.startsWith(entry.key)) return entry.value;
    }
  }
  return null;
}

String? installedSchemeKey(List<String> schemas, String? installedScheme) {
  if (installedScheme?.startsWith('local-') == true) return installedScheme;
  final family = schemeKeyFromSchemas(schemas);
  return family == 'xmjd' && installedScheme == 'xmjd-feiding'
      ? 'xmjd-feiding'
      : family;
}

String schemeForFamily(String family, String? installed) =>
    installed == 'xmjd-feiding' && family == 'xmjd' ? 'xmjd-feiding' : family;

String? displayedSchemeVersion(
  List<String> schemas,
  String? fileVersion,
  String? installedScheme,
  String? installedVersion,
) {
  if (installedScheme?.startsWith('local-') == true) return installedVersion;
  final family = schemeKeyFromSchemas(schemas);
  if (family == 'keytao') return fileVersion;
  final installedFamily = installedScheme == 'xmjd-feiding'
      ? 'xmjd'
      : installedScheme;
  return family != null && installedFamily == family ? installedVersion : null;
}

Duration _aiEntitlementFetchTimeout = const Duration(seconds: 15);
Duration get aiEntitlementFetchTimeout => _aiEntitlementFetchTimeout;

@visibleForTesting
set aiEntitlementFetchTimeout(Duration value) =>
    _aiEntitlementFetchTimeout = value;

String errorText(Object error) => error is PlatformException
    ? error.message ?? AppStrings.systemFailure
    : error is StateError
    ? error.message
    : '$error';

String formatWindowTitle(String pageTitle, Locale locale) =>
    '$pageTitle · KeyTao ${locale.languageCode.startsWith('zh') ? '输入法' : 'Input Method'}';

typedef PendingSchemaSelectionPrompt = ({
  String packageKey,
  bool activateOnConfirm,
  bool convert,
});

enum CandidateQuickAction {
  pin('pin_candidate', '置顶'),
  hide('hide_candidate', '隐藏');

  const CandidateQuickAction(this.wireName, this.label);
  final String wireName;
  final String label;

  static CandidateQuickAction? fromWire(String action) =>
      values.where((item) => item.wireName == action).firstOrNull;
}

class AppController extends ChangeNotifier {
  AppController({
    required this._info,
    this._initializeBridge,
    this.launchArgs = const [],
    this.xdgCurrentDesktop,
    this.quickAddWindow = false,
    this.android = const AndroidHost(),
    this.ios = const IosHost(),
    this.pickDesktopDirectory = getDirectoryPath,
    this.pickDesktopArchive = _pickDesktopArchive,
    this.pickDesktopLocalSource = _pickMacosLocalSchemeSource,
    this.pickFontFiles = _pickFontFiles,
    this.runDesktopOpen = Process.run,
    this.relaunchMacOsApp,
  });
  BridgeInfo _info;
  BridgeInfo get info => _info;
  final _progressChanges = _ProgressNotifier();

  /// Fires on running progress ticks (download percentages, deploy step text,
  /// speech/grammar model downloads, cloud transfers) without triggering
  /// full-page rebuilds on [AppController].
  Listenable get progressListenable => _progressChanges;

  void _progressChanged() {
    if (!_disposed) _progressChanges.notify();
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }
  Future<BridgeInfo> Function()? _initializeBridge;
  bool get bridgeReady => _initializeBridge == null && startupError == null;
  final List<String> launchArgs;
  final String? xdgCurrentDesktop;
  bool _startupInFlight = false;
  Future<void>? _deferredStartupWork;
  bool _deferredStartupInFlight = false;
  Timer? _deferredStartupYieldTimer;
  Completer<void>? _deferredStartupYieldCompleter;
  final Map<String, bool> _fileExistsCache = {};
  final Set<String> _fileExistsPending = {};
  bool _androidStartupMigrationPending = false;
  bool _deferredStartupMigrationPending = false;
  int _cloudPredictionRevision = 0;
  int _inputMemoryRevision = 0;
  int _mobileKeySoundsRevision = 0;
  int _mobileToolbarButtonsRevision = 0;
  int _activeThemeRevision = 0;
  int _desktopEnglishModeRevision = 0;
  int _desktopVoiceSettingsRevision = 0;
  int _iosVoiceEngineRevision = 0;
  int _addonsRevision = 0;
  bool? initialOnboardingCompleted;
  String? _startupStage;
  String? get startupStatus =>
      _startupStage ??
      (_initializeBridge != null && startupError == null ? '正在读取本机配置' : null);
  String? startupError;

  @visibleForTesting
  bool get hasDeferredStartupPendingForTest => _deferredStartupInFlight;

  @visibleForTesting
  Future<void> waitForDeferredStartupForTest() async {
    await _deferredStartupWork;
  }

  /// Non-blocking file existence check for UI widgets. Returns cached status
  /// immediately and schedules an async stat when unknown.
  bool cachedFileExists(String path) {
    if (path.isEmpty) return false;
    final cached = _fileExistsCache[path];
    if (cached != null) return cached;
    if (_fileExistsPending.add(path)) {
      unawaited(
        File(path).exists().then((exists) {
          _fileExistsPending.remove(path);
          if (_disposed) return;
          _fileExistsCache[path] = exists;
          if (exists) _changed();
        }).catchError((Object _) {
          _fileExistsPending.remove(path);
          if (!_disposed) _fileExistsCache[path] = false;
        }),
      );
    }
    return false;
  }

  bool _hasInitializedIsolatedWorkspace() {
    final root = info.userRoot;
    if (root.isEmpty) return false;
    final sep = Platform.pathSeparator;
    try {
      return File('$root${sep}runtime$sep.keytao-migration.json').existsSync() &&
          File('$root${sep}installation.yaml').existsSync();
    } catch (_) {
      return false;
    }
  }
  final bool quickAddWindow;

  Future<void> prepareQuickAddWindow() async {
    local = await core.checkLocalSchema();
    installedPackages = await core.listInstalledPackages();
    isolatedPackages = await core.isolatedPackages();
    inputEngine = await core.inputEngine();
    accountUser = await core.accountSession();
    try {
      uiSettings = await core.getImeUiSettings();
    } catch (failure) {
      debugPrint('Quick-add appearance unavailable: $failure');
    }
  }

  void didSaveInQuickAddWindow(String package) {
    userWordsRevision++;
    if (isKeytaoScheme(package) || package == 'builtin/keytao') {
      scheduleUserDictionarySync();
    }
    _changed();
  }
  final AndroidHost android;
  final IosHost ios;
  final Future<String?> Function() pickDesktopDirectory;
  final Future<String?> Function() pickDesktopArchive;
  final Future<String?> Function() pickDesktopLocalSource;
  final Future<List<XFile>> Function() pickFontFiles;
  final Future<ProcessResult> Function(String, List<String>) runDesktopOpen;
  final Future<void> Function()? relaunchMacOsApp;

  bool get supportsUnifiedLocalSchemePicker =>
      info.platform == BridgePlatform.macOs || isIos;

  static Future<String?> _pickMacosLocalSchemeSource() =>
      const MethodChannel(
        'ink.rea.keytao/window',
      ).invokeMethod<String>('pickLocalSchemeSource');

  static const _maxFontImportBytes = 100 * 1024 * 1024;
  static const fontFileTypeGroup = XTypeGroup(
    label: '字体文件',
    extensions: ['ttf', 'otf', 'ttc', 'otc', 'woff', 'woff2'],
    mimeTypes: [
      'font/ttf',
      'font/otf',
      'font/collection',
      'font/woff',
      'font/woff2',
      'application/x-font-ttf',
      'application/x-font-otf',
      'application/font-woff',
      'application/font-woff2',
    ],
    uniformTypeIdentifiers: [
      'public.font',
      'public.truetype-ttf-font',
      'public.opentype-font',
      'public.truetype-collection-font',
      'org.w3.woff',
      'org.w3.woff2',
    ],
  );

  static Future<List<XFile>> _pickFontFiles() =>
      openFiles(acceptedTypeGroups: const [fontFileTypeGroup]);

  static Future<String?> _pickDesktopArchive() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Rime 方案压缩包',
          extensions: ['zip', '7z'],
          uniformTypeIdentifiers: [
            'public.zip-archive',
            'org.7-zip.7-zip-archive',
          ],
          mimeTypes: [
            'application/zip',
            'application/x-zip-compressed',
            'application/x-7z-compressed',
          ],
        ),
      ],
    );
    return file?.path;
  }

  bool get isAndroid => info.platform == BridgePlatform.android;
  bool get isWindows => info.platform == BridgePlatform.windows;
  bool get isLinux => info.platform == BridgePlatform.linux;
  bool get supportsDesktopVoice => !isMobile && info.desktopVoiceSupported;
  bool get usesIbusSystemPanel =>
      isLinux && ibusSystemPanelDesktop(xdgCurrentDesktop);
  bool get isIos => info.platform == BridgePlatform.ios;
  bool get isMobile => isAndroid || isIos;
  bool get supportsSpeechModel => isMobile || supportsDesktopVoice;
  bool get supportsHandwritingModel => isMobile;
  bool get hasOnboarding => true;
  bool get showsEmbeddedComposition => !isMobile;
  bool _busy = false;
  bool _installingAppUpdate = false;
  bool _switchingInput = false;
  bool get isSwitchingInput => _switchingInput;
  bool get busy =>
      busyWithoutPendingUserWordDeletes || _pendingUserWordDeletes.isNotEmpty;
  bool get _deploymentInProgress => isDeploying || hasPackageDeployProgress;
  bool get busyOutsideDeployment => busy && !_deploymentInProgress;
  bool get busyWithoutPendingUserWordDeletes =>
      _busy ||
      _initializeBridge != null ||
      startupError != null ||
      windowsRegistrationBusy ||
      _installingAppUpdate ||
      (isMobile && savingTheme);
  set busy(bool value) => _busy = value;
  Completer<void>? _operationFinished;
  bool _platformStarted = false;
  bool _windowsActionRequested = false;
  bool _windowsActionInFlight = false;
  bool _managingWindowsIme = false;
  static const _windowsChannel = MethodChannel('keytao/windows');
  static const _windowChannel = MethodChannel('ink.rea.keytao/window');
  static const _mobileAppLinkChannel = MethodChannel('keytao/app-links');
  bool _disposed = false;
  final _pendingLuaActions = Queue<core.LuaActionDto>();
  bool _luaActionPollInFlight = false;
  AiWorkbenchRequest? _aiWorkbenchRequest;
  int _aiWorkbenchNonce = 0;
  AiWorkbenchRequest? get aiWorkbenchRequest => _aiWorkbenchRequest;
  bool get hasPendingLuaAction =>
      !cloudProfileBlocking && _pendingLuaActions.isNotEmpty;
  core.LuaActionDto? takePendingLuaAction() =>
      hasPendingLuaAction ? _pendingLuaActions.removeFirst() : null;

  static const wordWindowPaths = {
    'add-word': 'add_user_word',
    'edit-code-order': 'edit_code_order',
    'insert-code-word': 'insert_code_word',
  };

  PendingAppRoute? _pendingRoute;
  bool _onboardingBlocking = false;
  int _routeConsumerCount = 0;

  bool get hasPendingRoute => _pendingRoute != null;
  PendingAppRoute? get pendingRoute => _pendingRoute;

  bool get onboardingBlocking => _onboardingBlocking;

  void setOnboardingBlocking(bool value) {
    if (_onboardingBlocking == value) return;
    _onboardingBlocking = value;
    if (!value && _startupStarted && !_disposed) {
      _startAppUpdateSchedule(checkNow: true);
    }
  }

  void attachRouteConsumer() {
    _routeConsumerCount++;
  }

  void detachRouteConsumer() {
    if (_routeConsumerCount > 0) _routeConsumerCount--;
  }

  void requestVoiceSettingsRoute() {
    _pendingRoute = const PendingAppRoute.voiceSettings();
    _changed();
  }

  static final _marketItemIdPattern = RegExp(r'^[A-Za-z0-9_-]{8,64}$');

  void requestHandwritingModelRoute() {
    _pendingRoute = const PendingAppRoute.handwritingModel();
    _changed();
  }

  void requestMarketRoute({String? itemId, MarketKindDto? kind}) {
    _pendingRoute = PendingAppRoute.market(
      marketItemId: itemId,
      marketKind: kind,
    );
    _changed();
  }

  void requestPageRoute(AppPage page) {
    if (_onboardingBlocking ||
        _routeConsumerCount > 0 ||
        cloudProfileBlocking ||
        !bridgeReady) {
      _pendingRoute = PendingAppRoute.page(page);
      _changed();
      return;
    }
    _pendingRoute = null;
    selectPage(page);
    _changed();
  }

  PendingAppRoute? takePendingRoute() {
    final route = _pendingRoute;
    _pendingRoute = null;
    return route;
  }

  bool takeVoiceRouteRequest() {
    if (_pendingRoute?.kind != PendingAppRouteKind.voiceSettings) return false;
    _pendingRoute = null;
    return true;
  }

  bool handleLuaActionUrl(String rawUrl) {
    if (rawUrl == 'keytao://ime/voice') {
      requestVoiceSettingsRoute();
      return true;
    }
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null ||
        uri.scheme.toLowerCase() != 'keytao' ||
        uri.host.toLowerCase() != 'ime') {
      return false;
    }
    final normalizedPath = uri.path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalizedPath == 'handwriting') {
      requestHandwritingModelRoute();
      return true;
    }
    if (normalizedPath == 'market') {
      Map<String, String> params;
      try {
        params = uri.queryParameters;
      } on ArgumentError {
        params = const {};
      }
      final rawItem = params['item'];
      final itemId = rawItem != null && _marketItemIdPattern.hasMatch(rawItem)
          ? rawItem
          : null;
      final kind = switch (params['kind']) {
        'theme' => MarketKindDto.theme,
        'scheme' => MarketKindDto.scheme,
        'keyboard' => MarketKindDto.keyboard,
        _ => null,
      };
      requestMarketRoute(itemId: itemId, kind: kind);
      return true;
    }
    if (normalizedPath == 'ai') {
      requestPageRoute(AppPage.ai);
      return true;
    }
    if (normalizedPath == 'ai-assistant') {
      final mode = uri.queryParameters['mode']?.trim().toLowerCase();
      final liveParam = uri.queryParameters['live']?.trim().toLowerCase();
      _aiWorkbenchRequest = AiWorkbenchRequest(
        translate: mode == 'translate',
        live: liveParam == '1' || liveParam == 'true',
        nonce: ++_aiWorkbenchNonce,
      );
      requestPageRoute(AppPage.ai);
      return true;
    }
    final rawReason = uri.queryParameters['reason']?.trim();
    final authRequired =
        normalizedPath == 'ai-subscribe' &&
        rawReason?.toUpperCase() == 'AUTH_REQUIRED';
    if ((authRequired || normalizedPath == 'login') &&
        _waitingForInitialAccountLoad) {
      _pendingAccountLink = rawUrl;
      return true;
    }
    if (authRequired) {
      if (accountUser != null) {
        requestPageRoute(AppPage.ai);
      } else {
        requestAccountLogin();
      }
      return true;
    }
    if (normalizedPath == 'ai-subscribe') {
      requestAiSubscription(
        reason: AiSubscriptionEntryReason.fromLink(rawReason),
      );
      return true;
    }
    if (normalizedPath == 'billing-return') {
      _pendingWebBillingSync = false;
      _changed();
      if (accountUser != null) {
        _lastAiResumeRefreshAt = DateTime.now();
        unawaited(refreshAiEntitlement());
        unawaited(refreshAccountProfile());
        showToast('已返回 KeyTao，正在同步最新 AI 额度');
      } else {
        showToast('已返回 KeyTao');
      }
      return true;
    }
    if (normalizedPath == 'auth-callback') {
      final code = uri.queryParameters['code']?.trim() ?? '';
      final state = uri.queryParameters['state']?.trim() ?? '';
      if (code.isNotEmpty && state.isNotEmpty) {
        unawaited(completeBrowserAuth(code: code, state: state));
      }
      return true;
    }
    if (normalizedPath == 'login') {
      final rawUsername = uri.queryParameters['username']?.trim();
      final username =
          rawUsername != null &&
              rawUsername.isNotEmpty &&
              rawUsername.length <= 64
          ? rawUsername
          : null;
      if (accountUser == null) {
        requestAccountLogin(username: username);
      } else {
        unawaited(refreshAccountProfile());
        unawaited(refreshAiEntitlement());
        showToast('已返回 KeyTao');
      }
      return true;
    }
    if (normalizedPath == 'open') {
      unawaited(pollPendingLuaAction());
      return false;
    }
    final action = wordWindowPaths[normalizedPath];
    if (action == null) return false;
    String? nonEmpty(String? value) {
      final trimmed = value?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    }

    _pendingLuaActions.add(core.LuaActionDto(
      action: action,
      packageKey: nonEmpty(uri.queryParameters['packageKey']),
      schema: nonEmpty(uri.queryParameters['schema']),
      word: nonEmpty(uri.queryParameters['word']),
      code: nonEmpty(uri.queryParameters['code']),
    ));
    _changed();
    return true;
  }

  Future<String?> _readAuthTokenFromStateFile() async {
    try {
      String? dataDir;
      switch (info.platform) {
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
          final paths = await const AndroidHost().paths();
          dataDir = paths['dataDir'] as String?;
        case BridgePlatform.ios:
          final paths = await const IosHost().paths();
          dataDir = paths['dataDir'] as String?;
      }
      if (dataDir == null || dataDir.isEmpty) return null;
      final file = File('$dataDir${Platform.pathSeparator}app-state.json');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final token = (decoded['auth_token'] as String?)?.trim();
      if (token == null || token.isEmpty) return null;
      return token;
    } catch (_) {
      return null;
    }
  }

  Future<AiTransformOutcome> runAiTransform({
    required String text,
    required bool translate,
    String style = 'natural',
    String targetLang = 'en',
  }) async {
    final cleaned = text
        .replaceAll(RegExp(r'[\u200B\u200E\u200F\u2060\uFEFF\u00AD\uFFFC]'), '')
        .replaceAll(RegExp(r'[\u2028\u2029]'), '\n')
        .trim();
    if (cleaned.isEmpty || cleaned.runes.length > 500) {
      return const AiTransformOutcome(error: '请输入 1–500 个字符。');
    }
    final blocked = aiTransformBlockedNotice;
    if (blocked != null) {
      return AiTransformOutcome(
        error: '${blocked.title}：${blocked.detail}',
        subscriptionReason: blocked.reason,
      );
    }
    final token = await _readAuthTokenFromStateFile();
    if (token == null) {
      return const AiTransformOutcome(error: '请先登录 KeyTao 账号后再使用 AI 润色与翻译。');
    }
    final apiOrigin = (info.websiteOrigin?.trim().isNotEmpty == true)
        ? info.websiteOrigin!.trim().replaceAll(RegExp(r'/+$'), '')
        : keytaoWordPlatformUrl;
    final endpoint = Uri.parse('$apiOrigin/api/ai/transform');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client
          .postUrl(endpoint)
          .timeout(const Duration(seconds: 12));
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      request.headers.set('X-KeyTao-Client-Version', info.appVersion);
      final payload = translate
          ? <String, dynamic>{
              'mode': 'translate',
              'text': cleaned,
              'targetLang': targetLang,
            }
          : <String, dynamic>{
              'mode': 'polish',
              'text': cleaned,
              'style': style,
            };
      request.add(utf8.encode(jsonEncode(payload)));
      final response = await request.close().timeout(const Duration(seconds: 12));
      final bodyText = await utf8.decodeStream(response).timeout(
        const Duration(seconds: 12),
      );
      Map<String, dynamic>? decoded;
      try {
        final parsed = jsonDecode(bodyText);
        if (parsed is Map<String, dynamic>) decoded = parsed;
      } catch (_) {}
      if (response.statusCode == 200) {
        final result = (decoded?['result'] as String?)?.trim() ?? '';
        if (result.isEmpty) {
          return const AiTransformOutcome(error: 'AI 服务返回为空，请重试。');
        }
        return AiTransformOutcome(
          result: result,
          detectedLang: decoded?['detectedLang'] as String?,
        );
      }
      final code = decoded?['code'] as String?;
      final message = (decoded?['error'] as String?)?.trim();
      if (response.statusCode == 426 || code == 'UPGRADE_REQUIRED') {
        return AiTransformOutcome(
          error: (message?.isNotEmpty == true)
              ? message
              : 'AI 接口已升级，请更新至最新版 KeyTao App。',
          upgradeRequired: true,
        );
      }
      if (response.statusCode == 401) {
        return const AiTransformOutcome(error: '登录已过期，请重新登录 KeyTao 账号。');
      }
      final reason = switch (code) {
        'TRIAL_AVAILABLE' => AiSubscriptionEntryReason.subscriptionRequired,
        'TRIAL_EXHAUSTED' => AiSubscriptionEntryReason.trialExhausted,
        'TRIAL_EXPIRED' => AiSubscriptionEntryReason.trialExpired,
        'SUBSCRIPTION_REQUIRED' => AiSubscriptionEntryReason.subscriptionRequired,
        'DAILY_QUOTA_EXCEEDED' => AiSubscriptionEntryReason.dailyQuotaExceeded,
        'MONTHLY_QUOTA_EXCEEDED' => AiSubscriptionEntryReason.monthlyQuotaExceeded,
        _ => null,
      };
      if (reason != null) {
        unawaited(refreshAiEntitlement());
      }
      return AiTransformOutcome(
        error: (message?.isNotEmpty == true)
            ? message
            : (response.statusCode == 429
                ? '请求过于频繁或额度不足，请稍后重试。'
                : 'AI 服务暂时不可用（${response.statusCode}）。'),
        subscriptionReason: reason,
      );
    } on TimeoutException {
      return const AiTransformOutcome(error: 'AI 请求超时，请重试。');
    } catch (_) {
      return const AiTransformOutcome(error: '无法连接 AI 服务，请检查网络后重试。');
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> resolveLuaActionPackage(core.LuaActionDto action) async {
    final key = action.packageKey;
    final schema = action.schema;
    final quick = CandidateQuickAction.fromWire(action.action) != null;
    if (quick && (key?.trim().isNotEmpty != true ||
        schema?.trim().isNotEmpty != true ||
        action.code?.trim().isNotEmpty != true ||
        action.word?.trim().isNotEmpty != true)) {
      showToast('候选词来源不完整，请回到候选条重新选择。');
      return null;
    }
    try {
      final packages = quickAddWindow ? isolatedPackages : await core.isolatedPackages();
      final matches = <String>[];
      for (final package in packages) {
        if (key != null && key != package.packageKey) continue;
        if (schema == null || package.schemas.any((item) => item.id == schema) ||
            (await packageSchemas(package.packageKey)).any((item) => item.id == schema)) {
          matches.add(package.packageKey);
        }
      }
      if (matches.length == 1) return matches.single;
      if (matches.isEmpty && packages.isEmpty && local?.installed == true &&
          installedPackages.length <= 1 && (key == null || key == activeSchemeKey) &&
          schema != null && local!.schemas.contains(schema)) {
        return activeSchemeKey;
      }
    } catch (failure) {
      debugPrint('Could not resolve the dictionary action source: ${errorText(failure)}');
    }
    showToast('无法确认触发请求的方案包，请回到输入法重新触发。');
    return null;
  }

  Future<void> pollPendingLuaAction() async {
    if (_disposed || _luaActionPollInFlight) return;
    _luaActionPollInFlight = true;
    try {
      final action = await core.claimPendingLuaAction();
      if (_disposed || action == null) return;
      if (wordWindowPaths.containsValue(action.action) ||
          CandidateQuickAction.fromWire(action.action) != null) {
        _pendingLuaActions.add(action);
        _changed();
      }
    } catch (_) {
      // Best-effort poll; ignore when bridge mock or runtime lacks pending actions.
    } finally {
      _luaActionPollInFlight = false;
    }
  }
  bool _refreshSchemasWhenIdle = false;
  bool _resumeRefreshInFlight = false;
  bool _refreshOnResumeWhenIdle = false;
  bool _manuallySelectedScheme = false;
  bool _startupStarted = false;
  String? migrationError;
  bool get packageMigrationFailed => migrationError != null;
  bool _migrationDuringOperation = false;
  String? migrationBackupDir;

  static const libjdRepositoryUrl = 'https://github.com/hronro/ime-jd';
  String? _pendingToast;
  bool get hasPendingToast => _pendingToast != null;
  String? takePendingToast() {
    final message = _pendingToast;
    _pendingToast = null;
    return message;
  }

  void showToast(String message) {
    _pendingToast = message;
    _changed();
  }

  PendingSchemaSelectionPrompt? _pendingSchemaSelectionPrompt;
  bool get hasPendingSchemaSelectionPrompt =>
      !cloudProfileBlocking && _pendingSchemaSelectionPrompt != null;
  PendingSchemaSelectionPrompt? takePendingSchemaSelectionPrompt() {
    if (!hasPendingSchemaSelectionPrompt) return null;
    final prompt = _pendingSchemaSelectionPrompt;
    _pendingSchemaSelectionPrompt = null;
    return prompt;
  }

  void requestSchemaSelectionPrompt(
    String packageKey, {
    bool activateOnConfirm = false,
    bool convert = false,
  }) {
    _pendingSchemaSelectionPrompt = (
      packageKey: packageKey,
      activateOnConfirm: activateOnConfirm,
      convert: convert,
    );
    _changed();
  }

  Future<bool> _deferDeployForSchemaSelection(
    String key, {
    required bool activateOnConfirm,
    bool convert = false,
    bool userChoseScheme = false,
  }) async {
    final schemas = await packageSchemas(key);
    if (schemas.length <= 2) return false;
    if (_autoConfirmSchemaSelection) {
      if (convert) {
        final id =
            (schemas.where((s) => s.selected).firstOrNull ??
                    schemas.firstOrNull)
                ?.id;
        if (id != null) {
          await _convertSchemePackage(
            key,
            schemaId: id,
            userChoseScheme: userChoseScheme,
          );
        }
        return true;
      }
      final ids = [
        for (final schema in schemas)
          if (schema.selected) schema.id,
      ];
      final chosen = ids.isEmpty && schemas.isNotEmpty
          ? [schemas.first.id]
          : ids;
      if (chosen.isNotEmpty) {
        await core.setPackageSchemas(schemeKey: key, ids: chosen);
      }
      return false;
    }
    _pendingSchemaSelectionPrompt = (
      packageKey: key,
      activateOnConfirm: activateOnConfirm,
      convert: convert,
    );
    return true;
  }

  Future<void> _finishAddonDownload(
    String key,
    core.AddonStatusDto status,
  ) async {
    if (!status.installed) return;
    if (prefersLibjd) {
      if (!await _deferDeployForSchemaSelection(
        key,
        activateOnConfirm: false,
        convert: true,
      )) {
        await _convertSchemePackage(key);
      }
    } else if (!status.deployed) {
      await _deferDeployForSchemaSelection(key, activateOnConfirm: false);
    }
  }

  void _recordMigrationFailure(String message) {
    migrationError = message;
  }

  final Set<String> _iosUpgradeDeploymentAttempts = {};
  bool _editingLogs = false;
  bool get canEditLogs => !logsLoading && !_editingLogs;
  bool savingTheme = false;
  int skinRevision = 0;
  int themeLibraryRevision = 0;
  bool get canSaveTheme =>
      !savingTheme &&
      !_applyingCloudProfile &&
      !_installingAppUpdate &&
      (!isMobile || !busyOutsideDeployment);
  int _releaseRequest = 0;
  int _schemeUpdatesRequest = 0;
  final _activePage = ValueNotifier<AppPage>(AppPage.input);
  ValueListenable<AppPage> get activePageChanges => _activePage;
  AppPage get activePage => _activePage.value;
  set activePage(AppPage value) => _activePage.value = value;
  void clearFileExistsCache() => _fileExistsCache.clear();
  late final _reduceMotion = ValueNotifier(info.reduceMotion);
  ValueListenable<bool> get reduceMotionChanges => _reduceMotion;
  bool get reduceMotion => _reduceMotion.value;
  bool _savingReduceMotion = false;
  bool get canSaveReduceMotion => !_savingReduceMotion;
  List<AppPage> get visiblePages => [
    AppPage.input,
    AppPage.skin,
    AppPage.market,
    AppPage.library,
    AppPage.ai,
    AppPage.settings,
    if (!isMobile) AppPage.about,
  ];
  OperationKind? operation;
  bool checkingStorage = false;
  bool releaseLoading = false;
  bool logsLoading = false;
  bool onboardingCompleted = false;
  static const Duration appUpdateCheckInterval = Duration(hours: 6);
  static const Duration appUpdateRetryInterval = Duration(minutes: 5);
  // Keep background dictionary polling well above Neon's 5-minute auto-suspend window.
  static const Duration userDictionaryPullInterval = Duration(minutes: 30);

  late bool _appUpdatePrereleases = info.appUpdatePrereleases;
  bool get appUpdatePrereleases => _appUpdatePrereleases;
  AppUpdateDto? appUpdate;
  MobileKeySoundSettingsDto? mobileKeySounds;
  bool mobileKeySoundBusy = false;
  List<Map<String, dynamic>> mobileToolbarButtons = const [];
  bool mobileToolbarBusy = false;
  bool checkingAppUpdate = false;
  bool _checkingAppUpdateInFlight = false;
  bool _appUpdateCheckInteractive = false;
  Future<AppUpdateDto?>? _appUpdateCheckFuture;
  String? appUpdateError;
  bool appUpdateBusy = false;
  InstallProgressDto? appUpdateProgress;
  String? appUpdateActionError;
  String? _appUpdateDownloadedVersion;
  String? _appUpdateMissingPackageVersion;
  String _androidAppUpdateSource = 'link';
  DateTime? _lastAppUpdateSuccess;
  DateTime? _lastAppUpdateAttempt;
  Timer? _appUpdateTimer;
  Timer? _appUpdateRetryTimer;
  DateTime Function() appUpdateClock = DateTime.now;

  AppUpdateAction get appUpdateAction {
    final update = appUpdate;
    if (update == null) return AppUpdateAction.openLink;
    if ((update.installMode != 'package' && update.installMode != 'restart') ||
        (isAndroid && _androidAppUpdateSource != 'package') ||
        _appUpdateMissingPackageVersion == update.latestVersion) {
      return AppUpdateAction.openLink;
    }
    if (_appUpdateDownloadedVersion != update.latestVersion) {
      return AppUpdateAction.download;
    }
    return update.installMode == 'restart'
        ? AppUpdateAction.restart
        : AppUpdateAction.openPackage;
  }

  bool get canChangeAppUpdateChannel => !appUpdateBusy && !checkingAppUpdate;
  bool get canDownloadAppUpdate => canChangeAppUpdateChannel;
  bool get canRunAppUpdate =>
      canChangeAppUpdateChannel &&
      ((!busy && !savingTheme) ||
          appUpdateAction == AppUpdateAction.download ||
          appUpdateAction == AppUpdateAction.openLink);

  List<InstalledPackageDto> installedPackages = [];
  List<IsolatedPackageDto> isolatedPackages = [];
  int _isolatedPackagesRequest = 0;
  List<SchemeUpdateDto> schemeUpdates = [];
  final Set<String> checkingSchemePackages = {};
  final _latestSchemeVersions = <String, String>{};
  Map<String, String> dismissedSchemeUpdates = {};
  bool schemeUpdatesLoading = false;
  bool get schemeLibraryRefreshing => _refreshingSchemeLibrary;
  final Set<String> userWordsPendingDeploy = {};
  int userWordsRevision = 0;
  final Set<String> _pendingUserWordDeletes = {};
  String? userWordsReportScheme;
  UserWordsReportDto? userWordsReport;
  String? userWordsReportError;
  String? packageError;
  String? releaseError;
  String? installError;
  String? deployWarning;
  String? addonError;
  String? wanxiangError;
  String? wanxiangGrammarError;
  String? managingGrammarModelId;
  String? macosImeError;
  String? windowsImeError;
  String? linuxImeError;
  String? imeUiError;
  String? debugError;
  String? debugNotice;
  RimeSyncSettingsDto? rimeSyncSettings;
  bool rimeSyncLoading = false;
  bool rimeSyncing = false;
  String? rimeSyncError;
  InstallProgressDto? installProgress;
  String? installingSchemeKey;
  String? removingSchemeKey;
  InstallProgressDto? addonProgress;
  InstallProgressDto? wanxiangProgress;
  InstallProgressDto? wanxiangGrammarProgress;
  final List<DeployStep> deploySteps = [];
  final _packageDeployProgress = <String, DeployProgressDto?>{};
  LibjdStatusDto? libjd;
  String inputEngine = 'rime';
  bool inputEngineEnabled = true;
  bool? inputEngineTransition;
  core.AddonStatusDto? wanxiang;
  core.WanxiangGrammarStatusDto? wanxiangGrammar;
  core.GrammarModelsOverviewDto? grammarModels;
  core.SpeechModelStatusDto? speechModel;
  InstallProgressDto? speechModelProgress;
  String? speechModelError;
  bool speechModelBusy = false;
  bool _speechModelDeleting = false;
  bool _selectSenseVoiceAfterDownload = false;
  core.HandwritingModelStatusDto? handwritingModel;
  InstallProgressDto? handwritingModelProgress;
  String? handwritingModelError;
  bool handwritingModelBusy = false;
  core.TinyAsrStatusDto? tinyAsr;
  String? tinyAsrError;
  bool _tinyAsrUpdating = false;
  bool _tinyAsrDeleting = false;
  String? _tinyAsrDownloadingLanguage;
  bool _selectTinyAsrAfterReady = false;
  String? _selectedWanxiangVariant;
  String? wanxiangLatestVersion;
  final rimeAddons = Map<String, RimeAddonSlot>.unmodifiable({
    'rime_ice': RimeAddonSlot._(
      OperationKind.rimeIce,
      AppStrings.rimeIce,
      AppStrings.installRimeIceTooltip,
      AppStrings.rimeIceInstalled,
      AppStrings.rimeIceRemoved,
      core.rimeIceStatus,
      core.manageRimeIce,
    ),
    'rime_mint': RimeAddonSlot._(
      OperationKind.rimeMint,
      AppStrings.rimeMint,
      AppStrings.installRimeMintTooltip,
      AppStrings.rimeMintInstalled,
      AppStrings.rimeMintRemoved,
      core.rimeMintStatus,
      core.manageRimeMint,
    ),
    'rime_frost': RimeAddonSlot._(
      OperationKind.rimeFrost,
      AppStrings.rimeFrost,
      AppStrings.installRimeFrostTooltip,
      AppStrings.rimeFrostInstalled,
      AppStrings.rimeFrostRemoved,
      core.rimeFrostStatus,
      core.manageRimeFrost,
    ),
    'triple_pinyin_lssp': RimeAddonSlot._(
      OperationKind.rimeLssp,
      AppStrings.rimeLssp,
      AppStrings.installRimeLsspTooltip,
      AppStrings.rimeLsspInstalled,
      AppStrings.rimeLsspRemoved,
      core.rimeLsspStatus,
      core.manageRimeLssp,
    ),
    'bopomofo': RimeAddonSlot._(
      OperationKind.bopomofo,
      AppStrings.bopomofo,
      AppStrings.installBopomofoTooltip,
      AppStrings.bopomofoInstalled,
      AppStrings.bopomofoRemoved,
      core.bopomofoStatus,
      core.manageBopomofo,
    ),
    'kagiroi': RimeAddonSlot._(
      OperationKind.kagiroi,
      AppStrings.kagiroi,
      AppStrings.installKagiroiTooltip,
      AppStrings.kagiroiInstalled,
      AppStrings.kagiroiRemoved,
      core.kagiroiStatus,
      core.manageKagiroi,
    ),
    'jaroomaji': RimeAddonSlot._(
      OperationKind.jaroomaji,
      AppStrings.jaroomaji,
      AppStrings.installJaroomajiTooltip,
      AppStrings.jaroomajiInstalled,
      AppStrings.jaroomajiRemoved,
      core.jaroomajiStatus,
      core.manageJaroomaji,
    ),
  });
  String? addonLatestVersion;
  static final _failedAddonUpdateCheck = Object();
  String? _addonCheckError;
  final _addonUpdateChecks = <String, Object>{};
  DebugLogsDto? systemLogs;
  String? error;
  String progress = '';
  double? installFraction;
  final List<String> operationLogs = [];
  List<VerifyEntryDto> verification = [];
  LocalSchemaDto? local;
  String? activeSchemaLogoPath;
  String? _localSchemaError;
  core.AddonStatusDto? addon;
  Map<String, dynamic>? storage;
  Map<String, dynamic>? ime;
  Map<String, dynamic>? voiceInput;
  bool _voiceInputBusy = false;
  bool get voiceInputBusy => _voiceInputBusy;
  int _voiceInputRevision = 0;
  bool iosKeyboardEnabled = false;
  bool? iosKeyboardFullAccess;
  bool iosAppGroupAvailable = true;
  MacosImeStatusDto? macosIme;
  WindowsImeStatusDto? windowsIme;
  LinuxImeStatusDto? linuxIme;
  AndroidImeInputSettingsDto? androidSettings;
  List<KeyboardSummaryDto> keyboards = [];
  ActiveKeyboardStatusDto? activeKeyboardStatus;
  final Map<String, String> _previewKeyboardVariants = {};
  List<KeyboardSummaryDto> recommendedKeyboards = [];
  List<KeyboardSummaryDto> pendingRecommendedKeyboards = [];
  ImeUiSettingsDto? uiSettings;
  CloudPredictionSettingsDto? cloudPredictionSettings;
  static const _cloudUsageCooldown = Duration(minutes: 10);
  DateTime Function() cloudUsageClock = DateTime.now;
  InputMemoryStateDto? inputMemoryState;
  bool _inputMemorySyncing = false;
  bool inputMemoryMutating = false;
  String? _inputMemoryError;
  Object? _consentDeferredAccountId;
  CloudUsageDto? cloudUsage;
  bool cloudUsageUnsupported = false;
  bool cloudUsageLoading = false;
  DateTime? _lastCloudUsageAt;
  Object? _cloudUsageProbedAccountId;
  Future<void>? _cloudUsageFlight;
  bool _authReloadInFlight = false;
  Object? _authReloadTriggeredForAccountId;
  bool _accountLoadInFlight = false;
  String? _pendingAccountLink;
  final Map<String, List<CloudItemDto>> _cloudItems = {};
  bool cloudItemsSyncing = false;
  bool _accountCloudSyncInFlight = false;
  Future<void>? _accountCloudSyncFlight;
  bool _accountCloudSyncPending = false;
  bool _accountCloudSyncPendingForce = false;
  bool _accountCloudSyncPendingCheckProfile = false;

  bool get inputMemoryEnabled => inputMemoryState?.enabled ?? true;
  int? get inputMemoryCount => inputMemoryState?.localCount;
  bool get inputMemorySyncing =>
      _inputMemorySyncing || (inputMemoryState?.syncing ?? false);
  String? get inputMemoryError =>
      _inputMemoryError ?? inputMemoryState?.error;
  int? get inputMemoryReminder =>
      accountUser == null ? inputMemoryState?.reminder : null;
  bool get inputMemoryNeedsConsent =>
      accountUser != null &&
      followAccountSync &&
      inputMemoryState?.consent == 'ask';
  bool get shouldAskCloudConsent =>
      inputMemoryNeedsConsent && _consentDeferredAccountId != accountUser?.id;
  List<CloudItemDto>? cloudItemsFor(String kind) => _cloudItems[kind];
  bool get isHighestCloudPlan {
    if (cloudUsage?.tier.toLowerCase() == 'max') return true;
    final e = aiEntitlement;
    if (e == null) return false;
    if (e.unlimited) return true;
    if (!e.active || e.trial) return false;
    final raw = (e.data['tier'] ?? e.data['planName'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    return raw == 'max' || raw.endsWith(' max');
  }

  void deferCloudConsentForSession() {
    _consentDeferredAccountId = accountUser?.id;
    _changed();
  }

  static bool isCloudUsageNotFoundError(Object error) {
    final text = errorText(error).toLowerCase();
    return RegExp(r'\b404\b').hasMatch(text) || text.contains('not found');
  }

  static bool isCloudAuthError(Object error) {
    final text = errorText(error).toLowerCase();
    return RegExp(r'\b401\b').hasMatch(text) ||
        text.contains('unauthorized') ||
        text.contains('请先登录') ||
        text.contains('登录已过期') ||
        text.contains('登录已失效') ||
        text.contains('重新登录');
  }

  static bool isCloudLimitError(Object error) {
    final text = errorText(error).toLowerCase();
    return text.contains('cloud_limit') ||
        RegExp(r'\b403\b').hasMatch(text) ||
        text.contains('已存满') ||
        text.contains('上限');
  }
  int? candidatePageSize;
  List<({String text, String comment})> candidatePreviewCandidates = [];
  String? candidatePreviewPreedit;
  int? candidatePreviewPageSize;
  int _candidatePreviewRequest = 0;
  Future<void>? _candidatePreviewRefresh;
  (String, String, String?)? _candidatePreviewTarget;
  List<SchemaSwitchDto> schemaSwitches = [];
  String? schemaSwitchError;
  int _schemaSwitchesRequest = 0;
  List<SchemaDto> schemas = [];
  String? currentSchemaId;
  String? deployingSchemeKey;

  bool get hasPackageDeployProgress => _packageDeployProgress.isNotEmpty;
  bool get hasUsableBuild =>
      local?.deployed == true || local?.buildAvailable == true;
  String? _attemptedAutoDeployKey;
  String? _attemptedAutoConvertKey;
  bool get _activeBuildHasChanges =>
      !prefersLibjd &&
      !packageMigrationFailed &&
      _localSchemaError == null &&
      local?.installed == true &&
      local?.buildAvailable == true &&
      local?.deployed == false;
  bool get _activeLibjdNeedsAutoConvert =>
      prefersLibjd &&
      activeSchemeKey != 'easy_en' &&
      !isUsingLibjd &&
      !packageMigrationFailed &&
      _localSchemaError == null &&
      (installedPackageFor(activeSchemeKey) != null ||
          isolatedPackages.any((p) => p.packageKey == activeSchemeKey));
  bool get autoDeployQueued =>
      _activeBuildHasChanges && _attemptedAutoDeployKey != activeSchemeKey;

  void _deployChangedScheme() {
    if (_disposed || busy || setupInstalling || _resumeRefreshInFlight) return;
    if (_activeLibjdNeedsAutoConvert &&
        _attemptedAutoConvertKey != activeSchemeKey) {
      final key = activeSchemeKey;
      _attemptedAutoConvertKey = key;
      unawaited(
        run(() async {
          packageError = null;
          await _convertSchemePackage(key);
        }),
      );
      return;
    }
    if (!_activeLibjdNeedsAutoConvert) {
      _attemptedAutoConvertKey = null;
    }
    if (!_activeBuildHasChanges) {
      _attemptedAutoDeployKey = null;
      return;
    }
    if (!autoDeployQueued || hasPendingSchemaSelectionPrompt) return;
    unawaited(deploy(schemeKey: activeSchemeKey));
  }

  bool get activeSchemeDownloaded =>
      local?.installed == true ||
      installedPackageFor(activeSchemeKey)?.hasPackageZip == true ||
      isolatedPackages.any((package) => package.active);

  String? packageDeployLabel(String key) {
    final packageKey = _packageDeployKey(key);
    if (!busy || !_packageDeployProgress.containsKey(packageKey)) return null;
    return switch (_packageDeployProgress[packageKey]?.step) {
      null => AppStrings.packageDeployQueued,
      DeployStepDto.materialize ||
      DeployStepDto.compile ||
      DeployStepDto.validate ||
      DeployStepDto.prune => AppStrings.packageDeploying,
      DeployStepDto.skip || DeployStepDto.done || DeployStepDto.failed => null,
    };
  }

  String? packageDeployError(String key) {
    final package =
        deploySteps.where((step) => step.packageKey == key).firstOrNull ??
        deploySteps
            .where((step) => step.packageKey == 'builtin/$key')
            .firstOrNull;
    return package?.error;
  }

  String _packageDeployKey(String key) =>
      _packageDeployProgress.containsKey(key) ? key : 'builtin/$key';

  String? get currentSchemaName =>
      schemas.where((schema) => schema.id == currentSchemaId).firstOrNull?.name;

  static const Duration remoteLogoCacheTtl = Duration(days: 2);
  static const Duration remoteLogoFailureCooldown = Duration(minutes: 5);
  final Map<String, String?> _remoteSchemeLogos = {};
  final Map<String, DateTime> _remoteSchemeLogoFetchedAt = {};
  final Map<String, DateTime> _remoteSchemeLogoFailedAt = {};
  final Map<String, bool> _addonLogoInstalledState = {};
  final Set<String> _remoteSchemeLogoInFlight = {};
  final _schemaLogoVersions = <String, (DateTime, DateTime, int)>{};

  Object? schemaLogoVersion(String path) => _schemaLogoVersions[path];

  String? effectiveSchemeLogoPath(String key) {
    final package = installedPackageFor(key);
    return package?.logoPath ??
        (package?.hasPackageZip == true ? null : _remoteSchemeLogos[key]);
  }

  bool shouldFetchRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    bool? addonInstalled,
  }) {
    if (_disposed || _remoteSchemeLogoInFlight.contains(key)) return false;
    final package = installedPackageFor(key);
    if (package?.hasPackageZip == true) return false;
    final url =
        repoUrl ??
        package?.git?.repoUrl ??
        schemeRepositoryUrls[key == 'triple_pinyin_lssp' ? 'rime_lssp' : key] ??
        recommendedSchemes[key]?.url;
    if (url == null || url.isEmpty) return false;
    if (addonInstalled != null &&
        _addonLogoInstalledState[key] != addonInstalled) {
      return true;
    }
    final now = DateTime.now();
    final fetchedAt = _remoteSchemeLogoFetchedAt[key];
    if (fetchedAt != null && now.difference(fetchedAt) < remoteLogoCacheTtl) {
      return false;
    }
    final failedAt = _remoteSchemeLogoFailedAt[key];
    if (failedAt != null &&
        now.difference(failedAt) < remoteLogoFailureCooldown) {
      return false;
    }
    return true;
  }

  Future<bool> _readSchemaLogoVersion(String path) async {
    final stat = await File(path).stat();
    if (_disposed || stat.type != FileSystemEntityType.file) return false;
    final version = (stat.modified, stat.changed, stat.size);
    if (version == _schemaLogoVersions[path]) return false;
    _schemaLogoVersions[path] = version;
    return true;
  }

  Future<void> ensureRemoteSchemeLogo(
    String key, {
    String? repoUrl,
    String? branch,
    bool? addonInstalled,
  }) async {
    if (_disposed) return;
    final package = installedPackageFor(key);
    if (package?.hasPackageZip == true) {
      if (package?.logoPath != null) {
        _remoteSchemeLogos.remove(key);
        _remoteSchemeLogoFetchedAt.remove(key);
        _remoteSchemeLogoFailedAt.remove(key);
      }
      return;
    }
    if (addonInstalled != null &&
        _addonLogoInstalledState[key] != addonInstalled) {
      _addonLogoInstalledState[key] = addonInstalled;
      _remoteSchemeLogoFetchedAt.remove(key);
      _remoteSchemeLogoFailedAt.remove(key);
    }
    final now = DateTime.now();
    final fetchedAt = _remoteSchemeLogoFetchedAt[key];
    if (fetchedAt != null && now.difference(fetchedAt) < remoteLogoCacheTtl) {
      return;
    }
    final failedAt = _remoteSchemeLogoFailedAt[key];
    if (failedAt != null &&
        now.difference(failedAt) < remoteLogoFailureCooldown) {
      return;
    }
    final url =
        repoUrl ??
        package?.git?.repoUrl ??
        schemeRepositoryUrls[key == 'triple_pinyin_lssp' ? 'rime_lssp' : key] ??
        recommendedSchemes[key]?.url;
    if (url == null || url.isEmpty) return;
    if (!_remoteSchemeLogoInFlight.add(key)) return;
    try {
      final path = await core.remoteSchemeLogo(
        schemeKey: key,
        repoUrl: url,
        branch: branch ?? package?.git?.branch,
      );
      if (_disposed) return;
      final imageChanged = path != null && await _readSchemaLogoVersion(path);
      if (_disposed) return;
      _remoteSchemeLogoFailedAt.remove(key);
      _remoteSchemeLogoFetchedAt[key] = DateTime.now();
      final latestPkg = installedPackageFor(key);
      if (latestPkg?.hasPackageZip == true && latestPkg?.logoPath != null) {
        _remoteSchemeLogos.remove(key);
        return;
      }
      final previous = _remoteSchemeLogos[key];
      _remoteSchemeLogos[key] = path;
      if (previous != path || imageChanged) {
        _changed();
      }
    } catch (_) {
      // Uninstalled preview icon lookup is best-effort; cool down before retry
      // so offline/rate-limited rebuilds do not hammer the bridge or flicker UI.
      if (!_disposed) _remoteSchemeLogoFailedAt[key] = DateTime.now();
    } finally {
      _remoteSchemeLogoInFlight.remove(key);
    }
  }

  EnglishModeDto? _desktopEnglishMode;
  EnglishModeDto get desktopEnglishMode =>
      _desktopEnglishMode ?? EnglishModeDto.schema;
  set desktopEnglishMode(EnglishModeDto value) => _desktopEnglishMode = value;
  String desktopEnglishSwitchKey = 'schema';
  List<String> desktopSchemaEnglishSwitchKeys = const [];
  String desktopSwitcherHotkey = 'schema';
  List<String> desktopSchemaSwitcherHotkeys = const [];
  String? _desktopAiAssistantHotkey;
  String? _desktopAiLiveTranslateHotkey;
  String? _desktopAiLivePolishHotkey;
  String get desktopAiAssistantHotkey =>
      _desktopAiAssistantHotkey ?? 'Control+Alt+a';
  set desktopAiAssistantHotkey(String value) =>
      _desktopAiAssistantHotkey = value;
  String get desktopAiLiveTranslateHotkey =>
      _desktopAiLiveTranslateHotkey ??
      (isLinux ? 'Control+Alt+y' : 'Control+Alt+t');
  set desktopAiLiveTranslateHotkey(String value) =>
      _desktopAiLiveTranslateHotkey = value;
  String get desktopAiLivePolishHotkey =>
      _desktopAiLivePolishHotkey ?? 'Control+Alt+p';
  set desktopAiLivePolishHotkey(String value) =>
      _desktopAiLivePolishHotkey = value;

  void _applyDesktopAiShortcuts(core.DesktopAiShortcutsDto shortcuts) {
    _desktopAiAssistantHotkey = shortcuts.assistant;
    _desktopAiLiveTranslateHotkey = shortcuts.liveTranslate;
    _desktopAiLivePolishHotkey = shortcuts.livePolish;
  }

  String? _desktopVoiceHotkey;
  String? _desktopVoiceEngine;
  String get desktopVoiceHotkey => _desktopVoiceHotkey ?? 'Control+Alt+r';
  set desktopVoiceHotkey(String value) => _desktopVoiceHotkey = value;
  String get desktopVoiceEngine =>
      _desktopVoiceEngine ??
      (info.platform == BridgePlatform.macOs ? 'system' : 'sensevoice');
  set desktopVoiceEngine(String value) => _desktopVoiceEngine = value;

  void _applyDesktopVoiceSettings(core.DesktopVoiceSettingsDto settings) {
    _desktopVoiceHotkey = settings.hotkey;
    _desktopVoiceEngine = settings.engine;
  }

  String iosVoiceEngine = 'sensevoice';
  ComponentVersionsDto? versions;
  RuntimeLogSettingsDto? logSettings;
  DebugLogFileDto? runtimeLog;
  String? sharedLogPath;
  String scheme = 'keytao';
  final schemeLibraryTagOrder = SchemeLibraryTag.values.toList();
  final schemeLibraryTags = {...SchemeLibraryTag.recommended};
  bool _schemeLibraryModified = false;
  bool _schemeSettingsLoaded = false;

  Future<void> saveSchemeLibraryPreferences() async {
    _schemeLibraryModified = true;
    _changed();
    if (_disposed || !bridgeReady) return;
    await _writeSchemeLibraryPreferences();
  }

  Future<void> _writeSchemeLibraryPreferences() => _writeSchemePayload(
    () async {
      if (!_schemeSettingsLoaded) await _loadLocalSchemeSettings();
      if (!_schemeSettingsLoaded || _disposed) return null;
      return _settingsToSave();
    },
  );

  void _restoreSchemeLibraryPreferences(Map<String, dynamic> schemeSettings) {
    if (_schemeLibraryModified) return;
    final settings = schemeSettings['scheme_library'];
    if (settings is! Map) return;
    if (settings['tags'] case final List tags) {
      schemeLibraryTags
        ..clear()
        ..addAll(SchemeLibraryTag.values.where((tag) => tags.contains(tag.name)));
    }
    if (settings['order'] case final List order) {
      final byName = SchemeLibraryTag.values.asNameMap();
      schemeLibraryTagOrder
        ..clear()
        ..addAll({
          for (final name in order) ?byName[name],
          ...SchemeLibraryTag.values,
        });
    }
  }

  ReleaseInfoDto? latestRelease;
  SchemeReleaseDto? schemeRelease;
  AccountUserDto? accountUser;
  bool loggingIn = false;
  bool syncingDictionary = false;
  UserDictionarySyncDto? pendingDictionarySync;
  Object? _pendingDictionarySyncAccountId;
  final Map<Object, Set<String>> _cancelledDictionarySyncDeletions = {};
  Timer? _dictionarySyncDebounce;
  Timer? _dictionaryPullTimer;
  Timer? _dictionaryPullCooldown;
  final _userWordsDeployTimers = <(String, String?), Timer>{};
  bool _foreground = true;
  String? accountError;
  String? accountMessage;
  bool followAccountSync = false;
  final Set<String> syncedSchemes = {};
  String? lastSchemeSyncAt;
  String? activeThemeId;
  ThemeAdjustmentsDto themeAdjustments = const ThemeAdjustmentsDto();
  Set<String> _knownThemeIds = const {};
  final LinkedHashMap<
    String,
    ({
      (bool, String?) themeTarget,
      Object? value,
      bool? hideCandidatePanel,
      List<Completer<bool>> waiters,
    })
  > _queuedThemeAdjustments = LinkedHashMap();
  Future<void>? _drainingThemeAdjustments;
  List<Map<String, dynamic>> cloudPackages = [];
  bool schemeSyncBusy = false;
  String? schemeSyncError;
  String? cloudTransferError;
  CloudTransferProgressDto? cloudTransferProgress;
  Map<String, dynamic>? pendingCloudProfile;
  Map<String, dynamic>? _pendingCloudOffer;
  String? _pendingCloudProfileUpdateAt;
  Object? _pendingCloudProfileAccountId;
  String? pendingCloudActiveScheme;
  Timer? _schemeSyncDebounce;
  final Set<String> _pendingCloudPackageUploads = {};
  final Set<Object> _checkedSchemeSyncAccounts = {};
  Object? _readySchemeSyncAccount;
  Object? _checkingSchemeSyncAccount;
  Future<void>? _checkingSchemeSyncFuture;
  bool _applyingCloudProfile = false;
  bool _cloudProfileDialogOpen = false;
  Completer<void>? _cloudApplyGate;
  bool _schemeProfileDirty = false;
  int _schemeProfileRevision = 0;
  Map<String, dynamic>? _lastCloudProfile;
  bool _hasPendingApply = false;
  bool _stateRead = false;
  Future<void>? _schemeSettingsWrite;

  bool get applyingCloudProfile => _applyingCloudProfile;
  bool get cloudProfileBlocking =>
      _applyingCloudProfile || _cloudProfileDialogOpen;

  void setCloudProfileDialogOpen(bool open, {bool notify = true}) {
    if (_cloudProfileDialogOpen == open) return;
    _cloudProfileDialogOpen = open;
    if (notify) _changed();
  }

  bool get _localStateReadyForSchemeSync =>
      _stateRead && uiSettings != null && (!isAndroid || storageReady);

  Future<T> _enqueueSchemeWrite<T>(Future<T> Function() action) {
    final previous = _schemeSettingsWrite;
    Future<T> runAfterApply() async {
      while (_cloudApplyGate != null) {
        await _cloudApplyGate!.future;
      }
      return action();
    }

    final next = previous == null
        ? Future<T>.sync(runAfterApply)
        : previous.catchError((_) {}).then((_) => runAfterApply());
    late final Future<void> tail;
    tail = next.then((_) {}, onError: (_) {}).whenComplete(() {
      if (identical(_schemeSettingsWrite, tail)) _schemeSettingsWrite = null;
    });
    return (_schemeSettingsWrite = tail, next).$2;
  }
  Map<String, int> _schemeUsage = {};
  Map<String, int> _modelUsage = {};
  int _libraryUsageRequest = 0;
  bool _refreshingSchemeLibrary = false;
  static const _libraryUsageFile = '.keytao-library-usage.json';

  int schemeUsageCount(String key) => _schemeUsage[key] ?? 0;
  bool hasSchemeUsage(String key) =>
      _schemeUsage.containsKey(key) || schemeUsageCount(key) > 0;
  int modelUsageCount(String id) => _modelUsage[id] ?? 0;

  Future<void> _readLibraryUsage() async {
    final request = ++_libraryUsageRequest;
    Map<String, int> counts(Object? value, {required bool keepZero}) => {
      if (value is Map<String, dynamic>)
        for (final entry in value.entries)
          if (entry.value case final int count
              when keepZero ? count >= 0 : count > 0)
            entry.key: count,
    };
    try {
      final data = jsonDecode(
        await File('${info.userRoot}/$_libraryUsageFile').readAsString(),
      );
      if (_disposed || request != _libraryUsageRequest || data is! Map<String, dynamic>) {
        return;
      }
      final schemes = counts(data['schemes'], keepZero: true);
      final models = counts(data['models'], keepZero: false);
      if (mapEquals(schemes, _schemeUsage) && mapEquals(models, _modelUsage)) {
        return;
      }
      _schemeUsage = schemes;
      _modelUsage = models;
      _changed();
    } on PathNotFoundException {
      if (!_disposed &&
          request == _libraryUsageRequest &&
          (_schemeUsage.isNotEmpty || _modelUsage.isNotEmpty)) {
        _schemeUsage = {};
        _modelUsage = {};
        _changed();
      }
    } on FileSystemException catch (failure) {
      debugPrint('Library usage unavailable: $failure');
    } on FormatException catch (failure) {
      debugPrint('Invalid library usage: $failure');
    }
  }

  StreamSubscription<BridgeEvent>? _events;
  StreamSubscription<InstallProgressDto>? _androidProgress;
  StreamSubscription<FileSystemEvent>? _currentSchemaEvents;
  Timer? _schemaSwitchPoll;

  bool get canInstall =>
      !busy && !releaseLoading && downloadUrl?.isNotEmpty == true;
  InstalledPackageDto? installedPackageFor(String key) {
    for (final package in installedPackages) {
      if (package.schemeKey == key) return package;
    }
    return null;
  }

  String packageDisplayName(String key) {
    final normalized = key.startsWith('builtin/')
        ? key.substring('builtin/'.length)
        : key;
    final installedName = installedPackageFor(normalized)?.displayName?.trim();
    if (installedName != null && installedName.isNotEmpty) return installedName;
    final isolatedName = isolatedPackages
        .where((p) => p.packageKey == key || p.packageKey == normalized)
        .map((p) => p.displayName.trim())
        .where((name) => name.isNotEmpty && name != key && name != normalized)
        .firstOrNull;
    if (isolatedName != null) return isolatedName;
    final cloudName = cloudPackages
        .where((p) => p['schemeKey'] == normalized)
        .map((p) => (p['name'] as String?)?.trim())
        .whereType<String>()
        .where((name) => name.isNotEmpty)
        .firstOrNull;
    if (cloudName != null) return cloudName;
    return bundledSchemeName(normalized) ?? schemeDisplayName(normalized);
  }

  bool isLocalScheme(String key) {
    final package = installedPackageFor(key);
    return package?.source == 'local' && package?.git == null;
  }

  List<InstalledPackageDto> get rememberedGitSchemes {
    final packages = <String, InstalledPackageDto>{};
    final stored = _schemeSettings['custom_git_schemes'];
    if (stored is List) {
      for (final value in stored.whereType<Map>()) {
        final key = value['scheme_key'];
        final repoUrl = value['repo_url'];
        final mode = value['mode'];
        if (key is! String ||
            !key.startsWith('local-') ||
            repoUrl is! String ||
            mode is! String) {
          continue;
        }
        packages[key] = InstalledPackageDto(
          schemeKey: key,
          active: false,
          inUse: false,
          hasPackageZip: false,
          source: 'git',
          displayName: value['display_name'] as String?,
          git: GitSchemeConfigDto(
            repoUrl: repoUrl,
            mode: mode,
            branch: value['branch'] as String?,
            assetName: value['asset_name'] as String?,
          ),
        );
      }
    }
    for (final package in installedPackages) {
      if (package.git != null) {
        packages[package.schemeKey] = package;
      } else {
        packages.remove(package.schemeKey);
      }
    }
    return packages.values.toList();
  }

  bool _rememberGitScheme({
    required String schemeKey,
    required String repoUrl,
    required String mode,
    required String? branch,
    required String? assetName,
    required String displayName,
  }) {
    final package = installedPackageFor(schemeKey);
    final git = package?.git;
    final url = git?.repoUrl ?? repoUrl;
    final savedMode = git?.mode ?? mode;
    final savedBranch = git?.branch ?? branch;
    final savedAsset = git?.assetName ?? assetName;
    final savedName = package?.displayName ?? displayName;
    final current = _schemeSettings['custom_git_schemes'];
    final entries = current is List
        ? current
              .whereType<Map>()
              .map((entry) => Map<String, dynamic>.from(entry))
              .toList()
        : <Map<String, dynamic>>[];
    final old = entries
        .where((entry) => entry['scheme_key'] == schemeKey)
        .firstOrNull;
    if (old != null &&
        old['repo_url'] == url &&
        old['mode'] == savedMode &&
        old['branch'] == savedBranch &&
        old['asset_name'] == savedAsset &&
        old['display_name'] == savedName) {
      return false;
    }
    entries.removeWhere((entry) => entry['scheme_key'] == schemeKey);
    entries.add({
      'scheme_key': schemeKey,
      'repo_url': url,
      'mode': savedMode,
      'branch': savedBranch,
      'asset_name': savedAsset,
      'display_name': savedName,
    });
    _schemeSettings['custom_git_schemes'] = entries;
    return true;
  }

  bool _rememberInstalledGitSchemes() {
    var changed = false;
    for (final package in installedPackages) {
      final git = package.git;
      if (git == null) continue;
      changed =
          _rememberGitScheme(
            schemeKey: package.schemeKey,
            repoUrl: git.repoUrl,
            mode: git.mode,
            branch: git.branch,
            assetName: git.assetName,
            displayName: package.displayName ?? '',
          ) ||
          changed;
    }
    return changed;
  }

  static String _schemeVisibilityKey(String key) {
    final normalized = key.startsWith('builtin/')
        ? key.substring('builtin/'.length)
        : key;
    return normalized == 'xmjd-feiding' ? 'xmjd' : normalized;
  }

  Set<String> get hiddenSchemes => {
    for (final key in _schemeSettings['hidden_schemes'] as List? ?? const [])
      if (key is String && _schemeVisibilityKey(key) != 'keytao')
        _schemeVisibilityKey(key),
  };

  bool isSchemeDeployed(String key) {
    final family = _schemeVisibilityKey(key);
    bool matches(String candidate) => _schemeVisibilityKey(candidate) == family;
    if (isolatedPackages.any(
      (package) => matches(package.packageKey) && package.ready,
    )) {
      return true;
    }
    if (local?.deployed == true && matches(activeSchemeKey)) return true;
    if (family == 'easy_en') return addon?.deployed == true;
    if (family == 'wanxiang') return wanxiang?.deployed == true;
    return rimeAddons.entries.any(
      (entry) => matches(entry.key) && entry.value.status?.deployed == true,
    );
  }

  bool canHideScheme(String key) =>
      !busyOutsideDeployment &&
      _schemeVisibilityKey(key) != 'keytao' &&
      (!isLocalScheme(key) || isBundledSchemePackage(key)) &&
      !isSchemeDeployed(key);

  bool isSchemeHidden(String key) =>
      hiddenSchemes.contains(_schemeVisibilityKey(key)) &&
      !isSchemeDeployed(key);

  Future<void> setSchemeHidden(String key, bool hidden) {
    if (busyOutsideDeployment ||
        _applyingCloudProfile ||
        (hidden && !canHideScheme(key)) ||
        _schemeVisibilityKey(key) == 'keytao' ||
        (isLocalScheme(key) && !isBundledSchemePackage(key))) {
      return Future<void>.value();
    }
    if (!_schemeSettingsLoaded && !bridgeReady) return Future<void>.value();
    final family = _schemeVisibilityKey(key);
    final preloaded = _schemeSettingsLoaded;
    if (preloaded) {
      final keys = hiddenSchemes;
      if (!(hidden ? keys.add(family) : keys.remove(family))) {
        return Future<void>.value();
      }
      _schemeSettings['hidden_schemes'] = keys.toList()..sort();
      _changed();
    }
    return _writeSchemePayload(
      () async {
        if (!_schemeSettingsLoaded) await _loadLocalSchemeSettings();
        if (!_schemeSettingsLoaded || _disposed) return null;
        final keys = hiddenSchemes;
        final changed = hidden ? keys.add(family) : keys.remove(family);
        if (!preloaded && !changed) return null;
        final list = keys.toList()..sort();
        _schemeSettings['hidden_schemes'] = list;
        return {
          ..._settingsToSave(),
          'hidden_schemes': list,
          '_sync_dirty': true,
        };
      },
      schedule: true,
    ).then((_) {});
  }

  String get activeSchemeKey {
    final installed = local?.installedScheme;
    if (installed != null) {
      return installed.startsWith('builtin/')
          ? installed.substring('builtin/'.length)
          : installed;
    }
    final isolated = isolatedPackages
        .where((package) => package.active)
        .firstOrNull;
    if (isolated != null) return isolated.packageKey;
    for (final package in installedPackages) {
      if (package.active) return package.schemeKey;
    }
    return local == null
        ? scheme
        : installedSchemeKey(local!.schemas, local!.installedScheme) ??
              switch (local!.schemas.firstOrNull) {
                'easy_en' => 'easy_en',
                'wanxiang' => 'wanxiang',
                'rime_ice' => 'rime_ice',
                'rime_mint' => 'rime_mint',
                'rime_frost' => 'rime_frost',
                'triple_pinyin_lssp' => 'triple_pinyin_lssp',
                'kagiroi' || 'kagiroi_flick' => 'kagiroi',
                'jaroomaji' => 'jaroomaji',
                'bopomofo' || 'bopomofo_tw' => 'bopomofo',
                _ => scheme,
              };
  }

  static const userWordsDeployDebounceDuration = Duration(milliseconds: 200);

  bool get _canAutoDeployUserWords =>
      (isKeytaoScheme(activeSchemeKey) &&
          (local?.installed == true || isUsingLibjd)) ||
      isUsingLibjd;

  void markUserWordsChanged(String key, {bool autoDeploy = true}) {
    userWordsRevision++;
    final affectsActive = userWordsAffectActiveScheme(key);
    if (isKeytaoScheme(key)) {
      if (affectsActive && autoDeploy) _scheduleUserWordsDeploy();
      scheduleUserDictionarySync();
    } else if (affectsActive && isUsingLibjd && autoDeploy) {
      _scheduleUserWordsDeploy();
    } else if (affectsActive) {
      userWordsPendingDeploy.add(activeSchemeKey);
    }
    _changed();
  }

  void _scheduleUserWordsDeploy() {
    if (_disposed || !_canAutoDeployUserWords) {
      return;
    }
    final package = activeIsolatedPackageKey ?? activeSchemeKey;
    final scheme = activeSchemeKey;
    final schema = currentSchemaId;
    final target = (package, schema);
    _userWordsDeployTimers.remove(target)?.cancel();
    void deployWhenReady() {
      if (_disposed) return;
      if (busy) {
        _userWordsDeployTimers[target] = Timer(userWordsDeployDebounceDuration, deployWhenReady);
      } else {
        _userWordsDeployTimers.remove(target);
        unawaited(deployActivePackage(
          schemeKey: scheme,
          dictionaryPackage: package,
          dictionarySchema: schema,
        ));
      }
    }
    _userWordsDeployTimers[target] = Timer(userWordsDeployDebounceDuration, deployWhenReady);
  }

  bool isKeytaoScheme(String key) =>
      const {'keytao', 'keytao-dz', 'keytao-bj', 'keytao-yjl'}.contains(key);

  String userDictionaryPackage(String key) {
    if (!isKeytaoScheme(key)) return key;
    final installed = installedPackageFor('keytao');
    if (installed?.source == 'official') return 'keytao';
    if (installed == null && activeIsolatedPackageKey == 'builtin/keytao') {
      return 'builtin/keytao';
    }
    return key;
  }

  bool canContributeDictionary(String package, String? schema) {
    if (schema == null || !isKeytaoScheme(schema)) return false;
    if (package == 'builtin/keytao') return true;
    final installed = installedPackageFor(package);
    return package == 'keytao' &&
        installed?.hasPackageZip == true &&
        installed?.source == 'official';
  }

  bool userWordsAffectActiveScheme(String key) =>
      key == activeSchemeKey ||
      (isKeytaoScheme(key) && isKeytaoScheme(activeSchemeKey)) ||
      (const {'xmjd', 'xmjd-feiding'}.contains(key) &&
          const {'xmjd', 'xmjd-feiding'}.contains(activeSchemeKey));

  void setUserWordDeletePending(String key, bool pending) {
    if (pending) {
      _pendingUserWordDeletes.add(key);
    } else {
      _pendingUserWordDeletes.remove(key);
      _resumeDeferredActions();
    }
    _changed();
  }

  void dismissUserWordsReport() {
    userWordsReport = null;
    userWordsReportScheme = null;
    userWordsReportError = null;
    _changed();
  }

  Future<void> _readUserWordsReport(String key) async {
    try {
      final report = await core.takeUserWordsReport(schemeKey: key);
      if (report.removed.isNotEmpty || report.conflicts.isNotEmpty) {
        userWordsReportScheme = key;
        userWordsReport = report;
      } else {
        userWordsReportScheme = null;
        userWordsReport = null;
      }
      userWordsReportError = null;
      if (report.removed.isNotEmpty && isKeytaoScheme(key)) {
        scheduleUserDictionarySync();
      }
    } catch (failure) {
      userWordsReportScheme = key;
      userWordsReport = null;
      userWordsReportError = errorText(failure);
      addOperationLogs(['[WARN] $userWordsReportError']);
    }
  }

  SchemeUpdateDto? schemeUpdateFor(String key) {
    for (final update in schemeUpdates) {
      if (update.schemeKey == key && update.hasUpdate) return update;
    }
    return null;
  }

  String? latestSchemeVersionFor(String key) {
    final cached = _latestSchemeVersions[key];
    if (cached != null) return cached;
    if (key == 'keytao') return _publishedVersion(latestRelease?.version);
    return schemeRelease?.scheme == key
        ? _publishedVersion(schemeRelease?.version)
        : null;
  }

  static String? _publishedVersion(String? raw) {
    final tag = raw?.trim();
    return tag == null || tag.isEmpty || tag.toLowerCase() == 'unknown'
        ? null
        : tag;
  }

  bool usesImportedLibjd(String key) {
    final isolated = isolatedPackages
        .where((package) => package.packageKey == key)
        .firstOrNull;
    return (isolated?.engine ?? installedPackageFor(key)?.engine) ==
        'libjd_engine';
  }

  bool get prefersLibjd => inputEngine == 'libjd_engine';
  bool get hasConvertedSchemes =>
      isolatedPackages.any(
        (package) => usesImportedLibjd(package.packageKey),
      ) ||
      installedPackages.any((package) => usesImportedLibjd(package.schemeKey));

  bool usesLibjd(String key) => prefersLibjd && usesImportedLibjd(key);

  bool get isUsingLibjd => usesLibjd(activeSchemeKey);

  bool requireRimeEngine() {
    if (!isUsingLibjd) return true;
    const message = '这项功能仅适用于 Rime';
    packageError = message;
    showToast(message);
    return false;
  }

  bool get hasSchemeUpdates => schemeUpdates.any((update) => update.hasUpdate);
  List<SchemeUpdateDto> get visibleSchemeUpdates => [
    for (final update in schemeUpdates)
      if (update.hasUpdate &&
          _normalizedVersion(dismissedSchemeUpdates[update.schemeKey] ?? '') !=
              _normalizedVersion(update.latestVersion))
        update,
  ];
  static String _normalizedVersion(String version) =>
      version.startsWith('v') ? version.substring(1) : version;
  bool get isInstalling => operation == OperationKind.install;
  bool get isManagingLibjd => operation == OperationKind.libjd;
  bool get isImportingLibjd => isManagingLibjd && installingSchemeKey != null;
  bool get canCancelDownload =>
      ((isInstalling || isManagingLibjd) &&
          installProgress?.stage == 'downloading') ||
      (_managingRimeAddon != null &&
          removingSchemeKey == null &&
          _canCancelAddonProgress(_managingRimeAddon!.progress));

  static bool _canCancelAddonProgress(InstallProgressDto? progress) =>
      progress == null ||
      (progress.stage.endsWith('-download') && progress.percent <= 50);
  bool get isDeploying => operation == OperationKind.deploy;
  bool get isManagingAddon => operation == OperationKind.addon;
  bool get isManagingWanxiang => operation == OperationKind.wanxiang;
  static const wanxiangHansModelId = 'wanxiang-lts-zh-hans';
  static const rerankerModelId = 'metasequoia-4m';
  static const rerankerModelIds = {rerankerModelId, 'metasequoia-25m'};
  Iterable<core.GrammarModelItemDto> get rerankerModels =>
      grammarModels?.models.where((model) => rerankerModelIds.contains(model.id)) ??
      const [];
  bool get showModelLibrary => showWanxiangGrammar || rerankerModels.isNotEmpty;
  bool supportsGrammarModel(String id) => rerankerModelIds.contains(id)
      ? rerankerModels.any((model) => model.id == id)
      : showWanxiangGrammar;

  List<core.GrammarModelItemDto> get effectiveGrammarModels {
    final live = grammarModels?.models;
    if (live != null && live.isNotEmpty) return live;
    final wx = wanxiangGrammar;
    return [
      core.GrammarModelItemDto(
        id: wanxiangHansModelId,
        name: '万象语法模型（简体）',
        shortName: '万象·简体',
        description: '简体大语料模型，整句与长句准确率高，适合万象、雾凇、白霜及各类双拼主力使用。',
        repoUrl: 'https://github.com/amzxyz/rime-wanxiang-data',
        installed: wx?.installed == true,
        damaged: wx?.damaged,
        version: wx?.version ?? '',
        size: wx != null && wx.size > BigInt.zero
            ? wx.size
            : BigInt.from(390786092),
      ),
      core.GrammarModelItemDto(
        id: 'wanxiang-lts-zh-hant',
        name: '万象语法模型（繁体）',
        shortName: '万象·繁体',
        description: '万象同源繁体大语料模型，适合繁体拼音、注音、仓颉等繁体整句输入场景。',
        repoUrl: 'https://github.com/amzxyz/rime-wanxiang-data',
        installed: false,
        version: '',
        size: BigInt.from(409859116),
      ),
      core.GrammarModelItemDto(
        id: 'zh-hans-t-essay-bgw',
        name: '八股文·简体词级（Rime 官方）',
        shortName: '八股文·简体',
        description: 'Rime 官方轻量简体词级模型，体积小、内存与流量占用低，适合移动端或轻量整句纠错。',
        repoUrl: 'https://github.com/lotem/rime-octagram-data',
        installed: false,
        version: '',
        size: BigInt.from(40925228),
      ),
      core.GrammarModelItemDto(
        id: 'zh-hant-t-essay-bgw',
        name: '八股文·繁体词级（Rime 官方）',
        shortName: '八股文·繁体',
        description: 'Rime 官方轻量繁体词级模型，搭配朙月、地球拼音等繁体方案开箱即用。',
        repoUrl: 'https://github.com/lotem/rime-octagram-data',
        installed: false,
        version: '',
        size: BigInt.from(41415724),
      ),
    ];
  }

  Map<String, String> get effectivePackageGrammarModels {
    final live = grammarModels?.packageModels;
    if (live != null) return live;
    final enabled = wanxiangGrammar?.enabledPackages ?? const <String>[];
    return {for (final pkg in enabled) pkg: wanxiangHansModelId};
  }

  bool get isManagingWanxiangGrammar =>
      operation == OperationKind.wanxiangGrammar;
  bool isManagingGrammarModel(String modelId) =>
      isManagingWanxiangGrammar &&
      (managingGrammarModelId == null || managingGrammarModelId == modelId);
  bool get showWanxiangGrammar =>
      grammarModels?.available ?? wanxiangGrammar?.available ?? false;
  bool get canManageWanxiangGrammar =>
      !busy &&
      showWanxiangGrammar &&
      (!prefersLibjd || wanxiangGrammar?.installed == true);
  bool canManageGrammarModel(core.GrammarModelItemDto model) =>
      (!busy ||
          (_deploymentInProgress &&
              (!model.installed || !_modelInUse(model.id)))) &&
      supportsGrammarModel(model.id) &&
      (!prefersLibjd || model.installed || model.damaged == true);
  bool _modelInUse(String id) =>
      effectivePackageGrammarModels.containsValue(id) ||
      (grammarModels?.schemaModels?.values.any((models) =>
              models.containsValue(id)) ??
          false) ||
      (grammarModels?.rerankerModels?.values.any((models) =>
              models.containsValue(id)) ??
          false) ||
      (id == rerankerModelId &&
          (grammarModels?.rerankerPackages?.isNotEmpty ?? false));
  bool get canToggleWanxiangGrammarOnPackages =>
      !prefersLibjd && showWanxiangGrammar;
  String? grammarModelForPackage(String packageKey) {
    final id = effectivePackageGrammarModels[packageKey];
    if (id == null) return null;
    final installed = effectiveGrammarModels
        .where((m) => m.id == id && m.installed)
        .isNotEmpty;
    return installed ? id : null;
  }

  String? grammarModelShortName(String? modelId) {
    if (modelId == null) return null;
    for (final model in effectiveGrammarModels) {
      if (model.id == modelId) return model.shortName;
    }
    return modelId;
  }

  String? grammarModelForSchema(String key, String schemaId) =>
      grammarModels?.schemaModels?[key]?[schemaId];

  Map<String, int> modelParametersForSchema(String key, String schemaId, String modelId) =>
      grammarModels?.schemaModelParameters?[key]?[schemaId]?[modelId] ?? const {};

  String? rerankerModelForSchema(String key, String schemaId) =>
      grammarModels?.rerankerModels?[key]?[schemaId] ??
      (grammarModels?.rerankerSchemas?[key]?.contains(schemaId) == true
          ? rerankerModelId
          : null);

  bool isWanxiangGrammarEnabledFor(String packageKey) =>
      grammarModelForPackage(packageKey) == wanxiangHansModelId;
  bool get canCancelWanxiangGrammarDownload =>
      isManagingWanxiangGrammar &&
      wanxiangGrammarProgress?.stage.startsWith('wanxiang-grammar-download') ==
          true;
  bool get isDownloadingSpeechModel =>
      (speechModelBusy && !_speechModelDeleting) ||
      speechModel?.kind == 'downloading';
  bool get isDownloadingHandwritingModel =>
      handwritingModelBusy || handwritingModel?.state == 'downloading';
  bool get isHandwritingModelReady => handwritingModel?.state == 'ready';
  bool get showHandwritingModelBanner =>
      supportsHandwritingModel &&
      (isDownloadingHandwritingModel ||
          handwritingModelError != null ||
          (currentKeyboardHasHandwriting &&
              handwritingModel?.state == 'missing'));

  double? get handwritingModelProgressFraction {
    final progress = handwritingModelProgress;
    if (isDownloadingHandwritingModel &&
        progress != null &&
        progress.stage == 'handwriting-model-download' &&
        progress.percent > 0) {
      return progress.percent.clamp(0, 100) / 100;
    }
    return null;
  }

  String get handwritingModelProgressLabel {
    final progress = handwritingModelProgress;
    if (isDownloadingHandwritingModel &&
        progress != null &&
        progress.stage == 'handwriting-model-download' &&
        progress.message.trim().isNotEmpty) {
      return progress.message;
    }
    return '正在下载手写识别…';
  }

  bool get currentKeyboardHasHandwriting {
    for (final board in keyboards) {
      if (!board.current) continue;
      if (board.variants.isNotEmpty) {
        final activeVariant =
            board.variants.where((v) => v.current).firstOrNull ??
            board.variants.first;
        return layoutHasHandwritingKey(activeVariant.previewLayoutJson) ||
            board.id == 'keytao.handwriting';
      }
      return layoutHasHandwritingKey(board.previewLayoutJson) ||
          board.id == 'keytao.handwriting';
    }
    return false;
  }
  bool get isTinyAsrReady =>
      tinyAsr?.languages.any((lang) => lang.enabled) == true;
  bool get isTinyAsrInstalled =>
      (tinyAsr?.installedSize ?? BigInt.zero) > BigInt.zero ||
      tinyAsr?.languages.any((lang) => lang.installed) == true;
  String? get tinyAsrDownloadingLanguage =>
      _tinyAsrDownloadingLanguage ?? tinyAsr?.downloading?.language;
  bool get isDownloadingTinyAsr => tinyAsrDownloadingLanguage != null;
  bool get tinyAsrMutating => _tinyAsrUpdating || _tinyAsrDeleting;
  bool get isAnySpeechModelDownloading =>
      isDownloadingSpeechModel || isDownloadingTinyAsr;
  bool get canCancelSpeechModelDownload => isAnySpeechModelDownloading;
  bool get isSpeechModelInstalled =>
      speechModel?.installed == true ||
      speechModel?.kind == 'ready' ||
      speechModel?.kind == 'update';
  bool get isSelectedIosVoiceModelInstalled =>
      iosVoiceEngine == 'tinyasr' ? isTinyAsrReady : isSpeechModelInstalled;
  bool get iosVoiceReady =>
      isIos &&
      voiceInput != null &&
      voiceInput?['enabled'] != false &&
      voiceInput?['permission'] == 'granted' &&
      iosKeyboardFullAccess == true &&
      isSelectedIosVoiceModelInstalled;
  bool get isTinyAsrSelected => !isMobile
      ? desktopVoiceEngine == 'tinyasr'
      : isIos
      ? iosVoiceEngine == 'tinyasr'
      : voiceInput?['usesTinyAsr'] == true ||
            voiceInput?['preferredEngineComponent'] == 'keytao:tinyasr' ||
            voiceInput?['selectedEngineComponent'] == 'keytao:tinyasr';
  bool get isSenseVoiceSelected => !isMobile
      ? desktopVoiceEngine == 'sensevoice'
      : isIos
      ? iosVoiceEngine != 'tinyasr'
      : voiceInput?['usesSenseVoice'] == true ||
            voiceInput?['preferredEngineComponent'] == 'keytao:sensevoice';
  BigInt get speechModelTotalBytes {
    final total = speechModel?.total ?? BigInt.zero;
    if (total > BigInt.zero) return total;
    return speechModel?.availableSize ?? speechModel?.size ?? BigInt.zero;
  }

  BigInt get speechModelDoneBytes {
    final progress = speechModelProgress;
    if (isDownloadingSpeechModel &&
        progress != null &&
        progress.stage == 'speech-model-download') {
      final match = RegExp(r'(\d+)\s*/\s*(\d+)\s*MB').firstMatch(progress.message);
      if (match != null) {
        final doneMb = int.tryParse(match.group(1)!);
        if (doneMb != null) return BigInt.from(doneMb) * BigInt.from(1000000);
      }
      final total = speechModelTotalBytes;
      if (total > BigInt.zero) {
        return (total * BigInt.from(progress.percent.clamp(0, 100))) ~/
            BigInt.from(100);
      }
    }
    return speechModel?.done ?? BigInt.zero;
  }

  BigInt get tinyAsrDownloadTotalBytes {
    final dtoTotal = tinyAsr?.downloading?.total ?? BigInt.zero;
    if (dtoTotal > BigInt.zero) return dtoTotal;
    final progress = speechModelProgress;
    if (isDownloadingTinyAsr &&
        progress != null &&
        progress.stage == 'speech-model-download') {
      final match = RegExp(r'(\d+)\s*/\s*(\d+)\s*MB').firstMatch(progress.message);
      if (match != null) {
        final totalMb = int.tryParse(match.group(2)!);
        if (totalMb != null && totalMb > 0) {
          return BigInt.from(totalMb) * BigInt.from(1000000);
        }
      }
    }
    final langId = tinyAsrDownloadingLanguage;
    if (langId != null) {
      for (final lang in tinyAsr?.languages ?? const <core.TinyAsrLanguageDto>[]) {
        if (lang.id == langId && lang.size != null && lang.size! > BigInt.zero) {
          return lang.size!;
        }
      }
    }
    return BigInt.zero;
  }

  BigInt get tinyAsrDownloadDoneBytes {
    final progress = speechModelProgress;
    if (isDownloadingTinyAsr &&
        progress != null &&
        progress.stage == 'speech-model-download') {
      final match = RegExp(r'(\d+)\s*/\s*(\d+)\s*MB').firstMatch(progress.message);
      if (match != null) {
        final doneMb = int.tryParse(match.group(1)!);
        if (doneMb != null) return BigInt.from(doneMb) * BigInt.from(1000000);
      }
      final total = tinyAsrDownloadTotalBytes;
      if (total > BigInt.zero) {
        return (total * BigInt.from(progress.percent.clamp(0, 100))) ~/
            BigInt.from(100);
      }
    }
    return tinyAsr?.downloading?.done ?? BigInt.zero;
  }
  String get wanxiangGrammarSize =>
      wanxiangGrammar != null && wanxiangGrammar!.size > BigInt.zero
      ? formatLogBytes(wanxiangGrammar!.size)
      : '407 MB';
  RimeAddonSlot? get _managingRimeAddon {
    for (final slot in rimeAddons.values) {
      if (operation == slot.operation) return slot;
    }
    return null;
  }

  bool get canInstallAddon => !busy;
  bool get canInstallWanxiang => canInstallAddon;
  bool get canUninstallAddon => !busy && addon?.installed == true;
  bool get canUninstallWanxiang => !busy && wanxiang?.installed == true;
  String get installedWanxiangVariant =>
      wanxiang?.installed == true ? wanxiang?.variant ?? 'base' : 'base';
  String get selectedWanxiangVariant =>
      _selectedWanxiangVariant ?? installedWanxiangVariant;
  bool get addonHasUpdate =>
      addon?.installed == true &&
      (addon!.version.isEmpty ||
          (addonLatestVersion != null && addonLatestVersion != addon!.version));
  bool get _wanxiangIsLegacy =>
      wanxiang?.installed == true && wanxiang!.version.isEmpty;
  bool get wanxiangUpdateNeedsConfirmation =>
      _wanxiangIsLegacy && installedWanxiangVariant != 'base';
  bool get wanxiangHasUpdate =>
      _wanxiangIsLegacy ||
      (wanxiang?.installed == true &&
          wanxiangLatestVersion != null &&
          _normalizedVersion(wanxiangLatestVersion!) !=
              _normalizedVersion(wanxiang!.version));
  bool get showAddonInstall =>
      addon?.installed != true || addon?.deployed != true || addonHasUpdate;
  bool get showWanxiangInstall =>
      wanxiang?.installed != true ||
      wanxiang?.deployed != true ||
      wanxiangHasUpdate ||
      selectedWanxiangVariant != installedWanxiangVariant;
  int get operationLogCount => operationLogs.length;
  String get installButtonLabel => checkingStorage
      ? AppStrings.checkingPermission
      : isInstalling
      ? AppStrings.installing
      : isDeploying
      ? AppStrings.deploying
      : installedPackageFor(scheme) != null ||
            (local?.installed == true &&
                installedSchemeKey(local!.schemas, local!.installedScheme) ==
                    scheme)
      ? AppStrings.updateScheme
      : AppStrings.installScheme;
  String get deployTooltip => activeSchemeDownloaded
      ? AppStrings.deployCurrent
      : AppStrings.installFirst;
  String get addonTooltip => AppStrings.installEnglishTooltip;
  String get wanxiangTooltip => AppStrings.installWanxiangTooltip;
  String get addonButtonLabel => addonHasUpdate
      ? AppStrings.update
      : addon?.installed == true
      ? AppStrings.deploy
      : AppStrings.download;
  String get wanxiangButtonLabel =>
      wanxiang?.installed == true &&
          selectedWanxiangVariant != installedWanxiangVariant
      ? AppStrings.download
      : wanxiangHasUpdate
      ? AppStrings.update
      : wanxiang?.installed == true
      ? AppStrings.deploy
      : AppStrings.download;
  String get addonStatusText => _addonStatus('easy_en', addon, addonHasUpdate);
  String rimeAddonStatusText(String id) {
    final slot = rimeAddons[id]!;
    return _addonStatus(id, slot.status, slot.hasUpdate);
  }

  String get wanxiangStatusText {
    final status = _addonStatus('wanxiang', wanxiang, wanxiangHasUpdate);
    return wanxiang?.installed == true
        ? '$status · ${AppStrings.wanxiangVariants[installedWanxiangVariant] ?? installedWanxiangVariant}'
        : status;
  }

  String _addonStatus(String key, core.AddonStatusDto? addon, bool hasUpdate) {
    if (addon == null) return AppStrings.checking;
    if (!addon.installed) return AppStrings.notInstalled;
    if (prefersLibjd && key != 'easy_en') {
      final status = activeSchemeKey == key && isUsingLibjd
          ? '使用中'
          : hasUpdate
          ? '可更新'
          : usesImportedLibjd(key)
          ? '已转换'
          : '待转换';
      return '$status · ${addon.version.isEmpty ? AppStrings.unknownVersion : addon.version}';
    }
    final state = activeSchemeKey == key
        ? addon.deployed
              ? '使用中'
              : AppStrings.pendingDeploy
        : hasUpdate
        ? '可更新'
        : addon.deployed
        ? '已安装'
        : AppStrings.pendingDeploy;
    return '$state · ${addon.version.isEmpty ? AppStrings.unknownVersion : addon.version}';
  }

  String? get localStatusLine => local == null
      ? null
      : AppStrings.localStatus(
          installed: local!.installed,
          deployed: hasUsableBuild,
          version: displayedSchemeVersion(
            local!.schemas,
            local!.version,
            local!.installedScheme,
            local!.installedSchemeVersion,
          ),
          label: schemes[schemeKeyFromSchemas(local!.schemas)],
        );
  String? get localSchemaIds =>
      local?.installed == true && local!.schemas.isNotEmpty
      ? '(${local!.schemas.join(', ')})'
      : null;

  /// 星猫键道有两个发行包（顶功 / 非顶功），它们同属一个方案族。
  String get schemeFamily => scheme == 'xmjd-feiding' ? 'xmjd' : scheme;
  String get selectedSchemeAsset => scheme == 'keytao'
      ? Uri.tryParse(downloadUrl ?? '')?.pathSegments.lastOrNull ?? ''
      : schemeRelease?.assetName ?? schemeAssets[scheme] ?? '';
  String get schemeSelectionText =>
      '${AppStrings.selection} ${schemes[schemeFamily] ?? scheme}'
      '${releaseVersion == null ? '' : ' $releaseVersion'} · $selectedSchemeAsset';
  String? get changelogBody =>
      scheme == 'keytao' && latestRelease?.body.isNotEmpty == true
      ? latestRelease!.body
      : null;
  String? get changelogTitle => changelogBody == null
      ? null
      : AppStrings.changelogTitle(
          latestRelease!.name.isEmpty
              ? latestRelease!.version
              : latestRelease!.name,
        );
  ImeBadgeState get macosImeBadge => macosIme == null
      ? ImeBadgeState.checking
      : !macosIme!.installed
      ? ImeBadgeState.componentMissing
      : !activeSchemeDownloaded
      ? ImeBadgeState.schemeMissing
      : !hasUsableBuild && !isUsingLibjd
      ? ImeBadgeState.pendingDeploy
      : ImeBadgeState.ready;
  String get macosImeBadgeText => switch (macosImeBadge) {
    ImeBadgeState.checking => AppStrings.checking,
    ImeBadgeState.componentMissing => AppStrings.componentMissing,
    ImeBadgeState.schemeMissing => AppStrings.schemeMissing,
    ImeBadgeState.pendingDeploy => AppStrings.pendingDeploy,
    ImeBadgeState.ready => AppStrings.usable,
  };
  bool get windowsRegistrationBusy =>
      isWindows &&
      (_managingWindowsIme || windowsIme?.registrationBusy == true);
  String get windowsRegistrationLabel {
    final state = windowsIme?.registrationState;
    if (windowsRegistrationBusy) {
      return switch (state) {
        'registering' => AppStrings.registering,
        'repairing' => AppStrings.repairing,
        _ => AppStrings.checkingRegistration,
      };
    }
    if (state == 'repair_failed') return AppStrings.repairFailed;
    if (state == 'failed') return AppStrings.registrationFailed;
    if (windowsIme?.registered == true) return AppStrings.registered;
    return switch (state) {
      'partial' => AppStrings.partiallyRegistered,
      'missing_runtime' => AppStrings.runtimeMissing,
      _ => windowsIme == null ? AppStrings.checking : AppStrings.notRegistered,
    };
  }

  String get defaultDir => info.userRoot;

  String? get activeIsolatedPackageKey {
    final activeIsolated = isolatedPackages
        .where((pkg) => pkg.active)
        .firstOrNull;
    if (activeIsolated != null && activeIsolated.packageKey.isNotEmpty) {
      return activeIsolated.packageKey;
    }
    final installed = local?.installedScheme;
    if (installed != null && installed.isNotEmpty) return installed;
    for (final package in installedPackages) {
      if (package.active && package.schemeKey.isNotEmpty) {
        return package.schemeKey;
      }
    }
    return null;
  }

  String schemeDirectoryFor(String packageKey) {
    final root = defaultDir;
    if (root.isEmpty || packageKey.isEmpty) return root;
    final sep = isWindows ? r'\' : '/';
    final normalizedKey = isWindows
        ? packageKey.replaceAll('/', r'\')
        : packageKey;
    final trimmedRoot = root.endsWith(sep)
        ? root.substring(0, root.length - 1)
        : root;
    return '$trimmedRoot${sep}runtime$sep$normalizedKey';
  }

  String get activeSchemeDir {
    final key = activeIsolatedPackageKey;
    if (key == null) return defaultDir;
    return schemeDirectoryFor(key);
  }

  String get dictionaryManagerUrl => Uri(
    scheme: 'rime-dict',
    host: 'open',
    queryParameters: {'dir': activeSchemeDir},
  ).toString();
  bool get canOpenDictionaryManager =>
      !isMobile && !busy && defaultDir.isNotEmpty;
  String? get englishModeHint => englishReady ? null : AppStrings.englishHint;
  bool get canOpenStorageSettings =>
      !busy && storage?['canOpenSettings'] != false;
  String get permissionDescription =>
      AppStrings.permissionDescription(storage?['path'] as String?);
  String? get imeMessage => ime?['message'] as String?;
  String? get logDirectory => logSettings?.logDir;
  int get logFileCount => logSettings?.fileCount ?? 0;
  String get logTotalSize =>
      formatLogBytes(logSettings?.totalBytes ?? BigInt.zero);
  String? get logStatsText => logSettings == null
      ? null
      : AppStrings.logStats(logFileCount, logTotalSize);
  List<String> get logFileLines => [
    for (final file in logSettings?.files ?? <RuntimeLogFileInfoDto>[])
      '${file.name} · ${formatLogBytes(file.size)}',
  ];
  String? get sharedLogResultText =>
      sharedLogPath == null ? null : AppStrings.savedLog(sharedLogPath!);
  bool _isInlineError(String? message) => [
    AppStrings.downloadCancelled,
    AppStrings.retryPackageMigration,
    releaseError,
    packageError,
    installError,
    setupInstallError,
    addonError,
    wanxiangError,
    wanxiangGrammarError,
    ...rimeAddons.values.map((slot) => slot.error),
    macosImeError,
    windowsImeError,
    linuxImeError,
    imeUiError,
    schemaSwitchError,
    debugError,
    rimeSyncError,
    schemeSyncError,
    cloudTransferError,
    ...deploySteps.map((step) => step.message),
  ].contains(message);
  String? get unhandledError =>
      cloudProfileBlocking || _isInlineError(error) ? null : error;

  bool get storageReady =>
      storage?['granted'] == true && storage?['writable'] == true;
  bool get englishReady =>
      addon?.englishAvailable == true ||
      schemas.any(
        (schema) =>
            const {'easy_en', 'english'}.contains(schema.id) ||
            const {'easy english', 'english'}.contains(
              schema.name.toLowerCase(),
            ),
      );
  bool get hasLocalScheme =>
      (local?.installed == true && hasUsableBuild) ||
      isolatedPackages.any((pkg) => pkg.active && pkg.ready);

  bool get setupBusy => busy || setupInstalling;

  bool get setupSchemeReady =>
      hasLocalScheme && !setupInstalling && setupInstallError == null;

  bool get systemSetupReady {
    if (isAndroid) {
      return storageReady &&
          ime?['enabled'] == true &&
          ime?['selected'] == true;
    }
    if (isIos) return iosKeyboardEnabled && iosKeyboardFullAccess == true;
    if (info.platform == BridgePlatform.macOs) {
      return macosIme?.installed == true;
    }
    return true;
  }

  bool get setupReady {
    if (isMobile) return systemSetupReady;
    return local?.installed == true && hasUsableBuild && systemSetupReady;
  }

  SetupSchemeTab _setupSchemeTab = SetupSchemeTab.jiandao;
  String _setupSelectedJiandao = 'keytao';
  String _setupSelectedPinyin = 'rime_ice';
  bool setupInstalling = false;
  String? setupInstallError;
  bool _autoConfirmSchemaSelection = false;
  Map<String, BigInt> schemeDownloadSizes = {};
  bool _schemeDownloadSizesLoading = false;
  bool _schemeDownloadSizesLoaded = false;

  SetupSchemeTab get setupSchemeTab => _setupSchemeTab;
  String get setupSelectedScheme => _setupSchemeTab == SetupSchemeTab.jiandao
      ? _setupSelectedJiandao
      : _setupSelectedPinyin;
  String get setupSelectedFamily =>
      xmjdVariantSchemes.containsKey(setupSelectedScheme)
      ? 'xmjd'
      : setupSelectedScheme;

  void selectSetupSchemeTab(SetupSchemeTab tab) {
    if (setupInstalling || busyOutsideDeployment || _setupSchemeTab == tab) {
      return;
    }
    _setupSchemeTab = tab;
    setupInstallError = null;
    _changed();
  }

  void selectSetupScheme(String key) {
    if (setupInstalling || busyOutsideDeployment) return;
    if (schemes.containsKey(key) || xmjdVariantSchemes.containsKey(key)) {
      _setupSchemeTab = SetupSchemeTab.jiandao;
      if (key == 'xmjd') {
        _setupSelectedJiandao = xmjdVariantSchemes.containsKey(
          _setupSelectedJiandao,
        )
            ? _setupSelectedJiandao
            : 'xmjd';
      } else {
        _setupSelectedJiandao = key;
      }
      scheme = _setupSelectedJiandao;
    } else {
      _setupSchemeTab = SetupSchemeTab.pinyin;
      _setupSelectedPinyin = key;
    }
    setupInstallError = null;
    _changed();
  }

  void selectSetupXmjdVariant(String variant) {
    if (setupInstalling ||
        busyOutsideDeployment ||
        !xmjdVariantSchemes.containsKey(variant)) {
      return;
    }
    _setupSchemeTab = SetupSchemeTab.jiandao;
    _setupSelectedJiandao = variant;
    scheme = variant;
    setupInstallError = null;
    _changed();
  }

  String setupSchemeName(String key) {
    if (key == t9BundledScheme.packageKey) return t9BundledScheme.name;
    if (xmjdVariantSchemes.containsKey(key)) return schemes['xmjd']!;
    return schemeDisplayName(key);
  }

  String get setupInstallProgressLabel {
    final name = setupSchemeName(setupSelectedScheme);
    if (isDeploying || deployingSchemeKey != null) {
      return '正在部署$name';
    }
    final message = installProgress?.message.trim();
    if (message != null && message.isNotEmpty) return message;
    if (setupSelectedScheme == t9BundledScheme.packageKey) {
      return '正在安装$name';
    }
    return '正在下载$name';
  }

  double? get setupInstallProgressValue {
    if (isDeploying || deployingSchemeKey != null) return null;
    if (setupSelectedScheme == t9BundledScheme.packageKey) return null;
    final percent = installProgress?.percent;
    if (percent == null || percent <= 0) return null;
    return percent.clamp(0, 100) / 100;
  }

  Future<void> refreshSchemeDownloadSizes({bool force = false}) async {
    if (_disposed || _schemeDownloadSizesLoading) return;
    if (_schemeDownloadSizesLoaded && !force) return;
    _schemeDownloadSizesLoading = true;
    try {
      final sizes = await core.schemeDownloadSizes();
      if (_disposed) return;
      schemeDownloadSizes = sizes;
      _schemeDownloadSizesLoaded = true;
      _changed();
    } catch (_) {
      // Offline or unavailable: keep unknown sizes empty.
    } finally {
      _schemeDownloadSizesLoading = false;
    }
  }

  bool _hasChosenKeyboardFile() {
    final root = info.userRoot;
    if (root.isEmpty) return true;
    final path = '$root${Platform.pathSeparator}keyboard.yaml';
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type != FileSystemEntityType.notFound) return true;
      try {
        final file = File(path).openSync();
        file.closeSync();
        return true;
      } on PathNotFoundException {
        return false;
      } on FileSystemException catch (failure) {
        final code = failure.osError?.errorCode;
        // ENOENT (2) / ENOTDIR (20): file genuinely absent; any other error
        // (e.g. EACCES) treats keyboard.yaml as existing so nothing is overwritten.
        if (code == 2 || code == 20) return false;
        return true;
      }
    } catch (_) {
      return true;
    }
  }

  Future<bool> installSetupScheme() async {
    if (setupInstalling || busy || _disposed) return false;
    final key = setupSelectedScheme;
    setupInstalling = true;
    setupInstallError = null;
    installProgress = null;
    installFraction = null;
    _autoConfirmSchemaSelection = true;
    _changed();
    try {
      bool ok;
      if (key == t9BundledScheme.packageKey) {
        if (installedPackageFor(key) == null) {
          try {
            await addBundledScheme(t9BundledScheme);
            ok = true;
          } catch (failure) {
            setupInstallError = errorText(failure);
            ok = false;
          }
        } else {
          ok = true;
        }
        if (ok && !_disposed) {
          ok = await switchPackage(key, userChoseScheme: true);
          if (!ok) {
            setupInstallError =
                packageError ?? error ?? AppStrings.deployFailed;
          }
        }
      } else if (key == 'wanxiang') {
        _selectedWanxiangVariant = 'base';
        ok = wanxiang?.installed == true ? true : await manageWanxiang(true);
        if (!ok) {
          setupInstallError = wanxiangError ?? error ?? AppStrings.installFailed;
        } else if (!_disposed) {
          ok = await switchPackage(key, userChoseScheme: true);
          if (!ok) {
            setupInstallError =
                packageError ?? error ?? AppStrings.deployFailed;
          }
        }
      } else if (rimeAddons.containsKey(key)) {
        ok = rimeAddons[key]?.installed == true
            ? true
            : await manageRimeAddon(key, true);
        if (!ok) {
          setupInstallError =
              rimeAddons[key]?.error ?? error ?? AppStrings.installFailed;
        } else if (!_disposed) {
          ok = await switchPackage(key, userChoseScheme: true);
          if (!ok) {
            setupInstallError =
                packageError ?? error ?? AppStrings.deployFailed;
          }
        }
      } else {
        final alreadyDownloaded =
            installedPackageFor(key)?.hasPackageZip == true;
        ok = alreadyDownloaded
            ? await switchPackage(key, userChoseScheme: true)
            : await downloadSchemePackage(key, userChoseScheme: true);
        if (!ok) {
          setupInstallError =
              packageError ??
              installError ??
              error ??
              (alreadyDownloaded
                  ? AppStrings.deployFailed
                  : AppStrings.installFailed);
        }
      }
      if (!ok || _disposed) return false;
      if (isMobile &&
          pendingRecommendedKeyboards.isNotEmpty &&
          !keyboards.any((k) => k.current && !k.builtIn) &&
          !_hasChosenKeyboardFile()) {
        final preferred = pendingRecommendedKeyboards.first.id;
        await applyKeyboardProfile(preferred);
      }
      return true;
    } catch (failure) {
      if (!_disposed) setupInstallError = errorText(failure);
      return false;
    } finally {
      _autoConfirmSchemaSelection = false;
      setupInstalling = false;
      if (!_disposed) {
        _changed();
        _resumeDeferredActions();
      }
    }
  }

  String? get releaseVersion =>
      scheme == 'keytao' ? latestRelease?.version : schemeRelease?.version;
  String? get downloadUrl => scheme == 'keytao'
      ? latestRelease?.downloadUrl
      : schemeRelease?.downloadUrl;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  static bool _isWindowsImeActionUri(String arg) =>
      arg == 'keytao://ime/open' || arg == 'keytao://ime/redeploy';

  static bool _isKeyTaoUri(String arg) =>
      arg.trimLeft().toLowerCase().startsWith('keytao://');

  void _handleExternalAppUrl(String url) {
    if (!handleLuaActionUrl(url) && _isKeyTaoUri(url)) {
      debugPrint('Ignored unrecognized keytao:// argument');
    }
  }

  List<String> _dispatchAppArgs(Iterable<String> args) {
    final forwarded = <String>[];
    for (final arg in args) {
      if (handleLuaActionUrl(arg)) continue;
      if (_isWindowsImeActionUri(arg)) {
        forwarded.add(arg);
        continue;
      }
      if (_isKeyTaoUri(arg)) {
        debugPrint('Ignored unrecognized keytao:// argument');
        continue;
      }
      forwarded.add(arg);
    }
    return forwarded;
  }

  Future<void> connectEvents({List<String> args = const []}) async {
    if (_events != null) return;
    if (isAndroid) {
      _androidProgress = android.installProgress.listen(
        _receiveInstallProgress,
      );
    }
    final ready = Completer<void>();
    if (isMobile) {
      void receive(Object? url) {
        if (url is String && !_disposed) _handleExternalAppUrl(url);
      }
      _mobileAppLinkChannel.setMethodCallHandler((call) async {
        if (call.method != 'openAppUrl') throw MissingPluginException();
        receive(call.arguments);
      });
      unawaited(() async {
        try {
          receive(await _mobileAppLinkChannel.invokeMethod<String>('takeAppUrl'));
        } on MissingPluginException {
          // Older platform hosts do not expose app links.
        } on PlatformException catch (failure) {
          debugPrint('App link failed: ${errorText(failure)}');
        }
      }());
    }
    if (info.platform == BridgePlatform.macOs || isLinux) {
      _windowChannel.setMethodCallHandler((call) async {
        if (call.method == 'openAppUrl') {
          final url = call.arguments;
          if (url is String && !_disposed) _handleExternalAppUrl(url);
          return null;
        }
        throw MissingPluginException();
      });
      if (info.platform == BridgePlatform.macOs) {
        unawaited(() async {
          try {
            final url = await _windowChannel.invokeMethod<String>('takeAppUrl');
            if (url is String && !_disposed) _handleExternalAppUrl(url);
          } on MissingPluginException {
            // Older platform hosts do not expose pending window URLs.
          } on PlatformException catch (failure) {
            debugPrint('Window app link failed: ${errorText(failure)}');
          }
        }());
      }
    }
    if (isWindows) {
      _windowsChannel.setMethodCallHandler((call) async {
        if (call.method != 'appArgs') throw MissingPluginException();
        final value = call.arguments;
        if (value is! List || value.any((arg) => arg is! String)) {
          throw PlatformException(code: 'invalid_args');
        }
        await ready.future;
        final forwarded = _dispatchAppArgs(value.cast<String>());
        if (forwarded.isNotEmpty) {
          await core.handleAppArgs(args: forwarded);
        }
      });
    }
    _events = core.coreEvents().listen(
      (event) {
        if (event.kind == BridgeEventKind.ready && !ready.isCompleted) {
          ready.complete();
        }
        if (event.installProgress case final value?) {
          _receiveInstallProgress(value);
          return;
        }
        if (event.cloudTransferProgress case final value?) {
          final previous = cloudTransferProgress;
          cloudTransferProgress = value;
          final stageChanged =
              previous == null ||
              previous.direction != value.direction ||
              previous.schemeKey != value.schemeKey;
          final percentChanged =
              previous == null ||
              _cloudTransferPercent(previous) != _cloudTransferPercent(value);
          if (stageChanged) {
            _changed();
            _progressChanged();
          } else if (percentChanged) {
            _progressChanged();
          }
          return;
        }
        if (event.deployProgress case final value?) {
          _receiveDeployProgress(value);
          return;
        }
        if (isWindows) {
          if (event.windowsImeStatus case final status?) {
            windowsIme = status;
            windowsImeError = status.registrationError;
          }
          if (event.kind == BridgeEventKind.windowsImeAction) {
            requestPageRoute(AppPage.input);
            _windowsActionRequested = true;
          }
          unawaited(_handleWindowsAction());
        }
        _changed();
      },
      onError: (Object failure) {
        if (!ready.isCompleted) {
          ready.completeError(failure);
        } else {
          error = errorText(failure);
        }
        _changed();
      },
    );
    try {
      await ready.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      await _events?.cancel();
      _events = null;
      await _androidProgress?.cancel();
      _androidProgress = null;
      rethrow;
    }
    final remainingArgs = _dispatchAppArgs(args);
    if (isWindows) {
      if (remainingArgs.isNotEmpty) {
        await core.handleAppArgs(args: remainingArgs);
      }
      _windowsActionRequested = true;
    }
    unawaited(pollPendingLuaAction());
  }

  Future<void> _handleWindowsAction() async {
    if (!isWindows ||
        _disposed ||
        !_platformStarted ||
        (local == null && _localSchemaError == null) ||
        busy ||
        _windowsActionInFlight ||
        !_windowsActionRequested) {
      return;
    }
    _windowsActionInFlight = true;
    _windowsActionRequested = false;
    try {
      final id = await core.windowsPendingImeAction();
      if (_disposed || id == null) return;
      if (busy) {
        _windowsActionRequested = true;
        return;
      }
      selectPage(AppPage.input);
      await deploy(imeActionId: id);
      // The old app acknowledges attempted deployments, including errors and
      // missing schemes; retry requires a new IME request.
      await core.windowsDismissImeAction(id: id);
      _windowsActionRequested = true;
    } catch (failure) {
      _deployStep(errorText(failure), DeployStepState.failed);
    } finally {
      _windowsActionInFlight = false;
      if (!_disposed && !busy && _windowsActionRequested) {
        unawaited(_handleWindowsAction());
      }
    }
  }

  static BigInt? _cloudTransferPercent(CloudTransferProgressDto value) =>
      value.totalBytes == BigInt.zero
      ? null
      : value.bytesTransferred * BigInt.from(100) ~/ value.totalBytes;

  @visibleForTesting
  void receiveInstallProgressForTest(InstallProgressDto value) =>
      _receiveInstallProgress(value);

  void _receiveInstallProgress(InstallProgressDto value) {
    bool percentChangedFrom(InstallProgressDto? previous) =>
        previous?.stage != value.stage || previous?.percent != value.percent;

    if (value.stage == 'app_update_downloading' ||
        value.stage == 'app_update_verifying') {
      if (appUpdateBusy && appUpdateAction == AppUpdateAction.download) {
        final previous = appUpdateProgress;
        final stageChanged = previous == null || previous.stage != value.stage;
        final changed = percentChangedFrom(previous);
        appUpdateProgress = value;
        if (stageChanged) {
          _changed();
          _progressChanged();
        } else if (changed) {
          _progressChanged();
        }
      }
      return;
    }
    if (value.stage == 'speech-model-download' ||
        value.stage == 'speech-model-done') {
      final previous = speechModelProgress;
      final stageChanged = previous == null || previous.stage != value.stage;
      final changed =
          stageChanged ||
          previous.percent != value.percent ||
          previous.message != value.message;
      speechModelProgress = value;
      if (stageChanged) {
        _changed();
        _progressChanged();
      } else if (changed) {
        _progressChanged();
      }
      return;
    }
    if (value.stage == 'handwriting-model-download' ||
        value.stage == 'handwriting-model-done') {
      final previous = handwritingModelProgress;
      final stageChanged = previous == null || previous.stage != value.stage;
      final changed =
          stageChanged ||
          previous.percent != value.percent ||
          previous.message != value.message;
      handwritingModelProgress = value;
      if (stageChanged) {
        _changed();
        _progressChanged();
      } else if (changed) {
        _progressChanged();
      }
      return;
    }
    final previous = installProgress;
    final stageChanged = previous == null || previous.stage != value.stage;
    final changed = percentChangedFrom(previous);
    var structuralChange = stageChanged;
    installProgress = value;
    progress = value.message;
    installFraction = value.percent.clamp(0, 100) / 100;
    if (isManagingAddon) addonProgress = value;
    if (value.stage.contains('deploy') &&
        operation == OperationKind.rimeIce &&
        deployingSchemeKey != 'rime_ice') {
      deployingSchemeKey = 'rime_ice';
      structuralChange = true;
    }
    if (isManagingWanxiang) wanxiangProgress = value;
    if (isManagingWanxiangGrammar) wanxiangGrammarProgress = value;
    _managingRimeAddon?.progress = value;
    if (value.stage == 'repairing') {
      addOperationLogs(['[REPAIR] ${value.message}']);
      showToast(value.message);
      _progressChanged();
    } else if (structuralChange) {
      _changed();
      _progressChanged();
    } else if (changed) {
      _progressChanged();
    }
  }

  void _receiveDeployProgress(DeployProgressDto value) {
    if (value.legacyMessage case final message?) {
      if (message == AppStrings.migratingPackageDirs) {
        if (busy && operation != OperationKind.migrate) {
          _migrationDuringOperation = true;
          _changed();
        }
        return;
      }
      if (message == AppStrings.retryPackageMigration ||
          (_migrationDuringOperation && message.isEmpty)) {
        _migrationDuringOperation = false;
        if (message.isNotEmpty) {
          _recordMigrationFailure(message);
        } else {
          migrationError = null;
        }
        _changed();
        return;
      }
      if (message.isEmpty) return;
      var structuralChange = false;
      if (isManagingAddon || operation == OperationKind.rimeIce) {
        if (operation == OperationKind.rimeIce &&
            deployingSchemeKey != 'rime_ice') {
          deployingSchemeKey = 'rime_ice';
          structuralChange = true;
        }
        progress = message;
      }
      if (message == AppStrings.deployDone && deployWarning != null) {
        deployWarning = null;
        structuralChange = true;
      }
      final compileWarning = message.contains('编译失败，已跳过：');
      final publicWarning = message.startsWith('系统搜索框方案未更新：');
      if (compileWarning && deployWarning != message) {
        deployWarning = message;
        structuralChange = true;
      }
      if (publicWarning) {
        addOperationLogs(['[WARN] $message']);
      }
      if (isDeploying ||
          ((isManagingAddon ||
                  isManagingWanxiang ||
                  isManagingWanxiangGrammar ||
                  _managingRimeAddon != null) &&
              (publicWarning || compileWarning))) {
        final hadSteps = deploySteps.isNotEmpty;
        progress = message;
        deploySteps.add(DeployStep(message, DeployStepState.neutral));
        if (!isDeploying && !publicWarning) {
          addOperationLogs(['[WARN] $message']);
        } else if (structuralChange || !hadSteps) {
          _changed();
        }
        _progressChanged();
        return;
      }
      if (structuralChange) {
        _changed();
      } else {
        _progressChanged();
      }
      return;
    }

    final hadSteps = deploySteps.isNotEmpty;
    final hadPackageProgress = _packageDeployProgress.isNotEmpty;
    final isStart = value.index == 1 && value.step == DeployStepDto.materialize;
    if (isStart) {
      _packageDeployProgress
        ..clear()
        ..[value.packageKey] = value;
      for (final key in value.queuedPackageKeys) {
        _packageDeployProgress.putIfAbsent(key, () => null);
      }
      deploySteps.clear();
      deployWarning = null;
    }
    _packageDeployProgress[value.packageKey] = value;
    final heading = '正在部署 ${value.packageName}（${value.index}/${value.total}）';
    if (_startupInFlight) {
      _startupStage = heading;
      if (value.step == DeployStepDto.done) {
        addOperationLogs(['[DEPLOY] ${value.packageName} 部署完成']);
      }
    }
    final step = switch (value.step) {
      DeployStepDto.skip || DeployStepDto.done => DeployStep(
        value.packageName,
        DeployStepState.ok,
        packageKey: value.packageKey,
      ),
      DeployStepDto.failed => DeployStep(
        '${value.packageName}：${value.error ?? AppStrings.deployFailed}',
        DeployStepState.failed,
        packageKey: value.packageKey,
        error: value.error,
      ),
      _ => DeployStep(
        heading,
        DeployStepState.neutral,
        packageKey: value.packageKey,
      ),
    };
    if (step.state == DeployStepState.neutral) progress = heading;
    final row = deploySteps.indexWhere(
      (step) => step.packageKey == value.packageKey,
    );
    if (row == -1) {
      deploySteps.add(step);
    } else {
      deploySteps[row] = step;
    }
    final structuralChange =
        isStart ||
        !hadSteps ||
        !hadPackageProgress ||
        _startupInFlight ||
        value.step == DeployStepDto.done ||
        value.step == DeployStepDto.skip ||
        value.step == DeployStepDto.failed;
    if (structuralChange) {
      _changed();
    }
    _progressChanged();
  }

  void addOperationLogs(Iterable<String> lines) {
    final now = DateTime.now().toLocal();
    String part(int value) => value.toString().padLeft(2, '0');
    final time = '${part(now.hour)}:${part(now.minute)}:${part(now.second)}';
    for (final line in lines) {
      for (final part in line.split('\n')) {
        operationLogs.add('[$time] $part');
      }
    }
    _changed();
  }

  void clearOperationLogs() {
    operationLogs.clear();
    _changed();
  }

  void _deployStep(String message, DeployStepState state) {
    deploySteps.add(DeployStep(message, state));
    _changed();
  }

  void selectPage(AppPage page) {
    if (cloudProfileBlocking) return;
    if (page == AppPage.ai) unawaited(refreshAiEntitlement());
    if (!bridgeReady) return;
    if (page == AppPage.scheme) {
      page = AppPage.input;
    }
    if (activePage == page) {
      return;
    }
    activePage = page;
    unawaited(setWindowTitle());
    if (page == AppPage.about) {
      sharedLogPath = null;
      unawaited(refreshLogs());
    }
    if (page == AppPage.input) {
      unawaited(refreshSchemeUpdates(retryMissingAddonVersions: false));
      unawaited(_refreshLiveSchemaSwitches());
      unawaited(refreshSchemas());
    }
  }

  Future<bool> saveReduceMotion(bool enabled) async {
    if (_disposed || !canSaveReduceMotion) return false;
    if (enabled == reduceMotion) return true;
    _savingReduceMotion = true;
    _changed();
    try {
      await core.setReduceMotion(enabled: enabled);
      if (_disposed) return false;
      _reduceMotion.value = enabled;
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      _savingReduceMotion = false;
      _changed();
    }
  }

  Future<bool> run(
    Future<void> Function() action, {
    bool switchingInput = false,
    bool waitForDeployment = false,
  }) async {
    _addonsRevision++;
    if (!_disposed &&
        waitForDeployment &&
        _deploymentInProgress &&
        _operationFinished != null) {
      showToast('部署完成后继续此操作');
      while (!_disposed && _operationFinished != null) {
        await _operationFinished!.future;
      }
    }
    if (busy || _disposed) return false;
    final finished = _operationFinished = Completer<void>();
    busy = true;
    _switchingInput = switchingInput;
    error = null;
    _changed();
    try {
      await action();
      return true;
    } catch (failure) {
      final message = errorText(failure);
      final migrationError =
          message == AppStrings.retryPackageMigration ||
          message.startsWith('方案目录迁移失败');
      if (migrationError) {
        _recordMigrationFailure(message);
      }
      if (_startupInFlight) {
        startupError = message;
      } else {
        error = migrationError || _isInlineError(message) ? null : message;
      }
      return false;
    } finally {
      _migrationDuringOperation = false;
      _packageDeployProgress.clear();
      _switchingInput = false;
      busy = false;
      _operationFinished = null;
      finished.complete();
      _changed();
      _resumeDeferredActions();
    }
  }

  void _resumeDeferredActions() {
    if (quickAddWindow || busy || setupInstalling || _disposed) return;
    if (_refreshOnResumeWhenIdle) {
      _refreshOnResumeWhenIdle = false;
      unawaited(_refreshOnResume());
    }
    if (_refreshSchemasWhenIdle) {
      _refreshSchemasWhenIdle = false;
      unawaited(refreshSchemas());
    }
    unawaited(_handleWindowsAction());
    _deployChangedScheme();
  }

  Future<void> _readLocal({
    bool includeAddons = true,
    bool includeSwitches = true,
  }) async {
    _localSchemaError = null;
    await Future.wait([
      () async {
        try {
          inputEngine = await core.inputEngine();
        } catch (failure) {
          debugPrint('Input engine refresh failed: ${errorText(failure)}');
        }
      }(),
      _readInputEngineEnabled(),
      () async {
        try {
          local = await core.checkLocalSchema();
          deployWarning = local?.deployWarning;
        } catch (failure) {
          _localSchemaError = errorText(failure);
          rethrow;
        }
      }(),
      refreshIsolatedPackages(notify: false),
    ]);
    if (!_manuallySelectedScheme) {
      final detected = installedSchemeKey(
        local!.schemas,
        local!.installedScheme,
      );
      if (detected != null && detected != scheme) {
        scheme = detected;
        schemeRelease = null;
        latestRelease = null;
        if (_startupStarted) unawaited(refreshRelease());
      }
    }
    _watchCurrentSchema();
    await Future.wait([
      _readSchemas(),
      _readActiveSchemaLogo(),
      if (includeSwitches) _readSchemaSwitches(),
      if (includeAddons)
        () async {
          try {
            addon = await core.addonSchemaStatus(id: 'easy_en');
            addonError = null;
          } catch (failure) {
            addonError = errorText(failure);
          }
        }(),
      if (includeAddons) _readRimeAddon(rimeAddons['rime_ice']!),
    ]);
  }

  Future<void> _readActiveSchemaLogo() async {
    final logoPath = await core.activeSchemaLogoPath();
    if (_disposed) return;
    if (logoPath != null) await _readSchemaLogoVersion(logoPath);
    if (_disposed) return;
    activeSchemaLogoPath = logoPath;
  }

  Future<void> _readRimeAddon(RimeAddonSlot slot) async {
    try {
      slot.status = await slot._readStatus();
      if (slot.operation != OperationKind.rimeIce ||
          operation != slot.operation) {
        slot.error = null;
      }
    } catch (failure) {
      if (slot.operation != OperationKind.rimeIce || slot.error == null) {
        slot.error = errorText(failure);
      }
    }
  }

  void _watchCurrentSchema() {
    if (_disposed ||
        _currentSchemaEvents != null ||
        _schemaSwitchPoll != null) {
      return;
    }
    if (!FileSystemEntity.isWatchSupported) {
      _pollSchemaSwitches();
      return;
    }
    try {
      _currentSchemaEvents = Directory(info.userRoot)
          .watch(
            events:
                FileSystemEvent.create |
                FileSystemEvent.modify |
                FileSystemEvent.move,
          )
          .listen(
            (event) {
              if (!_foreground) return;
              final separator = Platform.pathSeparator;
              bool schemaChanged(String? path) =>
                  path?.endsWith('$separator.keytao-current-schema') == true ||
                  path?.endsWith('${separator}keytao-ime.reload') == true;
              bool luaActionChanged(String? path) =>
                  path?.endsWith('$separator.keytao-pending-action.json') ==
                      true ||
                  path?.endsWith('$separator.keytao-action.json') == true;
              final destination = event is FileSystemMoveEvent
                  ? event.destination
                  : null;
              if (luaActionChanged(event.path) ||
                  luaActionChanged(destination)) {
                unawaited(pollPendingLuaAction());
              } else if (event.path.endsWith('$separator$_libraryUsageFile') ||
                  destination?.endsWith('$separator$_libraryUsageFile') == true) {
                unawaited(_readLibraryUsage());
              } else if (schemaChanged(event.path) ||
                  schemaChanged(destination)) {
                unawaited(refreshSchemas());
              } else if (event.path.endsWith(_liveSwitchesPath) ||
                  destination?.endsWith(_liveSwitchesPath) == true) {
                unawaited(_refreshLiveSchemaSwitches());
              }
            },
            onError: (Object _) {
              _currentSchemaEvents = null;
              _pollSchemaSwitches();
            },
            cancelOnError: true,
          );
    } on FileSystemException {
      _pollSchemaSwitches();
    } on UnsupportedError {
      _pollSchemaSwitches();
    }
  }

  String get _liveSwitchesPath =>
      '${Platform.pathSeparator}.keytao-live-switches.json';

  void _pollSchemaSwitches() {
    if (_disposed || _schemaSwitchPoll != null) return;
    final marker = File('${info.userRoot}$_liveSwitchesPath');
    DateTime? lastModified;
    _schemaSwitchPoll = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!_foreground || activePage != AppPage.input) return;
      final stat = await marker.stat();
      if (_disposed || !_foreground || stat.type != FileSystemEntityType.file) {
        return;
      }
      if (lastModified != stat.modified) {
        lastModified = stat.modified;
        await _refreshLiveSchemaSwitches();
      }
    });
  }

  ({
    String? currentSchemaId,
    List<SchemaDto> schemas,
    List<SchemaSwitchDto> schemaSwitches,
    String? schemaSwitchError,
    String? activeSchemaLogoPath,
    Object? activeSchemaLogoVersion,
    String desktopEnglishSwitchKey,
    List<String> desktopSchemaEnglishSwitchKeys,
    String desktopSwitcherHotkey,
    List<String> desktopSchemaSwitcherHotkeys,
    String? desktopAiAssistantHotkey,
    String? desktopAiLiveTranslateHotkey,
    String? desktopAiLivePolishHotkey,
    List<KeyboardSummaryDto> keyboards,
    List<KeyboardSummaryDto> recommendedKeyboards,
    ActiveKeyboardStatusDto? activeKeyboardStatus,
  }) _captureLiveSchemaSwitchesState() => (
    currentSchemaId: currentSchemaId,
    schemas: schemas,
    schemaSwitches: schemaSwitches,
    schemaSwitchError: schemaSwitchError,
    activeSchemaLogoPath: activeSchemaLogoPath,
    activeSchemaLogoVersion: activeSchemaLogoPath == null
        ? null
        : _schemaLogoVersions[activeSchemaLogoPath],
    desktopEnglishSwitchKey: desktopEnglishSwitchKey,
    desktopSchemaEnglishSwitchKeys: desktopSchemaEnglishSwitchKeys,
    desktopSwitcherHotkey: desktopSwitcherHotkey,
    desktopSchemaSwitcherHotkeys: desktopSchemaSwitcherHotkeys,
    desktopAiAssistantHotkey: _desktopAiAssistantHotkey,
    desktopAiLiveTranslateHotkey: _desktopAiLiveTranslateHotkey,
    desktopAiLivePolishHotkey: _desktopAiLivePolishHotkey,
    keyboards: keyboards,
    recommendedKeyboards: recommendedKeyboards,
    activeKeyboardStatus: activeKeyboardStatus,
  );

  bool _sameLiveSchemaSwitchesState(
    ({
      String? currentSchemaId,
      List<SchemaDto> schemas,
      List<SchemaSwitchDto> schemaSwitches,
      String? schemaSwitchError,
      String? activeSchemaLogoPath,
      Object? activeSchemaLogoVersion,
      String desktopEnglishSwitchKey,
      List<String> desktopSchemaEnglishSwitchKeys,
      String desktopSwitcherHotkey,
      List<String> desktopSchemaSwitcherHotkeys,
      String? desktopAiAssistantHotkey,
      String? desktopAiLiveTranslateHotkey,
      String? desktopAiLivePolishHotkey,
      List<KeyboardSummaryDto> keyboards,
      List<KeyboardSummaryDto> recommendedKeyboards,
      ActiveKeyboardStatusDto? activeKeyboardStatus,
    }) before,
  ) {
    final after = _captureLiveSchemaSwitchesState();
    return before.currentSchemaId == after.currentSchemaId &&
        listEquals(before.schemas, after.schemas) &&
        _schemaSwitchListEquals(before.schemaSwitches, after.schemaSwitches) &&
        before.schemaSwitchError == after.schemaSwitchError &&
        before.activeSchemaLogoPath == after.activeSchemaLogoPath &&
        before.activeSchemaLogoVersion == after.activeSchemaLogoVersion &&
        before.desktopEnglishSwitchKey == after.desktopEnglishSwitchKey &&
        listEquals(
          before.desktopSchemaEnglishSwitchKeys,
          after.desktopSchemaEnglishSwitchKeys,
        ) &&
        before.desktopSwitcherHotkey == after.desktopSwitcherHotkey &&
        listEquals(
          before.desktopSchemaSwitcherHotkeys,
          after.desktopSchemaSwitcherHotkeys,
        ) &&
        before.desktopAiAssistantHotkey == after.desktopAiAssistantHotkey &&
        before.desktopAiLiveTranslateHotkey ==
            after.desktopAiLiveTranslateHotkey &&
        before.desktopAiLivePolishHotkey == after.desktopAiLivePolishHotkey &&
        _keyboardSummaryListEquals(before.keyboards, after.keyboards) &&
        _keyboardSummaryListEquals(
          before.recommendedKeyboards,
          after.recommendedKeyboards,
        ) &&
        before.activeKeyboardStatus == after.activeKeyboardStatus;
  }

  @visibleForTesting
  Future<void> refreshLiveSchemaSwitchesForTest() =>
      _refreshLiveSchemaSwitches();

  Future<void> _refreshLiveSchemaSwitches() async {
    if (_disposed || !_foreground) return;
    if (busy || setupInstalling) {
      _refreshSchemasWhenIdle = true;
      return;
    }
    final span = beginAppOperation(AppOperationName.refreshLiveSchemaSwitches);
    try {
      final previous = _activePreviewTarget;
      final before = _captureLiveSchemaSwitchesState();
      await _readSchemas(refreshKeyboardOnChange: true);
      await _readSchemaSwitches();
      await _readActiveSchemaLogo();
      if (previous != _activePreviewTarget) {
        unawaited(refreshCandidatePreview());
      }
      if (!_sameLiveSchemaSwitchesState(before)) {
        _changed();
      }
    } catch (failure) {
      debugPrint('Live schema refresh failed: ${errorText(failure)}');
    } finally {
      span?.dispose();
    }
  }

  Future<void> _readSchemas({bool refreshKeyboardOnChange = false}) async {
    unawaited(_readLibraryUsage());
    final previous = _recommendationSchemaKey;
    if (!hasUsableBuild && !isUsingLibjd) {
      schemas = [];
      currentSchemaId = null;
    } else {
      final result = await core.getSchemas();
      schemas = result.schemas;
      currentSchemaId = result.current;
    }
    if (refreshKeyboardOnChange &&
        isMobile &&
        previous != _recommendationSchemaKey) {
      await _refreshKeyboardLibrary();
    }
  }

  Future<void> refreshSchemas() async {
    if (_disposed) return;
    if (busy || setupInstalling) {
      _refreshSchemasWhenIdle = true;
      return;
    }
    try {
      final previous = _activePreviewTarget;
      final previousEngineEnabled = inputEngineEnabled;
      final previousLocal = local;
      final previousLocalError = _localSchemaError;
      final previousDeployWarning = deployWarning;
      final previousInstalled = installedPackages;
      final previousLibjd = libjd;
      final previousUpdates = schemeUpdates;
      final previousIsolated = isolatedPackages;
      final beforeLive = _captureLiveSchemaSwitchesState();
      await _readInputEngineEnabled();
      final snapshot = await core.checkLocalSchema();
      if (_disposed) return;
      if (busy || setupInstalling) {
        _refreshSchemasWhenIdle = true;
        return;
      }
      local = snapshot;
      _localSchemaError = null;
      deployWarning = local?.deployWarning;
      final packageLogosChanged = await _readInstalledPackages();
      await refreshIsolatedPackages(notify: false);
      await _readSchemas(refreshKeyboardOnChange: true);
      await _readSchemaSwitches();
      await _readActiveSchemaLogo();
      if (previous != _activePreviewTarget ||
          previousEngineEnabled != inputEngineEnabled) {
        unawaited(refreshCandidatePreview());
      }
      final changed =
          previousEngineEnabled != inputEngineEnabled ||
          !_localSchemaEquals(previousLocal, local) ||
          previousLocalError != _localSchemaError ||
          previousDeployWarning != deployWarning ||
          !listEquals(previousInstalled, installedPackages) ||
          packageLogosChanged ||
          previousLibjd != libjd ||
          !listEquals(previousUpdates, schemeUpdates) ||
          !_isolatedPackageListEquals(previousIsolated, isolatedPackages) ||
          !_sameLiveSchemaSwitchesState(beforeLive);
      if (changed) {
        _changed();
      }
      _deployChangedScheme();
    } catch (_) {
      // Keep the last schema visible if a foreground refresh is unavailable.
    }
  }

  Future<void> refreshIsolatedPackages({bool notify = true}) async {
    final request = ++_isolatedPackagesRequest;
    try {
      final packages = await core.isolatedPackages();
      if (_disposed || request != _isolatedPackagesRequest) return;
      final changed = !_isolatedPackageListEquals(isolatedPackages, packages);
      isolatedPackages = packages;
      if (notify && changed) _changed();
    } catch (failure) {
      debugPrint('Package selector refresh failed: ${errorText(failure)}');
    }
  }

  Future<void> _readSchemaSwitches() async {
    final request = ++_schemaSwitchesRequest;
    List<SchemaSwitchDto> switches = [];
    String? loadError;
    if (hasUsableBuild && !usesLibjd(activeSchemeKey)) {
      try {
        switches = await core.getSchemaSwitches();
      } catch (failure) {
        loadError = AppStrings.schemaSwitchUnavailable;
        debugPrint('Schema switch refresh failed: ${errorText(failure)}');
      }
    }
    if (_disposed || request != _schemaSwitchesRequest) return;
    schemaSwitches = switches;
    schemaSwitchError = loadError;
    if (!isMobile) {
      try {
        final switchKey = await core.getDesktopEnglishSwitchKey();
        if (!_disposed && request == _schemaSwitchesRequest) {
          desktopEnglishSwitchKey = switchKey.key;
          desktopSchemaEnglishSwitchKeys = switchKey.schemaKeys;
        }
      } catch (_) {}
      try {
        final switcherHotkey = await core.getDesktopSwitcherHotkey();
        if (!_disposed && request == _schemaSwitchesRequest) {
          desktopSwitcherHotkey = switcherHotkey.key;
          desktopSchemaSwitcherHotkeys = switcherHotkey.schemaKeys;
        }
      } catch (_) {}
      try {
        final aiShortcuts = await core.getDesktopAiShortcuts();
        if (!_disposed && request == _schemaSwitchesRequest) {
          _applyDesktopAiShortcuts(aiShortcuts);
        }
      } catch (_) {}
    }
  }

  Future<void> refreshIosKeyboardStatus() async {
    if (!isIos || busy || _resumeRefreshInFlight || _disposed || !_foreground) {
      return;
    }
    try {
      if (await _readIosKeyboardStatus()) _changed();
    } catch (failure) {
      debugPrint('Keyboard status refresh failed: ${errorText(failure)}');
    }
  }

  Future<bool> _readIosKeyboardStatus() async {
    final status = await ios.keyboardStatus();
    final enabled = status['enabled'] == true;
    final fullAccess = enabled ? status['fullAccess'] == true : null;
    final appGroup = status.containsKey('appGroupAvailable')
        ? status['appGroupAvailable'] == true
        : true;
    if (iosKeyboardEnabled == enabled &&
        iosKeyboardFullAccess == fullAccess &&
        iosAppGroupAvailable == appGroup) {
      return false;
    }
    iosKeyboardEnabled = enabled;
    iosKeyboardFullAccess = fullAccess;
    iosAppGroupAvailable = appGroup;
    return true;
  }

  /// On iOS, when App Group is missing or full access is off, the keyboard
  /// extension cannot read shared own keyboards and runs the bundled default.
  bool get iosKeyboardCannotReadSharedData =>
      isIos &&
      (!iosAppGroupAvailable ||
          (iosKeyboardEnabled && iosKeyboardFullAccess != true));

  /// Keyboards shown in the App UI. Never claims an own keyboard is in use on
  /// iOS when the keyboard process cannot read shared storage.
  List<KeyboardSummaryDto> get displayedKeyboards {
    if (!iosKeyboardCannotReadSharedData) return keyboards;
    final active = keyboards.where((k) => k.current).firstOrNull;
    if (active == null || active.id == 'keytao.qwerty26') return keyboards;
    return [
      for (final kb in keyboards)
        KeyboardSummaryDto(
          id: kb.id,
          name: kb.name,
          description: kb.description,
          builtIn: kb.builtIn,
          current: kb.id == 'keytao.qwerty26',
          hasMnemonics: kb.hasMnemonics,
          recommendedSchemas: kb.recommendedSchemas,
          previewLayoutJson: kb.previewLayoutJson,
          variants: [
            for (final v in kb.variants)
              KeyboardVariantSummaryDto(
                id: v.id,
                name: v.name,
                current: false,
                hasMnemonics: v.hasMnemonics,
                recommendedSchemas: v.recommendedSchemas,
                previewLayoutJson: v.previewLayoutJson,
              ),
          ],
        ),
    ];
  }

  /// Non-null only when active keyboard resolution had to fall back to the
  /// bundled default because the active file could not be read.
  KeyboardProblemDto? get activeKeyboardFallbackProblem {
    final problem = activeKeyboardStatus?.problem;
    if (problem != null && problem.fellBackToDefault) return problem;
    final raw = androidSettings?.keyboardLayoutJson;
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic> &&
          decoded['problem'] is Map<String, dynamic>) {
        final p = decoded['problem'] as Map<String, dynamic>;
        if (p['fellBackToDefault'] == true) {
          return KeyboardProblemDto(
            code: p['code'] as String? ?? 'default_fallback',
            message: p['message'] as String? ?? '当前键盘文件无法读取，已暂时使用默认键盘',
            requestedId: p['requestedId'] as String?,
            requestedVariant: p['requestedVariant'] as String?,
            canReapply: p['canReapply'] == true,
            fellBackToDefault: true,
          );
        }
      }
    } catch (_) {}
    return null;
  }

  @visibleForTesting
  Future<void> readStateForTest() => _readState(refreshPreview: false);

  Future<void> _readPlatformStatus({
    required Future<void> Function(Future<void> Function()) read,
    required bool preserveExisting,
    required bool includeVoice,
    required bool includeLocalSpeech,
    required bool runPendingAndroidMigration,
    bool deferRoutineAndroidMigration = false,
    VoidCallback? onDeferAndroidMigration,
  }) async {
    if (isAndroid) {
      if (!preserveExisting) {
        storage = null;
        ime = null;
      }
      await Future.wait([
        read(() async {
          await _readStorage();
        }),
        read(() async {
          ime = await android.imeStatus();
        }),
        if (includeVoice)
          read(() async {
            if (voiceInputBusy) return;
            final revision = _voiceInputRevision;
            final status = await android.voiceInputStatus();
            if (revision == _voiceInputRevision) voiceInput = status;
          }),
        if (includeLocalSpeech && speechModel == null)
          read(_readLocalSpeechModel),
        if (includeLocalSpeech && tinyAsr == null)
          read(_readLocalTinyAsr),
      ]);
      if (runPendingAndroidMigration &&
          storageReady &&
          (_androidStartupMigrationPending || _deferredStartupMigrationPending)) {
        if (deferRoutineAndroidMigration) {
          bool pending;
          final initialized = _hasInitializedIsolatedWorkspace();
          try {
            pending = await core.packageMigrationPending();
          } catch (_) {
            pending = true;
          }
          if (!pending && initialized) {
            _androidStartupMigrationPending = false;
            _deferredStartupMigrationPending = true;
            onDeferAndroidMigration?.call();
          } else if (_resumeRefreshInFlight) {
            await run(_migrateStartupWorkspace);
          } else {
            await _migrateStartupWorkspace();
          }
        } else if (_resumeRefreshInFlight) {
          await run(_migrateStartupWorkspace);
        } else {
          await _migrateStartupWorkspace();
        }
      }
    } else if (isIos) {
      if (!preserveExisting) {
        iosKeyboardEnabled = false;
        iosKeyboardFullAccess = null;
      }
      await Future.wait([
        read(_readIosKeyboardStatus),
        if (includeVoice)
          read(() async {
            if (voiceInputBusy) return;
            final revision = _voiceInputRevision;
            final status = await ios.voiceStatus();
            if (revision == _voiceInputRevision) voiceInput = status;
          }),
        if (includeVoice) read(_readIosVoiceEngine),
        if (includeLocalSpeech && speechModel == null)
          read(_readLocalSpeechModel),
        if (includeLocalSpeech && tinyAsr == null)
          read(_readLocalTinyAsr),
      ]);
    } else if (isWindows) {
      await read(_readWindowsIme);
    } else if (isLinux) {
      await read(() async {
        try {
          linuxIme = await core.linuxImeStatus();
          linuxImeError = null;
        } catch (failure) {
          linuxImeError = errorText(failure);
          rethrow;
        }
      });
    } else {
      if (!preserveExisting) macosIme = null;
      await read(() async {
        try {
          macosIme = await core.macosImeStatus();
          macosImeError = null;
        } catch (failure) {
          macosImeError = errorText(failure);
          rethrow;
        }
      });
    }
    if (!isAndroid &&
        runPendingAndroidMigration &&
        !deferRoutineAndroidMigration &&
        _deferredStartupMigrationPending) {
      if (_resumeRefreshInFlight) {
        await run(_migrateStartupWorkspace);
      } else {
        await _migrateStartupWorkspace();
      }
    }
  }

  Future<void> _readState({
    bool quiet = false,
    bool refreshPreview = true,
    bool stage1Only = false,
    bool preserveExisting = false,
    bool syncCloud = true,
    VoidCallback? onDeferAndroidMigration,
  }) => measureAppOperation(
    AppOperationName.readState,
    () => _readStateSnapshot(
      quiet: quiet,
      refreshPreview: refreshPreview,
      stage1Only: stage1Only,
      preserveExisting: preserveExisting,
      syncCloud: syncCloud,
      onDeferAndroidMigration: onDeferAndroidMigration,
    ),
  );

  Future<void> _readStateSnapshot({
    required bool quiet,
    required bool refreshPreview,
    bool stage1Only = false,
    bool preserveExisting = false,
    bool syncCloud = true,
    VoidCallback? onDeferAndroidMigration,
  }) async {
    final errors = <String>[];
    Future<void> read(Future<void> Function() action) async {
      try {
        await action();
      } catch (failure) {
        errors.add(errorText(failure));
      }
    }
    _fileExistsCache.clear();

    await _readPlatformStatus(
      read: read,
      preserveExisting: preserveExisting,
      includeVoice: !stage1Only,
      includeLocalSpeech: !stage1Only,
      runPendingAndroidMigration: !stage1Only || _androidStartupMigrationPending,
      deferRoutineAndroidMigration: stage1Only,
      onDeferAndroidMigration: onDeferAndroidMigration,
    );

    if (stage1Only) {
      // First-picture critical group: only what is visible on the first page,
      // executed side by side.
      await Future.wait([
        read(() => _readLocal(includeAddons: false, includeSwitches: false)),
        read(_readInstalledPackages),
        if (!isAndroid || storageReady)
          read(() async {
            candidatePageSize = await core.getCandidatePageSize();
          }),
        if (isIos || (isAndroid && storageReady))
          read(() async {
            androidSettings = await core.getAndroidImeInputSettings();
          }),
        if (!isAndroid || storageReady)
          read(() async {
            if (isAndroid && await android.syncSystemPalette()) {
              themeLibraryRevision++;
              skinRevision++;
            }
            uiSettings = await core.getImeUiSettings();
          }),
      ]);
      if (isAndroid && !storageReady) {
        androidSettings = null;
        uiSettings = null;
        candidatePageSize = null;
        activeThemeId = null;
      }
      _stateRead = (!isAndroid || storageReady) && uiSettings != null;
      if (errors.isNotEmpty) {
        final message = errors.toSet().join('\n');
        if (quiet) {
          debugPrint('Startup stage-1 refresh failed: $message');
        } else {
          error = message;
        }
      }
      if (refreshPreview) unawaited(refreshCandidatePreview());
      return;
    }

    await Future.wait([
      read(_readLocal),
      read(_readInstalledPackages),
      read(() async {
        try {
          wanxiang = await core.wanxiangStatus();
          wanxiangError = null;
        } catch (failure) {
          wanxiangError = errorText(failure);
        }
      }),
      read(() async {
        wanxiangGrammarError = null;
        await _readWanxiangGrammar();
      }),
      for (final slot in rimeAddons.values)
        if (slot.operation != OperationKind.rimeIce)
          read(() => _readRimeAddon(slot)),
      read(() async {
        versions = await core.getComponentVersions();
      }),
      if (!isAndroid || storageReady)
        read(() async {
          candidatePageSize = await core.getCandidatePageSize();
        }),
      if (!isAndroid || storageReady)
        read(() async {
          final previous = cloudPredictionSettings;
          final settings = await core.getCloudPredictionSettings();
          if (identical(previous, cloudPredictionSettings)) {
            cloudPredictionSettings = settings;
          }
        }),
      if (!isAndroid || storageReady)
        read(() async {
          final memoryRev = _inputMemoryRevision;
          final state = await core.getInputMemoryState();
          if (_inputMemoryRevision == memoryRev) {
            _applyInputMemoryState(state);
          }
        }),
      if (isIos || (isAndroid && storageReady))
        read(() async {
          androidSettings = await core.getAndroidImeInputSettings();
        }),
      if (!isAndroid || storageReady)
        read(() async {
          mobileKeySounds = await core.getMobileKeySoundSettings();
        }),
      if (!isAndroid || storageReady)
        read(() async {
          final raw = await core.getMobileToolbarButtons();
          mobileToolbarButtons = _parseToolbarButtonsJson(raw);
        }),
      if (!isAndroid || storageReady)
        read(() async {
          if (isAndroid && await android.syncSystemPalette()) {
            themeLibraryRevision++;
            skinRevision++;
          }
          uiSettings = await core.getImeUiSettings();
          await _refreshActiveThemeId();
        }),
      if (!isMobile) ...[
        read(() async {
          desktopEnglishMode = await core.getDesktopEnglishMode();
        }),
        read(() async {
          final switchKey = await core.getDesktopEnglishSwitchKey();
          desktopEnglishSwitchKey = switchKey.key;
          desktopSchemaEnglishSwitchKeys = switchKey.schemaKeys;
        }),
        read(() async {
          final switcherHotkey = await core.getDesktopSwitcherHotkey();
          desktopSwitcherHotkey = switcherHotkey.key;
          desktopSchemaSwitcherHotkeys = switcherHotkey.schemaKeys;
        }),
        read(() async {
          _applyDesktopAiShortcuts(await core.getDesktopAiShortcuts());
        }),
        read(() async {
          _applyDesktopVoiceSettings(await core.getDesktopVoiceSettings());
        }),
        if (supportsDesktopVoice && speechModel == null)
          read(_readLocalSpeechModel),
        if (supportsDesktopVoice && tinyAsr == null)
          read(_readLocalTinyAsr),
      ],
    ]);
    if (!isAndroid || storageReady) {
      await _refreshKeyboardLibrary();
    }
    if (isAndroid && !storageReady) {
      androidSettings = null;
      uiSettings = null;
      candidatePageSize = null;
      activeThemeId = null;
    }
    _stateRead = (!isAndroid || storageReady) && uiSettings != null;
    if (syncCloud && accountUser != null) {
      unawaited(syncAccountCloud());
    }
    if (errors.isNotEmpty) {
      final message = errors.toSet().join('\n');
      if (quiet) {
        debugPrint('Resume refresh failed: $message');
      } else {
        error = message;
      }
    }
    if (refreshPreview) unawaited(refreshCandidatePreview());
    // The server may be slow or out of reach: nothing waits for its answer.
    if (supportsSpeechModel) {
      unawaited(refreshSpeechModelStatus());
      unawaited(refreshTinyAsrStatus());
    }
  }

  Future<void> _yieldLowPriority() {
    if (_disposed) return Future<void>.value();
    final completer = Completer<void>();
    _deferredStartupYieldCompleter = completer;
    _deferredStartupYieldTimer = Timer(Duration.zero, () {
      _deferredStartupYieldTimer = null;
      if (identical(_deferredStartupYieldCompleter, completer)) {
        _deferredStartupYieldCompleter = null;
      }
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  /// Stage 2: low-priority background reads that are not needed for the first
  /// complete picture, executed one after the other so frames stay smooth.
  Future<void> _runDeferredStartupWork({required bool runDeferredMigration}) async {
    if (_disposed) return;
    _deferredStartupInFlight = true;
    try {
      await _runDeferredStartupSteps(runDeferredMigration: runDeferredMigration);
    } finally {
      _deferredStartupInFlight = false;
    }
  }

  Future<void> _runDeferredStartupSteps({required bool runDeferredMigration}) async {
    if (_disposed || !_foreground) return;
    final switchesRev = _schemaSwitchesRequest;
    final cloudRev = _cloudPredictionRevision;
    final memoryRev = _inputMemoryRevision;
    final keySoundsRev = _mobileKeySoundsRevision;
    final toolbarRev = _mobileToolbarButtonsRevision;
    final themeRev = _activeThemeRevision;
    final keyboardRev = _keyboardLibraryRevision;
    final englishModeRev = _desktopEnglishModeRevision;
    final desktopVoiceRev = _desktopVoiceSettingsRevision;
    final iosVoiceRev = _iosVoiceEngineRevision;
    final addonsRev = _addonsRevision;

    Future<void> step(Future<void> Function() work) async {
      if (_disposed || !_foreground) return;
      await _yieldLowPriority();
      if (_disposed || !_foreground) return;
      try {
        await work();
      } catch (failure) {
        debugPrint('Deferred startup step failed: ${errorText(failure)}');
      }
    }

    if (runDeferredMigration &&
        _deferredStartupMigrationPending &&
        (!isAndroid || storageReady)) {
      await _yieldLowPriority();
      if (_disposed || !_foreground) return;
      _deferredStartupMigrationPending = false;
      await startPackageMigration();
      if (_disposed || !_foreground) return;
    }

    await step(() async {
      if (_schemaSwitchesRequest != switchesRev) return;
      await _readSchemaSwitches();
    });
    if (!isAndroid || storageReady) {
      await step(() async {
        if (_cloudPredictionRevision != cloudRev) return;
        final previous = cloudPredictionSettings;
        final settings = await core.getCloudPredictionSettings();
        if (!_disposed &&
            _foreground &&
            _cloudPredictionRevision == cloudRev &&
            identical(previous, cloudPredictionSettings)) {
          cloudPredictionSettings = settings;
        }
      });
      await step(() async {
        if (_inputMemoryRevision != memoryRev) return;
        final state = await core.getInputMemoryState();
        if (!_disposed &&
            _foreground &&
            _inputMemoryRevision == memoryRev) {
          _applyInputMemoryState(state);
        }
      });
      await step(() async {
        if (_mobileKeySoundsRevision != keySoundsRev || mobileKeySoundBusy) {
          return;
        }
        final settings = await core.getMobileKeySoundSettings();
        if (!_disposed &&
            _foreground &&
            _mobileKeySoundsRevision == keySoundsRev &&
            !mobileKeySoundBusy) {
          mobileKeySounds = settings;
        }
      });
      await step(() async {
        if (_mobileToolbarButtonsRevision != toolbarRev || mobileToolbarBusy) {
          return;
        }
        final raw = await core.getMobileToolbarButtons();
        if (!_disposed &&
            _foreground &&
            _mobileToolbarButtonsRevision == toolbarRev &&
            !mobileToolbarBusy) {
          mobileToolbarButtons = _parseToolbarButtonsJson(raw);
        }
      });
      await step(() async {
        if (_activeThemeRevision != themeRev || savingTheme) return;
        await _refreshActiveThemeId(guardRevision: themeRev);
      });
      await step(() async {
        if (_keyboardLibraryRevision != keyboardRev) return;
        await _refreshKeyboardLibrary(guardRevision: keyboardRev);
      });
    }
    if (isAndroid) {
      await step(() async {
        if (voiceInputBusy) return;
        final revision = _voiceInputRevision;
        final status = await android.voiceInputStatus();
        if (!_disposed && _foreground && revision == _voiceInputRevision) {
          voiceInput = status;
        }
      });
    } else if (isIos) {
      await step(() async {
        if (voiceInputBusy) return;
        final revision = _voiceInputRevision;
        final status = await ios.voiceStatus();
        if (!_disposed && _foreground && revision == _voiceInputRevision) {
          voiceInput = status;
        }
      });
      await step(() async {
        if (_iosVoiceEngineRevision != iosVoiceRev) return;
        final engine = await core.getVoiceEngine();
        if (!_disposed &&
            _foreground &&
            _iosVoiceEngineRevision == iosVoiceRev &&
            (engine == 'sensevoice' || engine == 'tinyasr')) {
          iosVoiceEngine = engine;
        }
      });
    } else {
      await step(() async {
        if (_desktopEnglishModeRevision != englishModeRev) return;
        final mode = await core.getDesktopEnglishMode();
        if (!_disposed &&
            _foreground &&
            _desktopEnglishModeRevision == englishModeRev) {
          desktopEnglishMode = mode;
        }
      });
      await step(() async {
        if (_desktopVoiceSettingsRevision != desktopVoiceRev) return;
        final settings = await core.getDesktopVoiceSettings();
        if (!_disposed &&
            _foreground &&
            _desktopVoiceSettingsRevision == desktopVoiceRev) {
          _applyDesktopVoiceSettings(settings);
        }
      });
    }
    if (supportsSpeechModel) {
      if (speechModel == null) {
        await step(() async {
          if (speechModel != null) return;
          await _readLocalSpeechModel();
        });
      }
      if (tinyAsr == null) {
        await step(() async {
          if (tinyAsr != null) return;
          await _readLocalTinyAsr();
        });
      }
    }
    if (_disposed || !_foreground) return;
    _changed();

    // Add-on statuses, grammar models and component versions one by one.
    await step(() async {
      if (_addonsRevision != addonsRev || _busy) return;
      try {
        final status = await core.addonSchemaStatus(id: 'easy_en');
        if (!_disposed &&
            _foreground &&
            _addonsRevision == addonsRev &&
            !_busy) {
          addon = status;
          addonError = null;
        }
      } catch (failure) {
        if (!_disposed &&
            _foreground &&
            _addonsRevision == addonsRev &&
            !_busy) {
          addonError = errorText(failure);
        }
      }
    });
    await step(() async {
      if (_addonsRevision != addonsRev || _busy) return;
      await _readRimeAddon(rimeAddons['rime_ice']!);
    });
    await step(() async {
      if (_addonsRevision != addonsRev || _busy) return;
      try {
        final status = await core.wanxiangStatus();
        if (!_disposed &&
            _foreground &&
            _addonsRevision == addonsRev &&
            !_busy) {
          wanxiang = status;
          wanxiangError = null;
        }
      } catch (failure) {
        if (!_disposed &&
            _foreground &&
            _addonsRevision == addonsRev &&
            !_busy) {
          wanxiangError = errorText(failure);
        }
      }
    });
    await step(() async {
      if (_addonsRevision != addonsRev || _busy) return;
      wanxiangGrammarError = null;
      await _readWanxiangGrammar();
    });
    for (final slot in rimeAddons.values) {
      if (slot.operation != OperationKind.rimeIce) {
        await step(() async {
          if (_addonsRevision != addonsRev || _busy) return;
          await _readRimeAddon(slot);
        });
      }
    }
    await step(() async {
      final fetched = await core.getComponentVersions();
      if (!_disposed && _foreground) {
        versions = fetched;
      }
    });

    if (_disposed || !_foreground) return;
    _changed();
    if (supportsSpeechModel) {
      unawaited(refreshSpeechModelStatus());
      unawaited(refreshTinyAsrStatus());
    }
    if (!_refreshingSchemeLibrary) {
      unawaited(_checkAddonUpdates());
    }
  }

  Future<void> retryStartup() async {
    if (_startupInFlight ||
        _busy ||
        _disposed ||
        (_startupStarted && startupError == null)) {
      return;
    }
    _startupInFlight = true;
    startupError = null;
    _startupStage = '正在读取本机配置';
    _changed();
    try {
      if (_initializeBridge case final initialize?) {
        final configured = await initialize();
        if (_disposed) return;
        await _loadLocalSchemeSettings(restoreStartupTags: true);
        if (_disposed) return;
        _info = configured;
        _initializeBridge = null;
        _reduceMotion.value = configured.reduceMotion;
        _appUpdatePrereleases = configured.appUpdatePrereleases;
      }
      await _refreshState(initializeWorkspace: true);
    } catch (failure) {
      startupError = errorText(failure);
    } finally {
      _startupInFlight = false;
      _startupStage = null;
      _resolvePendingAccountLink();
      if (!_disposed) _changed();
    }
  }

  Future<bool> refreshState() => _refreshState();

  Future<bool> refreshWorkspace() => _deploymentInProgress
      ? _refreshState(waitForDeployment: true)
      : refreshState();

  Future<bool> _refreshState({
    bool initializeWorkspace = false,
    bool waitForDeployment = false,
  }) async {
    var deferMigration = false;

    final result = await run(() async {
      if (initializeWorkspace) {
        await measureAppOperation(
          AppOperationName.connectEvents,
          () => connectEvents(args: launchArgs),
        );
        if (isAndroid) {
          final onboarding = await measureAppOperation(
            AppOperationName.onboarding,
            core.onboarding,
          );
          initialOnboardingCompleted = onboarding.completed;
          _androidStartupMigrationPending = true;
          _startupStage = '正在读取输入方案';
          _changed();
        } else {
          late final bool migrationPending;
          final initializedWorkspace = _hasInitializedIsolatedWorkspace();
          await Future.wait([
            measureAppOperation(AppOperationName.onboarding, core.onboarding)
                .then((onboarding) {
                  initialOnboardingCompleted = onboarding.completed;
                }),
            () async {
              try {
                migrationPending = await core.packageMigrationPending();
              } catch (_) {
                migrationPending = true;
              }
            }(),
          ]);
          if (migrationPending || !initializedWorkspace) {
            _startupStage = '正在检查方案部署';
            _changed();
            await _migrateStartupWorkspace();
          } else {
            // An already-initialized workspace with no pending migration can run
            // routine maintenance after the first page renders.
            deferMigration = true;
            _deferredStartupMigrationPending = true;
            _startupStage = '正在读取输入方案';
            _changed();
          }
        }
      }
      _attemptedAutoDeployKey = null;
      String? startupImeError;
      if (!_platformStarted) {
        _platformStarted = true;
        if (isWindows) {
          try {
            windowsIme = await core.windowsImeEnsureRegistered();
            windowsImeError = windowsIme!.registrationError;
          } catch (failure) {
            startupImeError = errorText(failure);
          }
          try {
            await core.windowsPrepareSearchSchemas();
          } catch (failure) {
            imeUiError = AppStrings.windowsSearchFailure(errorText(failure));
            addOperationLogs(['[WINDOWS SEARCH] $imeUiError']);
          }
        } else if (isLinux) {
          try {
            linuxIme = await core.linuxStartIme();
            linuxImeError = null;
          } catch (failure) {
            startupImeError = errorText(failure);
          }
        }
      }
      if (initializeWorkspace) {
        await measureAppOperation(
          AppOperationName.refreshState,
          () => _readState(
            stage1Only: true,
            onDeferAndroidMigration: () => deferMigration = true,
          ),
        );
      } else {
        await _readState();
      }
      await _deployIosUpgradeIfNeeded();
      if (startupImeError != null) {
        if (isWindows) windowsImeError = startupImeError;
        if (isLinux) linuxImeError = startupImeError;
      }
    }, waitForDeployment: waitForDeployment);
    if (!result) return false;

    if (!_startupStarted && !_disposed) {
      _startupStarted = true;
      if (initializeWorkspace) {
        _deferredStartupWork = _runDeferredStartupWork(
          runDeferredMigration: deferMigration,
        );
        unawaited(_deferredStartupWork);
      }
      unawaited(_loadAccount());
      _startAppUpdateSchedule(checkNow: true);
      if (!_refreshingSchemeLibrary) {
        unawaited(refreshSchemeUpdates(retryMissingAddonVersions: false));
      }
      unawaited(refreshRelease());
      unawaited(refreshSchemeDownloadSizes());
    }
    if (!_disposed && !_refreshingSchemeLibrary && !initializeWorkspace) {
      unawaited(_checkAddonUpdates());
    }
    return true;
  }

  Future<void> _deployIosUpgradeIfNeeded() async {
    if (!isIos ||
        prefersLibjd ||
        packageMigrationFailed ||
        _activeBuildHasChanges ||
        local?.installed != true ||
        local?.deployed == true) {
      return;
    }
    final String stamp;
    try {
      stamp = await File('${info.userRoot}/rime-data/.bundled-version')
          .readAsString();
    } on FileSystemException {
      return;
    }
    if (_disposed ||
        stamp.isEmpty ||
        !_iosUpgradeDeploymentAttempts.add(stamp)) {
      return;
    }
    // Keep run's busy guard held; core replaces an interrupted deploy sentinel.
    await _deploy();
  }

  Future<void> _checkAddonUpdates({
    bool retryMissing = false,
    bool force = false,
  }) async {
    await Future.wait([
      if (addon != null)
        _checkAddonUpdate(
          'easy_en',
          addon!.version,
          retry: retryMissing && !addon!.installed,
          force: force,
        ),
      if (wanxiang?.installed == true || (force && wanxiang != null))
        _checkAddonUpdate('wanxiang', wanxiang!.version, force: force),
      for (final entry in rimeAddons.entries)
        if (entry.value.installed ||
            (force && entry.value.status != null) ||
            (entry.key == 'rime_ice' && entry.value.status != null))
          _checkAddonUpdate(
            entry.key,
            entry.value.status!.version,
            retry: retryMissing && !entry.value.installed,
            force: force,
          ),
    ]);
  }

  Future<String?> _checkAddonUpdate(
    String id,
    String version, {
    bool retry = false,
    bool force = false,
  }) async {
    final previous = _addonUpdateChecks[id];
    if (!force && previous != null && !(retry && previous == _failedAddonUpdateCheck)) {
      return null;
    }
    final check = Object();
    _addonUpdateChecks[id] = check;
    try {
      final status = await core.checkAddonUpdate(id: id);
      final slot = rimeAddons[id];
      final current = switch (id) {
        'easy_en' => addon,
        'wanxiang' => wanxiang,
        _ => slot?.status,
      };
      if (_disposed || !identical(_addonUpdateChecks[id], check)) return null;
      final latest = _publishedVersion(status.latestVersion);
      final showUninstalled = force || id == 'easy_en' || id == 'rime_ice';
      if (current?.version != version ||
          (!showUninstalled && current?.installed != true) ||
          latest == null) {
        _addonUpdateChecks[id] = _failedAddonUpdateCheck;
        return null;
      }
      if (id == 'easy_en') {
        addonLatestVersion = latest;
      } else if (slot != null) {
        slot.latestVersion = latest;
      } else {
        wanxiangLatestVersion = latest;
      }
      _changed();
      return latest;
    } catch (failure) {
      if (force) _addonCheckError = errorText(failure);
      if (identical(_addonUpdateChecks[id], check)) {
        _addonUpdateChecks[id] = _failedAddonUpdateCheck;
      }
      return null;
    }
  }

  Future<void> _readWindowsIme() async {
    try {
      windowsIme = await core.windowsImeStatus();
      windowsImeError = windowsIme!.registrationError;
    } catch (failure) {
      windowsImeError = errorText(failure);
      rethrow;
    }
  }

  Future<void> refreshWindowsIme() async {
    if (windowsRegistrationBusy) return;
    _managingWindowsIme = true;
    windowsImeError = null;
    _changed();
    try {
      await _readWindowsIme();
      addOperationLogs(['[WINDOWS IME] ${windowsIme!.message}']);
    } catch (failure) {
      addOperationLogs(['[WINDOWS IME ERROR] ${errorText(failure)}']);
    } finally {
      _managingWindowsIme = false;
      _changed();
      unawaited(_handleWindowsAction());
    }
  }

  Future<bool> setAppUpdatePrereleases(bool enabled) async {
    if (_disposed ||
        !canChangeAppUpdateChannel ||
        appUpdatePrereleases == enabled) {
      return false;
    }
    appUpdateBusy = true;
    _changed();
    try {
      await core.setAppUpdatePrereleases(enabled: enabled);
      if (_disposed) return false;
      _appUpdatePrereleases = enabled;
      appUpdate = null;
      appUpdateError = null;
      appUpdateActionError = null;
      _appUpdateDownloadedVersion = null;
      _appUpdateMissingPackageVersion = null;
      _lastAppUpdateSuccess = null;
      _lastAppUpdateAttempt = null;
      return true;
    } catch (failure) {
      if (!_disposed) {
        showToast(
          AppStrings.appUpdateChannelSaveFailure(
            PlatformDispatcher.instance.locale,
            errorText(failure),
          ),
        );
      }
      return false;
    } finally {
      appUpdateBusy = false;
      _changed();
    }
  }

  Future<AppUpdateDto?> checkAppUpdateNow() => _checkAppUpdate();

  bool _shouldAutoCheckAppUpdate() {
    if (_disposed ||
        !_foreground ||
        _onboardingBlocking ||
        _checkingAppUpdateInFlight ||
        checkingAppUpdate ||
        appUpdateBusy) {
      return false;
    }
    final now = appUpdateClock();
    if (_lastAppUpdateSuccess != null) {
      return now.difference(_lastAppUpdateSuccess!) >= appUpdateCheckInterval;
    }
    if (_lastAppUpdateAttempt != null) {
      return now.difference(_lastAppUpdateAttempt!) >= appUpdateRetryInterval;
    }
    return true;
  }

  void _startAppUpdateSchedule({bool checkNow = false}) {
    _appUpdateTimer?.cancel();
    _appUpdateTimer = null;
    if (_disposed || !_foreground) return;
    if (checkNow && _shouldAutoCheckAppUpdate()) {
      unawaited(_checkAppUpdate(silent: true));
    }
    _appUpdateTimer = Timer.periodic(appUpdateCheckInterval, (_) {
      if (_shouldAutoCheckAppUpdate()) {
        unawaited(_checkAppUpdate(silent: true));
      }
    });
  }

  void _scheduleAppUpdateRetry() {
    _appUpdateRetryTimer?.cancel();
    _appUpdateRetryTimer = null;
    if (_disposed || !_foreground) return;
    _appUpdateRetryTimer = Timer(appUpdateRetryInterval, () {
      _appUpdateRetryTimer = null;
      if (_shouldAutoCheckAppUpdate()) {
        unawaited(_checkAppUpdate(silent: true));
      }
    });
  }

  Future<AppUpdateDto?> _checkAppUpdate({bool silent = false}) {
    if (_disposed || checkingAppUpdate || appUpdateBusy) {
      return Future.value(null);
    }
    if (_checkingAppUpdateInFlight) {
      if (silent || _appUpdateCheckFuture == null) return Future.value(null);
      _appUpdateCheckInteractive = true;
      checkingAppUpdate = true;
      appUpdateError = null;
      _changed();
      return _appUpdateCheckFuture!;
    }
    _appUpdateRetryTimer?.cancel();
    _appUpdateRetryTimer = null;
    _lastAppUpdateAttempt = appUpdateClock();
    final previousUpdate = appUpdate;
    final previousActionError = appUpdateActionError;
    _checkingAppUpdateInFlight = true;
    _appUpdateCheckInteractive = !silent;
    if (!silent) {
      checkingAppUpdate = true;
      appUpdateError = null;
      _changed();
    }
    final future = () async {
      try {
        final update = await core.checkAppUpdate();
        if (isAndroid && update.hasUpdate) {
          try {
            _androidAppUpdateSource = await android.appUpdateSource();
          } on PlatformException {
            _androidAppUpdateSource = 'link';
          } on MissingPluginException {
            _androidAppUpdateSource = 'link';
          }
        }
        if (_disposed) return null;
        _lastAppUpdateSuccess = appUpdateClock();
        if (appUpdate?.latestVersion != update.latestVersion) {
          appUpdateActionError = null;
        }
        _appUpdateMissingPackageVersion = null;
        appUpdate = !_appUpdateCheckInteractive && !update.hasUpdate
            ? null
            : update;
        return update;
      } catch (failure) {
        if (!_disposed) {
          if (_appUpdateCheckInteractive) {
            appUpdateError = errorText(failure);
          } else {
            _scheduleAppUpdateRetry();
          }
        }
        return null;
      } finally {
        final interactive = _appUpdateCheckInteractive;
        _checkingAppUpdateInFlight = false;
        _appUpdateCheckInteractive = false;
        _appUpdateCheckFuture = null;
        if (interactive) checkingAppUpdate = false;
        if (interactive ||
            appUpdate != previousUpdate ||
            appUpdateActionError != previousActionError) {
          _changed();
        }
      }
    }();
    _appUpdateCheckFuture = future;
    return future;
  }

  Future<bool> _readInstalledPackages() async {
    final request = _schemeUpdatesRequest;
    final packages = await core.listInstalledPackages();
    if (_disposed || request != _schemeUpdatesRequest) return false;
    LibjdStatusDto? libjdStatus;
    try {
      libjdStatus = await core.libjdStatus();
    } catch (failure) {
      debugPrint('ime-jd status refresh failed: ${errorText(failure)}');
    }
    if (_disposed || request != _schemeUpdatesRequest) return false;
    installedPackages = packages;
    final logoVersionReads = <Future<bool>>[];
    for (final package in packages) {
      final logoPath = package.logoPath;
      if (logoPath != null) {
        _remoteSchemeLogos.remove(package.schemeKey);
        _remoteSchemeLogoFetchedAt.remove(package.schemeKey);
        _remoteSchemeLogoFailedAt.remove(package.schemeKey);
        logoVersionReads.add(_readSchemaLogoVersion(logoPath));
      }
    }
    var logoChanged = false;
    if (logoVersionReads.isNotEmpty) {
      final results = await Future.wait(logoVersionReads);
      if (_disposed || request != _schemeUpdatesRequest) return false;
      logoChanged = results.any((changed) => changed);
    }
    libjd = libjdStatus;
    schemeUpdates = [
      for (final update in schemeUpdates)
        if (packages.any(
          (package) =>
              package.schemeKey == update.schemeKey &&
              (package.version ?? '') == update.installedVersion,
        ))
          update,
    ];
    return logoChanged;
  }

  Future<void> checkSchemePackageUpdate(String key) async {
    if (_disposed || !checkingSchemePackages.add(key)) return;
    final installed = installedPackageFor(key);
    _changed();
    try {
      final addonStatus = switch (key) {
        'easy_en' => addon,
        'wanxiang' => wanxiang,
        _ => rimeAddons[key]?.status,
      };
      if (addonStatus != null) {
        _addonCheckError = null;
        final latest = await _checkAddonUpdate(key, addonStatus.version, force: true);
        if (_disposed) return;
        if (latest == null) {
          showToast(
            _addonCheckError == null
                ? '无法确认该方案的版本'
                : '检查更新失败：$_addonCheckError',
          );
        } else {
          _showSchemeVersionResult(key, latest,
              _normalizedVersion(addonStatus.version) != _normalizedVersion(latest));
        }
        return;
      }
      final results = await core.checkSchemeUpdates(schemeKey: key);
      if (_disposed || installed?.version != installedPackageFor(key)?.version) return;
      final result = results.where((entry) => entry.schemeKey == key).firstOrNull;
      if (result == null || result.installedVersion.trim().isEmpty) {
        showToast('无法确认该方案的版本');
        return;
      }
      schemeUpdates = [
        for (final previous in schemeUpdates)
          if (previous.schemeKey != key) previous,
        result,
      ];
      _latestSchemeVersions[key] = result.latestVersion;
      _showSchemeVersionResult(key, result.latestVersion, result.hasUpdate);
    } catch (failure) {
      if (!_disposed) showToast('检查更新失败：${errorText(failure)}');
    } finally {
      checkingSchemePackages.remove(key);
      if (!_disposed) _changed();
    }
  }

  void _showSchemeVersionResult(String key, String latest, bool hasUpdate) {
    final name = packageDisplayName(key);
    showToast(hasUpdate ? '$name 发现新版本 $latest' : '$name 已是最新版本 $latest');
  }

  Future<bool> refreshSchemeLibrary() async {
    if (_disposed || busyOutsideDeployment || schemeLibraryRefreshing) {
      return false;
    }
    _refreshingSchemeLibrary = true;
    _addonCheckError = null;
    _changed();
    try {
      await refreshSchemeUpdates(forceAddonVersions: true);
      unawaited(refreshSchemeDownloadSizes(force: true));
      if (!_disposed && _addonCheckError != null) {
        showToast('检查更新失败：$_addonCheckError');
      }
      return !_disposed && await refreshWorkspace();
    } finally {
      _refreshingSchemeLibrary = false;
      _changed();
    }
  }

  static bool _debugLogFileEquals(DebugLogFileDto? a, DebugLogFileDto? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.truncated == b.truncated && listEquals(a.lines, b.lines);
  }

  static bool _debugLogsEquals(DebugLogsDto? a, DebugLogsDto? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return _debugLogFileEquals(a.ime, b.ime) &&
        _debugLogFileEquals(a.app, b.app) &&
        _debugLogFileEquals(a.macosIme, b.macosIme);
  }

  static bool _runtimeLogSettingsEquals(
    RuntimeLogSettingsDto? a,
    RuntimeLogSettingsDto? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.enabled == b.enabled &&
        a.level == b.level &&
        a.logDir == b.logDir &&
        a.fileCount == b.fileCount &&
        a.totalBytes == b.totalBytes &&
        listEquals(a.files, b.files);
  }

  Future<bool> refreshSchemeUpdates({
    bool retryMissingAddonVersions = true,
    bool forceAddonVersions = false,
  }) async {
    if (_disposed || (schemeUpdatesLoading && !forceAddonVersions)) {
      return false;
    }
    final request = ++_schemeUpdatesRequest;
    schemeUpdatesLoading = true;
    final prevPackages = installedPackages;
    final prevDismissed = Map<String, String>.of(dismissedSchemeUpdates);
    final prevUpdates = schemeUpdates;
    final prevLatest = Map<String, String>.of(_latestSchemeVersions);
    var packageLogosChanged = false;
    final forced = forceAddonVersions ? _checkAddonUpdates(force: true) : null;
    if (retryMissingAddonVersions && !forceAddonVersions) {
      unawaited(_checkAddonUpdates(retryMissing: true));
    }
    try {
      packageLogosChanged = await _readInstalledPackages();
      final dismissed = await core.getDismissedSchemeUpdates();
      final updates = await core.checkSchemeUpdates();
      if (_disposed || request != _schemeUpdatesRequest) return false;
      dismissedSchemeUpdates = dismissed;
      schemeUpdates = updates;
      for (final update in updates) {
        final version = _publishedVersion(update.latestVersion);
        if (version != null) _latestSchemeVersions[update.schemeKey] = version;
      }
      return true;
    } catch (_) {
      // Update checks are optional and must not interrupt local package actions.
      return false;
    } finally {
      await forced;
      if (request == _schemeUpdatesRequest) {
        schemeUpdatesLoading = false;
        final changed =
            packageLogosChanged ||
            !listEquals(prevPackages, installedPackages) ||
            !mapEquals(prevDismissed, dismissedSchemeUpdates) ||
            !listEquals(prevUpdates, schemeUpdates) ||
            !mapEquals(prevLatest, _latestSchemeVersions);
        if (changed) _changed();
      }
    }
  }

  void _invalidateSchemeUpdates() {
    _schemeUpdatesRequest++;
    schemeUpdatesLoading = false;
  }

  Future<bool> dismissSchemeUpdate(SchemeUpdateDto update) => run(() async {
    await core.dismissSchemeUpdate(
      schemeKey: update.schemeKey,
      version: update.latestVersion,
    );
    _invalidateSchemeUpdates();
    dismissedSchemeUpdates[update.schemeKey] = update.latestVersion;
  });

  void onResume() {
    _foreground = true;
    if (_initializeBridge != null || _startupInFlight || startupError != null) return;
    // An IME-launched window may have saved a word while the app was inactive.
    userWordsRevision++;
    if (activePage == AppPage.library) {
      _changed();
    }
    _startUserDictionaryPull(resumed: true);
    if (_startupStarted) {
      _startAppUpdateSchedule(checkNow: true);
    }
    unawaited(pollPendingLuaAction());
    if (accountUser != null) {
      final now = DateTime.now();
      final due =
          _pendingWebBillingSync ||
          _lastAiResumeRefreshAt == null ||
          now.difference(_lastAiResumeRefreshAt!) >= const Duration(seconds: 15);
      if (due) {
        _pendingWebBillingSync = false;
        _lastAiResumeRefreshAt = now;
        _changed();
        unawaited(refreshAiEntitlement());
      }
      unawaited(syncAccountCloud());
    }
    if ((isMobile && busy) || setupInstalling) {
      _refreshOnResumeWhenIdle = true;
    } else {
      unawaited(_refreshOnResume());
    }
  }

  Future<void> _refreshOnResume() async {
    if (busy || setupInstalling || _resumeRefreshInFlight || _disposed) return;
    final span = beginAppOperation(AppOperationName.refreshOnResume);
    _resumeRefreshInFlight = true;
    try {
      final previousSize = candidatePageSize;
      final previousEngineEnabled = inputEngineEnabled;
      await _readState(
        quiet: true,
        refreshPreview: false,
        preserveExisting: true,
        syncCloud: false,
      );
      if (isMobile) themeLibraryRevision++;
      if (_candidatePreviewTarget != _activePreviewTarget ||
          candidatePreviewPageSize == null ||
          previousSize != candidatePageSize ||
          previousEngineEnabled != inputEngineEnabled) {
        unawaited(refreshCandidatePreview());
      }
    } catch (failure) {
      debugPrint('Resume refresh failed: ${errorText(failure)}');
    } finally {
      span?.dispose();
      _resumeRefreshInFlight = false;
      if (!_disposed) _changed();
      _deployChangedScheme();
    }
  }

  void onPause() {
    _foreground = false;
    _deferredStartupYieldTimer?.cancel();
    _deferredStartupYieldTimer = null;
    final deferredYield = _deferredStartupYieldCompleter;
    _deferredStartupYieldCompleter = null;
    if (deferredYield != null && !deferredYield.isCompleted) {
      deferredYield.complete();
    }
    _dictionaryPullTimer?.cancel();
    _dictionarySyncDebounce?.cancel();
    _appUpdateTimer?.cancel();
    _appUpdateTimer = null;
    _appUpdateRetryTimer?.cancel();
    _appUpdateRetryTimer = null;
  }

  void _startUserDictionaryPull({bool resumed = false}) {
    _dictionaryPullTimer?.cancel();
    if (_disposed || !_foreground || accountUser == null) return;
    if (!resumed || _dictionaryPullCooldown?.isActive != true) {
      scheduleUserDictionaryPull();
    }
    _dictionaryPullTimer = Timer.periodic(
      userDictionaryPullInterval,
      (_) => scheduleUserDictionaryPull(),
    );
  }

  String? userWordsPageScheme;

  bool get _canPullUserDictionary =>
      isKeytaoScheme(userWordsPageScheme ?? activeSchemeKey) &&
      installedPackages.any((package) => isKeytaoScheme(package.schemeKey));

  void scheduleUserDictionaryPull() {
    if (_canPullUserDictionary && _dictionarySyncDebounce?.isActive != true) {
      _scheduleDictionarySync(pullOnly: true);
    }
  }

  void selectSchemeFamily(String family) {
    final installed = local == null
        ? null
        : installedSchemeKey(local!.schemas, local!.installedScheme);
    selectScheme(
      schemeFamily == family ? scheme : schemeForFamily(family, installed),
    );
  }

  void selectScheme(String value) {
    final known =
        schemes.containsKey(value) ||
        xmjdVariantSchemes.containsKey(value) ||
        installedPackageFor(value) != null;
    if (busyOutsideDeployment || !known) return;
    _manuallySelectedScheme = true;
    if (value == scheme) return;
    scheme = value;
    schemeRelease = null;
    latestRelease = null;
    error = null;
    _changed();
    unawaited(_persistSchemeSettings());
    unawaited(refreshRelease());
  }

  void selectWanxiangVariant(String? value) {
    if (busyOutsideDeployment ||
        value == null ||
        value == selectedWanxiangVariant ||
        !AppStrings.wanxiangVariants.containsKey(value)) {
      return;
    }
    _selectedWanxiangVariant = value;
    _changed();
  }

  Future<bool> refreshRelease() async {
    if (_disposed) return false;
    final request = ++_releaseRequest;
    final selected = scheme;
    releaseLoading = true;
    releaseError = null;
    latestRelease = null;
    schemeRelease = null;
    if (isLocalScheme(selected) || installedPackageFor(selected)?.git != null) {
      releaseLoading = false;
      _changed();
      return true;
    }
    _changed();
    try {
      if (selected == 'keytao') {
        final release = await core.fetchLatestRelease();
        if (request == _releaseRequest && !_disposed) latestRelease = release;
      } else {
        final release = await core.fetchSchemeRelease(scheme: selected);
        if (request == _releaseRequest && !_disposed) schemeRelease = release;
      }
      return request == _releaseRequest && !_disposed;
    } catch (failure) {
      if (request == _releaseRequest && !_disposed) {
        releaseError = '${AppStrings.releaseFailure}${errorText(failure)}';
      }
      return false;
    } finally {
      if (request == _releaseRequest && !_disposed) {
        releaseLoading = false;
        _changed();
      }
    }
  }

  Future<void> _readStorage() async {
    storage = await android.storagePermissionStatus();
  }

  Future<void> _requireStorage({bool redirect = false}) async {
    checkingStorage = true;
    _changed();
    try {
      await _readStorage();
      if (!storageReady) {
        final message = storage?['message'] as String?;
        final failure = message == null || message.isEmpty
            ? AppStrings.storagePermission
            : message;
        if (redirect) {
          installError = failure;
          addOperationLogs(['[ANDROID PERMISSION] $failure']);
          try {
            await android.openStoragePermissionSettings();
          } catch (settingsFailure) {
            addOperationLogs([
              '[ANDROID PERMISSION] ${errorText(settingsFailure)}',
            ]);
          }
        }
        throw StateError(failure);
      }
    } finally {
      checkingStorage = false;
      _changed();
    }
  }

  void _startOperation(OperationKind kind, String message) {
    operation = kind;
    verification = [];
    installProgress = null;
    installFraction = null;
    progress = message;
    _changed();
  }

  Future<void> cancelDownload() async {
    if (canCancelDownload) await core.cancelSchemeDownload();
  }

  Future<bool> setInputEngine(String engine) => run(() async {
    packageError = null;
    try {
      if (engine == 'libjd_engine' &&
          activeSchemeKey == 'easy_en' &&
          !hasConvertedSchemes) {
        throw StateError('请先切换到要转换的中文方案，再选择 ime-jd。');
      }
      if (isAndroid) await _requireStorage(redirect: true);
      await core.setInputEngine(engine: engine, androidDeploy: _androidDeploy);
      if (engine == 'libjd_engine') _pendingSchemaSelectionPrompt = null;
      await _readInstalledPackages();
      await _readLocal();
      final key = activeSchemeKey;
      final hasInstalledPackage =
          installedPackageFor(key) != null ||
          isolatedPackages.any((p) => p.packageKey == key);
      if (engine == 'libjd_engine' && !isUsingLibjd && hasInstalledPackage) {
        _attemptedAutoConvertKey = key;
        await _convertSchemePackage(key);
        return;
      }
      if (engine == 'rime' && !hasUsableBuild && hasInstalledPackage) {
        _attemptedAutoDeployKey = key;
        await _deploy();
        return;
      }
      unawaited(refreshCandidatePreview());
    } catch (failure) {
      packageError = errorText(failure);
      rethrow;
    }
  }, switchingInput: true);

  Future<bool> convertSchemePackage(String key, String schemaId) =>
      run(() async {
        packageError = null;
        await _convertSchemePackage(key, schemaId: schemaId);
      });

  Future<void> _convertSchemePackage(
    String key, {
    String? schemaId,
    bool userChoseScheme = false,
  }) async {
    final previousOperation = operation;
    final previousKey = installingSchemeKey;
    installingSchemeKey = key;
    _startOperation(OperationKind.libjd, '正在准备转换词库…');
    try {
      if (isAndroid) await _requireStorage(redirect: true);
      final skipped = await core.importLibjdPackage(
        key: key,
        schemaId: schemaId,
      );
      await _refreshAfterPackageSwitch(key, userChoseScheme: userChoseScheme);
      if (skipped > 0) showToast('已转换，跳过 $skipped 条不兼容词条');
    } catch (failure) {
      packageError = errorText(failure);
      // The downloaded source stays installed even if it cannot be converted.
      try {
        await _readInstalledPackages();
        await _readLocal();
      } catch (refreshFailure) {
        debugPrint('Scheme refresh failed: ${errorText(refreshFailure)}');
      }
      rethrow;
    } finally {
      installingSchemeKey = previousKey;
      operation = previousOperation;
    }
  }

  Future<void> cancelWanxiangGrammarDownload() async {
    if (canCancelWanxiangGrammarDownload) {
      await core.cancelWanxiangGrammarDownload();
    }
  }

  Future<bool> install() {
    if (prefersLibjd) return downloadSchemePackage(scheme);
    if (!canInstall || !requireRimeEngine()) return Future.value(false);
    return run(() async {
      final installing = scheme;
      await _install();
      if (verification.every((entry) => entry.ok)) {
        await _deferDeployForSchemaSelection(
          installing,
          activateOnConfirm: true,
        );
      }
    });
  }

  Future<void> _install() async {
    _invalidateSchemeUpdates();
    final url = downloadUrl!;
    final installing = scheme;
    final installingVersion = releaseVersion;
    _startOperation(OperationKind.install, AppStrings.installing);
    installError = null;
    deploySteps.clear();
    try {
      if (isAndroid) await _requireStorage(redirect: true);
      final InstallResultDto result;
      if (isAndroid) {
        final zipPath = await core.prepareAndroidInstall(url: url);
        try {
          final extracted = await android.smartExtractZipToPrivate(zipPath);
          result = await core.finishAndroidInstall(
            resultJson: jsonEncode(extracted),
            schemeKey: installing,
            version: installingVersion,
          );
        } finally {
          await core.removeDownloadedArchive(path: zipPath);
        }
      } else {
        result = await core.installSchemeFromUrl(
          url: url,
          schemeKey: installing,
          version: installingVersion,
        );
      }
      _recordInstallResult(result);
      verification = result.verify;
      _invalidateSchemeUpdates();
      await _readInstalledPackages();
      await _readLocal();
      await _readUserWordsReport(installing);
      scheduleSchemeProfileSync(packageKey: installing);
      progress = AppStrings.installDone;
      final broken = [
        for (final line in result.logs.expand((log) => log.split('\n')))
          if (line.startsWith('[BROKEN] ')) line.substring('[BROKEN] '.length),
      ];
      if (broken.isNotEmpty) installError = broken.join('\n');
    } catch (failure) {
      final message = errorText(failure);
      if (message == AppStrings.downloadCancelled) {
        progress = message;
      } else {
        progress = AppStrings.installFailed;
        installError = message;
        addOperationLogs(['[ERROR] $installError']);
      }
      rethrow;
    } finally {
      operation = null;
    }
  }

  Future<bool> installSchemePackage(String key) =>
      recommendedSchemes.containsKey(key)
      ? downloadSchemePackage(key)
      : _installSchemePackage(key);

  Future<bool> _installSchemePackage(String key) {
    if (!schemeAssets.containsKey(key)) return Future.value(false);
    if (prefersLibjd) return downloadSchemePackage(key);
    return run(() async {
      installingSchemeKey = key;
      try {
        packageError = null;
        _manuallySelectedScheme = true;
        scheme = key;
        if (!await refreshRelease()) {
          throw StateError(releaseError ?? '获取方案版本信息失败，请检查网络后重试');
        }
        if (downloadUrl?.isNotEmpty != true) {
          throw StateError('方案安装包暂时不可用，请稍后重试');
        }
        await _install();
        if (verification.every((entry) => entry.ok)) {
          if (!await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: true,
          )) {
            await _switchSchemePackage(key);
          }
        }
      } finally {
        installingSchemeKey = null;
      }
    }).then((result) => result && verification.every((entry) => entry.ok));
  }

  Future<bool> updateSchemePackage(String key) {
    final package = installedPackageFor(key);
    if (package == null) return Future.value(false);
    return downloadSchemePackage(key);
  }

  Future<bool> downloadSchemePackage(
    String key, {
    bool userChoseScheme = false,
  }) {
    return run(() async {
      installingSchemeKey = key;
      packageError = null;
      _invalidateSchemeUpdates();
      _startOperation(OperationKind.install, AppStrings.installing);
      try {
        if (isAndroid) await _requireStorage(redirect: true);
        await core.downloadSchemePackage(schemeKey: key);
        if (prefersLibjd) {
          await _readInstalledPackages();
          final defer = await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: true,
            convert: true,
            userChoseScheme: userChoseScheme,
          );
          if (!defer) {
            await _convertSchemePackage(key, userChoseScheme: userChoseScheme);
          } else {
            await _readLocal();
          }
        } else {
          final defer = await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: true,
            userChoseScheme: userChoseScheme,
          );
          if (!defer) {
            await _switchSchemePackage(key, userChoseScheme: userChoseScheme);
          }
          await _readInstalledPackages();
          if (defer) await _readLocal();
        }
        _invalidateSchemeUpdates();
        await _readUserWordsReport(key);
        scheduleSchemeProfileSync(packageKey: key);
        progress = AppStrings.installDone;
      } catch (failure) {
        final message = errorText(failure);
        if (message == AppStrings.downloadCancelled) {
          progress = message;
        } else {
          packageError = message;
          progress = AppStrings.installFailed;
        }
        rethrow;
      } finally {
        installingSchemeKey = null;
        operation = null;
      }
    });
  }

  Future<bool> exportSchemeZip(String packageKey) => run(() async {
    final name = packageDisplayName(packageKey)
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .trim()
        .replaceFirst(RegExp(r'[. ]+$'), '');
    final fileName = '${name.isEmpty ? 'scheme' : name}.zip';
    if (!isMobile) {
      final location = await getSaveLocation(
        suggestedName: fileName,
        acceptedTypeGroups: const [
          XTypeGroup(
            label: 'ZIP',
            extensions: ['zip'],
            uniformTypeIdentifiers: ['public.zip-archive'],
            mimeTypes: ['application/zip'],
          ),
        ],
      );
      if (location == null) return;
      showToast('正在导出方案…');
      await core.exportSchemePackageZip(
        packageKey: packageKey,
        destination: location.path,
      );
      showToast('方案已导出');
      return;
    }
    final directory = await Directory.systemTemp.createTemp(
      'keytao-scheme-export-',
    );
    try {
      final path = '${directory.path}/$fileName';
      showToast('正在导出方案…');
      await core.exportSchemePackageZip(
        packageKey: packageKey,
        destination: path,
      );
      final saved = isAndroid
          ? await android.saveSchemeZip(path)
          : await ios.saveSchemeZip(path);
      showToast(saved ? '方案已导出' : '已取消导出');
    } finally {
      await directory.delete(recursive: true);
    }
  }, waitForDeployment: true);

  Future<bool> importLocalScheme({
    String? schemeKey,
    bool? fromArchive,
    String? bundledDirectory,
    String? bundledSchemaId,
    String? bundledDisplayName,
    Future<List<String>?> Function(LocalImportInspectionDto inspection)?
    selectSchemas,
  }) async {
    final wasActive = installedPackageFor(schemeKey ?? '')?.active == true;
    String? importedKey;
    var deferred = false;
    final result = await run(() async {
      packageError = null;
      String? temporaryDirectory;
      try {
        final String sourcePath;
        final String displayName;
        List<String>? selectedSchemas;
        if (bundledDirectory != null &&
            bundledSchemaId != null &&
            bundledDisplayName != null) {
          sourcePath = bundledDirectory;
          displayName = bundledDisplayName;
          selectedSchemas = [bundledSchemaId];
        } else if (isMobile) {
          final selected = fromArchive == null
              ? (isIos
                    ? await ios.importLocalSchemeSource()
                    : await android.importLocalSchemeDirectory())
              : fromArchive
              ? (isAndroid
                    ? await android.importLocalSchemeArchive()
                    : await ios.importLocalSchemeArchive())
              : (isAndroid
                    ? await android.importLocalSchemeDirectory()
                    : await ios.importLocalSchemeDirectory());
          if (selected == null) return;
          temporaryDirectory =
              selected['temporaryDirectory'] as String? ??
              selected['path'] as String;
          sourcePath = selected['path'] as String;
          displayName = selected['name'] as String;
        } else {
          final unifiedPicker =
              fromArchive == null && supportsUnifiedLocalSchemePicker;
          final selected = unifiedPicker
              ? await pickDesktopLocalSource()
              : fromArchive == true
              ? await pickDesktopArchive()
              : await pickDesktopDirectory();
          if (selected == null) return;
          sourcePath = selected;
          final segments = selected
              .split(RegExp(r'[/\\]'))
              .where((segment) => segment.isNotEmpty);
          final rawName = segments.isEmpty ? 'local-scheme' : segments.last;
          final isArchive =
              fromArchive == true ||
              (unifiedPicker && await FileSystemEntity.isFile(selected));
          displayName = isArchive
              ? rawName.replaceFirst(
                  RegExp(r'(?<=.)\.(zip|7z)$', caseSensitive: false),
                  '',
                )
              : rawName;
        }
        if (selectedSchemas == null &&
            schemeKey == null &&
            selectSchemas != null) {
          final inspection = await core.inspectLocalScheme(
            directoryPath: sourcePath,
          );
          if (inspection.totalSchemas > 2) {
            final chosen = await selectSchemas(inspection);
            if (chosen == null || chosen.isEmpty) return;
            selectedSchemas = chosen;
          }
        }
        final key = await core.importLocalScheme(
          directoryPath: sourcePath,
          displayName: displayName,
          schemeKey: schemeKey,
          selectedSchemas: selectedSchemas,
        );
        importedKey = key;
        final userSelectedBeforeImport = selectedSchemas != null;
        _pendingCloudPackageUploads.remove(key);
        _invalidateSchemeUpdates();
        if (prefersLibjd) {
          await _readInstalledPackages();
          if (!userSelectedBeforeImport) {
            deferred = await _deferDeployForSchemaSelection(
              key,
              activateOnConfirm: true,
              convert: true,
            );
          }
          if (!deferred) {
            await _convertSchemePackage(key);
          } else {
            await _readLocal();
          }
          scheduleSchemeProfileSync();
          return;
        }
        await _readInstalledPackages();
        await _readLocal();
        _manuallySelectedScheme = true;
        scheme = key;
        await refreshRelease();
        await _persistSchemeSettings(schedule: false);
        if (!userSelectedBeforeImport) {
          deferred = await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: true,
          );
        }
        if (!deferred && wasActive) {
          await _switchSchemePackage(key);
        } else {
          scheduleSchemeProfileSync();
        }
      } catch (failure) {
        packageError = errorText(failure);
        rethrow;
      } finally {
        if (temporaryDirectory != null) {
          try {
            await Directory(temporaryDirectory).delete(recursive: true);
          } on FileSystemException catch (failure) {
            addOperationLogs(['[WARN] ${errorText(failure)}']);
          }
        }
      }
    });
    return result &&
        importedKey != null &&
        (prefersLibjd ||
            !wasActive ||
            deferred ||
            verification.every((entry) => entry.ok));
  }

  Future<bool> importGitScheme({
    required String repoUrl,
    required String mode,
    String? branch,
    String? assetName,
    String displayName = '',
    String? schemeKey,
    bool activate = true,
  }) async {
    final existingActive = installedPackageFor(schemeKey ?? '')?.active == true;
    final shouldActivate =
        !prefersLibjd && (schemeKey == null ? activate : existingActive);
    String? importedKey;
    var deferred = false;
    final result = await run(() async {
      packageError = null;
      if (schemeKey != null) installingSchemeKey = schemeKey;
      _startOperation(OperationKind.install, '正在从 Git 下载方案…');
      try {
        if (isAndroid) await _requireStorage(redirect: true);
        final key = await core.importGitScheme(
          repoUrl: repoUrl,
          mode: mode,
          branch: branch,
          assetName: assetName,
          displayName: displayName,
          schemeKey: schemeKey,
        );
        importedKey = key;
        _pendingCloudPackageUploads.remove(key);
        _invalidateSchemeUpdates();
        await _readInstalledPackages();
        if (!_schemeSettingsLoaded) await _loadLocalSchemeSettings();
        if (_rememberGitScheme(
          schemeKey: key,
          repoUrl: repoUrl,
          mode: mode,
          branch: branch,
          assetName: assetName,
          displayName: displayName,
        )) {
          await _persistSchemeSettings(schedule: false);
        }
        if (prefersLibjd) {
          deferred = await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: true,
            convert: true,
          );
          if (!deferred) {
            await _convertSchemePackage(key);
          } else {
            await _readLocal();
          }
        } else {
          await _readLocal();
          _manuallySelectedScheme = true;
          scheme = key;
          await refreshRelease();
          await _persistSchemeSettings(schedule: false);
          deferred = await _deferDeployForSchemaSelection(
            key,
            activateOnConfirm: shouldActivate,
          );
        }
        if (!deferred && shouldActivate) {
          await _switchSchemePackage(key);
        } else {
          scheduleSchemeProfileSync();
        }
        progress = AppStrings.installDone;
      } catch (failure) {
        final message = errorText(failure);
        if (message == AppStrings.downloadCancelled) {
          progress = message;
        } else {
          packageError = message;
          progress = AppStrings.installFailed;
        }
        rethrow;
      } finally {
        installingSchemeKey = null;
        operation = null;
      }
    });
    return result &&
        importedKey != null &&
        (!shouldActivate ||
            deferred ||
            verification.every((entry) => entry.ok));
  }

  Future<bool> activateSchemePackage(String key) async {
    final previousKey = activeSchemeKey;
    var package = installedPackageFor(key);
    final addonStatus = switch (key) {
      'easy_en' => addon,
      'wanxiang' => wanxiang,
      _ => rimeAddons[key]?.status,
    };
    if (prefersLibjd &&
        (package?.hasPackageZip == true ||
            addonStatus?.installed == true ||
            usesImportedLibjd(key))) {
      return (activeSchemeKey != key || !isUsingLibjd) &&
          await switchPackage(key, userChoseScheme: key != previousKey);
    }
    if (package?.active == true && package!.inUse) return false;
    if (addonStatus?.installed != true && package?.hasPackageZip != true) {
      if (package == null || isLocalScheme(key)) return false;
      if (!await downloadSchemePackage(
        key,
        userChoseScheme: key != previousKey,
      )) {
        return false;
      }
      package = installedPackageFor(key);
      if (package?.hasPackageZip != true) return false;
      if (package!.inUse || hasPendingSchemaSelectionPrompt) return true;
    }
    return switchPackage(key, userChoseScheme: key != previousKey);
  }

  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) => core.packageSchemas(
    schemeKey: key,
    includeModelTranslators: includeModelTranslators,
  );

  Future<bool> setPackageSchemas(
    String key,
    List<String> ids, {
    bool activate = false,
  }) => run(() async {
    packageError = null;
    _startOperation(OperationKind.install, AppStrings.installing);
    try {
      if (isAndroid &&
          (activate || (installedPackageFor(key)?.active ?? true))) {
        await _requireStorage(redirect: true);
      }
      final shouldDeploy = await core.setPackageSchemas(
        schemeKey: key,
        ids: ids,
      );
      await _readInstalledPackages();
      if (activate) {
        await _switchSchemePackage(key, userChoseScheme: true);
      } else if (shouldDeploy) {
        await _readLocal();
        if (local?.installed != true) {
          await _switchSchemePackage(key);
        } else {
          await _deploy(schemeKey: key);
        }
      }
    } catch (failure) {
      packageError = errorText(failure);
      rethrow;
    } finally {
      operation = null;
    }
  });

  Future<void> _switchSchemePackage(
    String key, {
    String? schemaId,
    bool userChoseScheme = false,
  }) async {
    packageError = null;
    if (prefersLibjd && key != 'easy_en' && !usesImportedLibjd(key)) {
      await _convertSchemePackage(
        key,
        schemaId: schemaId,
        userChoseScheme: userChoseScheme,
      );
      return;
    }
    deployingSchemeKey = key;
    _startOperation(
      OperationKind.deploy,
      usesLibjd(key) ? '正在切换方案…' : AppStrings.deployingLibrime,
    );
    try {
      if (isAndroid) await _requireStorage(redirect: true);
      if (key == 'easy_en' && prefersLibjd) {
        await core.setInputEngine(
          engine: 'rime',
          androidDeploy: _androidDeploy,
        );
        inputEngine = 'rime';
      }
      await core.switchPackage(
        packageKey: key,
        schemaId: prefersLibjd ? null : schemaId,
        androidDeploy: _androidDeploy,
      );
      await _refreshAfterPackageSwitch(key, userChoseScheme: userChoseScheme);
    } catch (failure) {
      packageError = errorText(failure);
      try {
        await Future.wait([_readInstalledPackages(), _readLocal()]);
      } catch (refreshFailure) {
        debugPrint(
          'Package switch state refresh failed: ${errorText(refreshFailure)}',
        );
      }
      rethrow;
    } finally {
      deployingSchemeKey = null;
      operation = null;
    }
  }

  Future<bool> switchPackage(
    String key, {
    String? schemaId,
    bool userChoseScheme = false,
  }) => run(
    () => _switchSchemePackage(
      key,
      schemaId: schemaId,
      userChoseScheme: userChoseScheme,
    ),
    switchingInput: true,
  );

  Future<bool> selectPackageSchema(String packageKey, String schemaId) {
    final changed =
        packageKey != activeSchemeKey || schemaId != currentSchemaId;
    if (prefersLibjd) {
      return switchPackage(
        packageKey,
        schemaId: schemaId,
        userChoseScheme: changed,
      );
    }
    final active = isolatedPackages.where((pkg) => pkg.active).firstOrNull;
    if (active != null && active.packageKey == packageKey && active.ready) {
      return selectSchema(schemaId);
    }
    return switchPackage(
      packageKey,
      schemaId: schemaId,
      userChoseScheme: changed,
    );
  }

  Future<void> _refreshAfterPackageSwitch(
    String key, {
    bool userChoseScheme = false,
  }) async {
    verification = [];
    if (schemeAssets.containsKey(key) || isLocalScheme(key)) {
      _manuallySelectedScheme = true;
      scheme = key;
      latestRelease = null;
      schemeRelease = null;
    }
    _invalidateSchemeUpdates();
    await _readInstalledPackages();
    await _readLocal();
    if (isMobile) {
      await _checkRecommendedKeyboardAfterSchemaSwitch(
        currentSchemaId ?? key,
        prompt: userChoseScheme,
      );
    }
    if (key == 'wanxiang') {
      wanxiang = await core.wanxiangStatus();
      await _readWanxiangGrammar();
    } else if (rimeAddons[key] case final slot? when key != 'rime_ice') {
      slot.status = await slot._readStatus();
    }
    scheduleSchemeProfileSync(
      packageKey: key,
      afterSuccessfulDeploy: !prefersLibjd,
    );
    unawaited(refreshCandidatePreview());
  }

  Future<void> _migrateStartupWorkspace() async {
    _androidStartupMigrationPending = false;
    _deferredStartupMigrationPending = false;
    await measureAppOperation(
      AppOperationName.startPackageMigration,
      () => startPackageMigration(onPending: () {
        if (!_startupInFlight) return;
        _startupStage = AppStrings.migratingPackageDirs;
        _changed();
      }),
    );
    if (_startupInFlight) {
      _startupStage = '正在读取输入方案';
      _changed();
    }
  }

  Future<void> startPackageMigration({VoidCallback? onPending}) async {
    migrationError = null;
    var migrating = false;
    try {
      migrating = await core.packageMigrationPending();
      if (migrating) {
        addOperationLogs(['[MIGRATE] ${AppStrings.migratingPackageDirs}']);
        onPending?.call();
        if (isAndroid) await android.prepareRimeData();
      }
      final warning = await core.migrateToIsolated(androidDeploy: _androidDeploy);
      if (migrating) addOperationLogs(['[MIGRATE] 方案目录迁移完成']);
      if (warning != null) {
        addonError = warning;
        addOperationLogs(['[DEPLOY ERROR] $warning']);
      }
      try {
        migrationBackupDir = await core.pendingMigrationBackupDir();
      } on UnimplementedError catch (_) {}
      _changed();
    } catch (failure) {
      final text = errorText(failure);
      _recordMigrationFailure(text);
      addOperationLogs(['[MIGRATE] $text']);
      _changed();
    }
  }

  Future<void> dismissMigrationBackupNotice() async {
    migrationBackupDir = null;
    _changed();
    try {
      await core.dismissMigrationBackupNotice();
    } catch (failure) {
      debugPrint(
        'Dismiss migration backup notice failed: ${errorText(failure)}',
      );
    }
  }

  Future<bool> retryPackageMigration() => run(() async {
    _startOperation(OperationKind.migrate, AppStrings.migratingPackageDirs);
    try {
      await startPackageMigration();
      if (!packageMigrationFailed) await _readState();
    } finally {
      operation = null;
    }
  }).then((ran) => ran && !packageMigrationFailed);

  Future<bool> repairSchemePackage(String key) {
    if (!requireRimeEngine()) return Future.value(false);
    return run(() async {
      packageError = null;
      installingSchemeKey = key;
      _invalidateSchemeUpdates();
      _startOperation(
        OperationKind.install,
        isLocalScheme(key) ? '正在修复方案…' : '正在备份并修复方案…',
      );
      try {
        if (isAndroid) await _requireStorage(redirect: true);
        final backup = await core.repairSchemePackage(
          packageKey: key,
          androidDeploy: _androidDeploy,
        );
        if (backup != null && backup.isNotEmpty) {
          addOperationLogs(['[REPAIR] 已备份异常文件至 $backup 并重新下载修复']);
          showToast('已备份异常文件并重新下载修复方案');
        } else {
          addOperationLogs(['[REPAIR] 已重新部署方案 $key']);
          showToast('已重新部署方案');
        }
        await _readState();
      } catch (failure) {
        packageError = errorText(failure);
        rethrow;
      } finally {
        installingSchemeKey = null;
        operation = null;
      }
    });
  }

  Future<bool> removeSchemePackage(String key) {
    final package = installedPackageFor(key);
    if (package == null) return Future.value(false);
    return run(() async {
      packageError = null;
      removingSchemeKey = key;
      _changed();
      _invalidateSchemeUpdates();
      try {
        final kept = await core.removeSchemePackage(
          schemeKey: key,
          androidDeploy: _androidDeploy,
        );
        addOperationLogs(
          kept.map((path) => '[KEPT] User-modified file: $path'),
        );
        _reportKeptPackageFiles(kept);
        _invalidateSchemeUpdates();
        if (package.active) {
          await _readState();
        } else {
          await _readInstalledPackages();
          unawaited(_readLibraryUsage());
        }
        if (package.active || scheme == key) {
          _manuallySelectedScheme = true;
          scheme =
              installedPackages
                  .where((package) => package.active)
                  .firstOrNull
                  ?.schemeKey ??
              (package.active
                  ? installedPackages.firstOrNull?.schemeKey
                  : null) ??
              'keytao';
          await _persistSchemeSettings(schedule: false);
          unawaited(refreshRelease());
        }
        scheduleSchemeProfileSync();
      } catch (failure) {
        packageError = errorText(failure);
        if (package.active) {
          try {
            await _readState();
          } catch (_) {}
        }
        rethrow;
      } finally {
        removingSchemeKey = null;
      }
    });
  }

  Future<bool> releasePackageCache(String key, {required bool imeJd}) =>
      run(() async {
        packageError = null;
        try {
          await core.releasePackageCache(schemeKey: key, imeJd: imeJd);
          _invalidateSchemeUpdates();
          await _readInstalledPackages();
          await refreshIsolatedPackages(notify: false);
          if (key == activeSchemeKey) {
            await _readLocal();
          }
        } catch (failure) {
          packageError = errorText(failure);
          rethrow;
        }
      });

  Future<PackageOrphanReportDto> packageOrphanReport() =>
      core.packageOrphanReport();

  Future<bool> trashPackageOrphans(
    List<PackageOrphanFileDto> files, [
    List<PackageKeptBackupDto> keptBackups = const [],
  ]) => run(() async {
    final moved = await core.trashPackageOrphans(
      files: files,
      keptBackups: keptBackups,
    );
    addOperationLogs(moved.map((path) => '[TRASH] $path'));
  });

  void _recordInstallResult(InstallResultDto result) {
    addOperationLogs(result.logs);
    const keptPrefix = '[KEPT] User-modified file: ';
    _reportKeptPackageFiles([
      for (final line in result.logs.expand((log) => log.split('\n')))
        if (line.startsWith(keptPrefix)) line.substring(keptPrefix.length),
    ]);
    addOperationLogs(
      result.verify
          .where((entry) => !entry.ok)
          .map((entry) => '[VERIFY FAIL] ${entry.path}: ${entry.note}'),
    );
  }

  void _reportKeptPackageFiles(Iterable<String> paths) {
    final files = paths.join('\n');
    if (files.isNotEmpty) packageError = '已保留您修改过的文件：\n$files';
  }

  Future<bool> deploy({int? imeActionId, String? schemeKey}) =>
      run(() => _deploy(imeActionId: imeActionId, schemeKey: schemeKey));

  Future<bool> deployActivePackage({String? schemeKey, String? dictionaryPackage, String? dictionarySchema}) =>
      run(() => _deploy(schemeKey: schemeKey, activeOnly: true, dictionaryPackage: dictionaryPackage, dictionarySchema: dictionarySchema));

  Future<void> _readInputEngineEnabled() async {
    try {
      inputEngineEnabled = await core.inputEngineEnabled();
    } catch (failure) {
      debugPrint('Input engine state refresh failed: ${errorText(failure)}');
    }
  }

  Future<bool> setInputEngineEnabled(bool enabled) => run(() async {
    inputEngineTransition = enabled;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      await core.setInputEngineEnabled(enabled: enabled);
      inputEngineEnabled = enabled;
    } catch (_) {
      await _readInputEngineEnabled();
      rethrow;
    } finally {
      inputEngineTransition = null;
      unawaited(refreshCandidatePreview());
    }
  });

  Future<void> _deploy({
    int? imeActionId,
    String? schemeKey,
    bool activeOnly = false,
    String? dictionaryPackage,
    String? dictionarySchema,
  }) async {
    _pendingCloudPackageUploads.clear();
    _packageDeployProgress.clear();
    deployingSchemeKey =
        schemeKey ??
        installedPackages
            .where((package) => package.inUse)
            .map((package) => package.schemeKey)
            .firstOrNull ??
        (activeSchemeDownloaded ? activeSchemeKey : null);
    if (_activeBuildHasChanges && deployingSchemeKey == activeSchemeKey) {
      _attemptedAutoDeployKey = activeSchemeKey;
    }
    final deployTarget = (
      dictionaryPackage ?? activeIsolatedPackageKey ?? activeSchemeKey,
      dictionarySchema ?? currentSchemaId,
    );
    _userWordsDeployTimers.remove(deployTarget)?.cancel();
    final deploying = prefersLibjd
        ? AppStrings.deployingLibjd
        : AppStrings.deployingLibrime;
    _startOperation(OperationKind.deploy, deploying);
    deploySteps.clear();
    try {
      if (dictionaryPackage == null && !activeSchemeDownloaded) {
        throw StateError(
          _localSchemaError == null
              ? AppStrings.noSchemeForDeploy
              : AppStrings.localCheckFailure(_localSchemaError!),
        );
      }
      _deployStep(deploying, DeployStepState.neutral);
      final String message;
      String? warning;
      if (isAndroid) await _requireStorage();
      Future<String> runAndroidDeployCallback({
        void Function(Map<String, dynamic> response)? onResponse,
      }) async {
        if (!isAndroid) return '';
        try {
          final response = await android.deployImeData();
          onResponse?.call(response);
          if (response['deployed'] == true) return '';
          final text = response['message'] as String?;
          return text != null && text.isNotEmpty
              ? text
              : AppStrings.deployIncomplete;
        } catch (failure) {
          return errorText(failure);
        }
      }

      if (activeOnly && imeActionId == null) {
        final result = await core.deployActivePackage(
          packageKey: dictionaryPackage,
          schemaId: dictionarySchema,
          androidDeploy: () => runAndroidDeployCallback(),
        );
        if (!result.success) throw StateError(result.message);
        message = result.message;
        warning = result.warning;
      } else if (isAndroid && !prefersLibjd) {
        Map<String, dynamic>? result;
        await core.deployAndroid(
          androidDeploy: () => runAndroidDeployCallback(
            onResponse: (response) => result = response,
          ),
        );
        message = result?['message'] as String? ?? AppStrings.deployDone;
        warning = result?['warning'] as String?;
      } else {
        final result = imeActionId == null || prefersLibjd
            ? await core.deployDefault()
            : await core.windowsRedeployImeAction(id: imeActionId);
        if (!result.success) throw StateError(result.message);
        message = result.message;
        warning = result.warning;
      }
      if (quickAddWindow) {
        local = await core.checkLocalSchema();
      } else {
        await _readState();
      }
      if ((dictionaryPackage == null || dictionaryPackage == activeSchemeKey) &&
          !prefersLibjd &&
          !hasPackageDeployProgress &&
          local?.deployed != true) {
        throw StateError(AppStrings.deployCheckFailed);
      }
      final effectiveWarning = warning?.isNotEmpty == true
          ? warning
          : local?.deployWarning;
      deployWarning = effectiveWarning;
      _deployStep(message, DeployStepState.ok);
      if (effectiveWarning != null && effectiveWarning.isNotEmpty) {
        if (!deploySteps.any((step) => step.message == effectiveWarning)) {
          _deployStep(effectiveWarning, DeployStepState.neutral);
        }
        addOperationLogs(['[WARN] $effectiveWarning']);
      }
      if (dictionaryPackage == null) {
        userWordsPendingDeploy.removeWhere(userWordsAffectActiveScheme);
      } else {
        userWordsPendingDeploy.remove(dictionaryPackage);
        if (schemeKey != null) userWordsPendingDeploy.remove(schemeKey);
      }
      addOperationLogs(['[DEPLOY] $message']);
      progress = message;
      scheduleSchemeProfileSync(
        packageKey: dictionaryPackage ?? activeSchemeKey,
        afterSuccessfulDeploy: true,
      );
    } catch (failure) {
      progress = AppStrings.deployFailed;
      _deployStep(errorText(failure), DeployStepState.failed);
      addOperationLogs(['[DEPLOY ERROR] ${errorText(failure)}']);
      rethrow;
    } finally {
      _packageDeployProgress.clear();
      deployingSchemeKey = null;
      operation = null;
    }
  }

  String? get accountName =>
      accountUser?.nickname ?? accountUser?.name ?? accountUser?.email;

  void _setAccountUser(AccountUserDto? value) {
    final previous = accountUser?.id;
    accountUser = value;
    if (previous == value?.id) return;
    aiEntitlement = null;
    aiEntitlementError = null;
    _dismissedAiQuotaNotice = null;
    _aiRefreshGeneration++;
    _cancelAiRefresh();
    _claimAiTrialCancel?.call();
    if (value != null) unawaited(refreshAiEntitlement());
    _dictionaryPullCooldown?.cancel();
    _schemeSyncDebounce?.cancel();
    _readySchemeSyncAccount = null;
    _checkingSchemeSyncAccount = null;
    _checkingSchemeSyncFuture = null;
    _checkedSchemeSyncAccounts.clear();
    pendingCloudProfile = null;
    _pendingCloudOffer = null;
    _pendingCloudProfileUpdateAt = null;
    _pendingCloudProfileAccountId = null;
    pendingCloudActiveScheme = null;
    cloudPackages = [];
    cloudUsage = null;
    cloudUsageUnsupported = false;
    _lastCloudUsageAt = null;
    _cloudUsageProbedAccountId = null;
    _authReloadTriggeredForAccountId = null;
    _cloudItems.clear();
    _accountCloudSyncPending = false;
    _accountCloudSyncPendingForce = false;
    _accountCloudSyncPendingCheckProfile = false;
    _inputMemoryError = null;
    _consentDeferredAccountId = null;
    if (previous != null) {
      _pendingCloudPackageUploads.clear();
    }
  }

  bool get _waitingForInitialAccountLoad =>
      _initializeBridge != null || _startupInFlight || _accountLoadInFlight;

  void _resolvePendingAccountLink() {
    final link = _pendingAccountLink;
    if (_disposed || link == null || _waitingForInitialAccountLoad) return;
    _pendingAccountLink = null;
    handleLuaActionUrl(link);
  }

  Future<void> _loadAccount() async {
    _accountLoadInFlight = true;
    await loadSchemeSyncState();
    try {
      _setAccountUser(await core.accountSession());
      _changed();
      await core.accountRefresh();
      await _refreshAccountProfileSilently();
    } catch (failure) {
      debugPrint('Account refresh failed: ${errorText(failure)}');
    } finally {
      try {
        await reloadAccountSession();
        _startUserDictionaryPull();
      } finally {
        _accountLoadInFlight = false;
        _resolvePendingAccountLink();
      }
    }
  }

  AiEntitlementState? _aiEntitlement;
  Object? _aiEntitlementAccountId;
  String? aiEntitlementError;
  int _aiRefreshGeneration = 0;
  Object? _aiRefreshAccountId;
  Future<void>? _aiRefreshFlight;
  VoidCallback? _aiRefreshCancel;
  AiSubscriptionEntryReason? _aiSubscriptionRequested;
  (int, AiSubscriptionEntryReason)? _dismissedAiQuotaNotice;

  AiEntitlementState? get aiEntitlement => _aiEntitlement;

  AiEntitlementState? aiEntitlementFor(Object? accountId) =>
      accountId != null && _aiEntitlementAccountId == accountId
      ? _aiEntitlement
      : null;

  set aiEntitlement(AiEntitlementState? value) {
    _aiEntitlement = value;
    _aiEntitlementAccountId = value == null ? null : accountUser?.id;
  }

  AiQuotaNotice? get aiQuotaNotice {
    if (accountUser == null) return null;
    final entitlement = aiEntitlement;
    if (entitlement == null) return null;
    return switch (entitlement.exhaustionReason) {
      AiSubscriptionEntryReason.trialExhausted => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.trialExhausted,
        title: 'AI 体验用量已用完',
        detail: '云端联想与纠错已暂停，订阅会员后可继续使用',
        actionLabel: '继续订阅',
      ),
      AiSubscriptionEntryReason.trialExpired => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.trialExpired,
        title: '3 天免费体验已结束',
        detail: '云端联想与纠错已暂停，订阅会员后可继续使用',
        actionLabel: '继续订阅',
      ),
      AiSubscriptionEntryReason.dailyQuotaExceeded => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.dailyQuotaExceeded,
        title: '今日 AI 额度已用完',
        detail: '云端联想与纠错今日已达上限，次日重置或升级额度后继续使用',
        actionLabel: '升级额度',
      ),
      AiSubscriptionEntryReason.monthlyQuotaExceeded => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.monthlyQuotaExceeded,
        title: '本月 AI 额度已用完',
        detail: '云端联想与纠错当前周期已达上限，升级或购买额度包后继续使用',
        actionLabel: '升级额度',
      ),
      AiSubscriptionEntryReason.subscriptionRequired => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.subscriptionRequired,
        title: 'AI 订阅已到期',
        detail: '云端联想与纠错已暂停，续费或购买额度包后继续使用',
        actionLabel: '前往订阅',
      ),
      AiSubscriptionEntryReason.general => null,
    };
  }

  AiQuotaNotice? get aiTransformBlockedNotice {
    if (accountUser == null) return null;
    final entitlement = aiEntitlement;
    if (entitlement == null || entitlement.canUseTransform) return null;
    if (entitlement.canClaimTrial && !entitlement.active) {
      return AiQuotaNotice(
        reason: AiSubscriptionEntryReason.general,
        title: '尚未开启 AI 用量',
        detail: '领取 ${entitlement.trialDays} 天免费试用或购买额度方案后即可使用（用完即停，不自动续费）。',
        actionLabel: '前往领取试用',
      );
    }
    return switch (entitlement.transformBlockReason) {
      AiSubscriptionEntryReason.trialExhausted => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.trialExhausted,
        title: '免费试用润色额度已用完',
        detail: '免费额度用完即停，购买额度方案后即可继续使用。',
        actionLabel: '购买方案',
      ),
      AiSubscriptionEntryReason.trialExpired => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.trialExpired,
        title: '3 天免费体验已结束',
        detail: '体验到期即停，购买额度方案后即可继续使用。',
        actionLabel: '购买方案',
      ),
      AiSubscriptionEntryReason.dailyQuotaExceeded => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.dailyQuotaExceeded,
        title: '今日润色与翻译额度已用完',
        detail: '今日额度用完即停，明日 00:00 重置，或升级/购买方案后继续使用。',
        actionLabel: '升级额度',
      ),
      AiSubscriptionEntryReason.monthlyQuotaExceeded => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.monthlyQuotaExceeded,
        title: '本月润色与翻译额度已用完',
        detail: '当月额度用完即停，升级或购买方案后即可继续使用。',
        actionLabel: '购买方案',
      ),
      AiSubscriptionEntryReason.subscriptionRequired ||
      AiSubscriptionEntryReason.general => const AiQuotaNotice(
        reason: AiSubscriptionEntryReason.subscriptionRequired,
        title: '当前无可用润色与翻译额度',
        detail: '免费或已购用量已用完/已到期，购买额度方案后即可继续使用。',
        actionLabel: '购买方案',
      ),
    };
  }

  bool get showGlobalAiQuotaBanner {
    final user = accountUser;
    final notice = aiQuotaNotice;
    if (user == null || notice == null) return false;
    return _dismissedAiQuotaNotice != (user.id, notice.reason);
  }

  void dismissGlobalAiQuotaBanner() {
    final user = accountUser;
    final notice = aiQuotaNotice;
    if (user == null || notice == null) return;
    _dismissedAiQuotaNotice = (user.id, notice.reason);
    _changed();
  }

  BillingChannel get billingChannel => BillingChannel.resolve(
    const String.fromEnvironment('KEYTAO_BILLING_CHANNEL', defaultValue: 'direct'),
    isIos: isIos,
    isAndroid: isAndroid,
  );

  late final BillingService billingService = switch (billingChannel) {
    BillingChannel.direct => DirectBillingService(this),
    BillingChannel.appStore => AppleStoreKitBillingService(this),
    BillingChannel.googlePlay => GooglePlayBillingService(this),
  };

  bool _loginRequested = false;
  String? _pendingLoginUsername;
  bool _pendingWebBillingSync = false;
  DateTime? _lastAiResumeRefreshAt;
  bool _claimingAiTrial = false;
  Future<bool>? _claimAiTrialFlight;
  VoidCallback? _claimAiTrialCancel;

  bool get pendingWebBillingSync => _pendingWebBillingSync;
  bool get claimingAiTrial => _claimingAiTrial;

  List<UnverifiedStoreOrder> unverifiedStoreOrdersFor(Object? accountId) =>
      billingService.openOrdersFor(accountId);

  bool get hasUnverifiedStoreOrders =>
      unverifiedStoreOrdersFor(accountUser?.id).isNotEmpty;

  void notifyStoreOrdersChanged() => _changed();

  void markPendingWebBillingSync() {
    _pendingWebBillingSync = true;
    _changed();
  }

  void requestAccountLogin({String? username}) {
    _loginRequested = true;
    _pendingLoginUsername = username;
    _changed();
  }

  ({String? username})? takeAccountLoginRequest() {
    if (!_loginRequested) return null;
    final username = _pendingLoginUsername;
    _loginRequested = false;
    _pendingLoginUsername = null;
    return (username: username);
  }

  void requestAiSubscription({
    AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
  }) {
    _aiSubscriptionRequested = reason;
    _changed();
  }

  AiSubscriptionEntryReason? takeAiSubscriptionRequest() {
    final requested = _aiSubscriptionRequested;
    _aiSubscriptionRequested = null;
    return requested;
  }

  void _cancelAiRefresh() {
    final cancel = _aiRefreshCancel;
    _aiRefreshCancel = null;
    _aiRefreshFlight = null;
    _aiRefreshAccountId = null;
    cancel?.call();
  }

  Future<void> _awaitLatestAiRefresh(
    Object accountId,
    Future<void> initialFlight,
  ) async {
    var flight = initialFlight;
    while (true) {
      await flight;
      if (_disposed || accountUser?.id != accountId) return;
      final latest = _aiRefreshAccountId == accountId ? _aiRefreshFlight : null;
      if (latest == null || identical(latest, flight)) return;
      flight = latest;
    }
  }

  Future<void> ensureAiEntitlementLoaded() {
    final accountId = accountUser?.id;
    if (accountId == null || _disposed || aiEntitlementFor(accountId) != null) {
      return Future<void>.value();
    }
    final active = _aiRefreshAccountId == accountId ? _aiRefreshFlight : null;
    if (active != null) {
      return _awaitLatestAiRefresh(accountId, active);
    }
    return refreshAiEntitlement();
  }

  Future<void> refreshAiEntitlement() {
    final accountId = accountUser?.id;
    if (accountId == null || _disposed) return Future<void>.value();
    final generation = ++_aiRefreshGeneration;
    final previousCancel = _aiRefreshCancel;
    final completer = Completer<void>();
    var timedOut = false;
    late final Future<void> flight;
    late final Timer timer;

    void finish() {
      timer.cancel();
      if (identical(_aiRefreshFlight, flight)) {
        _aiRefreshFlight = null;
        _aiRefreshAccountId = null;
        _aiRefreshCancel = null;
      }
      if (!completer.isCompleted) completer.complete();
    }

    timer = Timer(aiEntitlementFetchTimeout, () {
      timedOut = true;
      if (generation == _aiRefreshGeneration &&
          accountUser?.id == accountId &&
          !_disposed) {
        aiEntitlementError = '获取账号状态超时，请稍后重试。';
        finish();
        _changed();
      } else {
        finish();
      }
    });

    flight = completer.future;
    _aiRefreshAccountId = accountId;
    _aiRefreshFlight = flight;
    _aiRefreshCancel = finish;
    previousCancel?.call();

    unawaited(
      Future<String>.sync(core.fetchAiEntitlement)
          .then(AiEntitlementState.new)
          .then(
            (state) {
              timer.cancel();
              if (generation != _aiRefreshGeneration ||
                  accountUser?.id != accountId ||
                  _disposed) {
                finish();
                return;
              }
              final unchanged =
                  _aiEntitlementAccountId == accountId &&
                  _aiEntitlement != null &&
                  _jsonDeepEquals(_aiEntitlement!.data, state.data) &&
                  aiEntitlementError == null &&
                  !_pendingWebBillingSync;
              _aiEntitlement = state;
              _aiEntitlementAccountId = accountId;
              if (aiQuotaNotice == null) _dismissedAiQuotaNotice = null;
              billingService.listenForUpdates();
              aiEntitlementError = null;
              _pendingWebBillingSync = false;
              finish();
              if (!unchanged) _changed();
            },
            onError: (Object failure) {
              timer.cancel();
              if (timedOut ||
                  generation != _aiRefreshGeneration ||
                  accountUser?.id != accountId ||
                  _disposed) {
                finish();
                return;
              }
              aiEntitlementError = errorText(failure);
              finish();
              _changed();
            },
          ),
    );

    return _awaitLatestAiRefresh(accountId, flight);
  }

  Future<bool> claimAiTrial() {
    if (_claimAiTrialFlight case final active?) return active;
    final accountId = accountUser?.id;
    final limit = aiEntitlementFetchTimeout;
    final done = Completer<bool>();
    late final Future<bool> flight;
    late final Timer timer;

    void settle({bool claimed = false, Object? error, StackTrace? stack}) {
      if (done.isCompleted) return;
      timer.cancel();
      _claimingAiTrial = false;
      if (identical(_claimAiTrialFlight, flight)) {
        _claimAiTrialFlight = null;
        _claimAiTrialCancel = null;
      }
      _changed();
      error != null ? done.completeError(error, stack) : done.complete(claimed);
    }

    _claimingAiTrial = true;
    flight = done.future;
    _claimAiTrialFlight = flight;
    _claimAiTrialCancel = settle;
    timer = Timer(limit, () => settle(error: TimeoutException('开启免费试用超时，请稍后重试。', limit)));
    _changed();

    unawaited(
      Future<void>.microtask(() async {
        await core.claimAiTrial();
        if (!_disposed && accountUser?.id == accountId) {
          await refreshAiEntitlement();
        }
      }).then(
        (_) => settle(claimed: !_disposed && accountUser?.id == accountId),
        onError: (Object e, StackTrace s) => settle(error: e, stack: s),
      ),
    );
    return flight;
  }

  Future<void> redeemAiCode(String code) async {
    await core.redeemBillingCode(code: code);
    await refreshAiEntitlement();
  }

  Future<Map<String, dynamic>> createAiCheckout(String plan, String channel) async =>
      jsonDecode(await core.createBillingCheckout(planSlug: plan, channel: channel))
          as Map<String, dynamic>;

  Future<Map<String, dynamic>> queryAiOrder(String orderNo) async =>
      jsonDecode(await core.queryBillingOrder(orderNo: orderNo))
          as Map<String, dynamic>;

  Future<void> submitAiPayerNote(String orderNo, String note) =>
      core.submitBillingPayerNote(orderNo: orderNo, note: note);

  Future<void> verifyApplePurchase(String signedTransaction, String plan) =>
      core.verifyAppleIap(signedTransaction: signedTransaction, planSlug: plan);

  Future<void> verifyGooglePurchase(
    String token,
    String productId,
    String plan,
  ) => core.verifyGooglePlayPurchase(
    purchaseToken: token,
    productId: productId,
    planSlug: plan,
  );

  Future<void> _refreshAccountProfileSilently() async {
    if (accountUser == null) return;
    try {
      final refreshed = await core.accountRefreshProfile();
      if (refreshed != null) {
        _setAccountUser(refreshed);
        _changed();
      }
    } catch (failure) {
      debugPrint('Account profile refresh failed: ${errorText(failure)}');
    }
  }

  Future<void> refreshAccountProfile() async {
    await _refreshAccountProfileSilently();
  }

  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {
    try {
      final previous = accountUser?.id;
      _setAccountUser(await core.accountSession());
      final accountChanged = previous != accountUser?.id;
      if (accountChanged) {
        await _refreshSchemeSyncState(quiet: true);
        unawaited(refreshInputMemoryState());
      }
      if (_pendingDictionarySyncAccountId != accountUser?.id) {
        pendingDictionarySync = null;
        _pendingDictionarySyncAccountId = null;
      }
      _changed();
      if (accountUser != null && (checkSchemeProfile || accountChanged)) {
        await syncAccountCloud(checkProfile: checkSchemeProfile);
      }
    } catch (failure) {
      debugPrint('Account session failed: ${errorText(failure)}');
    }
  }

  String? _pkceVerifier;
  String? _pkceState;
  DateTime? _pkceStartedAt;
  bool get browserAuthPending =>
      _pkceVerifier != null &&
      _pkceState != null &&
      _pkceStartedAt != null &&
      DateTime.now().difference(_pkceStartedAt!) < const Duration(minutes: 10);

  static String _randomBase64Url(int byteLength) {
    final rng = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  Future<bool> startBrowserAuth({bool register = false}) async {
    if (loggingIn || _disposed) return false;
    accountError = null;
    accountMessage = null;
    final verifier = _randomBase64Url(32);
    final challenge = base64UrlEncode(
      sha256.convert(utf8.encode(verifier)).bytes,
    ).replaceAll('=', '');
    final state = _randomBase64Url(18);
    _pkceVerifier = verifier;
    _pkceState = state;
    _pkceStartedAt = DateTime.now();
    _changed();
    final mode = register ? 'register' : 'login';
    final url =
        '$keytaoWordPlatformUrl/auth/app-callback?challenge=$challenge&state=$state&mode=$mode';
    final opened = await open(url);
    if (!opened) {
      _pkceVerifier = null;
      _pkceState = null;
      _pkceStartedAt = null;
      accountError = '无法打开系统浏览器，请手动使用账号密码登录。';
      _changed();
    }
    return opened;
  }

  @visibleForTesting
  Future<AccountUserDto> exchangePkceCode(String code, String codeVerifier) =>
      core.accountExchangePkce(code: code, codeVerifier: codeVerifier);

  Future<bool> completeBrowserAuth({
    required String code,
    required String state,
  }) async {
    if (loggingIn || _disposed) return false;
    final expectedState = _pkceState;
    final verifier = _pkceVerifier;
    final startedAt = _pkceStartedAt;
    if (expectedState == null ||
        verifier == null ||
        startedAt == null ||
        DateTime.now().difference(startedAt) >= const Duration(minutes: 10) ||
        state != expectedState) {
      accountError = '浏览器授权状态无效或已过期，请在应用内重新点击浏览器登录。';
      _changed();
      return false;
    }
    _pkceVerifier = null;
    _pkceState = null;
    _pkceStartedAt = null;
    loggingIn = true;
    accountError = null;
    accountMessage = null;
    _changed();
    try {
      _setAccountUser(await exchangePkceCode(code, verifier));
      await _enableCloudPredictionByDefaultAfterLogin();
      pendingDictionarySync = null;
      _pendingDictionarySyncAccountId = null;
      _startUserDictionaryPull();
      await loadSchemeSyncState();
      unawaited(refreshInputMemoryState());
      unawaited(syncAccountCloud());
      showToast('已通过浏览器登录 KeyTao');
      return true;
    } catch (failure) {
      accountError = errorText(failure);
      return false;
    } finally {
      loggingIn = false;
      _changed();
    }
  }

  Future<bool> login(String name, String password) async {
    if (loggingIn) return false;
    loggingIn = true;
    accountError = null;
    accountMessage = null;
    _changed();
    try {
      _setAccountUser(await core.accountLogin(name: name, password: password));
      await _enableCloudPredictionByDefaultAfterLogin();
      pendingDictionarySync = null;
      _pendingDictionarySyncAccountId = null;
      _startUserDictionaryPull();
      await loadSchemeSyncState();
      unawaited(refreshInputMemoryState());
      unawaited(syncAccountCloud());
      return true;
    } catch (failure) {
      accountError = errorText(failure);
      return false;
    } finally {
      loggingIn = false;
      _changed();
    }
  }

  Future<void> _enableCloudPredictionByDefaultAfterLogin() async {
    if (_disposed || accountUser == null) return;
    if (isAndroid && !storageReady) return;
    try {
      final current =
          cloudPredictionSettings ?? await core.getCloudPredictionSettings();
      if (_disposed || accountUser == null) return;
      if (current.enabled) {
        cloudPredictionSettings = current;
        return;
      }
      _cloudPredictionRevision++;
      cloudPredictionSettings = await core.setCloudPredictionSettings(
        settings: CloudPredictionSettingsDto(
          enabled: true,
          composing: current.composing,
          trigger: current.trigger,
          delayMs: current.delayMs,
          digitSelect: current.digitSelect,
          contextChars: current.contextChars,
        ),
      );
      _changed();
    } catch (failure) {
      debugPrint(
        'Default-enable cloud prediction after login failed: ${errorText(failure)}',
      );
    }
  }

  Future<void> logout() async {
    _dictionarySyncDebounce?.cancel();
    _dictionaryPullTimer?.cancel();
    _schemeSyncDebounce?.cancel();
    accountError = null;
    accountMessage = null;
    try {
      await core.accountLogout();
      _setAccountUser(null);
      await _refreshSchemeSyncState(quiet: true);
      pendingDictionarySync = null;
      _pendingDictionarySyncAccountId = null;
      pendingCloudProfile = null;
      _pendingCloudOffer = null;
      _pendingCloudProfileUpdateAt = null;
      _pendingCloudProfileAccountId = null;
      _hasPendingApply = false;
      pendingCloudActiveScheme = null;
      _readySchemeSyncAccount = null;
      cloudPackages = [];
      unawaited(refreshInputMemoryState());
    } catch (failure) {
      accountError = errorText(failure);
    }
    _changed();
  }

  Map<String, dynamic> _readSchemeSyncState(
    String value, {
    bool preserveSelection = false,
  }) {
    final state = jsonDecode(value) as Map<String, dynamic>;
    followAccountSync = state['follow_account_sync'] == true;
    syncedSchemes
      ..clear()
      ..addAll((state['synced_schemes'] as List? ?? []).cast<String>());
    lastSchemeSyncAt = state['last_sync_at'] as String?;
    final seenProfile = state['last_cloud_profile'];
    _lastCloudProfile = seenProfile is Map
        ? Map<String, dynamic>.from(seenProfile)
        : null;
    _hasPendingApply = state['pending_apply'] is Map;
    _schemeProfileDirty = state['profile_dirty'] == true;
    if (state['revision'] case final num rev) {
      _schemeProfileRevision = rev.toInt();
    }
    _schemeSettings = Map<String, dynamic>.from(
      state['settings'] as Map? ?? const {},
    )
      ..remove('_ack_sync_at')
      ..remove('_ack_profile')
      ..remove('_ack_revision')
      ..remove('_ack_account')
      ..remove('_ack_kind')
      ..remove('_sync_dirty')
      ..remove('_upload_whole')
      ..remove('_device_unread')
      ..remove('_base_offer')
      ..remove('_meta_only');
    if (_schemeSettings['selected_scheme'] case final String value
        when !preserveSelection || !_manuallySelectedScheme) {
      if (value != scheme) {
        scheme = value;
        schemeRelease = null;
        latestRelease = null;
        if (_startupStarted) unawaited(refreshRelease());
      }
      _manuallySelectedScheme = true;
    }
    return state;
  }

  Future<bool> _refreshSchemeSyncState({
    bool preserveSelection = false,
    Object? expectedAccount,
    bool quiet = false,
  }) async {
    if (_disposed || _initializeBridge != null) return false;
    try {
      final state = await core.getSchemeSyncState();
      if (_disposed ||
          (expectedAccount != null && accountUser?.id != expectedAccount)) {
        return false;
      }
      _readSchemeSyncState(state, preserveSelection: preserveSelection);
      return true;
    } catch (_) {
      if (!quiet) rethrow;
      return false;
    }
  }

  Map<String, dynamic> _schemeSettings = {};

  Future<void> _loadLocalSchemeSettings({bool restoreStartupTags = false}) async {
    if (_schemeSettingsLoaded) return;
    final state = await core.getSchemeSyncState();
    if (_disposed || _schemeSettingsLoaded) return;
    _readSchemeSyncState(state, preserveSelection: true);
    // Taps before startup loaded the settings used the default filters.
    if (restoreStartupTags) _schemeLibraryModified = false;
    _restoreSchemeLibraryPreferences(_schemeSettings);
    _schemeSettingsLoaded = true;
  }

  Future<void> loadSchemeSyncState() async {
    try {
      await _refreshSchemeSyncState();
      final saveLibraryPreferences =
          !_schemeSettingsLoaded && _schemeLibraryModified;
      _schemeSettingsLoaded = true;
      _restoreSchemeLibraryPreferences(_schemeSettings);
      if (_rememberInstalledGitSchemes() || saveLibraryPreferences) {
        await _persistSchemeSettings(schedule: false);
      }
      _changed();
    } catch (failure) {
      schemeSyncError = errorText(failure);
      _changed();
    }
  }

  bool get _hasExplicitThemeChoice {
    final ui = uiSettings;
    if (ui == null) return activeThemeId != null;
    if (!ui.themeExists) return false;
    final path = ui.themePath;
    if (path == null || path.isEmpty) return activeThemeId != null;
    try {
      final file = File(path);
      return file.existsSync() &&
          RegExp(r'^themeId\s*:\s*\S', multiLine: true).hasMatch(
            file.readAsStringSync(),
          );
    } catch (_) {
      return activeThemeId != null;
    }
  }

  /// The settings to save. Before this device's own settings were read, these
  /// are the saved ones with the choices made since. While a sync that was cut
  /// off is not settled, a look or keyboard value may still be its own and not
  /// a choice made here, so these wait for the reading.
  Map<String, dynamic> _settingsToSave() {
    final now = _schemeSettingsSnapshot();
    if (_localStateReadyForSchemeSync) return now;
    return {
      ..._schemeSettings,
      for (final key in [
        'scheme_library',
        'selected_scheme',
        if (!_hasPendingApply) ...['android', 'ime_ui'],
      ])
        key: ?now[key],
      '_device_unread': true,
    };
  }

  Map<String, dynamic> _schemeSettingsSnapshot() {
    final input = androidSettings;
    final ui = uiSettings;
    final base = Map<String, dynamic>.from(_schemeSettings)
      ..remove(isMobile ? 'desktop_english_mode' : 'android');
    if (isMobile) {
      base
        ..remove('desktop_english_switch_key')
        ..remove('desktop_switcher_hotkey');
    }
    return {
      ...base,
      if (_schemeSettingsLoaded)
        'scheme_library': {
          'tags': schemeLibraryTags.map((tag) => tag.name).toList(),
          'order': schemeLibraryTagOrder.map((tag) => tag.name).toList(),
        },
      'selected_scheme': scheme,
      if (input != null)
        'android': {
          'haptics_enabled': input.hapticsEnabled,
          'haptic_intensity': input.hapticIntensity,
          'enter_key_behavior': input.enterKeyBehavior,
          'key_preview_enabled': input.keyPreviewEnabled,
          'long_press_delay_ms': input.longPressDelayMs,
          'keyboard_height_scale': input.keyboardHeightScale,
          'delete_speed': input.deleteSpeed,
          'english_mode': input.englishMode,
          'backspace_gesture_mode': input.backspaceGestureMode,
          'keyboard_height_dp': input.keyboardHeightDp,
          'candidate_bar_height_dp': input.candidateBarHeightDp,
          'swipe_threshold_dp': input.swipeThresholdDp,
          'key_sound_enabled': input.keySoundEnabled,
          'key_sound_volume': input.keySoundVolume,
          if (mobileKeySounds?.profile case final String profile
              when profile.isNotEmpty)
            'key_sound_profile': profile,
          'key_hint_visible': input.keyHintVisible,
          'mnemonic_hints_enabled': input.mnemonicHintsEnabled,
          'flick_keys_enabled': input.flickKeysEnabled,
          'number_row_enabled': input.numberRowEnabled,
          'candidate_font_scale': input.candidateFontScale,
          'double_space_period_enabled': input.doubleSpacePeriodEnabled,
          'symbol_auto_return': input.symbolAutoReturn,
          'phrases': input.phrases,
          'clipboard_history_enabled': input.clipboardHistoryEnabled,
          'clipboard_history_limit': input.clipboardHistoryLimit,
          'clipboard_suggestion_enabled': input.clipboardSuggestionEnabled,
          'clipboard_suggestion_timeout_sec':
              input.clipboardSuggestionTimeoutSec,
          'clipboard_return_after_paste': input.clipboardReturnAfterPaste,
          'clipboard_hide_sensitive': input.clipboardHideSensitive,
          'floating_portrait_enabled': input.floatingPortraitEnabled,
          'floating_portrait_scale': input.floatingPortraitScale,
          'floating_landscape_enabled': input.floatingLandscapeEnabled,
          'floating_landscape_scale': input.floatingLandscapeScale,
        },
      if (ui != null)
        'ime_ui': _imeUiSyncSnapshot(ui),
      if (!isMobile && _desktopEnglishMode != null)
        'desktop_english_mode': desktopEnglishMode.name,
      if (!isMobile) 'desktop_english_switch_key': desktopEnglishSwitchKey,
      if (!isMobile) 'desktop_switcher_hotkey': desktopSwitcherHotkey,
    };
  }

  static Map<String, dynamic> themeAdjustmentsToJson(
    ThemeAdjustmentsDto record,
  ) => {
    if (record.accentColor case final String v when v.isNotEmpty)
      'accentColor': v,
    if (record.backgroundColor case final String v when v.isNotEmpty)
      'backgroundColor': v,
    if (record.cornerRadius case final double v) 'cornerRadius': v,
    if (record.fontFamily case final String v when v.isNotEmpty) 'fontFamily': v,
    if (record.fontWeight case final String v when v.isNotEmpty) 'fontWeight': v,
    if (record.fontSize case final double v) 'fontSize': v,
    if (record.orientation case final String v when v.isNotEmpty)
      'orientation': v,
  };

  static bool _fontFamilyMatches(String raw, String family) {
    if (family.isEmpty || raw.isEmpty) return false;
    final lower = family.toLowerCase();
    return raw
        .split(',')
        .map((part) => part.trim())
        .any((part) => part.isNotEmpty && part.toLowerCase() == lower);
  }

  Map<String, dynamic> _imeUiSyncSnapshot(ImeUiSettingsDto ui) {
    final hasChoice = _hasExplicitThemeChoice;
    final id = activeThemeId;
    final hasThemeId = hasChoice && id != null && id.isNotEmpty;
    return {
      if (hasThemeId) 'theme_id': id,
      'color_scheme': ui.colorScheme.name,
      'theme_adjustments': themeAdjustmentsToJson(themeAdjustments),
      if (!isMobile) ...{
        'embedded_composition': ui.embeddedComposition,
        'hide_candidate_panel': ui.hideCandidatePanel,
        'candidate_panel_max_width': ui.candidatePanelMaxWidth,
      },
      if (isWindows) 'show_tray_mode_indicator': ui.showTrayModeIndicator,
    };
  }

  Future<Map<String, dynamic>?> _writeSchemePayload(
    FutureOr<Map<String, dynamic>?> Function() build, {
    Object? expectedAccount,
    bool schedule = false,
    bool fromCloudApply = false,
  }) {
    if (_disposed || _initializeBridge != null || fromCloudApply) {
      return Future<Map<String, dynamic>?>.value(null);
    }
    return _enqueueSchemeWrite<Map<String, dynamic>?>(() async {
      try {
        if (_disposed ||
            (expectedAccount != null && accountUser?.id != expectedAccount)) {
          return null;
        }
        final built = build();
        final payload =
            built is Future<Map<String, dynamic>?> ? await built : built;
        if (_disposed ||
            (expectedAccount != null && accountUser?.id != expectedAccount)) {
          return null;
        }
        if (payload == null) return null;
        final result = await core.setSchemeSyncPreferences(
          settingsJson: jsonEncode(payload),
        );
        if (_disposed ||
            (expectedAccount != null && accountUser?.id != expectedAccount)) {
          return null;
        }
        final decoded = _readSchemeSyncState(result);
        if (schedule) _scheduleSchemeProfileUpload();
        return decoded;
      } catch (failure) {
        if (!_disposed &&
            (expectedAccount == null || accountUser?.id == expectedAccount)) {
          schemeSyncError = errorText(failure);
        }
        return null;
      } finally {
        _changed();
      }
    });
  }

  Future<bool> _persistSchemeSettings({
    bool schedule = true,
    bool markDirty = false,
    bool fromCloudApply = false,
  }) {
    final mark = markDirty || schedule;
    return _writeSchemePayload(
      () async {
        if (!_schemeSettingsLoaded) {
          await _loadLocalSchemeSettings();
          if (!_schemeSettingsLoaded || _disposed) return null;
        }
        return {
          ..._settingsToSave(),
          if (mark) '_sync_dirty': true,
          if (accountUser?.id case final int id) '_ack_account': id,
        };
      },
      schedule: schedule,
      fromCloudApply: fromCloudApply,
    ).then((result) => result != null);
  }

  Future<Map<String, dynamic>?> _hydrateSchemeSettings(Object account) =>
      _writeSchemePayload(() async {
        if (!_schemeSettingsLoaded) await _loadLocalSchemeSettings();
        if (!_schemeSettingsLoaded ||
            !_localStateReadyForSchemeSync ||
            _disposed ||
            _applyingCloudProfile) {
          return null;
        }
        return {
          ..._schemeSettingsSnapshot(),
          if (account is int) '_ack_account': account,
        };
      }, expectedAccount: account);

  Future<bool> setFollowAccountSync(bool enabled) async {
    final result = await _schemeCloudAction(() async {
      _readSchemeSyncState(
        await _enqueueSchemeWrite(
          () => core.setSchemeSyncPreferences(followAccountSync: enabled),
        ),
      );
    }, waitForDeployment: true);
    if (!enabled) _schemeSyncDebounce?.cancel();
    if (result && !enabled) {
      pendingCloudProfile = null;
      _pendingCloudOffer = null;
      _pendingCloudProfileUpdateAt = null;
      _pendingCloudProfileAccountId = null;
      if (accountUser != null) {
        _checkedSchemeSyncAccounts.remove(accountUser!.id);
        if (_readySchemeSyncAccount == accountUser!.id) {
          _readySchemeSyncAccount = null;
        }
      }
      _changed();
    }
    if (result && enabled) {
      final account = accountUser?.id;
      if (!_disposed && account != null && accountUser?.id == account) {
        _consentDeferredAccountId = null;
        await refreshInputMemoryState();
      }
      if (!_disposed &&
          account != null &&
          accountUser?.id == account &&
          followAccountSync) {
        // The core sends nothing of memory, themes and keyboards before a
        // "yes"; the account settings do not wait for that answer.
        await syncAccountCloud();
        if (!_disposed &&
            followAccountSync &&
            accountUser?.id == account &&
            _readySchemeSyncAccount == account &&
            pendingCloudProfile == null &&
            lastSchemeSyncAt == null) {
          scheduleSchemeProfileSync();
        }
      }
    }
    return result;
  }

  Future<bool> setSchemeAccountSync(String key, bool enabled) async {
    final result = await _schemeCloudAction(() async {
      _readSchemeSyncState(
        await _enqueueSchemeWrite(
          () => core.setSchemeSyncPreferences(schemeKey: key, sync_: enabled),
        ),
      );
    }, waitForDeployment: true);
    if (result) {
      if (!enabled) _pendingCloudPackageUploads.remove(key);
      scheduleSchemeProfileSync(packageKey: enabled ? key : null);
    }
    return result;
  }

  bool _cloudIsNewerThanLastSync(String? cloudAt, String? syncedAt) {
    if (syncedAt == null || syncedAt.isEmpty || cloudAt == null || cloudAt.isEmpty) {
      return true;
    }
    if (cloudAt == syncedAt) return false;
    final parsedCloud = DateTime.tryParse(cloudAt);
    final parsedSynced = DateTime.tryParse(syncedAt);
    return parsedCloud == null ||
        parsedSynced == null ||
        parsedCloud.isAfter(parsedSynced);
  }

  bool _isHydrationOnly(
    Map<String, dynamic> prev,
    Map<String, dynamic> next,
    bool hasSeen,
  ) {
    if (!prev.keys.any((k) => k != 'scheme_library' && k != 'custom_git_schemes')) {
      return true;
    }
    if (hasSeen) return false;
    return !hasCloudProfileNews(
      offer: {'version': 1, 'packages': const [], 'settings': prev},
      local: {'version': 1, 'packages': const [], 'settings': next},
      platform: info.platform,
      knownThemeIds: _knownThemeIds,
      lastSyncAt: lastSchemeSyncAt,
    );
  }

  Future<bool> _persistSyncMeta({
    String? ackSyncAt,
    Map? ackProfile,
    int? ackRevision,
    Object? ackAccount,
    String? ackKind,
    bool markDirty = false,
    bool uploadWhole = false,
    bool schedule = false,
  }) {
    if (ackSyncAt == null &&
        ackRevision == null &&
        !markDirty &&
        !uploadWhole) {
      return Future<bool>.value(false);
    }
    return _writeSchemePayload(
      () => {
        ..._schemeSettings,
        '_meta_only': true,
        '_ack_sync_at': ?ackSyncAt,
        if (ackSyncAt != null && ackProfile != null) '_ack_profile': ackProfile,
        '_ack_revision': ?ackRevision,
        if (ackAccount is int) '_ack_account': ackAccount,
        '_ack_kind': ?ackKind,
        if (markDirty) '_sync_dirty': true,
        if (uploadWhole) '_upload_whole': true,
      },
      expectedAccount: ackAccount ?? accountUser?.id,
      schedule: schedule,
    ).then((result) => result != null);
  }

  Future<void> checkCloudProfileAfterLogin() {
    final account = accountUser?.id;
    if (_disposed ||
        account == null ||
        !_localStateReadyForSchemeSync ||
        _checkedSchemeSyncAccounts.contains(account)) {
      return Future<void>.value();
    }
    if (_checkingSchemeSyncAccount == account &&
        _checkingSchemeSyncFuture != null) {
      return _checkingSchemeSyncFuture!;
    }
    _checkingSchemeSyncAccount = account;
    late final Future<void> runCheck;
    runCheck = _runCloudProfileCheck(account).whenComplete(() {
      if (identical(_checkingSchemeSyncFuture, runCheck)) {
        _checkingSchemeSyncFuture = null;
      }
      if (_checkingSchemeSyncAccount == account &&
          _checkingSchemeSyncFuture == null) {
        _checkingSchemeSyncAccount = null;
      }
    });
    return _checkingSchemeSyncFuture = runCheck;
  }

  Future<bool> _evaluateFetchedCloudProfile({
    required Object? profile,
    Object? offer,
    required String? cloudUpdateAt,
    required Object? local,
    required String? knownSyncAt,
    required Map<String, dynamic>? seenProfile,
    required Object? account,
    bool throwOnAckFailure = false,
  }) async {
    final ackAt = cloudUpdateAt != null && cloudUpdateAt.isNotEmpty
        ? cloudUpdateAt
        : null;
    if (profile is! Map || local is! Map) {
      pendingCloudProfile = null;
      _pendingCloudOffer = null;
      _pendingCloudProfileUpdateAt = null;
      _pendingCloudProfileAccountId = null;
      return false;
    }
    final effectiveOffer = offer is Map ? offer : profile;
    final newer = _cloudIsNewerThanLastSync(cloudUpdateAt, knownSyncAt);
    if (newer &&
        hasCloudProfileNews(
          offer: effectiveOffer,
          local: local,
          platform: info.platform,
          knownThemeIds: _knownThemeIds,
          lastSyncAt: knownSyncAt,
        )) {
      pendingCloudProfile = Map<String, dynamic>.from(profile);
      _pendingCloudOffer = Map<String, dynamic>.from(effectiveOffer);
      _pendingCloudProfileUpdateAt = cloudUpdateAt;
      _pendingCloudProfileAccountId = account;
      return true;
    }
    pendingCloudProfile = null;
    _pendingCloudOffer = null;
    _pendingCloudProfileUpdateAt = null;
    _pendingCloudProfileAccountId = null;
    if (ackAt != null &&
        (newer || (seenProfile == null && ackAt == knownSyncAt))) {
      final saved = await _persistSyncMeta(
        ackSyncAt: ackAt,
        ackProfile: profile,
        ackKind: 'silent',
        ackAccount: account,
      );
      if (!saved && throwOnAckFailure) {
        throw StateError(schemeSyncError ?? '保存同步配置失败');
      }
    }
    return false;
  }

  Future<void> _runCloudProfileCheck(Object account) async {
    bool stale() => _disposed || accountUser?.id != account;
    _schemeSyncDebounce?.cancel();
    try {
      if (!await _refreshSchemeSyncState(
        expectedAccount: account,
        preserveSelection: true,
      )) {
        return;
      }
      if (stale()) return;
      if (followAccountSync) {
        final knownSyncAt = lastSchemeSyncAt;
        final seenProfile = _lastCloudProfile;
        final prevSettings = Map<String, dynamic>.from(_schemeSettings);
        await _refreshKnownThemeIds();
        if (stale()) return;
        final hydrated = await _hydrateSchemeSettings(account);
        if (hydrated == null || stale()) return;
        if (hydrated['was_dirty'] != true &&
            hydrated['profile_dirty'] == true &&
            _isHydrationOnly(prevSettings, _schemeSettings, seenProfile != null)) {
          await _persistSyncMeta(
            ackRevision: (hydrated['revision'] as num).toInt(),
            ackAccount: account,
          );
          if (stale()) return;
        }
        final envelope = jsonDecode(await core.fetchSchemeProfile()) as Map;
        if (stale()) return;
        final local = jsonDecode(await core.exportSchemeProfile());
        if (stale()) return;
        _readySchemeSyncAccount = account;
        _checkedSchemeSyncAccounts.add(account);
        await _evaluateFetchedCloudProfile(
          profile: envelope['profile'],
          offer: envelope['offer'],
          cloudUpdateAt: envelope['updateAt'] as String?,
          local: local,
          knownSyncAt: knownSyncAt,
          seenProfile: seenProfile,
          account: account,
        );
      }
      if (stale()) return;
      schemeSyncError = null;
      try {
        final packages = (jsonDecode(await core.listCloudPackages()) as List)
            .map((value) => Map<String, dynamic>.from(value as Map))
            .toList();
        if (!stale()) cloudPackages = packages;
      } catch (failure) {
        if (!stale()) schemeSyncError = errorText(failure);
      }
    } catch (failure) {
      if (!stale()) schemeSyncError = errorText(failure);
    } finally {
      if (!stale()) {
        await _refreshSchemeSyncState(expectedAccount: account, quiet: true);
        _changed();
      }
    }
    if (_checkingSchemeSyncAccount == account) {
      _checkingSchemeSyncAccount = null;
    }
    if (!stale() && pendingCloudProfile == null && _schemeProfileDirty) {
      _scheduleSchemeProfileUpload();
    }
  }

  void dismissCloudProfileOffer() {
    final dismissedProfile = pendingCloudProfile;
    final dismissedUpdateAt = _pendingCloudProfileUpdateAt;
    final account = accountUser?.id;
    final firstDecision = _lastCloudProfile == null;
    pendingCloudProfile = null;
    _pendingCloudOffer = null;
    _pendingCloudProfileUpdateAt = null;
    _pendingCloudProfileAccountId = null;
    _changed();
    // An accept that failed halfway left values of the cloud on this device.
    if (_hasPendingApply && account != null) {
      unawaited(_hydrateSchemeSettings(account));
    }
    final ack = dismissedUpdateAt != null && dismissedUpdateAt.isNotEmpty
        ? dismissedUpdateAt
        : null;
    if (dismissedProfile != null && ack != null) {
      unawaited(
        _persistSyncMeta(
          ackSyncAt: ack,
          ackProfile: dismissedProfile,
          ackKind: 'refusal',
          ackRevision: firstDecision ? _schemeProfileRevision : null,
          ackAccount: account,
        ).then((_) {
          if (!_disposed &&
              accountUser?.id == account &&
              pendingCloudProfile == null &&
              _schemeProfileDirty) {
            _scheduleSchemeProfileUpload();
          }
        }),
      );
      return;
    }
    if (_schemeProfileDirty) _scheduleSchemeProfileUpload();
  }

  void dismissCloudActiveScheme() {
    pendingCloudActiveScheme = null;
    _changed();
  }

  void scheduleSchemeProfileSync({
    String? packageKey,
    bool afterSuccessfulDeploy = false,
  }) {
    unawaited(_persistSyncMeta(markDirty: true, schedule: true));
    if (afterSuccessfulDeploy &&
        packageKey != null &&
        installedPackageFor(packageKey)?.active == true &&
        syncedSchemes.contains(packageKey)) {
      _pendingCloudPackageUploads.add(packageKey);
    }
  }

  bool get _canScheduleSchemeUpload =>
      !_disposed &&
      followAccountSync &&
      accountUser != null &&
      _readySchemeSyncAccount == accountUser?.id &&
      _checkingSchemeSyncAccount == null &&
      pendingCloudProfile == null &&
      !_applyingCloudProfile;

  void _scheduleSchemeProfileUpload() {
    _schemeSyncDebounce?.cancel();
    if (!_canScheduleSchemeUpload) return;
    _schemeSyncDebounce = Timer(const Duration(milliseconds: 800), () async {
      if (busy || schemeSyncBusy) {
        _scheduleSchemeProfileUpload();
        return;
      }
      if (!_canScheduleSchemeUpload) return;
      await _schemeCloudAction(() async {
        final account = accountUser?.id;
        bool stale() => _disposed || (account != null && accountUser?.id != account);
        await _refreshSchemeSyncState(expectedAccount: account, preserveSelection: true);
        if (stale()) return;
        final knownSyncAt = lastSchemeSyncAt;
        final envelope = jsonDecode(await core.fetchSchemeProfile()) as Map;
        if (stale()) return;
        final remoteProfile = envelope['profile'];
        final cloudUpdateAt = envelope['updateAt'] as String?;
        if (remoteProfile is Map) {
          final newer = _cloudIsNewerThanLastSync(cloudUpdateAt, knownSyncAt);
          Object? local;
          if (newer) {
            await _refreshKnownThemeIds();
            if (stale()) return;
            if (!await _persistSchemeSettings(schedule: false)) {
              throw StateError(schemeSyncError ?? '保存同步配置失败');
            }
            if (stale()) return;
            local = jsonDecode(await core.exportSchemeProfile());
            if (stale()) return;
          } else {
            local = const <String, dynamic>{};
          }
          if (await _evaluateFetchedCloudProfile(
                profile: remoteProfile,
                offer: envelope['offer'],
                cloudUpdateAt: cloudUpdateAt,
                local: local,
                knownSyncAt: knownSyncAt,
                seenProfile: _lastCloudProfile,
                account: account,
                throwOnAckFailure: true,
              ) ||
              stale()) {
            return;
          }
        }
        Object? packageFailure;
        for (final key in _pendingCloudPackageUploads.toList()) {
          final pkg = installedPackageFor(key);
          if (!syncedSchemes.contains(key) ||
              pkg?.active != true ||
              local?.deployed != true) {
            _pendingCloudPackageUploads.remove(key);
            continue;
          }
          if (pkg?.hasPackageZip != true) continue;
          try {
            await core.uploadCloudPackage(schemeKey: key);
            _pendingCloudPackageUploads.remove(key);
          } catch (failure) {
            packageFailure ??= failure;
          }
        }
        await _uploadSchemeProfile();
        if (packageFailure != null) throw packageFailure;
      });
    });
  }

  Future<bool> _schemeCloudAction(
    Future<void> Function() action, {
    bool modal = false,
    bool waitForDeployment = false,
  }) async {
    if (schemeSyncBusy) return false;
    return run(() async {
      final account = accountUser?.id;
      schemeSyncBusy = true;
      schemeSyncError = null;
      if (modal) {
        cloudTransferError = null;
        cloudTransferProgress = null;
      }
      try {
        await action();
      } catch (failure) {
        await reloadAccountSession(checkSchemeProfile: false);
        if (!_disposed &&
            (accountUser == null || accountUser?.id == account)) {
          if (modal) {
            cloudTransferError = errorText(failure);
          } else {
            schemeSyncError = errorText(failure);
          }
        }
        rethrow;
      } finally {
        schemeSyncBusy = false;
      }
    }, waitForDeployment: waitForDeployment);
  }

  Future<void> _uploadSchemeProfile() async {
    final account = accountUser?.id;
    if (!await _persistSchemeSettings(schedule: false)) {
      throw StateError(schemeSyncError ?? '保存同步配置失败');
    }
    if (account != null && accountUser?.id != account || _disposed) return;
    final envelope = jsonDecode(await core.uploadSchemeProfile()) as Map;
    if (envelope['account_changed'] == true ||
        (account != null && accountUser?.id != account) ||
        _disposed) {
      return;
    }
    await _refreshSchemeSyncState(expectedAccount: account);
    if (_schemeProfileDirty && _schemeSyncDebounce?.isActive != true) {
      _scheduleSchemeProfileUpload();
    }
  }

  Future<bool> uploadSchemeProfile() => _schemeCloudAction(() async {
    final account = accountUser?.id;
    if (!await _persistSyncMeta(uploadWhole: true, ackAccount: account)) {
      throw StateError(schemeSyncError ?? '保存同步配置失败');
    }
    if (account != null && accountUser?.id != account || _disposed) return;
    await _uploadSchemeProfile();
  }, waitForDeployment: true);

  Future<bool> fetchCloudProfile() => _schemeCloudAction(() async {
    final envelope = jsonDecode(await core.fetchSchemeProfile()) as Map;
    if (envelope['profile'] is! Map) throw StateError('云端暂无配置');
    final full = Map<String, dynamic>.from(envelope['profile'] as Map);
    pendingCloudProfile = full;
    // The whole profile: "nothing hidden" is stored as a missing list.
    _pendingCloudOffer = {
      ...full,
      'settings': {'hidden_schemes': const [], ...?full['settings'] as Map?},
    };
    _pendingCloudProfileUpdateAt = envelope['updateAt'] as String?;
    _pendingCloudProfileAccountId = accountUser?.id;
  }, waitForDeployment: true);

  Future<void> _applyCloudSettings(Map<String, dynamic> settings) async {
    if (settings['selected_scheme'] case final String value) {
      if (value != scheme) {
        scheme = value;
        schemeRelease = null;
        latestRelease = null;
        if (_startupStarted) unawaited(refreshRelease());
      }
      _manuallySelectedScheme = true;
    }
    if (isMobile && settings['android'] is Map) {
      if (isAndroid) await _requireStorage();
      final input = settings['android'] as Map;
      final patch = <String, Object>{};
      for (final key in androidDefaults.keys) {
        if (key == 'embeddedComposition') continue;
        final snakeKey = key.replaceAllMapped(
          RegExp('[A-Z]'),
          (match) => '_${match[0]!.toLowerCase()}',
        );
        if (input[snakeKey] case final Object value) patch[key] = value;
      }
      if (patch.isNotEmpty) {
        androidSettings = await core.setAndroidImeInputSettings(
          settings: patchAndroidSettings(
            await core.getAndroidImeInputSettings(),
            patch,
          ),
        );
      }
      if (input['active_keyboard'] case final String keyboardId
          when keyboardId.isNotEmpty) {
        try {
          if (await core.applySyncedKeyboard(id: keyboardId)) {
            await _refreshKeyboardsAfterCloudChange();
          }
        } catch (_) {
          // Local device may not have this keyboard ID.
        }
      }
      if (input['key_sound_profile'] case final String profile
          when profile.isNotEmpty) {
        try {
          final currentAndroid =
              androidSettings ?? await core.getAndroidImeInputSettings();
          _mobileKeySoundsRevision++;
          mobileKeySounds = await core.setMobileKeySoundSettings(
            enabled: currentAndroid.keySoundEnabled,
            volume: currentAndroid.keySoundVolume,
            profile: profile,
          );
        } catch (_) {}
      } else if (patch.isNotEmpty) {
        try {
          mobileKeySounds = await core.getMobileKeySoundSettings();
        } catch (_) {}
      }
    }
    if (settings['ime_ui'] is Map) {
      if (isAndroid) await _requireStorage();
      final ui = settings['ime_ui'] as Map;
      final incomingThemeId = ui['theme_id'] as String?;
      final hasIncomingTheme =
          incomingThemeId != null && incomingThemeId.isNotEmpty;
      final hasAdjustments = ui['theme_adjustments'] is Map;
      final adjustmentsJson = hasAdjustments
          ? jsonEncode(ui['theme_adjustments'])
          : null;
      var applyOldThemeToUnchosen = false;
      if (!hasAdjustments && hasIncomingTheme) {
        final before = await core.getImeUiSettings();
        uiSettings = before;
        await _refreshActiveThemeId();
        applyOldThemeToUnchosen = canAdoptOldProfileThemeFor(
          _imeUiSyncSnapshot(before),
          syncedAt: lastSchemeSyncAt,
        );
      }
      var appliedTheme = false;
      if (hasAdjustments || applyOldThemeToUnchosen) {
        try {
          appliedTheme = await core.applySyncedTheme(
            themeId: hasIncomingTheme ? incomingThemeId : null,
            adjustmentsJson: adjustmentsJson,
          );
          if (appliedTheme) {
            themeLibraryRevision++;
            skinRevision++;
          }
        } catch (_) {
          // Local device may not have this theme ID or may reject invalid adjustments.
        }
      }
      final current = await core.getImeUiSettings();
      if (ui['color_scheme'] case final String schemeName) {
        uiSettings = await core.setImeUiSettings(
          colorScheme: UiColorSchemeDto.values.firstWhere(
            (value) => value.name == schemeName,
            orElse: () => current.colorScheme,
          ),
          orientation: current.orientation,
          accentColor: null,
          cornerRadius: current.cornerRadius,
          backgroundColor: current.backgroundColor,
          fontSize: current.fontSize,
          changedFields: 0,
        );
      } else {
        uiSettings = current;
      }
      if (appliedTheme) {
        await _refreshActiveThemeId();
      }
      if (ui['embedded_composition'] case final bool value when !isMobile) {
        uiSettings = await core.setImeEmbeddedComposition(embedded: value);
      }
      if (ui['hide_candidate_panel'] case final bool value when !isMobile) {
        uiSettings = await core.setImeHideCandidatePanel(hide_: value);
      }
      if (ui['show_tray_mode_indicator'] case final bool value when isWindows) {
        uiSettings = await core.setImeShowTrayModeIndicator(show_: value);
      }
      if (!isMobile && ui.containsKey('candidate_panel_max_width')) {
        uiSettings = await core.setImeCandidatePanelMaxWidth(
          maxWidth: (ui['candidate_panel_max_width'] as num?)?.toDouble(),
        );
      }
    }
    if (settings['desktop_english_mode'] case final String mode
        when !isMobile) {
      desktopEnglishMode = await core.setDesktopEnglishMode(
        mode: EnglishModeDto.values.firstWhere(
          (value) => value.name == mode,
          orElse: () => desktopEnglishMode,
        ),
      );
    }
    if (settings['desktop_english_switch_key'] case final String key
        when !isMobile) {
      final saved = await core.setDesktopEnglishSwitchKey(key: key);
      desktopEnglishSwitchKey = saved.key;
      desktopSchemaEnglishSwitchKeys = saved.schemaKeys;
    }
    if (settings['desktop_switcher_hotkey'] case final String key
        when !isMobile) {
      // An AI shortcut of this computer may use the key: keep the local one,
      // the rest of the profile must still arrive.
      try {
        final saved = await core.setDesktopSwitcherHotkey(key: key);
        desktopSwitcherHotkey = saved.key;
        desktopSchemaSwitcherHotkeys = saved.schemaKeys;
      } catch (_) {}
    }
    if (!isMobile &&
        (settings.containsKey('desktop_english_switch_key') ||
            settings.containsKey('desktop_switcher_hotkey'))) {
      await _refreshDesktopAiShortcuts();
    }
    _changed();
  }

  Future<bool> applyCloudProfile() async {
    final profile = pendingCloudProfile;
    final offer = _pendingCloudOffer ?? profile;
    final cloudUpdateAt = _pendingCloudProfileUpdateAt;
    final account = _pendingCloudProfileAccountId ?? accountUser?.id;
    if (profile == null ||
        offer == null ||
        savingTheme ||
        mobileKeySoundBusy ||
        schemeSyncBusy ||
        _applyingCloudProfile) {
      return false;
    }
    if (_pendingCloudProfileAccountId != null &&
        accountUser?.id != _pendingCloudProfileAccountId) {
      pendingCloudProfile = null;
      _pendingCloudOffer = null;
      _pendingCloudProfileUpdateAt = null;
      _pendingCloudProfileAccountId = null;
      _changed();
      return false;
    }
    bool stale() => _disposed || (account != null && accountUser?.id != account);
    _applyingCloudProfile = true;
    _schemeSyncDebounce?.cancel();
    _changed();
    try {
      return await _schemeCloudAction(() async {
        while (_drainingThemeAdjustments != null ||
            _schemeSettingsWrite != null) {
          await _drainingThemeAdjustments;
          await _schemeSettingsWrite;
        }
        if (stale()) throw StateError('账号登录状态已变更');
        if (account != null) {
          final coreSession = await core.accountSession();
          if (coreSession?.id != account) {
            throw StateError('账号登录状态已变更');
          }
        }
        _cloudApplyGate = Completer<void>();
        if (!await _refreshSchemeSyncState(
          expectedAccount: account,
          preserveSelection: true,
        )) {
          throw StateError('读取同步状态失败');
        }
        final baseRevision = _schemeProfileRevision;
        final pkgPayload = <String, dynamic>{
          ...profile,
          '_offer': offer,
          '_base_revision': baseRevision,
          '_packages_only': true,
          if (cloudUpdateAt != null && cloudUpdateAt.isNotEmpty)
            '_cloud_update_at': cloudUpdateAt,
        };
        final pkgResult = jsonDecode(
          await core.applySchemeProfile(profileJson: jsonEncode(pkgPayload)),
        ) as Map;
        if (pkgResult['account_changed'] == true || stale()) {
          throw StateError('账号登录状态已变更');
        }
        final nextRevision =
            (pkgResult['revision'] as num?)?.toInt() ?? baseRevision;
        await _applyCloudSettings(
          Map<String, dynamic>.from(offer['settings'] as Map? ?? const {}),
        );
        if (stale()) throw StateError('账号登录状态已变更');
        final payload = <String, dynamic>{
          ...profile,
          '_offer': offer,
          '_base_revision': nextRevision,
          '_local_settings': _schemeSettingsSnapshot(),
          if (cloudUpdateAt != null && cloudUpdateAt.isNotEmpty)
            '_cloud_update_at': cloudUpdateAt,
        };
        final result = jsonDecode(
          await core.applySchemeProfile(profileJson: jsonEncode(payload)),
        ) as Map;
        if (result['account_changed'] == true || stale()) {
          throw StateError('账号登录状态已变更');
        }
        await _readInstalledPackages();
        final active = result['active_scheme'] as String?;
        pendingCloudActiveScheme =
            active != null && active != activeSchemeKey ? active : null;
        pendingCloudProfile = null;
        _pendingCloudOffer = null;
        _pendingCloudProfileUpdateAt = null;
        _pendingCloudProfileAccountId = null;
        _hasPendingApply = false;
        if (result['dirty'] != true) {
          _pendingCloudPackageUploads.clear();
        }
        await _refreshSchemeSyncState(
          expectedAccount: account,
          preserveSelection: true,
          quiet: true,
        );
        if (account is int && !stale()) {
          if (result['dirty'] != true) {
            final stepCRev =
                (result['revision'] as num?)?.toInt() ?? _schemeProfileRevision;
            _readSchemeSyncState(
              await core.setSchemeSyncPreferences(
                settingsJson: jsonEncode({
                  ..._schemeSettingsSnapshot(),
                  '_ack_revision': stepCRev,
                  '_ack_account': account,
                }),
              ),
              preserveSelection: true,
            );
          } else if (result['was_dirty'] == true &&
              result['concurrent_change'] != true) {
            _readSchemeSyncState(
              await core.setSchemeSyncPreferences(
                settingsJson: jsonEncode({
                  ..._schemeSettingsSnapshot(),
                  '_base_offer': offer,
                  '_ack_account': account,
                }),
              ),
              preserveSelection: true,
            );
          }
        }
      });
    } finally {
      if (stale() && accountUser != null && schemeSyncError == null) {
        error = null;
      }
      _applyingCloudProfile = false;
      final gate = _cloudApplyGate;
      _cloudApplyGate = null;
      if (gate != null && !gate.isCompleted) gate.complete();
      await _schemeSettingsWrite;
      if (!stale() && pendingCloudProfile != null) {
        await _refreshSchemeSyncState(
          expectedAccount: account,
          preserveSelection: true,
          quiet: true,
        );
      }
      _changed();
      if (!stale() && pendingCloudProfile == null && _schemeProfileDirty) {
        _scheduleSchemeProfileUpload();
      }
    }
  }

  Future<bool> refreshCloudPackages() => _schemeCloudAction(() async {
    cloudPackages = (jsonDecode(await core.listCloudPackages()) as List)
        .map((value) => Map<String, dynamic>.from(value as Map))
        .toList();
  }, waitForDeployment: true);

  Future<Map<String, dynamic>?> previewCloudPackage(String key) async {
    Map<String, dynamic>? preview;
    await _schemeCloudAction(() async {
      preview = Map<String, dynamic>.from(
        jsonDecode(await core.previewCloudPackage(schemeKey: key)) as Map,
      );
    }, modal: true, waitForDeployment: true);
    return preview;
  }

  Future<bool> uploadCloudPackage(String key, {String? expectedSha256}) =>
      _schemeCloudAction(() async {
        await core.uploadCloudPackage(
          schemeKey: key,
          expectedSha256: expectedSha256,
        );
        scheduleSchemeProfileSync();
        cloudPackages = (jsonDecode(await core.listCloudPackages()) as List)
            .map((value) => Map<String, dynamic>.from(value as Map))
            .toList();
        unawaited(refreshCloudUsage(force: true));
      }, modal: true, waitForDeployment: true);

  Future<bool> downloadCloudPackage(String id) => _schemeCloudAction(() async {
    if (!cloudPackages.any((package) => package['id'] == id)) {
      cloudPackages = (jsonDecode(await core.listCloudPackages()) as List)
          .map((value) => Map<String, dynamic>.from(value as Map))
          .toList();
    }
    final package = cloudPackages.firstWhere((package) => package['id'] == id);
    final previous = installedPackages
        .map((package) => package.schemeKey)
        .toSet();
    if (isAndroid) await _requireStorage(redirect: true);
    await core.downloadCloudPackage(id: id);
    await _readInstalledPackages();
    final key =
        installedPackages
            .where((package) => !previous.contains(package.schemeKey))
            .firstOrNull
            ?.schemeKey ??
        package['schemeKey'] as String;
    if (prefersLibjd) {
      if (!await _deferDeployForSchemaSelection(
        key,
        activateOnConfirm: true,
        convert: true,
      )) {
        await _convertSchemePackage(key);
      }
    } else if (!await _deferDeployForSchemaSelection(
      key,
      activateOnConfirm: true,
    )) {
      await _switchSchemePackage(key);
    }
    scheduleSchemeProfileSync();
  }, modal: true);

  Future<bool> deleteCloudPackage(String id) => _schemeCloudAction(() async {
    await core.deleteCloudPackage(id: id);
    cloudPackages.removeWhere((package) => package['id'] == id);
    scheduleSchemeProfileSync();
    unawaited(refreshCloudUsage(force: true));
  }, waitForDeployment: true);

  void scheduleUserDictionarySync() => _scheduleDictionarySync(pullOnly: false);

  void _scheduleDictionarySync({required bool pullOnly}) {
    _dictionarySyncDebounce?.cancel();
    if (_disposed ||
        !_foreground ||
        accountUser == null ||
        pendingDictionarySync != null) {
      return;
    }
    _dictionarySyncDebounce = Timer(const Duration(milliseconds: 800), () {
      if (_disposed ||
          !_foreground ||
          accountUser == null ||
          pendingDictionarySync != null ||
          (pullOnly && !_canPullUserDictionary)) {
        return;
      }
      if (busy || syncingDictionary) {
        _scheduleDictionarySync(pullOnly: pullOnly);
      } else {
        unawaited(syncUserDictionary(automatic: true));
      }
    });
  }

  void dismissDictionarySyncConfirmation() {
    final pending = pendingDictionarySync;
    final account = accountUser?.id;
    if (pending != null &&
        account != null &&
        _pendingDictionarySyncAccountId == account) {
      (_cancelledDictionarySyncDeletions[account] ??= {}).add(
        _dictionarySyncDeletionKey(pending),
      );
    }
    pendingDictionarySync = null;
    _pendingDictionarySyncAccountId = null;
    _changed();
  }

  String _dictionarySyncDeletionKey(UserDictionarySyncDto sync) => jsonEncode([
    for (final entries in [sync.localDeletions, sync.serverDeletions])
      (entries
          .map((entry) => jsonEncode([entry.word, entry.code, entry.remove]))
          .toSet()
          .toList()
        ..sort()),
  ]);

  Future<bool> syncUserDictionary({
    UserDictionarySyncDto? confirmedDeletions,
    bool automatic = false,
    bool blockUi = true,
  }) async {
    if (busy || syncingDictionary || accountUser == null) return false;
    final pending = pendingDictionarySync;
    if (confirmedDeletions != null &&
        (pending == null ||
            !identical(confirmedDeletions, pending) ||
            !pending.pending ||
            (pending.localDeletions.isEmpty &&
                pending.serverDeletions.isEmpty) ||
            _pendingDictionarySyncAccountId != accountUser?.id)) {
      return false;
    }
    final account = accountUser?.id;
    _dictionarySyncDebounce?.cancel();
    final blocksUi = blockUi && !automatic;
    if (blocksUi) busy = true;
    syncingDictionary = true;
    accountError = null;
    accountMessage = null;
    _changed();
    List<UserWordDto>? before;
    var synced = false;
    var syncCompleted = false;
    try {
      before = await core.listUserWords(schemeKey: 'keytao');
      final result = await core.accountSyncUserDictionary(
        confirmedDeletions: confirmedDeletions == null
            ? null
            : UserDictionaryDeletionConfirmationDto(
                localDeletions: List.of(confirmedDeletions.localDeletions),
                serverDeletions: List.of(confirmedDeletions.serverDeletions),
              ),
      );
      accountMessage = result.message;
      if (result.overlayChanged && accountUser?.id == account && userWordsAffectActiveScheme('keytao')) {
        _scheduleUserWordsDeploy();
      }
      pendingDictionarySync =
          result.pending &&
              accountUser?.id == account &&
              !(automatic &&
                  (_cancelledDictionarySyncDeletions[account]?.contains(
                        _dictionarySyncDeletionKey(result),
                      ) ??
                      false))
          ? result
          : null;
      _pendingDictionarySyncAccountId = pendingDictionarySync != null
          ? account
          : null;
      if (!result.pending) {
        userWordsRevision++;
        syncCompleted = true;
      }
      synced = true;
    } catch (failure) {
      accountError = errorText(failure);
    } finally {
      if (before != null) {
        try {
          final after = await core.listUserWords(schemeKey: 'keytao');
          if (!listEquals(before, after)) {
            if (!synced) userWordsRevision++;
            if (userWordsAffectActiveScheme('keytao')) _scheduleUserWordsDeploy();
          }
        } catch (failure) {
          accountError ??= errorText(failure);
          synced = false;
        }
      }
      await reloadAccountSession();
      syncingDictionary = false;
      if (blocksUi) busy = false;
      if (automatic &&
          synced &&
          syncCompleted &&
          !_disposed &&
          accountUser?.id == account) {
        _dictionaryPullCooldown?.cancel();
        _dictionaryPullCooldown = Timer(const Duration(seconds: 60), () {});
      }
      _changed();
    }
    return synced;
  }

  // The bridge holds its install lock while invoking this callback. Never
  // re-enter a bridge install/deploy call here, including during rollback.
  Future<String> _androidDeploy() async {
    try {
      final result = await android.deployImeData();
      if (result['deployed'] == true) {
        final warning = result['warning'] as String?;
        if (warning != null && warning.isNotEmpty) {
          deployWarning = warning;
          _deployStep(warning, DeployStepState.neutral);
          addOperationLogs(['[WARN] $warning']);
        }
        return '';
      }
      final message = result['message'] as String?;
      return message == null || message.isEmpty
          ? AppStrings.deployIncomplete
          : message;
    } catch (failure) {
      return errorText(failure);
    }
  }

  Future<bool> installAddon() => _manageAddon(true);

  Future<bool> uninstallAddon() => _manageAddon(false);

  Future<bool> _manageAddon(bool installed) => run(() async {
    _addonUpdateChecks['easy_en'] = Object();
    removingSchemeKey = installed ? null : 'easy_en';
    _startOperation(
      OperationKind.addon,
      installed ? AppStrings.installing : AppStrings.uninstall,
    );
    addonError = null;
    addonProgress = null;
    try {
      if (isAndroid) {
        await _requireStorage();
      }
      addon = installed
          ? await core.addonSchemaInstall(
              id: 'easy_en',
              androidDeploy: _androidDeploy,
            )
          : await core.addonSchemaUninstall(
              id: 'easy_en',
              androidDeploy: _androidDeploy,
            );
      if (installed) {
        addonLatestVersion = _publishedVersion(addon!.version);
      } else {
        _addonUpdateChecks.remove('easy_en');
        unawaited(_checkAddonUpdate('easy_en', addon!.version));
      }
      addOperationLogs([
        installed
            ? AppStrings.easyEnglishInstalled(addon!.version)
            : AppStrings.easyEnglishRemoved,
      ]);
      await _readLocal();
      if (isMobile) {
        androidSettings = await core.getAndroidImeInputSettings();
      } else {
        desktopEnglishMode = await core.getDesktopEnglishMode();
      }
    } catch (failure) {
      addonError = errorText(failure);
      addOperationLogs(['[ADDON ERROR] $addonError']);
      try {
        addon = await core.addonSchemaStatus(id: 'easy_en');
      } catch (_) {}
      if (addon?.installed != true) {
        _addonUpdateChecks['easy_en'] = _failedAddonUpdateCheck;
      }
      rethrow;
    } finally {
      deployingSchemeKey = null;
      removingSchemeKey = null;
      operation = null;
    }
  });

  Future<bool> manageWanxiang(bool installed) => run(() async {
    _addonUpdateChecks['wanxiang'] = Object();
    removingSchemeKey = installed ? null : 'wanxiang';
    _startOperation(
      OperationKind.wanxiang,
      installed ? AppStrings.installing : AppStrings.uninstall,
    );
    wanxiangError = null;
    wanxiangProgress = null;
    try {
      if (isAndroid) await _requireStorage();
      wanxiang = await core.manageWanxiang(
        installed: installed,
        variant: selectedWanxiangVariant,
        androidDeploy: _androidDeploy,
      );
      if (installed) {
        wanxiangLatestVersion = wanxiang!.version;
        await _finishAddonDownload('wanxiang', wanxiang!);
      }
      await _readWanxiangGrammar();
      await _readLocal();
      addOperationLogs([
        installed
            ? prefersLibjd
                  ? '[ADDON] ${AppStrings.wanxiang}已转换'
                  : wanxiang?.deployed == true
                  ? AppStrings.wanxiangInstalled
                  : '[ADDON] ${AppStrings.wanxiang}已下载'
            : AppStrings.wanxiangRemoved,
      ]);
    } catch (failure) {
      wanxiangError = errorText(failure);
      try {
        wanxiang = await core.wanxiangStatus();
        await _readWanxiangGrammar();
      } catch (_) {}
      try {
        await _readLocal();
      } catch (_) {}
      rethrow;
    } finally {
      removingSchemeKey = null;
      operation = null;
    }
  });

  core.WanxiangGrammarStatusDto _wanxiangGrammarFromOverview(
    core.GrammarModelsOverviewDto overview,
  ) {
    core.GrammarModelItemDto? item;
    for (final candidate in overview.models) {
      if (candidate.id == wanxiangHansModelId) {
        item = candidate;
        break;
      }
    }
    final enabled = <String>{
      for (final entry in overview.packageModels.entries)
        if (entry.value == wanxiangHansModelId) entry.key,
    };
    final schemas = overview.schemaModels;
    if (schemas != null) {
      for (final entry in schemas.entries) {
        if (entry.value.values.contains(wanxiangHansModelId)) {
          enabled.add(entry.key);
        }
      }
    }
    final enabledPackages = enabled.toList()..sort();
    return core.WanxiangGrammarStatusDto(
      available: overview.available,
      installed: item?.installed ?? false,
      damaged: item?.damaged,
      version: item?.version ?? '',
      size: item?.size ?? BigInt.zero,
      enabledPackages: enabledPackages,
    );
  }

  Future<void> _readWanxiangGrammar() async {
    try {
      final overview = await core.grammarModelsStatus(
        androidDeploy: _androidDeploy,
      );
      grammarModels = overview;
      wanxiangGrammar = _wanxiangGrammarFromOverview(overview);
      final errors = overview.migrationErrors;
      if (errors != null && errors.isNotEmpty) {
        wanxiangGrammarError = '模型设置等待重新部署\n${errors.join('\n')}';
      }
    } catch (failure) {
      wanxiangGrammar = null;
      wanxiangGrammarError ??= errorText(failure);
    }
  }

  Future<bool> manageWanxiangGrammar(bool installed) {
    if (installed && !requireRimeEngine()) return Future.value(false);
    return run(() async {
      managingGrammarModelId = wanxiangHansModelId;
      _startOperation(
        OperationKind.wanxiangGrammar,
        installed ? AppStrings.installing : AppStrings.uninstall,
      );
      wanxiangGrammarError = null;
      wanxiangGrammarProgress = null;
      try {
        if (!showWanxiangGrammar) {
          throw StateError(AppStrings.wanxiangGrammarUnavailable);
        }
        if (isAndroid) await _requireStorage();
        wanxiangGrammar = await core.manageWanxiangGrammar(
          installed: installed,
          androidDeploy: _androidDeploy,
        );
        try {
          grammarModels = await core.grammarModelsStatus(androidDeploy: _androidDeploy);
        } catch (_) {}
        await _readLocal();
        addOperationLogs([
          installed
              ? AppStrings.wanxiangGrammarInstalled
              : AppStrings.wanxiangGrammarRemoved,
        ]);
      } catch (failure) {
        wanxiangGrammarError = errorText(failure);
        try {
          await _readWanxiangGrammar();
          await _readLocal();
        } catch (_) {}
        rethrow;
      } finally {
        managingGrammarModelId = null;
        operation = null;
      }
    }, waitForDeployment: installed || !_modelInUse(wanxiangHansModelId));
  }

  Future<bool> manageGrammarModel(String modelId, bool installed) {
    if (modelId == wanxiangHansModelId) {
      return manageWanxiangGrammar(installed);
    }
    if (installed && !requireRimeEngine()) return Future.value(false);
    return run(() async {
      managingGrammarModelId = modelId;
      _startOperation(
        OperationKind.wanxiangGrammar,
        installed ? AppStrings.installing : AppStrings.uninstall,
      );
      wanxiangGrammarError = null;
      wanxiangGrammarProgress = null;
      try {
        if (!supportsGrammarModel(modelId)) {
          throw StateError(AppStrings.wanxiangGrammarUnavailable);
        }
        if (isAndroid) await _requireStorage();
        grammarModels = await core.manageGrammarModel(
          modelId: modelId,
          installed: installed,
          androidDeploy: _androidDeploy,
        );
        await _readLocal();
        final label = grammarModelShortName(modelId) ?? modelId;
        addOperationLogs([
          installed ? '[MODEL] $label 已安装' : '[MODEL] $label 已删除',
        ]);
      } catch (failure) {
        wanxiangGrammarError = errorText(failure);
        try {
          await _readWanxiangGrammar();
          await _readLocal();
        } catch (_) {}
        rethrow;
      } finally {
        managingGrammarModelId = null;
        operation = null;
      }
    }, waitForDeployment: installed || !_modelInUse(modelId));
  }

  Future<bool> setPackageWanxiangGrammar(String key, bool enabled) =>
      setPackageGrammarModel(key, enabled ? wanxiangHansModelId : null);

  Future<bool> setPackageGrammarModel(String key, String? modelId, {String? schemaId}) =>
      _deployModelChange(key, () => core.setPackageGrammarModel(
        packageKey: key,
        schemaId: schemaId,
        modelId: modelId,
        androidDeploy: _androidDeploy,
      ));

  Future<bool> setPackageReranker(
    String key,
    bool enabled, {
    String? schemaId,
    String? modelId,
  }) => _deployModelChange(
    key,
    () => core.setPackageReranker(
      packageKey: key,
      schemaId: schemaId,
      enabled: enabled,
      modelId: modelId,
      androidDeploy: _androidDeploy,
    ),
  );

  Future<bool> setSchemaGrammarModel(
    String key,
    String schemaId,
    String? modelId,
  ) => setPackageGrammarModel(key, modelId, schemaId: schemaId);

  Future<bool> setSchemaReranker(
    String key,
    String schemaId,
    bool enabled, {
    String? modelId,
  }) => setPackageReranker(key, enabled, schemaId: schemaId, modelId: modelId);

  Future<bool> setSchemaModelParameters(
    String key,
    String schemaId,
    String modelId,
    Map<String, int> values,
  ) => _deployModelChange(key, () => core.setSchemaModelParameters(
    packageKey: key,
    schemaId: schemaId,
    modelId: modelId,
    parameters: values,
    androidDeploy: _androidDeploy,
  ));

  Future<bool> _deployModelChange(
    String key,
    Future<core.GrammarModelsOverviewDto> Function() save,
  ) {
    if (!requireRimeEngine()) return Future.value(false);
    return run(() async {
      deployingSchemeKey = key;
      wanxiangGrammarError = null;
      wanxiangGrammarProgress = null;
      _startOperation(
        OperationKind.wanxiangGrammar,
        AppStrings.deployingLibrime,
      );
      try {
        if (isAndroid) await _requireStorage();
        final overview = await save();
        grammarModels = overview;
        wanxiangGrammar = _wanxiangGrammarFromOverview(overview);
        await _readLocal();
      } catch (failure) {
        try {
          await _readWanxiangGrammar();
          await _readLocal();
        } catch (_) {}
        wanxiangGrammarError = errorText(failure);
        rethrow;
      } finally {
        deployingSchemeKey = null;
        operation = null;
      }
    });
  }

  Future<bool> manageRimeAddon(String id, bool installed) => run(() async {
    final slot = rimeAddons[id]!;
    _addonUpdateChecks[id] = Object();
    installingSchemeKey = installed ? id : null;
    removingSchemeKey = installed ? null : id;
    _startOperation(
      slot.operation,
      installed ? AppStrings.installing : AppStrings.uninstall,
    );
    slot.error = null;
    slot.progress = null;
    try {
      if (isAndroid) await _requireStorage();
      final status = await slot._manage(
        installed: installed,
        androidDeploy: _androidDeploy,
      );
      slot.status = status;
      if (installed) {
        slot.latestVersion = _publishedVersion(status.version);
        await _finishAddonDownload(id, status);
      } else if (id == 'rime_ice') {
        _addonUpdateChecks.remove(id);
        unawaited(_checkAddonUpdate(id, status.version));
      }
      await _readLocal();
      addOperationLogs([
        !installed
            ? slot._removedMessage
            : prefersLibjd
            ? '[ADDON] ${slot.title}已转换'
            : slot.status?.deployed == true
            ? slot._installedMessage
            : '[ADDON] ${slot.title}已下载',
      ]);
    } catch (failure) {
      final message = errorText(failure);
      if (message == AppStrings.downloadCancelled) {
        progress = message;
      } else {
        slot.error = message;
      }
      try {
        slot.status = await slot._readStatus();
      } catch (_) {}
      if (id == 'rime_ice' && !slot.installed) {
        _addonUpdateChecks[id] = _failedAddonUpdateCheck;
      }
      try {
        await _readLocal();
      } catch (_) {}
      rethrow;
    } finally {
      if (id == 'rime_ice') deployingSchemeKey = null;
      installingSchemeKey = null;
      removingSchemeKey = null;
      operation = null;
    }
  });

  Future<bool> finishOnboarding({bool skipScheme = false}) => run(() async {
    if (!isMobile) await _readState();
    final ready = skipScheme
        ? systemSetupReady
        : (isMobile ? setupReady : (systemSetupReady && hasLocalScheme));
    if (!ready) throw StateError(AppStrings.finishSetupFirst);
    await core.completeOnboarding();
    onboardingCompleted = true;
  });

  Future<bool> saveAndroid(Map<String, Object> patch) => _saveAndroid(patch);

  static List<Map<String, dynamic>> _parseToolbarButtonsJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<Map<String, dynamic>> planLearningSentence(
    String text, {
    String? schemeKey,
  }) async {
    final targetScheme = schemeKey ?? activeSchemeKey;
    final raw = await core.planLearningSentence(
      schemeKey: targetScheme,
      text: text,
    );
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<Map<String, dynamic>> learningRuntimeInfo() async {
    final raw = await core.learningRuntimeInfo();
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<Map<String, dynamic>> learningProcessKey(
    int keycode, {
    String? schemaId,
    int mask = 0,
  }) async {
    final raw = await core.learningProcessKey(
      schemaId: schemaId,
      keycode: keycode,
      mask: mask,
    );
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<Map<String, dynamic>> learningResetSession({String? schemaId}) async {
    final raw = await core.learningResetSession(schemaId: schemaId);
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<void> learningCloseSession() => core.learningCloseSession();

  Future<Map<String, dynamic>> fetchLearningSentences({
    bool refresh = false,
  }) async {
    final raw = await core.fetchLearningSentences(refresh: refresh);
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<bool> saveMobileToolbarButtons(
    List<Map<String, dynamic>> buttons,
  ) async {
    if (_disposed || mobileToolbarBusy) return false;
    _mobileToolbarButtonsRevision++;
    mobileToolbarBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.setMobileToolbarButtons(
        buttonsJson: jsonEncode(buttons),
      );
      mobileToolbarButtons = _parseToolbarButtonsJson(saved);
      return true;
    } catch (failure) {
      if (!_disposed) {
        error = errorText(failure);
        showToast(error!);
      }
      return false;
    } finally {
      mobileToolbarBusy = false;
      _changed();
    }
  }

  bool get _canEditKeySounds =>
      !_disposed &&
      !mobileKeySoundBusy &&
      !busyOutsideDeployment;

  Future<bool> saveMobileKeySounds({
    required bool enabled,
    required int volume,
    required String profile,
    bool preview = false,
  }) async {
    if (!_canEditKeySounds) return false;
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      _mobileKeySoundsRevision++;
      mobileKeySounds = await core.setMobileKeySoundSettings(
        enabled: enabled,
        volume: volume.clamp(0, 100),
        profile: profile,
      );
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      await _persistSchemeSettings();
      if (preview && enabled) {
        unawaited(previewMobileKeySound(profile));
      }
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<bool> uploadCustomKeySoundToLibrary() async {
    if (_disposed || mobileKeySoundBusy) return false;
    final picked = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '按键音效音频',
          extensions: ['wav', 'mp3', 'm4a', 'caf', 'ogg'],
        ),
      ],
    );
    if (picked == null || picked.path.isEmpty || _disposed) return false;
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.addCustomKeySoundToLibrary(
        sourcePath: picked.path,
        displayName: picked.name.isNotEmpty ? picked.name : null,
      );
      if (_disposed) return false;
      mobileKeySounds = saved;
      showToast(saved.message.isNotEmpty ? saved.message : '已上传音频到音频库');
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<bool> deleteCustomKeySoundFromLibrary(String filename) async {
    if (_disposed || mobileKeySoundBusy) return false;
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.deleteCustomKeySoundFromLibrary(
        filename: filename,
      );
      if (_disposed) return false;
      mobileKeySounds = saved;
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      showToast(saved.message.isNotEmpty ? saved.message : '已删除自定义音频');
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<bool> setMobileKeySoundSlot(String slot, String selection) async {
    if (!_canEditKeySounds) return false;
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.setMobileKeySoundSlot(
        slot: slot,
        selection: selection,
      );
      if (_disposed) return false;
      mobileKeySounds = saved;
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      await _persistSchemeSettings();
      if (selection.isNotEmpty && selection != 'follow') {
        unawaited(previewMobileKeySound(selection, slot: slot));
      } else {
        unawaited(previewMobileKeySound('slot:$slot', slot: slot));
      }
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<void> previewMobileKeySound(
    String source, {
    String slot = 'standard',
  }) async {
    if (_disposed) return;
    try {
      final path = await core.resolveMobileKeySoundPreviewPath(
        source: source,
        slot: slot,
      );
      final vol = (mobileKeySounds?.volume ?? 100).clamp(0, 100) / 100.0;
      if (vol <= 0) return;
      if (isAndroid) {
        await android.previewKeySound(path ?? '', vol);
      } else if (isIos) {
        await ios.previewKeySound(path ?? '', vol);
      } else if (path != null && path.isNotEmpty) {
        if (info.platform == BridgePlatform.macOs) {
          final gain = vol.clamp(0.05, 1.0).toStringAsFixed(2);
          final res = await Process.run('afplay', ['-v', gain, path]);
          if (res.exitCode != 0 && !_disposed) {
            showToast('试听音频失败：${res.stderr.toString().trim()}');
          }
        } else if (isLinux) {
          final paVol = (vol.clamp(0.05, 1.0) * 65536).round().toString();
          ProcessResult? res;
          try {
            res = await Process.run('paplay', ['--volume=$paVol', path]);
          } catch (_) {}
          if (res == null || res.exitCode != 0) {
            try {
              res = await Process.run('ffplay', [
                '-nodisp',
                '-autoexit',
                '-loglevel',
                'quiet',
                path,
              ]);
            } catch (_) {}
          }
          if (res == null || res.exitCode != 0) {
            res = await Process.run('aplay', ['-q', path]);
          }
          if (res.exitCode != 0 && !_disposed) {
            showToast('试听音频失败（请确认已安装 PulseAudio / PipeWire 或 ALSA）');
          }
        } else if (isWindows) {
          final lower = path.toLowerCase();
          final script = lower.endsWith('.wav')
              ? r'(New-Object Media.SoundPlayer $env:KEYTAO_SOUND_FILE).PlaySync()'
              : r'Add-Type -AssemblyName presentationCore; $p = New-Object System.Windows.Media.MediaPlayer; $p.Volume = [double]$env:KEYTAO_SOUND_VOL; $p.Open([Uri]$env:KEYTAO_SOUND_FILE); Start-Sleep -Milliseconds 120; $p.Play(); $ms = if ($p.NaturalDuration.HasTimeSpan) { [Math]::Min(2000, [int]$p.NaturalDuration.TimeSpan.TotalMilliseconds + 150) } else { 600 }; Start-Sleep -Milliseconds $ms; $p.Stop(); $p.Close()';
          final res = await Process.run(
            'powershell',
            ['-NoProfile', '-NonInteractive', '-Command', script],
            environment: {
              'KEYTAO_SOUND_FILE': path,
              'KEYTAO_SOUND_VOL': vol.clamp(0.05, 1.0).toStringAsFixed(2),
            },
          );
          if (res.exitCode != 0 && !_disposed) {
            showToast('试听音频失败');
          }
        }
      } else if (!_disposed) {
        showToast('当前槽位尚未配置可试听的音频');
      }
    } catch (failure) {
      if (!_disposed) showToast('试听失败：${errorText(failure)}');
    }
  }

  Future<bool> importCustomKeySound(String slot) async {
    if (!_canEditKeySounds) return false;
    final picked = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '按键音效音频',
          extensions: ['wav', 'mp3', 'm4a', 'caf', 'ogg'],
        ),
      ],
    );
    if (picked == null || picked.path.isEmpty || !_canEditKeySounds) {
      return false;
    }
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.importCustomKeySound(
        slot: slot,
        sourcePath: picked.path,
      );
      if (_disposed) return false;
      mobileKeySounds = saved;
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      await _persistSchemeSettings();
      showToast(saved.message.isNotEmpty ? saved.message : '已导入自定义按键音效');
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<bool> clearCustomKeySound(String slot) async {
    if (!_canEditKeySounds) return false;
    _mobileKeySoundsRevision++;
    mobileKeySoundBusy = true;
    _changed();
    try {
      if (isAndroid) await _requireStorage();
      final saved = await core.clearCustomKeySound(slot: slot);
      if (_disposed) return false;
      mobileKeySounds = saved;
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      await _persistSchemeSettings();
      showToast(saved.message.isNotEmpty ? saved.message : '已清除自定义按键音效');
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      mobileKeySoundBusy = false;
      _changed();
    }
  }

  Future<bool> setKeyboardFlushBottom(bool enabled) => run(() async {
    await android.setKeyboardFlushBottom(enabled);
    ime = {...?ime, 'keyboardFlushBottom': enabled};
  }, waitForDeployment: true);

  Future<bool> _runVoiceInputAction(
    Future<void> Function() action, {
    bool androidOnly = false,
  }) async {
    if (!(androidOnly ? isAndroid : isMobile) || _disposed || voiceInputBusy) {
      return false;
    }
    _voiceInputBusy = true;
    _voiceInputRevision++;
    _changed();
    try {
      await action();
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    } finally {
      _voiceInputBusy = false;
      _changed();
    }
  }

  Future<bool> refreshVoiceInputStatus() => _runVoiceInputAction(() async {
    if (isIos) {
      await Future.wait([
        _readIosKeyboardStatus(),
        _readIosVoiceEngine(),
        () async {
          voiceInput = await ios.voiceStatus();
        }(),
      ]);
    } else {
      voiceInput = await android.voiceInputStatus();
    }
    unawaited(refreshSpeechModelStatus());
    unawaited(refreshTinyAsrStatus());
  });

  Future<bool> setVoiceInputEnabled(bool enabled) =>
      _runVoiceInputAction(() async {
        voiceInput = isIos
            ? await ios.setVoiceInputEnabled(enabled)
            : await android.setVoiceInputEnabled(enabled);
      });

  Future<bool> requestVoicePermission() => _runVoiceInputAction(() async {
    voiceInput = isIos
        ? await ios.requestVoicePermission()
        : await android.requestVoicePermission();
  });

  Future<bool> endVoiceWarmSession() => _runVoiceInputAction(() async {
    if (!isIos) return;
    voiceInput = await ios.endVoiceWarmSession();
  });

  Future<bool> setVoiceEngine(String? component) {
    if (component != 'keytao:sensevoice') {
      _selectSenseVoiceAfterDownload = false;
    }
    if (component != 'keytao:tinyasr') {
      _selectTinyAsrAfterReady = false;
    }
    return _runVoiceInputAction(() async {
      voiceInput = await android.setVoiceEngine(component);
    }, androidOnly: true);
  }

  Future<bool> setIosVoiceEngine(String engine) {
    _iosVoiceEngineRevision++;
    if (engine != 'sensevoice') {
      _selectSenseVoiceAfterDownload = false;
    }
    if (engine != 'tinyasr') {
      _selectTinyAsrAfterReady = false;
    }
    return _runVoiceInputAction(() async {
      if (!isIos) return;
      iosVoiceEngine = await core.setVoiceEngine(engine: engine);
    });
  }

  Future<void> _readIosVoiceEngine() async {
    try {
      final engine = await core.getVoiceEngine();
      if (!_disposed && (engine == 'sensevoice' || engine == 'tinyasr')) {
        iosVoiceEngine = engine;
      }
    } catch (_) {
      // Uninitialized core or test double: keep the previous value.
    }
  }

  Future<bool> openVoiceModelSettings() =>
      _runVoiceInputAction(android.openVoiceModelSettings, androidOnly: true);

  Future<void> _readLocalSpeechModel() async {
    try {
      speechModel = await core.speechModelStatus(checkRemote: false);
    } catch (_) {
      // Uninitialized core: keep the previous status.
    }
  }

  Future<void> _readLocalTinyAsr() async {
    try {
      tinyAsr = await core.tinyAsrStatus(checkRemote: false);
    } catch (_) {
      // Uninitialized core: keep the previous status.
    }
  }

  /// Loads local TinyASR state immediately, then refreshes sizes remotely.
  Future<void> loadTinyAsrStatus() async {
    if (_disposed) return;
    await _readLocalTinyAsr();
    if (!_disposed) _changed();
    unawaited(refreshTinyAsrStatus());
  }

  /// Also asks our server for TinyASR pack sizes. The answer may take long.
  Future<void> refreshTinyAsrStatus() async {
    if (_disposed) return;
    final before = tinyAsr;
    final core.TinyAsrStatusDto status;
    try {
      status = await core.tinyAsrStatus(checkRemote: true);
    } catch (_) {
      return;
    }
    if (_disposed ||
        tinyAsrMutating ||
        isDownloadingTinyAsr ||
        !identical(before, tinyAsr)) {
      return;
    }
    tinyAsr = status;
    _changed();
  }

  void requestSelectTinyAsrWhenReady({bool select = true}) {
    _selectTinyAsrAfterReady = select;
  }

  bool get _noVoiceEngineWorks {
    if (isAndroid) {
      final rawEngines = voiceInput?['engines'] as List? ?? const [];
      final hasSystem =
          rawEngines.isNotEmpty ||
          (!isSenseVoiceSelected &&
              !isTinyAsrSelected &&
              voiceInput?['recognitionAvailable'] == true);
      final senseVoiceReady =
          isSpeechModelInstalled || voiceInput?['senseVoiceInstalled'] == true;
      return !hasSystem && !senseVoiceReady && !isTinyAsrReady;
    }
    if (isIos) {
      return !isSpeechModelInstalled && !isTinyAsrReady;
    }
    if (info.platform == BridgePlatform.macOs) {
      return false;
    }
    return !isSpeechModelInstalled && !isTinyAsrReady;
  }

  Future<void> _selectTinyAsrEngine() async {
    if (_disposed) return;
    if (isAndroid) {
      voiceInput = await android.setVoiceEngine('keytao:tinyasr');
    } else if (isIos) {
      iosVoiceEngine = await core.setVoiceEngine(engine: 'tinyasr');
    } else {
      _applyDesktopVoiceSettings(
        await core.setDesktopVoiceEngine(engine: 'tinyasr'),
      );
    }
  }

  /// Also asks our server for a newer model. The answer may take long.
  Future<void> refreshSpeechModelStatus() async {
    if (_disposed) return;
    final before = speechModel;
    final core.SpeechModelStatusDto status;
    try {
      status = await core.speechModelStatus(checkRemote: true);
    } catch (_) {
      return;
    }
    // A download or removal in the meantime knows better than a late answer.
    if (_disposed || speechModelBusy || !identical(before, speechModel)) return;
    speechModel = status;
    _changed();
  }

  Future<bool> downloadSpeechModel({bool selectWhenDone = false}) async {
    if (_disposed) return false;
    if (speechModelBusy) {
      if (selectWhenDone && !_speechModelDeleting) {
        _selectSenseVoiceAfterDownload = true;
      }
      return false;
    }
    if (isDownloadingTinyAsr) return false;
    final noEngineWorked = _noVoiceEngineWorks;
    speechModelBusy = true;
    _speechModelDeleting = false;
    speechModelError = null;
    speechModelProgress = null;
    _selectSenseVoiceAfterDownload = selectWhenDone || noEngineWorked;
    _changed();
    try {
      speechModel = await core.downloadSpeechModel();
      if (isAndroid && !_disposed) {
        voiceInput = _selectSenseVoiceAfterDownload
            ? await android.setVoiceEngine('keytao:sensevoice')
            : await android.voiceInputStatus();
      } else if (isIos &&
          _selectSenseVoiceAfterDownload &&
          iosVoiceEngine != 'sensevoice' &&
          !_disposed) {
        iosVoiceEngine = await core.setVoiceEngine(engine: 'sensevoice');
      } else if (!isMobile && _selectSenseVoiceAfterDownload && !_disposed) {
        _applyDesktopVoiceSettings(
          await core.setDesktopVoiceEngine(engine: 'sensevoice'),
        );
      }
      return true;
    } catch (failure) {
      final text = errorText(failure);
      if (!text.contains('已取消')) {
        speechModelError = text;
      }
      await _readLocalSpeechModel();
      return false;
    } finally {
      speechModelBusy = false;
      speechModelProgress = null;
      _selectSenseVoiceAfterDownload = false;
      _changed();
    }
  }

  Future<bool> setTinyAsrLanguage(String id, bool enabled) async {
    if (_disposed) return false;
    if (!enabled && tinyAsrDownloadingLanguage == id) {
      await cancelSpeechModelDownload();
      return true;
    }
    core.TinyAsrLanguageDto? lang;
    for (final item in tinyAsr?.languages ?? const <core.TinyAsrLanguageDto>[]) {
      if (item.id == id) {
        lang = item;
        break;
      }
    }
    final needsDownload = enabled && !(lang?.installed ?? false);
    if (needsDownload) {
      if (speechModelBusy || isAnySpeechModelDownloading || tinyAsrMutating) {
        return false;
      }
    } else if (tinyAsrMutating) {
      return false;
    }
    final wasReady = isTinyAsrReady;
    final noEngineWorked = _noVoiceEngineWorks;
    tinyAsrError = null;
    if (needsDownload) {
      _tinyAsrDownloadingLanguage = id;
      speechModelProgress = null;
    } else {
      _tinyAsrUpdating = true;
    }
    _changed();
    try {
      tinyAsr = await core.setTinyAsrLanguage(id: id, enabled: enabled);
      if (!wasReady && isTinyAsrReady && !_disposed) {
        if (_selectTinyAsrAfterReady || (needsDownload && noEngineWorked)) {
          _selectTinyAsrAfterReady = false;
          await _selectTinyAsrEngine();
        } else if (isAndroid) {
          voiceInput = await android.voiceInputStatus();
        }
      } else if (isAndroid && !_disposed && !isTinyAsrReady && isTinyAsrSelected) {
        voiceInput = await android.voiceInputStatus();
      }
      return true;
    } catch (failure) {
      final text = errorText(failure);
      if (!text.contains('已取消')) {
        tinyAsrError = text;
      }
      await _readLocalTinyAsr();
      return false;
    } finally {
      if (needsDownload) {
        _tinyAsrDownloadingLanguage = null;
        speechModelProgress = null;
      } else {
        _tinyAsrUpdating = false;
      }
      _changed();
    }
  }

  Future<bool> setTinyAsrTraditional(bool traditional) async {
    if (_disposed || tinyAsrMutating) return false;
    _tinyAsrUpdating = true;
    tinyAsrError = null;
    _changed();
    try {
      tinyAsr = await core.setTinyAsrTraditional(traditional: traditional);
      return true;
    } catch (failure) {
      tinyAsrError = errorText(failure);
      return false;
    } finally {
      _tinyAsrUpdating = false;
      _changed();
    }
  }

  Future<bool> deleteTinyAsrPack(String pack) async {
    if (_disposed || tinyAsrMutating) return false;
    final downloadingId = tinyAsrDownloadingLanguage;
    if (downloadingId != null) {
      final downloadingPack = tinyAsr?.languages
          .where((lang) => lang.id == downloadingId)
          .map((lang) => lang.pack)
          .firstOrNull;
      if (downloadingPack == pack) return false;
    }
    _tinyAsrDeleting = true;
    tinyAsrError = null;
    _changed();
    try {
      if (isIos) {
        _voiceInputRevision++;
        voiceInput = await ios.endVoiceWarmSession();
      }
      tinyAsr = await core.deleteTinyAsrPack(pack: pack);
      return true;
    } catch (failure) {
      tinyAsrError = errorText(failure);
      return false;
    } finally {
      _tinyAsrDeleting = false;
      _changed();
    }
  }

  Future<void> cancelSpeechModelDownload() async {
    if (!canCancelSpeechModelDownload) return;
    _selectSenseVoiceAfterDownload = false;
    _selectTinyAsrAfterReady = false;
    try {
      await core.cancelSpeechModelDownload();
    } catch (_) {}
  }

  Future<bool> deleteSpeechModel() async {
    if (_disposed || speechModelBusy) return false;
    speechModelBusy = true;
    _speechModelDeleting = true;
    speechModelError = null;
    _changed();
    try {
      final wasUsingSenseVoice = isSenseVoiceSelected;
      if (isIos) {
        _voiceInputRevision++;
        voiceInput = await ios.endVoiceWarmSession();
      }
      speechModel = await core.deleteSpeechModel();
      if (isAndroid && !_disposed) {
        voiceInput = wasUsingSenseVoice
            ? await android.setVoiceEngine(null)
            : await android.voiceInputStatus();
      } else if (info.platform == BridgePlatform.macOs &&
          !_disposed &&
          wasUsingSenseVoice) {
        _applyDesktopVoiceSettings(
          await core.setDesktopVoiceEngine(engine: 'system'),
        );
      }
      return true;
    } catch (failure) {
      speechModelError = errorText(failure);
      return false;
    } finally {
      speechModelBusy = false;
      _speechModelDeleting = false;
      _changed();
    }
  }

  Future<bool> _saveAndroid(
    Map<String, Object> patch, {
    bool resetKeyboardLayout = false,
  }) => run(() async {
    if (isAndroid) await _requireStorage();
    if (isAndroid && resetKeyboardLayout) {
      await android.resetKeyboardLayout();
      ime = {...?ime, 'keyboardFlushBottom': false};
    } else if (isIos && resetKeyboardLayout) {
      await core.applyKeyboard(id: 'keytao.qwerty26');
    }
    final current = await core.getAndroidImeInputSettings();
    if (!resetKeyboardLayout && patch['englishMode'] == 'schema') {
      await _readLocal();
      if (!englishReady) throw StateError(AppStrings.englishNotReady);
    }
    androidSettings = await core.setAndroidImeInputSettings(
      settings: patchAndroidSettings(current, patch),
    );
    if (isIos || (isAndroid && storageReady)) {
      try {
        mobileKeySounds = await core.getMobileKeySoundSettings();
      } catch (_) {}
    }
    if (resetKeyboardLayout) {
      pendingRecommendedKeyboards = [];
      await _refreshKeyboardLibrary();
    }
    await _persistSchemeSettings();
    if (resetKeyboardLayout) showToast('已恢复键盘默认设置');
  }, waitForDeployment: true);

  Future<bool> saveSchemaSwitch(SchemaSwitchDto entry, int value) =>
      run(() async {
        if (isAndroid) await _requireStorage();
        ++_schemaSwitchesRequest;
        try {
          schemaSwitches = await core.setSchemaSwitch(
            schemaId: entry.schemaId,
            name: entry.name,
            value: value,
          );
          schemaSwitchError = null;
        } catch (failure) {
          schemaSwitchError = AppStrings.schemaSwitchUnavailable;
          debugPrint('Schema switch save failed: ${errorText(failure)}');
          throw StateError(schemaSwitchError!);
        }
        unawaited(refreshCandidatePreview());
      });

  Future<bool> selectSchema(String schemaId) {
    final changed = schemaId != currentSchemaId;
    if (prefersLibjd) {
      return switchPackage(
        activeSchemeKey,
        schemaId: schemaId,
        userChoseScheme: changed,
      );
    }
    return run(
      () => _selectSchema(schemaId, userChoseScheme: changed),
      switchingInput: true,
    );
  }

  Future<void> _selectSchema(
    String schemaId, {
    bool userChoseScheme = true,
  }) async {
    if (isAndroid) await _requireStorage();
    await core.selectSchema(schemaId: schemaId);
    await _readLocal();
    await _readInstalledPackages();
    if (isMobile) {
      await _checkRecommendedKeyboardAfterSchemaSwitch(
        schemaId,
        prompt: userChoseScheme,
      );
    }
    unawaited(refreshCandidatePreview());
  }

  String get _recommendationSchemaKey => currentSchemaId ?? activeSchemeKey;

  bool get currentKeyboardHasMnemonics {
    final active = keyboards.where((k) => k.current).firstOrNull;
    if (active != null) {
      return activeVariantOf(active)?.hasMnemonics ?? active.hasMnemonics;
    }
    final raw = androidSettings?.keyboardLayoutJson;
    if (raw == null || raw.isEmpty) return false;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> && decoded['hasMnemonics'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _readKeyboardLibrary(
    String schemaId, {
    int? guardRevision,
  }) async {
    final library = await core.getKeyboardLibrary();
    ActiveKeyboardStatusDto? status;
    try {
      status = await core.getActiveKeyboardStatus();
    } catch (_) {}
    final preferred = await core.getRecommendedKeyboardForSchema(
      schemaId: schemaId,
    );
    if (_disposed ||
        (guardRevision != null && guardRevision != _keyboardLibraryRevision)) {
      return;
    }
    keyboards = library;
    activeKeyboardStatus = status;
    recommendedKeyboards = resolveRecommendedKeyboards(
      library,
      schemaId,
      preferred: preferred,
    );
  }

  int _keyboardLibraryRevision = 0;

  /// Re-reads the keyboard library without acquiring [run]; the newest read
  /// wins and older results are ignored.
  Future<void> reloadKeyboardLibrary() async {
    if (_disposed) return;
    final revision = ++_keyboardLibraryRevision;
    try {
      final library = await core.getKeyboardLibrary();
      ActiveKeyboardStatusDto? status;
      try {
        status = await core.getActiveKeyboardStatus();
      } catch (_) {}
      if (_disposed || revision != _keyboardLibraryRevision) return;
      keyboards = library;
      activeKeyboardStatus = status;
      _changed();
    } catch (_) {}
  }

  Future<void> reloadInstalledPackages() async {
    if (_disposed) return;
    try {
      final packages = await core.listInstalledPackages();
      if (_disposed) return;
      installedPackages = packages;
      _changed();
    } catch (_) {}
  }

  Future<void> _refreshKeyboardLibrary({int? guardRevision}) async {
    try {
      await _readKeyboardLibrary(
        _recommendationSchemaKey,
        guardRevision: guardRevision,
      );
    } catch (failure) {
      debugPrint('Keyboard library refresh failed: ${errorText(failure)}');
    }
  }

  Future<void> _checkRecommendedKeyboardAfterSchemaSwitch(
    String schemaId, {
    bool prompt = false,
  }) async {
    try {
      await _readKeyboardLibrary(schemaId);
      final ownKeyboardActive = keyboards.any((k) => k.current && !k.builtIn);
      if (!prompt ||
          ownKeyboardActive ||
          activeKeyboardFallbackProblem != null ||
          recommendedKeyboards.any((k) => k.current)) {
        pendingRecommendedKeyboards = [];
      } else {
        pendingRecommendedKeyboards = recommendedKeyboards;
      }
      _changed();
    } catch (failure) {
      debugPrint('Recommended keyboard lookup failed: ${errorText(failure)}');
    }
  }

  void dismissRecommendedKeyboard() {
    if (pendingRecommendedKeyboards.isEmpty) return;
    pendingRecommendedKeyboards = [];
    _changed();
  }

  /// Variant currently shown on the card for [keyboard], shared between the
  /// keyboard section and the library page.
  KeyboardVariantSummaryDto? shownKeyboardVariant(KeyboardSummaryDto keyboard) {
    if (keyboard.variants.isEmpty) return null;
    if (keyboard.current) {
      _previewKeyboardVariants.remove(keyboard.id);
      return activeVariantOf(keyboard);
    }
    return variantOf(keyboard, _previewKeyboardVariants[keyboard.id]);
  }

  /// Sets the previewed variant for an inactive keyboard card.
  void setPreviewKeyboardVariant(String keyboardId, String variantId) {
    final base = keyboardBaseId(keyboardId);
    if (_previewKeyboardVariants[base] == variantId) return;
    _previewKeyboardVariants[base] = variantId;
    _changed();
  }

  void clearPreviewKeyboardVariant([String? keyboardId]) {
    if (keyboardId == null) {
      _previewKeyboardVariants.clear();
    } else {
      _previewKeyboardVariants.remove(keyboardBaseId(keyboardId));
    }
  }

  void clearHandwritingModelError() {
    if (handwritingModelError == null) return;
    handwritingModelError = null;
    _changed();
  }

  Future<void> refreshHandwritingModelStatus() async {
    if (_disposed || !supportsHandwritingModel) return;
    final before = handwritingModel;
    final core.HandwritingModelStatusDto status;
    try {
      status = await core.handwritingModelStatus();
    } catch (_) {
      return;
    }
    if (_disposed ||
        handwritingModelBusy ||
        !identical(before, handwritingModel)) {
      return;
    }
    handwritingModel = status;
    if (status.state == 'ready' || status.state == 'unsupported') {
      handwritingModelError = null;
    } else if (status.state == 'failed' &&
        status.error?.trim().isNotEmpty == true) {
      handwritingModelError = status.error;
    }
    _changed();
  }

  Future<void> openHandwritingModelDownload() async {
    if (_disposed || !supportsHandwritingModel) return;
    await refreshHandwritingModelStatus();
    if (_disposed || handwritingModelBusy) return;
    if (handwritingModel?.state != 'ready') {
      unawaited(downloadHandwritingModel());
    }
  }

  Future<bool> downloadHandwritingModel() async {
    if (_disposed || !supportsHandwritingModel || handwritingModelBusy) {
      return false;
    }
    handwritingModelBusy = true;
    handwritingModelError = null;
    handwritingModelProgress = null;
    _changed();
    try {
      final status = await core.downloadHandwritingModel();
      if (_disposed) return false;
      handwritingModel = status;
      if (status.state == 'ready') {
        handwritingModelError = null;
        return true;
      }
      if (status.state == 'failed') {
        handwritingModelError = status.error?.trim().isNotEmpty == true
            ? status.error
            : '下载失败，请重试';
      } else {
        handwritingModelError = null;
      }
      return false;
    } catch (failure) {
      if (!_disposed) {
        final text = errorText(failure);
        if (!text.contains('已取消')) {
          handwritingModelError = text;
        }
        try {
          handwritingModel = await core.handwritingModelStatus();
        } catch (_) {}
      }
      return false;
    } finally {
      handwritingModelBusy = false;
      handwritingModelProgress = null;
      _changed();
    }
  }

  Future<void> cancelHandwritingModelDownload() async {
    if (!supportsHandwritingModel || !isDownloadingHandwritingModel) return;
    try {
      await core.cancelHandwritingModelDownload();
    } catch (_) {}
  }

  bool _keyboardHasHandwritingKey(String id) {
    final base = keyboardBaseId(id);
    for (final board in keyboards) {
      if (board.id != base) continue;
      if (board.variants.isNotEmpty) {
        final chosen =
            variantOf(board, id) ??
            board.variants.where((v) => v.current).firstOrNull ??
            board.variants.first;
        if (chosen.previewLayoutJson.isNotEmpty) {
          return layoutHasHandwritingKey(chosen.previewLayoutJson);
        }
      }
      if (board.previewLayoutJson.isNotEmpty) {
        return layoutHasHandwritingKey(board.previewLayoutJson);
      }
      return board.id == 'keytao.handwriting';
    }
    return base == 'keytao.handwriting';
  }

  /// On Android and iPhone, starts downloading the handwriting model when the
  /// applied keyboard contains a writing area and the model is missing.
  Future<void> ensureHandwritingModelForKeyboard(
    String keyboardId, {
    String? layoutJson,
  }) async {
    if (_disposed || !supportsHandwritingModel) return;
    final hasHandwriting = layoutJson != null && layoutJson.isNotEmpty
        ? layoutHasHandwritingKey(layoutJson)
        : _keyboardHasHandwritingKey(keyboardId);
    if (!hasHandwriting) return;
    if (handwritingModelBusy) return;
    final core.HandwritingModelStatusDto status;
    try {
      status = await core.handwritingModelStatus();
    } catch (failure) {
      if (!_disposed) {
        handwritingModelError = errorText(failure);
        _changed();
      }
      return;
    }
    if (_disposed) return;
    handwritingModel = status;
    if (status.state == 'ready' || status.state == 'unsupported') {
      handwritingModelError = null;
      _changed();
      return;
    }
    if (status.state == 'downloading') {
      _changed();
      return;
    }
    await downloadHandwritingModel();
  }

  Future<bool> applyKeyboardProfile(String id) async {
    final applied = await run(() async {
      _keyboardLibraryRevision++;
      if (isAndroid) await _requireStorage();
      await core.applyKeyboard(id: id);
      clearPreviewKeyboardVariant(id);
      pendingRecommendedKeyboards = [];
      if (isIos || (isAndroid && storageReady)) {
        androidSettings = await core.getAndroidImeInputSettings();
      }
      await _refreshKeyboardLibrary();
    }, waitForDeployment: true);
    if (applied && supportsHandwritingModel) {
      unawaited(ensureHandwritingModelForKeyboard(id));
    }
    return applied;
  }

  Future<bool> deleteKeyboardProfile(String id) => run(() async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    await core.deleteKeyboard(id: id);
    clearPreviewKeyboardVariant(id);
    if (isIos || (isAndroid && storageReady)) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
  }, waitForDeployment: true);

  Future<KeyboardExportDto> exportKeyboardProfile(String id) =>
      core.exportKeyboard(id: id);

  Future<KeyboardImportPreviewDto> previewKeyboardImport(String text) =>
      core.previewKeyboardImport(text: text);

  Future<KeyboardImportResultDto> importKeyboardProfile(
    String text, {
    bool overwrite = false,
  }) async {
    if (_applyingCloudProfile) throw StateError('正在应用云端配置');
    _keyboardLibraryRevision++;
    final result = await core.importKeyboard(text: text, overwrite: overwrite);
    if (isIos || (isAndroid && storageReady)) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    return result;
  }

  Future<KeyboardDocumentDto> getKeyboardDocument(String id) =>
      core.getKeyboardDocument(id: id);

  Future<KeyboardSummaryDto> saveKeyboardDocument(
    String id,
    String layoutJson, {
    bool apply = true,
  }) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final saved = await core.saveKeyboardDocument(
      id: id,
      layoutJson: layoutJson,
      apply: apply,
    );
    if (saved.current && (isIos || (isAndroid && storageReady))) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    if (saved.current && supportsHandwritingModel) {
      unawaited(
        ensureHandwritingModelForKeyboard(id, layoutJson: layoutJson),
      );
    }
    return saved;
  }

  Future<KeyboardSummaryDto> duplicateKeyboardProfile(
    String id, {
    String? newName,
  }) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final dup = await core.duplicateKeyboard(id: id, newName: newName);
    await _refreshKeyboardLibrary();
    _changed();
    return dup;
  }

  Future<KeyboardSummaryDto> renameKeyboardProfile(
    String id,
    String newName,
  ) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final renamed = await core.renameKeyboard(id: id, newName: newName);
    if (renamed.current && (isIos || (isAndroid && storageReady))) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    return renamed;
  }

  Future<KeyboardVariantEditResultDto> addKeyboardVariant(
    String sourceId,
    String name, {
    String? mainVariantName,
    bool apply = false,
  }) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final result = await core.addKeyboardVariant(
      sourceId: sourceId,
      name: name,
      mainVariantName: mainVariantName,
      apply: apply,
    );
    if (result.summary.current && (isIos || (isAndroid && storageReady))) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    return result;
  }

  Future<KeyboardVariantEditResultDto> renameKeyboardVariant(
    String id,
    String newName,
  ) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final result = await core.renameKeyboardVariant(id: id, newName: newName);
    if (result.summary.current && (isIos || (isAndroid && storageReady))) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    return result;
  }

  Future<KeyboardVariantEditResultDto> deleteKeyboardVariant(String id) async {
    _keyboardLibraryRevision++;
    if (isAndroid) await _requireStorage();
    final result = await core.deleteKeyboardVariant(id: id);
    clearPreviewKeyboardVariant(id);
    clearPreviewKeyboardVariant(result.summary.id);
    if (isIos || (isAndroid && storageReady)) {
      androidSettings = await core.getAndroidImeInputSettings();
    }
    await _refreshKeyboardLibrary();
    _changed();
    return result;
  }

  Future<void> shareKeyboardFile(
    KeyboardExportDto keyboard,
  ) => themeLibraryAction(() async {
    if (isAndroid) {
      await android.shareThemeFile(keyboard.fileName, keyboard.json);
    } else if (isIos) {
      await ios.shareThemeFile(keyboard.fileName, keyboard.json);
    } else if (info.platform == BridgePlatform.macOs) {
      await const MethodChannel('ink.rea.keytao/window').invokeMethod<void>(
        'shareThemeFile',
        {'fileName': keyboard.fileName, 'json': keyboard.json},
      );
    } else {
      final location = await getSaveLocation(suggestedName: keyboard.fileName);
      if (location == null) return;
      await XFile.fromData(
        Uint8List.fromList(utf8.encode(keyboard.json)),
        mimeType: 'application/json',
        name: keyboard.fileName,
      ).saveTo(location.path);
    }
  });

  Future<bool> saveCandidatePageSize(int? size) => run(() async {
    if (isAndroid) await _requireStorage();
    candidatePageSize = await core.setCandidatePageSize(size: size);
    if (local?.installed == true && !prefersLibjd) {
      await _deploy();
    } else {
      unawaited(refreshCandidatePreview());
    }
  });

  Future<bool> saveCloudPrediction({
    bool? enabled,
    bool? composing,
    CloudPredictionTriggerDto? trigger,
    int? delayMs,
    bool? digitSelect,
  }) async {
    final current = cloudPredictionSettings;
    if (accountUser == null || current == null) return false;
    return run(() async {
      _cloudPredictionRevision++;
      cloudPredictionSettings = await core.setCloudPredictionSettings(
        settings: CloudPredictionSettingsDto(
          enabled: enabled ?? current.enabled,
          composing: composing ?? current.composing,
          trigger: trigger ?? current.trigger,
          delayMs: delayMs ?? current.delayMs,
          digitSelect: digitSelect ?? current.digitSelect,
          contextChars: current.contextChars,
        ),
      );
    });
  }

  InputMemoryStateDto _sanitizeInputMemoryState(InputMemoryStateDto state) {
    final err = state.error;
    if (err == null || !isCloudUsageNotFoundError(err)) return state;
    return InputMemoryStateDto(
      enabled: state.enabled,
      localCount: state.localCount,
      cloudCount: state.cloudCount,
      lastSyncedAt: state.lastSyncedAt,
      consent: state.consent,
      otherAccount: state.otherAccount,
      syncing: state.syncing,
      error: null,
      reminder: state.reminder,
    );
  }

  void _applyInputMemoryState(InputMemoryStateDto state) {
    inputMemoryState = _sanitizeInputMemoryState(state);
    _inputMemoryError = null;
    // The core has signed out: every answer of it can bring this news.
    if (state.consent == 'none' && accountUser != null) {
      unawaited(_reloadSignedOutAccount(accountUser!.id));
    }
  }

  Future<void> _reloadSignedOutAccount(Object accountId) async {
    if (_disposed ||
        accountUser?.id != accountId ||
        _authReloadInFlight ||
        _authReloadTriggeredForAccountId == accountId) {
      return;
    }
    _authReloadInFlight = true;
    _authReloadTriggeredForAccountId = accountId;
    try {
      await reloadAccountSession(checkSchemeProfile: false);
    } finally {
      _authReloadInFlight = false;
    }
  }

  Future<void> refreshInputMemoryState() async {
    if (_disposed || _initializeBridge != null || (isAndroid && !storageReady)) {
      return;
    }
    final rev = _inputMemoryRevision;
    try {
      final state = await core.getInputMemoryState();
      if (_disposed || _inputMemoryRevision != rev) return;
      _applyInputMemoryState(state);
      _changed();
    } catch (failure) {
      debugPrint('Refresh input memory state failed: ${errorText(failure)}');
    }
  }

  Future<bool> setInputMemoryEnabled(bool enabled) async {
    if (_disposed || _initializeBridge != null || (isAndroid && !storageReady)) {
      return false;
    }
    final rev = ++_inputMemoryRevision;
    inputMemoryMutating = true;
    _inputMemoryError = null;
    _changed();
    try {
      final state = await core.setInputMemoryEnabled(enabled: enabled);
      if (!_disposed && _inputMemoryRevision == rev) {
        _applyInputMemoryState(state);
        if (enabled &&
            accountUser != null &&
            followAccountSync &&
            state.consent == 'yes') {
          unawaited(syncAccountCloud());
        }
      }
      return true;
    } catch (failure) {
      if (!_disposed) _inputMemoryError = errorText(failure);
      return false;
    } finally {
      inputMemoryMutating = false;
      if (!_disposed) _changed();
    }
  }

  Future<bool> clearInputMemory() async {
    if (_disposed || _initializeBridge != null || (isAndroid && !storageReady)) {
      return false;
    }
    final rev = ++_inputMemoryRevision;
    inputMemoryMutating = true;
    _inputMemoryError = null;
    _changed();
    try {
      final state = await core.clearInputMemory();
      if (!_disposed && _inputMemoryRevision == rev) {
        _applyInputMemoryState(state);
      }
      return true;
    } catch (failure) {
      if (!_disposed) _inputMemoryError = errorText(failure);
      return false;
    } finally {
      inputMemoryMutating = false;
      if (!_disposed) _changed();
    }
  }

  Future<bool> answerCloudConsent(bool allow) async {
    if (_disposed || _initializeBridge != null || (isAndroid && !storageReady)) {
      return false;
    }
    final rev = ++_inputMemoryRevision;
    inputMemoryMutating = true;
    _inputMemoryError = null;
    _consentDeferredAccountId = null;
    _changed();
    try {
      final state = await core.answerCloudConsent(allow: allow);
      if (!_disposed && _inputMemoryRevision == rev) {
        _applyInputMemoryState(state);
      }
      if (allow && accountUser != null && followAccountSync) {
        unawaited(syncAccountCloud(force: true));
      }
      return true;
    } catch (failure) {
      if (!_disposed) _inputMemoryError = errorText(failure);
      return false;
    } finally {
      inputMemoryMutating = false;
      if (!_disposed) _changed();
    }
  }

  Future<bool> enableInputMemorySync() async {
    if (accountUser == null) return false;
    if (!followAccountSync) {
      final ok = await setFollowAccountSync(true);
      if (!ok) return false;
    }
    if (inputMemoryState?.consent != 'yes') {
      return answerCloudConsent(true);
    }
    unawaited(syncAccountCloud(force: true));
    return true;
  }

  /// Single ordered coordinator for every account cloud sync moment:
  /// own themes and keyboards -> settings profile -> input memory.
  /// Never runs two syncs at once; a second start while running remembers at
  /// most one follow-up run instead of a queue. A failure in one step never
  /// stops the next, and an account change or sign-out drops the rest of the
  /// active run.
  Future<void> syncAccountCloud({
    bool force = false,
    bool checkProfile = true,
  }) {
    if (_disposed || _initializeBridge != null || accountUser == null) {
      return Future<void>.value();
    }
    if (_accountCloudSyncInFlight) {
      _accountCloudSyncPending = true;
      if (force) _accountCloudSyncPendingForce = true;
      if (checkProfile) _accountCloudSyncPendingCheckProfile = true;
      return _accountCloudSyncFlight!;
    }
    final flight = _runAccountCloudSyncLoop(
      force: force,
      checkProfile: checkProfile,
    );
    _accountCloudSyncFlight = flight;
    return flight;
  }

  Future<void> _runAccountCloudSyncLoop({
    required bool force,
    required bool checkProfile,
  }) async {
    _accountCloudSyncInFlight = true;
    var nextForce = force;
    var nextCheckProfile = checkProfile;
    try {
      while (!_disposed) {
        final account = accountUser?.id;
        if (account == null) break;
        await _runAccountCloudSyncOnce(
          account: account,
          force: nextForce,
          checkProfile: nextCheckProfile,
        );
        if (_disposed || !_accountCloudSyncPending) break;
        nextForce = _accountCloudSyncPendingForce;
        nextCheckProfile = _accountCloudSyncPendingCheckProfile;
        _accountCloudSyncPending = false;
        _accountCloudSyncPendingForce = false;
        _accountCloudSyncPendingCheckProfile = false;
      }
    } finally {
      _accountCloudSyncInFlight = false;
      _accountCloudSyncPending = false;
      _accountCloudSyncPendingForce = false;
      _accountCloudSyncPendingCheckProfile = false;
      _accountCloudSyncFlight = null;
    }
  }

  Future<void> _runAccountCloudSyncOnce({
    required Object account,
    required bool force,
    required bool checkProfile,
  }) async {
    bool stale() => _disposed || accountUser?.id != account;

    if (stale()) return;
    await _syncCloudItemsStep(account: account, force: force);

    if (stale()) return;
    if (checkProfile) {
      if (force && pendingCloudProfile == null) {
        _checkedSchemeSyncAccounts.remove(account);
      }
      try {
        await checkCloudProfileAfterLogin();
      } catch (failure) {
        debugPrint('Check cloud profile failed: ${errorText(failure)}');
      }
    }

    if (stale()) return;
    await _syncInputMemoryStep(account: account, force: force);
  }

  void _applyCloudItemsList(List<CloudItemDto> items) {
    _cloudItems['theme'] = [
      for (final item in items)
        if (item.kind == 'theme') item,
    ];
    _cloudItems['keyboard'] = [
      for (final item in items)
        if (item.kind == 'keyboard') item,
    ];
  }

  Future<void> _refreshThemesAfterCloudChange() async {
    if (_disposed || (isAndroid && !storageReady)) return;
    try {
      uiSettings = await core.getImeUiSettings();
    } catch (_) {}
    if (_disposed) return;
    await _refreshActiveThemeId();
    if (_disposed) return;
    themeLibraryRevision++;
    skinRevision++;
    _changed();
  }

  Future<void> _refreshKeyboardsAfterCloudChange() async {
    if (_disposed || (isAndroid && !storageReady)) return;
    await _refreshKeyboardLibrary();
    if (_disposed) return;
    if (isIos || (isAndroid && storageReady)) {
      try {
        androidSettings = await core.getAndroidImeInputSettings();
      } catch (_) {}
    }
    if (!_disposed) _changed();
  }

  Future<void> _syncInputMemoryStep({
    required Object account,
    required bool force,
  }) async {
    if (_disposed ||
        _initializeBridge != null ||
        accountUser?.id != account ||
        (isAndroid && !storageReady)) {
      return;
    }
    final rev = _inputMemoryRevision;
    _inputMemorySyncing = true;
    if (force) _inputMemoryError = null;
    _changed();
    try {
      final state = await core.syncInputMemory(force: force);
      if (!_disposed &&
          accountUser?.id == account &&
          _inputMemoryRevision == rev) {
        _applyInputMemoryState(state);
      }
    } catch (failure) {
      if (!_disposed && accountUser?.id == account) {
        if (isCloudUsageNotFoundError(failure)) {
          // Old server without input-memory routes: keep quiet.
        } else if (isCloudAuthError(failure)) {
          await _reloadSignedOutAccount(account);
        } else if (force) {
          _inputMemoryError = errorText(failure);
        } else {
          debugPrint('Sync input memory failed: ${errorText(failure)}');
        }
      }
    } finally {
      _inputMemorySyncing = false;
      if (!_disposed) _changed();
    }
  }

  Future<void> dismissInputMemoryReminder(int step) async {
    if (_disposed || _initializeBridge != null || (isAndroid && !storageReady)) {
      return;
    }
    final rev = ++_inputMemoryRevision;
    final current = inputMemoryState;
    if (current != null && current.reminder == step) {
      inputMemoryState = InputMemoryStateDto(
        enabled: current.enabled,
        localCount: current.localCount,
        cloudCount: current.cloudCount,
        lastSyncedAt: current.lastSyncedAt,
        consent: current.consent,
        otherAccount: current.otherAccount,
        syncing: current.syncing,
        error: current.error,
        reminder: null,
      );
      _changed();
    }
    try {
      final state = await core.dismissInputMemoryReminder(step: step);
      if (!_disposed && _inputMemoryRevision == rev) {
        _applyInputMemoryState(state);
        _changed();
      }
    } catch (failure) {
      debugPrint('Dismiss input memory reminder failed: ${errorText(failure)}');
    }
  }

  Future<void> refreshCloudUsage({
    bool force = false,
    Duration maxAge = _cloudUsageCooldown,
  }) {
    if (_disposed ||
        _initializeBridge != null ||
        accountUser == null ||
        cloudUsageUnsupported) {
      return Future<void>.value();
    }
    if (cloudUsageLoading && _cloudUsageFlight != null) {
      return _cloudUsageFlight!;
    }
    final accountId = accountUser!.id;
    final lastAt = _lastCloudUsageAt;
    if (!force &&
        lastAt != null &&
        cloudUsageClock().difference(lastAt) < maxAge) {
      return Future<void>.value();
    }
    final flight = _runRefreshCloudUsage(accountId);
    _cloudUsageFlight = flight;
    return flight;
  }

  Future<void> _runRefreshCloudUsage(Object accountId) async {
    cloudUsageLoading = true;
    try {
      final usage = await core.getCloudUsage();
      if (!_disposed && accountUser?.id == accountId) {
        cloudUsage = usage;
        cloudUsageUnsupported = false;
        _lastCloudUsageAt = cloudUsageClock();
        _cloudUsageProbedAccountId = accountId;
      }
    } catch (failure) {
      if (!_disposed && accountUser?.id == accountId) {
        if (isCloudUsageNotFoundError(failure)) {
          cloudUsage = null;
          cloudUsageUnsupported = true;
          _lastCloudUsageAt = cloudUsageClock();
          _cloudUsageProbedAccountId = accountId;
        } else if (isCloudAuthError(failure)) {
          await _reloadSignedOutAccount(accountId);
        } else {
          debugPrint('Refresh cloud usage failed: ${errorText(failure)}');
        }
      }
    } finally {
      cloudUsageLoading = false;
      _cloudUsageFlight = null;
      if (!_disposed) _changed();
    }
  }

  Future<List<CloudItemDto>> loadCloudItems(String kind) async {
    final account = accountUser?.id;
    try {
      final items = await core.listCloudItems(kind: kind);
      if (!_disposed) {
        _cloudItems[kind] = items;
        _changed();
      }
      return items;
    } catch (failure) {
      if (account != null && isCloudAuthError(failure)) {
        unawaited(_reloadSignedOutAccount(account));
      }
      rethrow;
    }
  }

  Future<CloudItemDto> setCloudItemSynced(
    String kind,
    String key,
    bool synced,
  ) async {
    final account = accountUser?.id;
    final beforeList = _cloudItems[kind];
    final beforeKeys = {
      for (final item in beforeList ?? const <CloudItemDto>[]) item.key,
    };
    final beforeItem = beforeList?.where((item) => item.key == key).firstOrNull;
    final CloudItemDto updated;
    try {
      updated = await core.setCloudItemSynced(
        kind: kind,
        key: key,
        synced: synced,
      );
    } catch (failure) {
      if (account != null && isCloudAuthError(failure)) {
        unawaited(_reloadSignedOutAccount(account));
      }
      rethrow;
    }
    if (_disposed || accountUser?.id != account) return updated;
    if (synced) {
      List<CloudItemDto>? reloaded;
      try {
        reloaded = await core.listCloudItems(kind: kind);
      } catch (_) {}
      if (_disposed || accountUser?.id != account) return updated;
      if (reloaded != null) {
        _cloudItems[kind] = reloaded;
      } else if (beforeList != null) {
        _cloudItems[kind] = [
          for (final item in beforeList) item.key == key ? updated : item,
        ];
      }
      final movedConflict =
          reloaded != null &&
          beforeList != null &&
          reloaded.any((item) => !beforeKeys.contains(item.key));
      final broughtDown =
          (beforeItem == null && updated.local) ||
          (beforeItem != null && !beforeItem.local && updated.local);
      final replacedLocal =
          beforeItem != null &&
          beforeItem.local &&
          beforeItem.cloud &&
          (beforeItem.name != updated.name ||
              beforeItem.size != updated.size ||
              beforeItem.hasImage != updated.hasImage);
      if (movedConflict || broughtDown || replacedLocal) {
        if (kind == 'theme') {
          await _refreshThemesAfterCloudChange();
        } else if (kind == 'keyboard') {
          await _refreshKeyboardsAfterCloudChange();
        }
      }
    } else if (beforeList != null) {
      _cloudItems[kind] = [
        for (final item in beforeList) item.key == key ? updated : item,
      ];
    }
    if (!_disposed && accountUser?.id == account) {
      unawaited(refreshCloudUsage(force: true));
      _changed();
    }
    return updated;
  }

  Future<CloudItemDto> downloadCloudItem(String kind, String key) async {
    final account = accountUser?.id;
    final CloudItemDto updated;
    try {
      updated = await core.downloadCloudItem(kind: kind, key: key);
    } catch (failure) {
      if (account != null && isCloudAuthError(failure)) {
        unawaited(_reloadSignedOutAccount(account));
      }
      rethrow;
    }
    if (_disposed || accountUser?.id != account) return updated;
    final list = _cloudItems[kind];
    if (list != null) {
      _cloudItems[kind] = [
        for (final item in list) item.key == key ? updated : item,
      ];
    }
    if (kind == 'theme') {
      await _refreshThemesAfterCloudChange();
    } else if (kind == 'keyboard') {
      await _refreshKeyboardsAfterCloudChange();
    }
    if (!_disposed && accountUser?.id == account) {
      unawaited(refreshCloudUsage(force: true));
      _changed();
    }
    return updated;
  }

  Future<void> deleteCloudItem(String kind, String key) async {
    final account = accountUser?.id;
    try {
      await core.deleteCloudItem(kind: kind, key: key);
    } catch (failure) {
      if (account != null && isCloudAuthError(failure)) {
        unawaited(_reloadSignedOutAccount(account));
      }
      rethrow;
    }
    if (_disposed || accountUser?.id != account) return;
    final list = _cloudItems[kind];
    if (list != null) {
      _cloudItems[kind] = [
        for (final item in list)
          if (item.key != key || item.local) item,
      ];
    }
    unawaited(refreshCloudUsage(force: true));
    _changed();
  }

  Future<void> _syncCloudItemsStep({
    required Object account,
    required bool force,
  }) async {
    if (_disposed ||
        _initializeBridge != null ||
        accountUser?.id != account ||
        (isAndroid && !storageReady) ||
        cloudUsageUnsupported) {
      return;
    }
    var probedUsageNow = false;
    if (_cloudUsageProbedAccountId != account) {
      probedUsageNow = true;
      await refreshCloudUsage(force: true);
      if (_disposed ||
          accountUser?.id != account ||
          cloudUsageUnsupported) {
        return;
      }
    }
    cloudItemsSyncing = true;
    try {
      final result = await core.syncCloudItems(force: force);
      if (_disposed || accountUser?.id != account) return;
      _applyCloudItemsList(result.items);
      if (result.themesChanged) {
        await _refreshThemesAfterCloudChange();
      }
      if (_disposed || accountUser?.id != account) return;
      if (result.keyboardsChanged) {
        await _refreshKeyboardsAfterCloudChange();
      }
      if (_disposed || accountUser?.id != account) return;
      if (result.themesChanged || result.keyboardsChanged) {
        unawaited(refreshCloudUsage(force: true));
      } else if (!probedUsageNow) {
        unawaited(refreshCloudUsage());
      }
    } catch (failure) {
      if (!_disposed && accountUser?.id == account) {
        if (isCloudUsageNotFoundError(failure)) {
          cloudUsage = null;
          cloudUsageUnsupported = true;
          _cloudUsageProbedAccountId = account;
          _lastCloudUsageAt = cloudUsageClock();
        } else if (isCloudAuthError(failure)) {
          await _reloadSignedOutAccount(account);
        } else {
          debugPrint('Sync cloud items failed: ${errorText(failure)}');
        }
      }
    } finally {
      cloudItemsSyncing = false;
      if (!_disposed) _changed();
    }
  }

  /// Counts local user-owned themes and keyboards for the one-time consent dialog.
  Future<({int themes, int keyboards})> loadLocalCloudItemCounts() async {
    var themes = 0;
    var keyboardsCount = 0;
    try {
      final themeItems = await loadCloudItems('theme');
      themes = themeItems.where((item) => item.local).length;
    } catch (_) {
      themes = _cloudItems['theme']?.where((item) => item.local).length ?? 0;
    }
    try {
      final keyboardItems = await loadCloudItems('keyboard');
      keyboardsCount = keyboardItems.where((item) => item.local).length;
    } catch (_) {
      keyboardsCount =
          _cloudItems['keyboard']?.where((item) => item.local).length ??
          keyboards.where((k) => !k.builtIn).length;
    }
    return (themes: themes, keyboards: keyboardsCount);
  }

  (String, String, String?) get _activePreviewTarget =>
      (inputEngine, activeSchemeKey, currentSchemaId);

  Future<void> refreshCandidatePreview() {
    if (_disposed) return Future.value();
    _candidatePreviewRequest++;
    return _candidatePreviewRefresh ??= _readCandidatePreview().then<void>((
      request,
    ) {
      _candidatePreviewRefresh = null;
      if (!_disposed && request != _candidatePreviewRequest) {
        return refreshCandidatePreview();
      }
    });
  }

  Future<int> _readCandidatePreview() async {
    var request = 0;
    while (!_disposed && request != _candidatePreviewRequest) {
      request = _candidatePreviewRequest;
      if (!inputEngineEnabled) {
        final unchanged =
            candidatePreviewCandidates.isEmpty &&
            candidatePreviewPreedit == null &&
            candidatePreviewPageSize == null &&
            _candidatePreviewTarget == null;
        candidatePreviewCandidates = [];
        candidatePreviewPreedit = null;
        candidatePreviewPageSize = null;
        _candidatePreviewTarget = null;
        if (!unchanged) _changed();
        break;
      }
      final size = candidatePageSize;
      final target = _activePreviewTarget;
      final span = beginAppOperation(AppOperationName.previewCandidates);
      try {
        final result =
            jsonDecode(await core.previewCandidates(size: size)) as Map;
        final pageSize = result['page_size'] as int;
        final preedit = result['preedit'] as String?;
        final candidates = [
          for (final candidate in result['candidates'] as List)
            (
              text: (candidate as Map)['text'] as String,
              comment: candidate['comment'] as String,
            ),
        ];
        if (pageSize < 1 || pageSize > 255) {
          throw const FormatException('Invalid candidate preview');
        }
        if (_disposed ||
            request != _candidatePreviewRequest ||
            size != candidatePageSize ||
            target != _activePreviewTarget) {
          continue;
        }
        final nextPreedit =
            (preedit != null && preedit.isNotEmpty) ? preedit : null;
        final unchanged =
            listEquals(candidatePreviewCandidates, candidates) &&
            candidatePreviewPreedit == nextPreedit &&
            candidatePreviewPageSize == pageSize &&
            _candidatePreviewTarget == target;
        candidatePreviewCandidates = candidates;
        candidatePreviewPreedit = nextPreedit;
        candidatePreviewPageSize = pageSize;
        _candidatePreviewTarget = target;
        if (!unchanged) _changed();
      } catch (_) {
        // A temporary failure may keep the preview for the same scheme.
        if (!_disposed &&
            request == _candidatePreviewRequest &&
            target == _activePreviewTarget &&
            _candidatePreviewTarget != null &&
            _candidatePreviewTarget != target) {
          candidatePreviewCandidates = [];
          candidatePreviewPreedit = null;
          candidatePreviewPageSize = null;
          _candidatePreviewTarget = null;
          _changed();
        }
      } finally {
        span?.dispose();
      }
    }
    return request;
  }

  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) => jsonDecode(
    core.resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    ),
  ) as Map<String, dynamic>;

  Future<void> _refreshThemeAdjustments({int? guardRevision}) async {
    try {
      final fetched = await core.getThemeAdjustments();
      if (_disposed ||
          (guardRevision != null && guardRevision != _activeThemeRevision)) {
        return;
      }
      themeAdjustments = fetched;
    } catch (_) {}
  }

  Future<void> _refreshKnownThemeIds() async {
    try {
      final themes = await core.getThemeLibrary();
      _knownThemeIds = {for (final theme in themes) theme.id};
    } catch (_) {}
  }

  Future<void> _refreshActiveThemeId({int? guardRevision}) async {
    try {
      final themes = await core.getThemeLibrary();
      if (_disposed ||
          (guardRevision != null && guardRevision != _activeThemeRevision)) {
        return;
      }
      _knownThemeIds = {for (final theme in themes) theme.id};
      String? current;
      for (final theme in themes) {
        if (theme.current) {
          current = theme.id;
          break;
        }
      }
      activeThemeId = current;
    } catch (_) {}
    if (_disposed ||
        (guardRevision != null && guardRevision != _activeThemeRevision)) {
      return;
    }
    await _refreshThemeAdjustments(guardRevision: guardRevision);
  }

  /// Signals listeners that a theme was added or changed outside
  /// [themeLibraryAction], without locking or waiting on another action.
  void notifyThemeLibraryChanged() {
    if (_disposed) return;
    themeLibraryRevision++;
    _changed();
  }

  Future<T> themeLibraryAction<T>(
    Future<T> Function() action, {
    bool refresh = false,
    bool libraryChanged = false,
    bool syncSchemeSettings = true,
    String? appliedThemeId,
  }) async {
    if (_disposed || !canSaveTheme) throw StateError('操作中');
    _activeThemeRevision++;
    savingTheme = true;
    _changed();
    try {
      await _drainingThemeAdjustments;
      if (isAndroid) await _requireStorage();
      final result = await action();
      if (appliedThemeId != null && appliedThemeId.isNotEmpty) {
        activeThemeId = appliedThemeId;
      }
      if (refresh) {
        uiSettings = await core.getImeUiSettings();
        if (appliedThemeId == null) {
          await _refreshActiveThemeId();
        } else {
          await _refreshThemeAdjustments();
        }
        skinRevision++;
      }
      if (refresh || libraryChanged) themeLibraryRevision++;
      if (refresh && syncSchemeSettings) {
        await _persistSchemeSettings(markDirty: true);
      }
      return result;
    } finally {
      savingTheme = false;
      _changed();
      if (isMobile) _resumeDeferredActions();
    }
  }

  Directory get _hiddenThemeDirectory {
    final root = uiSettings?.themePath == null
        ? Directory(info.userRoot)
        : File(uiSettings!.themePath!).parent;
    return Directory.fromUri(root.uri.resolve('themes/.hidden-presets/'));
  }

  Set<String> hiddenThemePresets() {
    final directory = _hiddenThemeDirectory;
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return {};
    }
    return {
      for (final entry
          in directory.listSync(followLinks: false).whereType<File>())
        entry.uri.pathSegments.last,
    };
  }

  Future<void> setThemePresetHidden(String id, {required bool hidden}) async {
    if (!RegExp(r'^keytao\.[a-z0-9.-]+$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'Invalid built-in theme ID');
    }
    final directory = _hiddenThemeDirectory;
    final marker = File.fromUri(directory.uri.resolve(id));
    for (final folder in [directory.parent, directory]) {
      final type = await FileSystemEntity.type(folder.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        if (!hidden) return;
        await folder.create(recursive: true);
      } else if (type != FileSystemEntityType.directory) {
        throw const FileSystemException('Invalid theme library directory');
      }
    }
    final type = await FileSystemEntity.type(marker.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      if (hidden) await marker.create(exclusive: true);
    } else if (type != FileSystemEntityType.file) {
      throw const FileSystemException('Invalid theme visibility file');
    } else if (!hidden) {
      await marker.delete();
    }
  }

  Future<Map<String, dynamic>> getThemeEditor() async =>
      jsonDecode(await core.getThemeEditor()) as Map<String, dynamic>;

  Future<List<SystemFontFamilyDto>> listSystemFontFamilies() =>
      core.listSystemFontFamilies();

  Future<FontImportResultDto> importFonts({required List<String> paths}) async {
    final result = await core.importFonts(paths: paths);
    if (result.imported.isNotEmpty) {
      skinRevision++;
      _changed();
    }
    return result;
  }

  /// Picks and imports user font files. On Android uses the native document
  /// picker so large fonts stream into a cache directory off the main thread.
  /// Always deletes temporary copies after success, error, or cancel.
  Future<FontImportResultDto?> pickAndImportFonts({
    VoidCallback? onFilesPicked,
  }) async {
    if (isAndroid && identical(pickFontFiles, _pickFontFiles)) {
      final picked = await android.pickFontFiles();
      if (picked == null) return null;
      final tempDirPath = picked['temporaryDirectory'] as String?;
      try {
        final paths = (picked['paths'] as List? ?? const []).cast<String>();
        final preFailed = [
          for (final item in (picked['failed'] as List? ?? const []))
            FontImportFailureDto(
              fileName: (item as Map)['fileName'] as String? ?? '',
              reason: item['reason'] as String? ?? '读取失败',
            ),
        ];
        if (paths.isEmpty && preFailed.isEmpty) return null;
        onFilesPicked?.call();
        if (paths.isEmpty) {
          return FontImportResultDto(imported: const [], failed: preFailed);
        }
        final result = await importFonts(paths: paths);
        return FontImportResultDto(
          imported: result.imported,
          failed: [...preFailed, ...result.failed],
        );
      } finally {
        if (tempDirPath != null && tempDirPath.isNotEmpty) {
          await _deleteTempDirectory(tempDirPath);
        }
      }
    }
    final files = await pickFontFiles();
    if (files.isEmpty) return null;
    try {
      onFilesPicked?.call();
      return await importFontFiles(files);
    } catch (_) {
      if (isIos) {
        for (final file in files) {
          await _deletePickedIosTempFile(file.path);
        }
      }
      rethrow;
    }
  }

  /// Imports user-picked font files. Copies content URIs or synthetic files to
  /// a temporary directory and removes all temporary copies (including iOS
  /// plugin Inbox copies inside the App temp dir) after success or error.
  Future<FontImportResultDto> importFontFiles(List<XFile> files) async {
    if (files.isEmpty) {
      return const FontImportResultDto(imported: [], failed: []);
    }
    Directory? tempDir;
    final preFailed = <FontImportFailureDto>[];
    try {
      final paths = <String>[];
      for (var i = 0; i < files.length; i++) {
        final file = files[i];
        final rawPath = file.path;
        final rawName = file.name.isNotEmpty
            ? file.name
            : rawPath.split(RegExp(r'[/\\]')).last;
        final safeName = rawName
            .split(RegExp(r'[/\\]'))
            .last
            .replaceAll(RegExp(r'[\x00-\x1F]'), '')
            .trim();
        final fileName =
            safeName.isEmpty || safeName == '.' || safeName == '..'
            ? 'font-$i'
            : safeName;
        final entityType = rawPath.isEmpty || rawPath.startsWith('content://')
            ? FileSystemEntityType.notFound
            : FileSystemEntity.typeSync(rawPath, followLinks: false);
        final needsCopy =
            rawPath.isEmpty ||
            rawPath.startsWith('content://') ||
            entityType == FileSystemEntityType.notFound;
        if (!needsCopy) {
          paths.add(rawPath);
          continue;
        }
        Directory? slot;
        try {
          tempDir ??= await Directory.systemTemp.createTemp(
            'keytao-font-import-',
          );
          slot = await Directory(
            '${tempDir.path}${Platform.pathSeparator}$i',
          ).create();
          final dest = File('${slot.path}${Platform.pathSeparator}$fileName');
          final sink = dest.openWrite();
          var written = 0;
          try {
            await for (final chunk in file.openRead()) {
              final remaining = (_maxFontImportBytes + 1) - written;
              if (remaining <= 0) break;
              if (chunk.length <= remaining) {
                sink.add(chunk);
                written += chunk.length;
              } else {
                sink.add(chunk.sublist(0, remaining));
                written += remaining;
                break;
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          paths.add(dest.path);
        } catch (_) {
          if (slot != null) {
            await _deleteTempDirectory(slot.path);
          }
          preFailed.add(
            FontImportFailureDto(fileName: fileName, reason: '读取失败'),
          );
        }
      }
      if (paths.isEmpty) {
        return FontImportResultDto(imported: const [], failed: preFailed);
      }
      final result = await importFonts(paths: paths);
      return FontImportResultDto(
        imported: result.imported,
        failed: [...preFailed, ...result.failed],
      );
    } finally {
      if (tempDir != null) {
        await _deleteTempDirectory(tempDir.path);
      }
      if (isIos) {
        for (final file in files) {
          await _deletePickedIosTempFile(file.path);
        }
      }
    }
  }

  static Future<void> _deleteTempDirectory(String path) async {
    try {
      final dir = Directory(path);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  static Future<void> _deletePickedIosTempFile(String rawPath) async {
    if (rawPath.isEmpty || rawPath.startsWith('content://')) return;
    try {
      final type = await FileSystemEntity.type(rawPath, followLinks: false);
      if (type != FileSystemEntityType.file) return;
      final tempRoot = await Directory.systemTemp.resolveSymbolicLinks();
      final prefix = tempRoot.endsWith(Platform.pathSeparator)
          ? tempRoot
          : '$tempRoot${Platform.pathSeparator}';
      final file = File(rawPath);
      final resolved = await file.resolveSymbolicLinks();
      if (!resolved.startsWith(prefix)) return;
      await file.delete();
    } catch (_) {}
  }

  Future<void> deleteImportedFont({required String family}) =>
      themeLibraryAction(() async {
        await core.deleteImportedFont(family: family);
        if (themeAdjustments.fontFamily case final current?
            when _fontFamilyMatches(current, family)) {
          themeAdjustments = await core.setThemeAdjustment(
            key: 'fontFamily',
            valueJson: null,
          );
          try {
            uiSettings = await core.getImeUiSettings();
          } catch (_) {}
          skinRevision++;
          themeLibraryRevision++;
          _changed();
          await _persistSchemeSettings(markDirty: true);
          return;
        }
        skinRevision++;
      }, syncSchemeSettings: false);

  Future<String?> systemFontPath({required String family}) =>
      core.systemFontPath(family: family);

  Future<Uint8List> loadSystemFontBytes({required String family}) async {
    late Uint8List bytes;
    await core.loadSystemFontBytes(
      family: family,
      receive: (value) {
        bytes = value;
      },
    );
    return bytes;
  }

  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) => jsonDecode(
    core.resolveThemeEditorPreview(sourceJson: jsonEncode(source), dark: dark),
  ) as Map<String, dynamic>;

  Future<Map<String, dynamic>> updateThemeEditor({
    required String target,
    required String path,
    Object? value,
  }) async => jsonDecode(
    await themeLibraryAction(
      () => core.updateThemeEditor(
        target: target,
        path: path,
        valueJson: value == null ? null : jsonEncode(value),
      ),
      refresh: true,
    ),
  ) as Map<String, dynamic>;

  Future<Map<String, dynamic>> setThemeEditorColorScheme(
    UiColorSchemeDto? scheme,
  ) async => jsonDecode(
    await themeLibraryAction(
      () => core.setThemeEditorColorScheme(colorScheme: scheme),
      refresh: true,
    ),
  ) as Map<String, dynamic>;

  Future<void> shareThemeFile(ThemeExportDto theme) =>
      themeLibraryAction(() async {
        if (isAndroid) {
          await android.shareThemeFile(theme.fileName, theme.json);
        } else if (isIos) {
          await ios.shareThemeFile(theme.fileName, theme.json);
        } else if (info.platform == BridgePlatform.macOs) {
          await const MethodChannel('ink.rea.keytao/window').invokeMethod<void>(
            'shareThemeFile',
            {'fileName': theme.fileName, 'json': theme.json},
          );
        } else {
          final location = await getSaveLocation(suggestedName: theme.fileName);
          if (location == null) return;
          await XFile.fromData(
            Uint8List.fromList(utf8.encode(theme.json)),
            mimeType: 'application/json',
            name: theme.fileName,
          ).saveTo(location.path);
        }
      });

  Future<bool> setThemeAdjustment(
    String key,
    Object? value, {
    bool? hideCandidatePanel,
  }) {
    if (_disposed || !canSaveTheme) return Future.value(false);
    _activeThemeRevision++;
    Object? normalized = value;
    switch (key) {
      case 'accentColor' || 'backgroundColor':
        if (value == null) {
          normalized = null;
        } else if (value is String) {
          final trimmed = value.trim().toUpperCase();
          if (trimmed.isEmpty) {
            normalized = null;
          } else if (RegExp(r'^#[0-9A-F]{6}$').hasMatch(trimmed)) {
            normalized = trimmed;
          } else {
            return Future.value(false);
          }
        } else {
          return Future.value(false);
        }
      case 'cornerRadius':
        if (value != null) {
          if (value is! num || !value.isFinite) return Future.value(false);
          normalized = value.clamp(0, 28).toDouble();
        }
      case 'fontSize':
        if (value != null) {
          if (value is! num || !value.isFinite) return Future.value(false);
          normalized = value.clamp(10, 36).toDouble();
        }
      case 'fontFamily':
        if (value is String) {
          final trimmed = value.trim();
          normalized = trimmed.isEmpty ? null : trimmed;
        } else if (value != null) {
          return Future.value(false);
        }
      case 'fontWeight' || 'orientation':
        if (value is String) {
          final trimmed = value.trim();
          normalized = trimmed.isEmpty ? null : trimmed;
        } else if (value != null) {
          return Future.value(false);
        }
      default:
        return Future.value(false);
    }

    final targetTheme = _currentAdjustmentTarget;
    final waiter = Completer<bool>();
    final existing = _queuedThemeAdjustments.remove(key);
    final List<Completer<bool>> waiters;
    bool? effectiveHide = hideCandidatePanel;
    if (existing != null && existing.themeTarget != targetTheme) {
      for (final oldWaiter in existing.waiters) {
        if (!oldWaiter.isCompleted) oldWaiter.complete(false);
      }
      waiters = [waiter];
    } else {
      effectiveHide ??= existing?.hideCandidatePanel;
      waiters = [...?existing?.waiters, waiter];
    }
    _queuedThemeAdjustments[key] = (
      themeTarget: targetTheme,
      value: normalized,
      hideCandidatePanel: effectiveHide,
      waiters: waiters,
    );
    _drainingThemeAdjustments ??= _drainThemeAdjustments();
    return waiter.future;
  }

  (bool, String?) get _currentAdjustmentTarget =>
      (_hasExplicitThemeChoice, activeThemeId);

  Future<void> _drainThemeAdjustments() async {
    var anySucceeded = false;
    try {
      while (_queuedThemeAdjustments.isNotEmpty) {
        final key = _queuedThemeAdjustments.keys.first;
        final entry = _queuedThemeAdjustments.remove(key)!;
        var ok = false;
        try {
          if (_disposed || entry.themeTarget != _currentAdjustmentTarget) {
            for (final waiter in entry.waiters) {
              if (!waiter.isCompleted) waiter.complete(false);
            }
            continue;
          }
          if (isAndroid) await _requireStorage();
          final next = await core.setThemeAdjustment(
            key: key,
            valueJson: entry.value == null ? null : jsonEncode(entry.value),
          );
          if (!_disposed) {
            themeAdjustments = next;
            if (entry.hideCandidatePanel case final bool hide
                when uiSettings?.hideCandidatePanel != hide) {
              uiSettings = await core.setImeHideCandidatePanel(hide_: hide);
            }
          }
          ok = !_disposed;
          if (ok) anySucceeded = true;
        } catch (failure) {
          if (!_disposed) showToast(errorText(failure));
        }

        if (_queuedThemeAdjustments.isEmpty && anySucceeded && !_disposed) {
          try {
            uiSettings = await core.getImeUiSettings();
          } catch (_) {}
          skinRevision++;
          themeLibraryRevision++;
          _changed();
          await _persistSchemeSettings(markDirty: true);
          anySucceeded = false;
        }
        for (final waiter in entry.waiters) {
          if (!waiter.isCompleted) waiter.complete(ok);
        }
      }
    } finally {
      _drainingThemeAdjustments = null;
    }
  }

  Future<bool> saveUi({
    UiColorSchemeDto? colorScheme,
    bool? hideCandidatePanel,
  }) => _saveAppearance(() async {
    final current = await core.getImeUiSettings();
    if (colorScheme != null) {
      uiSettings = await core.setImeUiSettings(
        colorScheme: colorScheme,
        orientation: current.orientation,
        accentColor: null,
        cornerRadius: current.cornerRadius,
        backgroundColor: current.backgroundColor,
        fontSize: current.fontSize,
        changedFields: 0,
      );
    }
    if (hideCandidatePanel != null &&
        hideCandidatePanel != current.hideCandidatePanel) {
      uiSettings = await core.setImeHideCandidatePanel(
        hide_: hideCandidatePanel,
      );
    }
  });

  Future<bool> _saveAppearance(Future<void> Function() save) async {
    if (_disposed || !canSaveTheme) return false;
    try {
      await themeLibraryAction(
        () async {
          await save();
          if (uiSettings?.themePath != null) {
            await _refreshActiveThemeId();
          } else {
            await _refreshThemeAdjustments();
          }
          await _persistSchemeSettings();
        },
        syncSchemeSettings: false,
      );
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    }
  }

  Future<bool> saveEmbedded(bool value) => _saveAppearance(() async {
    uiSettings = await core.setImeEmbeddedComposition(embedded: value);
  });
  Future<bool> saveHideCandidatePanel(bool value) => _saveAppearance(() async {
    uiSettings = await core.setImeHideCandidatePanel(hide_: value);
  });
  Future<bool> saveShowTrayModeIndicator(bool value) => _saveAppearance(() async {
    uiSettings = await core.setImeShowTrayModeIndicator(show_: value);
  });
  Future<bool> saveCandidatePanelMaxWidth(double? value) =>
      _saveAppearance(() async {
        uiSettings = await core.setImeCandidatePanelMaxWidth(maxWidth: value);
      });
  Future<bool> saveDesktopEnglish(EnglishModeDto value) => run(() async {
    _desktopEnglishModeRevision++;
    await _readLocal();
    if (value == EnglishModeDto.schema && !englishReady) {
      throw StateError(AppStrings.englishNotReady);
    }
    desktopEnglishMode = await core.setDesktopEnglishMode(mode: value);
    await _persistSchemeSettings();
  }, waitForDeployment: true);
  Future<void> _refreshDesktopAiShortcuts() async {
    if (isMobile || _disposed) return;
    try {
      final shortcuts = await core.getDesktopAiShortcuts();
      if (!_disposed) _applyDesktopAiShortcuts(shortcuts);
    } catch (_) {}
  }

  Future<void> _refreshDesktopVoiceSettings() async {
    if (isMobile || _disposed) return;
    try {
      final settings = await core.getDesktopVoiceSettings();
      if (!_disposed) _applyDesktopVoiceSettings(settings);
    } catch (_) {}
  }

  Future<bool> saveDesktopEnglishSwitchKey(String value) => run(() async {
    ++_schemaSwitchesRequest;
    _desktopVoiceSettingsRevision++;
    final saved = await core.setDesktopEnglishSwitchKey(key: value);
    desktopEnglishSwitchKey = saved.key;
    desktopSchemaEnglishSwitchKeys = saved.schemaKeys;
    await _refreshDesktopAiShortcuts();
    await _refreshDesktopVoiceSettings();
    await _persistSchemeSettings();
  }, waitForDeployment: true);
  Future<bool> saveDesktopSwitcherHotkey(String value) => run(() async {
    ++_schemaSwitchesRequest;
    _desktopVoiceSettingsRevision++;
    final saved = await core.setDesktopSwitcherHotkey(key: value);
    desktopSwitcherHotkey = saved.key;
    desktopSchemaSwitcherHotkeys = saved.schemaKeys;
    await _refreshDesktopAiShortcuts();
    await _refreshDesktopVoiceSettings();
    await _persistSchemeSettings();
  }, waitForDeployment: true);
  Future<bool> saveDesktopAiShortcut(String action, String value) =>
      run(() async {
        ++_schemaSwitchesRequest;
        _desktopVoiceSettingsRevision++;
        _applyDesktopAiShortcuts(
          await core.setDesktopAiShortcut(action: action, key: value),
        );
        await _refreshDesktopVoiceSettings();
      }, waitForDeployment: true);
  Future<bool> saveDesktopVoiceHotkey(String value) => run(() async {
    _desktopVoiceSettingsRevision++;
    _applyDesktopVoiceSettings(await core.setDesktopVoiceHotkey(key: value));
    await _refreshDesktopAiShortcuts();
  }, waitForDeployment: true);
  Future<bool> saveDesktopVoiceEngine(String engine) => run(() async {
    _desktopVoiceSettingsRevision++;
    if (engine != 'sensevoice') _selectSenseVoiceAfterDownload = false;
    if (engine != 'tinyasr') _selectTinyAsrAfterReady = false;
    _applyDesktopVoiceSettings(
      await core.setDesktopVoiceEngine(engine: engine),
    );
  }, waitForDeployment: true);

  Future<bool> open(String value) async {
    if (_disposed) return false;
    error = null;
    try {
      await _open(value);
      return true;
    } catch (failure) {
      final message = errorText(failure);
      error = _isInlineError(message) ? null : message;
      return false;
    } finally {
      _changed();
    }
  }

  Future<void> _open(String value) async {
    if (isAndroid) {
      await android.openUrl(value);
    } else if (isIos) {
      await ios.openUrl(value);
    } else {
      final result = await runDesktopOpen(
        isWindows
            ? 'rundll32'
            : isLinux
            ? 'xdg-open'
            : 'open',
        [if (isWindows) 'url.dll,FileProtocolHandler', value],
      );
      if (result.exitCode != 0) {
        throw StateError('${result.stderr}');
      }
    }
  }

  Future<bool> openDictionaryManager() async {
    if (!canOpenDictionaryManager) return false;
    try {
      await _open(dictionaryManagerUrl);
      return true;
    } catch (failure) {
      addOperationLogs(['[OPEN RIME DICT ERROR] ${errorText(failure)}']);
      return false;
    }
  }

  Future<bool> openDefaultDirectory() => open(defaultDir);

  Future<bool> openSchemeDirectory(String packageKey) async {
    final target = schemeDirectoryFor(packageKey);
    if (target.isEmpty) return false;
    if (!isMobile && !Directory(target).existsSync()) {
      return open(defaultDir);
    }
    return open(target);
  }

  Future<bool> openActiveSchemeDirectory() async {
    final key = activeIsolatedPackageKey;
    if (key == null) return openDefaultDirectory();
    return openSchemeDirectory(key);
  }

  Future<bool> openTheme() => uiSettings?.themePath == null
      ? Future.value(false)
      : open(uiSettings!.themePath!);
  Future<bool> openAppUpdate({
    bool interactive = false,
    bool redownload = false,
  }) async {
    final update = appUpdate;
    if (_disposed ||
        update == null ||
        !update.hasUpdate ||
        !(redownload ? canDownloadAppUpdate : canRunAppUpdate)) {
      return false;
    }
    final version = update.latestVersion;
    if (redownload) _appUpdateDownloadedVersion = null;
    final action = interactive && appUpdateAction == AppUpdateAction.restart
        ? AppUpdateAction.openPackage
        : appUpdateAction;
    _installingAppUpdate =
        action == AppUpdateAction.openPackage ||
        action == AppUpdateAction.restart;
    appUpdateBusy = true;
    appUpdateProgress = null;
    appUpdateActionError = null;
    _changed();
    try {
      switch (action) {
        case AppUpdateAction.download:
          if (!await core.downloadAppUpdate(version: version)) {
            _appUpdateMissingPackageVersion = version;
            return false;
          }
          _appUpdateDownloadedVersion = version;
          return true;
        case AppUpdateAction.openPackage:
        case AppUpdateAction.restart:
          final restartLinux = isLinux && action == AppUpdateAction.restart;
          final restartMacOs =
              info.platform == BridgePlatform.macOs &&
              action == AppUpdateAction.restart;
          final executable = restartLinux ? Platform.resolvedExecutable : null;
          final path = await core.openAppUpdatePackage(
            version: version,
            restart: action == AppUpdateAction.restart,
          );
          if (executable != null) {
            try {
              await Process.start(
                executable,
                [],
                mode: ProcessStartMode.detached,
              );
            } on ProcessException {
              throw StateError(AppStrings.appUpdateReopenManually);
            }
            exit(0);
          }
          if (restartMacOs) {
            await _relaunchMacOsApp();
            return true;
          }
          if (isAndroid) {
            if (await android.openAppUpdatePackage(path, version)) return true;
            showToast(AppStrings.allowAppUpdatePackage);
            return false;
          }
          if (!isWindows) await _open(path);
          return true;
        case AppUpdateAction.openLink:
          await _open(
            isAndroid &&
                    _androidAppUpdateSource == 'play' &&
                    !version.contains('-')
                ? 'https://play.google.com/store/apps/details?id=ink.rea.keytao_app'
                : installPageUrl,
          );
          return true;
      }
    } catch (failure) {
      appUpdateActionError = errorText(failure);
      return false;
    } finally {
      _installingAppUpdate = false;
      appUpdateBusy = false;
      appUpdateProgress = null;
      _changed();
      _resumeDeferredActions();
    }
  }

  Future<void> _relaunchMacOsApp() async {
    if (relaunchMacOsApp case final override?) {
      await override();
      return;
    }
    try {
      await Process.start(
        '/bin/sh',
        [
          '-c',
          'pid="\$1"; i=0; while kill -0 "\$pid" 2>/dev/null && [ "\$i" -lt 100 ]; do /bin/sleep 0.1; i=\$((i + 1)); done; exec /usr/bin/open -a "/Applications/KeyTao.app"',
          '_',
          '$pid',
        ],
        mode: ProcessStartMode.detached,
      );
    } on ProcessException {
      throw StateError(AppStrings.appUpdateReopenManually);
    }
    exit(0);
  }

  // A title change must not toggle `busy`; a missing desktop channel is ignored.
  Future<void> setWindowTitle([String? title]) async {
    if (isMobile) return;
    try {
      await const MethodChannel('ink.rea.keytao/window').invokeMethod<void>(
        'setTitle',
        formatWindowTitle(
          title ?? activePage.title,
          PlatformDispatcher.instance.locale,
        ),
      );
    } on Object catch (_) {}
  }

  Future<bool> openStoragePermissionSettings() => run(() async {
    await android.openStoragePermissionSettings();
    await _readStorage();
  });
  Future<bool> _openSystemImeControl(Future<void> Function() action) async {
    if (!_deploymentInProgress) return run(action);
    if (_disposed) return false;
    try {
      await action();
      return true;
    } catch (failure) {
      if (!_disposed) showToast(errorText(failure));
      return false;
    }
  }

  Future<bool> openInputMethodSettings() => _openSystemImeControl(
    isIos ? ios.openSettings : android.openInputMethodSettings,
  );
  Future<bool> showInputMethodPicker() =>
      _openSystemImeControl(android.showInputMethodPicker);
  Future<bool> resetAndroidSettings() => _saveAndroid(
    {...androidDefaults}..remove('phrases'),
    resetKeyboardLayout: true,
  );

  Future<void> refreshRimeSyncSettings() async {
    if (_disposed || isMobile || busyOutsideDeployment || rimeSyncLoading) return;
    rimeSyncLoading = true;
    rimeSyncError = null;
    _changed();
    try {
      rimeSyncSettings = await core.getRimeSyncSettings();
    } catch (failure) {
      rimeSyncError = errorText(failure);
    } finally {
      rimeSyncLoading = false;
      _changed();
    }
  }

  Future<bool> _rimeSyncAction(
    Future<void> Function() action, {
    bool waitForDeployment = false,
  }) {
    if (isMobile || rimeSyncLoading) return Future.value(false);
    return run(() async {
      rimeSyncError = null;
      try {
        await action();
      } catch (failure) {
        rimeSyncError = errorText(failure);
        rethrow;
      }
    }, waitForDeployment: waitForDeployment);
  }

  Future<void> _saveRimeSyncSettings(
    String installationId,
    String syncDir,
  ) async {
    rimeSyncSettings = await core.saveRimeSyncSettings(
      installationId: installationId,
      syncDir: syncDir == rimeSyncSettings?.defaultSyncDir ? '' : syncDir,
    );
  }

  Future<bool> saveRimeSyncSettings(String installationId, String syncDir) =>
      _rimeSyncAction(
        () => _saveRimeSyncSettings(installationId, syncDir),
        waitForDeployment: true,
      );

  Future<bool> regenerateRimeInstallationId() {
    final settings = rimeSyncSettings;
    if (settings == null) return Future.value(false);
    return _rimeSyncAction(() async {
      rimeSyncSettings = await core.saveRimeSyncSettings(
        installationId: await core.newRimeInstallationId(),
        syncDir: settings.syncDir,
      );
    }, waitForDeployment: true);
  }

  Future<bool> pickRimeSyncDirectory(String installationId) =>
      _rimeSyncAction(() async {
        final selected = await pickDesktopDirectory();
        if (selected == null || selected.isEmpty) return;
        await _saveRimeSyncSettings(installationId, selected);
      }, waitForDeployment: true);

  Future<bool> resetRimeSyncDirectory(String installationId) =>
      saveRimeSyncSettings(installationId, '');

  Future<bool> openRimeSyncDirectory({Locale? locale}) => _rimeSyncAction(
    () async {
      if (rimeSyncSettings case final settings?
          when settings.packageSyncDir.isNotEmpty) {
        final directory = Directory(settings.packageSyncDir);
        if (!await directory.exists()) {
          final custom = settings.syncDir.isNotEmpty;
          final base = custom ? Directory(settings.syncDir) : directory.parent;
          final unavailable = StateError(
            AppStrings.syncFolderUnavailable(
              locale ?? PlatformDispatcher.instance.locale,
              base.path,
            ),
          );
          try {
            if (!await base.exists()) throw unavailable;
            if (directory.path != base.path) {
              // Create each level separately so the base is never recreated.
              if (custom) await directory.parent.create();
              await directory.create();
            }
          } on FileSystemException {
            throw unavailable;
          }
        }
        await _open(directory.path);
      }
    },
    waitForDeployment: true,
  );

  Future<bool> syncRimeUserData() => _rimeSyncAction(() async {
    rimeSyncing = true;
    _changed();
    try {
      await core.syncRimeUserData();
    } finally {
      try {
        rimeSyncSettings = await core.getRimeSyncSettings();
      } catch (failure) {
        rimeSyncError = errorText(failure);
      }
      rimeSyncing = false;
    }
  });

  Future<void> _readLogs() async {
    final prevSettings = logSettings;
    final prevRuntime = runtimeLog;
    final prevSystem = systemLogs;
    final prevError = debugError;
    final prevNotice = debugNotice;
    logsLoading = true;
    debugError = null;
    debugNotice = null;
    _progressChanged();
    Future<String?> read(String prefix, Future<void> Function() action) async {
      try {
        await action();
        return null;
      } catch (failure) {
        return AppStrings.failure(prefix, errorText(failure));
      }
    }

    try {
      final errors = await Future.wait([
        read(AppStrings.readLogSettingsFailure, () async {
          logSettings = await core.getRuntimeLogSettings();
        }),
        read(AppStrings.readRuntimeLogFailure, () async {
          // Omit maxLines to keep Core's 20,000-line limit.
          runtimeLog = await core.readRuntimeLog();
        }),
        read(AppStrings.readSystemLogsFailure, () async {
          systemLogs = await core.readDebugLogs();
        }),
      ]);
      // The folder can be opened while this runs, and that can fail too.
      final messages = [?debugError, ...errors.whereType<String>()];
      debugError = messages.isEmpty ? null : messages.join('；');
    } finally {
      logsLoading = false;
      final changed =
          !_runtimeLogSettingsEquals(prevSettings, logSettings) ||
          !_debugLogFileEquals(prevRuntime, runtimeLog) ||
          !_debugLogsEquals(prevSystem, systemLogs) ||
          prevError != debugError ||
          prevNotice != debugNotice;
      if (changed) {
        _changed();
      } else {
        _progressChanged();
      }
    }
  }

  Future<bool> refreshLogs() async {
    if (_disposed || !canEditLogs) return false;
    await _readLogs();
    return true;
  }

  Future<bool> _logAction(
    String failurePrefix,
    Future<void> Function() action, {
    String? notice,
    bool whileReading = false,
  }) async {
    if (_disposed || _editingLogs || logsLoading && !whileReading) return false;
    _editingLogs = true;
    debugError = null;
    debugNotice = null;
    _changed();
    try {
      await action();
      debugNotice = notice;
      return true;
    } catch (failure) {
      debugError = AppStrings.failure(failurePrefix, errorText(failure));
      return false;
    } finally {
      _editingLogs = false;
      _changed();
    }
  }

  Future<bool> saveLogSettings(bool enabled, RuntimeLogLevelDto level) =>
      _logAction(AppStrings.updateLogSettingsFailure, () async {
        await core.setRuntimeLogSettings(enabled: enabled, level: level);
        logSettings = await core.getRuntimeLogSettings();
      });
  Future<bool> clearLogs() => _logAction(AppStrings.clearLogsFailure, () async {
    await core.clearRuntimeLog();
    await _readLogs();
  }, notice: AppStrings.logsCleared);
  Future<void> _shareLogs() async {
    sharedLogPath = null;
    if (!isAndroid) {
      // Desktop's old share_runtime_log action opens the fixed log directory.
      await _open('$defaultDir/log');
      return;
    }
    final result = await android.shareRuntimeLog();
    sharedLogPath = result?['path'] as String?;
    if (result?['shareError'] case final String failure
        when failure.isNotEmpty) {
      throw StateError(failure);
    }
  }

  Future<bool> shareLogs() => _logAction(AppStrings.shareFailure, _shareLogs);
  Future<bool> openLogDirectory() =>
      _logAction(AppStrings.openLogDirectoryFailure, () async {
        if (logDirectory == null) return;
        try {
          await _open(logDirectory!);
        } catch (_) {
          await _shareLogs();
        }
      }, whileReading: true);
  Future<bool> copyLogDirectory() =>
      _logAction(AppStrings.copyPathFailure, () async {
        if (logDirectory == null) return;
        await Clipboard.setData(ClipboardData(text: logDirectory!));
      }, notice: AppStrings.logPathCopied, whileReading: true);

  @override
  void dispose() {
    billingService.dispose();
    _disposed = true;
    _activePage.dispose();
    _progressChanges.dispose();
    _cancelAiRefresh();
    _claimAiTrialCancel?.call();
    _reduceMotion.dispose();
    _dictionarySyncDebounce?.cancel();
    _dictionaryPullTimer?.cancel();
    _dictionaryPullCooldown?.cancel();
    _deferredStartupYieldTimer?.cancel();
    _deferredStartupYieldTimer = null;
    final deferredYield = _deferredStartupYieldCompleter;
    _deferredStartupYieldCompleter = null;
    if (deferredYield != null && !deferredYield.isCompleted) {
      deferredYield.complete();
    }
    _appUpdateTimer?.cancel();
    _appUpdateRetryTimer?.cancel();
    for (final timer in _userWordsDeployTimers.values) {
      timer.cancel();
    }
    _userWordsDeployTimers.clear();
    _schemaSwitchPoll?.cancel();
    _schemeSyncDebounce?.cancel();
    final applyGate = _cloudApplyGate;
    _cloudApplyGate = null;
    if (applyGate != null && !applyGate.isCompleted) applyGate.complete();
    if ((info.platform == BridgePlatform.macOs || isLinux) && _events != null) {
      _windowChannel.setMethodCallHandler(null);
    }
    if (isWindows && _events != null) {
      _windowsChannel.setMethodCallHandler(null);
    }
    if (isMobile && _events != null) {
      _mobileAppLinkChannel.setMethodCallHandler(null);
    }
    unawaited(_events?.cancel());
    unawaited(_androidProgress?.cancel());
    unawaited(_currentSchemaEvents?.cancel());
    super.dispose();
  }
}
