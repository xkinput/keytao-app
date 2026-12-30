part of 'controller.dart';

class _SliceNotifier extends ChangeNotifier {
  void fire() {
    if (hasListeners) notifyListeners();
  }
}

/// Narrow domain signals dispatched from [AppController.notifyListeners].
///
/// Each page and chrome surface subscribes only to the slice(s) it actually
/// renders so unrelated ticks (download progress, background update checks,
/// switches on another page) do not trigger whole-app rebuilds.
class _ControllerSignals {
  final navigation = _SliceNotifier();
  final themeScheme = _SliceNotifier();
  final actions = _SliceNotifier();
  final shellChrome = _SliceNotifier();
  final notices = _SliceNotifier();
  final downloadProgress = _SliceNotifier();
  final inputPage = _SliceNotifier();
  final skinPage = _SliceNotifier();
  final marketPage = _SliceNotifier();
  final libraryPage = _SliceNotifier();
  final aiPage = _SliceNotifier();
  final settingsPage = _SliceNotifier();
  final aboutPage = _SliceNotifier();

  bool _initialized = false;
  int _navHash = 0;
  UiColorSchemeDto? _themeScheme;
  int _actionsHash = 0;
  int _shellChromeHash = 0;
  int _noticesHash = 0;
  int _downloadProgressHash = 0;
  int _inputPageHash = 0;
  int _skinPageHash = 0;
  int _marketPageHash = 0;
  int _libraryPageHash = 0;
  int _aiPageHash = 0;
  int _settingsPageHash = 0;
  int _aboutPageHash = 0;

  static int _listHash(Iterable<Object?> items) => Object.hashAll(items);

  static int _mapHash(Map<Object?, Object?> map) => Object.hash(
    map.length,
    Object.hashAllUnordered(
      map.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );

  static int _noticesFingerprint(AppController c) => Object.hash(
    c.showGlobalAiQuotaBanner,
    c.aiQuotaNotice,
    c.onboardingBlocking,
    c.appUpdate,
    c.appUpdateBusy,
    c.appUpdateAction,
    c.appUpdateActionError,
    c.appUpdateError,
    _listHash(c.visibleSchemeUpdates),
    c.unhandledError,
    c.migrationBackupDir,
  );

  static int _rimeAddonsFingerprint(AppController c, {required bool progress}) =>
      Object.hashAll(
        c.rimeAddons.entries.map(
          (e) => Object.hash(
            e.key,
            e.value.status,
            e.value.latestVersion,
            e.value.error,
            progress ? e.value.progress?.stage : null,
            progress ? e.value.progress?.percent : null,
            progress ? e.value.progress?.message : null,
          ),
        ),
      );

  static int _navFingerprint(AppController c) => Object.hash(
    c.activePage,
    c.bridgeReady,
    c.startupError,
    c.startupStatus,
    c.migrationError,
    c.onboardingBlocking,
    c.hasPendingRoute,
    c.cloudProfileBlocking,
    c.busy,
    c.initialOnboardingCompleted,
    c.ime?['enabled'],
    c.storage?['granted'],
    c.info.platform,
  );

  static int _actionsFingerprint(AppController c) => Object.hash(
    c._actionEventNonce,
    c.hasPendingToast,
    c.hasPendingSchemaSelectionPrompt,
    c.hasPendingLuaAction,
    c.error,
    c.unhandledError,
    c.pendingCloudProfile,
    c.pendingCloudActiveScheme,
    c.pendingRecommendedKeyboards.length,
    c._aiSubscriptionRequested,
    c._loginRequested,
    c._pendingLoginUsername,
    c.busy,
    c.loggingIn,
    c.applyingCloudProfile,
    c.mobileKeySoundBusy,
    c.schemeSyncBusy,
    c.savingTheme,
    c.hasPendingRoute,
  );

  static int _shellChromeFingerprint(AppController c, int noticesHash) =>
      Object.hash(
        c.activePage,
        c.bridgeReady,
        c.startupError,
        c.startupStatus,
        c.accountUser,
        c.accountName,
        c.operationLogCount,
        noticesHash,
      );

  static int _downloadProgressFingerprint(AppController c) => Object.hashAll([
    c.installProgress?.stage,
    c.installProgress?.percent,
    c.installProgress?.message,
    c.installFraction,
    c.progress,
    c.addonProgress?.stage,
    c.addonProgress?.percent,
    c.addonProgress?.message,
    c.wanxiangProgress?.stage,
    c.wanxiangProgress?.percent,
    c.wanxiangProgress?.message,
    c.wanxiangGrammarProgress?.stage,
    c.wanxiangGrammarProgress?.percent,
    c.wanxiangGrammarProgress?.message,
    c.speechModelProgress?.stage,
    c.speechModelProgress?.percent,
    c.speechModelProgress?.message,
    c.appUpdateProgress?.stage,
    c.appUpdateProgress?.percent,
    c.appUpdateProgress?.message,
    _rimeAddonsFingerprint(c, progress: true),
  ]);

  static int _inputPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.bridgeReady,
        c.startupStatus,
        c.startupError,
        c.migrationError,
        c.storageReady,
        c.busy,
        c.busyOutsideDeployment,
        c.setupInstalling,
        c.canCancelDownload,
        c.isManagingLibjd,
        c.installingSchemeKey,
        c.deployingSchemeKey,
        c.removingSchemeKey,
        c.operation,
        c.installProgress?.stage,
        c.installError,
        c.packageError,
        c.error,
        c.activeSchemeKey,
        c.scheme,
        c.schemeFamily,
        c.currentSchemaId,
        c.currentSchemaName,
        _listHash(c.schemas),
        _listHash(c.schemaSwitches),
        c.schemaSwitchError,
        c.local,
        _listHash(c.installedPackages),
        _listHash(c.isolatedPackages),
        c.addon,
        c.addonError,
        c.addonLatestVersion,
        c.wanxiang,
        c.wanxiangError,
        c.wanxiangLatestVersion,
        c.wanxiangGrammar,
        c.wanxiangGrammarError,
        _rimeAddonsFingerprint(c, progress: false),
        c.libjd,
        c.inputEngine,
        c.inputEngineEnabled,
        c.activeSchemaLogoPath,
        _mapHash(c._remoteSchemeLogos),
        _listHash(c.schemeLibraryTagOrder),
        _listHash(c.schemeLibraryTags),
        c.schemeLibraryRefreshing,
        _mapHash(c.schemeDownloadSizes),
        _listHash(c.deploySteps),
        c.deployWarning,
        c.userWordsReport,
        c.userWordsReportError,
        c.operationLogCount,
        c.candidatePreviewPreedit,
        _listHash(c.candidatePreviewCandidates),
        c.candidatePreviewPageSize,
        c.candidatePageSize,
        c.uiSettings,
        c.skinRevision,
        c.androidSettings,
        c.accountUser,
        _listHash(c.cloudPackages),
        c.latestRelease,
        c.releaseError,
        c.checkingSchemePackages,
        c.managingGrammarModelId,
        c.rimeSyncing,
        c.rimeSyncLoading,
        c.rimeSyncError,
        c.rimeSyncSettings,
        _mapHash(c._schemeUsage),
        _mapHash(c._modelUsage),
        _mapHash(c._schemeSettings),
      ]);

  static int _skinPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.startupStatus,
        c.storageReady,
        c.uiSettings,
        c.themeAdjustments,
        c.skinRevision,
        c.activeThemeId,
        c.themeLibraryRevision,
        _listHash(c.keyboards),
        _listHash(c.recommendedKeyboards),
        c.androidSettings,
        c.voiceInput == null ? null : _mapHash(c.voiceInput!),
        c.iosKeyboardFullAccess,
        c.savingTheme,
        c.canSaveTheme,
        c.busy,
        c.busyOutsideDeployment,
        c.imeUiError,
        c.error,
        c.currentSchemaName,
        c.activeSchemeKey,
        _listHash(c.installedPackages),
        c.usesIbusSystemPanel,
        c.mobileKeySounds,
        c.mobileKeySoundBusy,
        c.candidatePreviewPreedit,
        _listHash(c.candidatePreviewCandidates),
        c.candidatePreviewPageSize,
      ]);

  static int _marketPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.accountUser,
        c.themeLibraryRevision,
        c.activeThemeId,
        _listHash(c.keyboards),
        _listHash(c.installedPackages),
        c.canSaveTheme,
        c.busy,
        c.busyOutsideDeployment,
        c.hasPendingSchemaSelectionPrompt,
        c.deployingSchemeKey,
        c.packageError,
        c.uiSettings,
        c.skinRevision,
        c.currentSchemaName,
        c.activeSchemeKey,
      ]);

  static int _libraryPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.userWordsRevision,
        _listHash(c.userWordsPendingDeploy),
        c.userWordsReport,
        c.userWordsReportScheme,
        c.userWordsReportError,
        c.activeSchemeKey,
        _listHash(c.installedPackages),
        c.local,
        c.accountUser,
        c.accountError,
        c.syncingDictionary,
        c.pendingDictionarySync,
        c.androidSettings,
        c.busy,
        c.busyOutsideDeployment,
        c.busyWithoutPendingUserWordDeletes,
        c._pendingUserWordDeletes.length,
        c.schemeSyncBusy,
        c.schemeSyncError,
      ]);

  static int _aiPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.activePage == AppPage.ai,
        c.aiWorkbenchRequest?.nonce,
        c.accountUser,
        c.aiEntitlement,
        c.aiEntitlementError,
        c.aiQuotaNotice,
        c.aiTransformBlockedNotice,
        c.claimingAiTrial,
        c.cloudPredictionSettings,
        c.desktopAiAssistantHotkey,
        c.desktopAiLiveTranslateHotkey,
        c.desktopAiLivePolishHotkey,
        c.pendingWebBillingSync,
        c.hasUnverifiedStoreOrders,
        c.busy,
        c.busyOutsideDeployment,
        c.bridgeReady,
        c.startupStatus,
        c.uiSettings,
        c.skinRevision,
        c.androidSettings,
        c.activeSchemeKey,
        c.currentSchemaName,
        _listHash(c.installedPackages),
        _listHash(c.keyboards),
      ]);

  static int _settingsPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.startupStatus,
        c.storageReady,
        c.uiSettings,
        c.androidSettings,
        c.macosIme,
        c.macosImeError,
        c.windowsIme,
        c.windowsImeError,
        c.linuxIme,
        c.linuxImeError,
        c.ime == null ? null : _mapHash(c.ime!),
        c.storage == null ? null : _mapHash(c.storage!),
        c.voiceInput == null ? null : _mapHash(c.voiceInput!),
        c.voiceInputBusy,
        c.iosKeyboardEnabled,
        c.iosKeyboardFullAccess,
        c.desktopEnglishMode,
        c.desktopEnglishSwitchKey,
        c.desktopSwitcherHotkey,
        c.desktopVoiceEngine,
        c.desktopVoiceHotkey,
        c.desktopAiAssistantHotkey,
        c.desktopAiLiveTranslateHotkey,
        c.desktopAiLivePolishHotkey,
        _listHash(c.desktopSchemaEnglishSwitchKeys),
        _listHash(c.desktopSchemaSwitcherHotkeys),
        c.inputEngine,
        c.inputEngineEnabled,
        c.inputEngineTransition,
        c.libjd,
        c.speechModel,
        c.speechModelBusy,
        c.speechModelError,
        c.speechModelDoneBytes,
        c.speechModelTotalBytes,
        c.speechModelProgress?.stage,
        c.speechModelProgress?.percent,
        c.tinyAsr,
        c.tinyAsrError,
        c.tinyAsrMutating,
        c.tinyAsrDownloadingLanguage,
        c.tinyAsrDownloadDoneBytes,
        c.tinyAsrDownloadTotalBytes,
        c.iosVoiceEngine,
        c.mobileKeySounds,
        c.mobileKeySoundBusy,
        c.candidatePageSize,
        c.reduceMotion,
        c.busy,
        c.busyOutsideDeployment,
        c.accountUser,
        c.local,
        _listHash(c.installedPackages),
        c.activeSchemeKey,
        c.currentSchemaName,
        c.cloudPredictionSettings,
        _listHash(c.deploySteps),
        c.imeUiError,
      ]);

  static int _aboutPageFingerprint(AppController c, int noticesHash) =>
      Object.hashAll([
        noticesHash,
        c.checkingAppUpdate,
        c.appUpdate,
        c.appUpdateBusy,
        c.appUpdateAction,
        c.appUpdateProgress?.stage,
        c.appUpdateProgress?.percent,
        c.appUpdateError,
        c.appUpdateActionError,
        c.appUpdatePrereleases,
        c.appUpdateRuntime,
        c.canChangeAppUpdateChannel,
        c.versions,
        c.libjd,
        c.logSettings,
        c.logStatsText,
        c.busy,
        c.busyOutsideDeployment,
        c.syncingDictionary,
        c.operationLogCount,
      ]);

  void ensureBaseline(AppController c) {
    if (_initialized) return;
    _capture(c);
  }

  void _capture(AppController c) {
    final noticesHash = _noticesFingerprint(c);
    _initialized = true;
    _noticesHash = noticesHash;
    _navHash = _navFingerprint(c);
    _themeScheme = c.uiSettings?.colorScheme;
    _actionsHash = _actionsFingerprint(c);
    _shellChromeHash = _shellChromeFingerprint(c, noticesHash);
    _downloadProgressHash = _downloadProgressFingerprint(c);
    _inputPageHash = _inputPageFingerprint(c, noticesHash);
    _skinPageHash = _skinPageFingerprint(c, noticesHash);
    _marketPageHash = _marketPageFingerprint(c, noticesHash);
    _libraryPageHash = _libraryPageFingerprint(c, noticesHash);
    _aiPageHash = _aiPageFingerprint(c, noticesHash);
    _settingsPageHash = _settingsPageFingerprint(c, noticesHash);
    _aboutPageHash = _aboutPageFingerprint(c, noticesHash);
  }

  void dispatch(AppController c) {
    if (!_initialized) {
      _capture(c);
      // Notify any listener that attached before the first dispatch.
      notices.fire();
      navigation.fire();
      themeScheme.fire();
      actions.fire();
      shellChrome.fire();
      downloadProgress.fire();
      inputPage.fire();
      skinPage.fire();
      marketPage.fire();
      libraryPage.fire();
      aiPage.fire();
      settingsPage.fire();
      aboutPage.fire();
      return;
    }

    final noticesHash = _noticesFingerprint(c);
    final navHash = _navFingerprint(c);
    final scheme = c.uiSettings?.colorScheme;
    final actionsHash = _actionsFingerprint(c);
    final shellChromeHash = _shellChromeFingerprint(c, noticesHash);
    final downloadHash = _downloadProgressFingerprint(c);
    final inputHash = _inputPageFingerprint(c, noticesHash);
    final skinHash = _skinPageFingerprint(c, noticesHash);
    final marketHash = _marketPageFingerprint(c, noticesHash);
    final libraryHash = _libraryPageFingerprint(c, noticesHash);
    final aiHash = _aiPageFingerprint(c, noticesHash);
    final settingsHash = _settingsPageFingerprint(c, noticesHash);
    final aboutHash = _aboutPageFingerprint(c, noticesHash);

    if (noticesHash != _noticesHash) {
      _noticesHash = noticesHash;
      notices.fire();
    }
    if (navHash != _navHash) {
      _navHash = navHash;
      navigation.fire();
    }
    if (scheme != _themeScheme) {
      _themeScheme = scheme;
      themeScheme.fire();
    }
    if (actionsHash != _actionsHash) {
      _actionsHash = actionsHash;
      actions.fire();
    }
    if (shellChromeHash != _shellChromeHash) {
      _shellChromeHash = shellChromeHash;
      shellChrome.fire();
    }
    if (downloadHash != _downloadProgressHash) {
      _downloadProgressHash = downloadHash;
      downloadProgress.fire();
    }
    if (inputHash != _inputPageHash) {
      _inputPageHash = inputHash;
      inputPage.fire();
    }
    if (skinHash != _skinPageHash) {
      _skinPageHash = skinHash;
      skinPage.fire();
    }
    if (marketHash != _marketPageHash) {
      _marketPageHash = marketHash;
      marketPage.fire();
    }
    if (libraryHash != _libraryPageHash) {
      _libraryPageHash = libraryHash;
      libraryPage.fire();
    }
    if (aiHash != _aiPageHash) {
      _aiPageHash = aiHash;
      aiPage.fire();
    }
    if (settingsHash != _settingsPageHash) {
      _settingsPageHash = settingsHash;
      settingsPage.fire();
    }
    if (aboutHash != _aboutPageHash) {
      _aboutPageHash = aboutHash;
      aboutPage.fire();
    }
  }

  void dispose() {
    navigation.dispose();
    themeScheme.dispose();
    actions.dispose();
    shellChrome.dispose();
    notices.dispose();
    downloadProgress.dispose();
    inputPage.dispose();
    skinPage.dispose();
    marketPage.dispose();
    libraryPage.dispose();
    aiPage.dispose();
    settingsPage.dispose();
    aboutPage.dispose();
  }
}
