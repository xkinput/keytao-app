import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/platform/ios_host.dart';
import 'package:keytao/src/rust/api/core.dart'
    show
        AddonStatusDto,
        BatchAddUserWordsDto,
        DesktopAiShortcutsDto,
        DesktopEnglishSwitchKeyDto,
        DesktopSwitcherHotkeyDto,
        DesktopVoiceSettingsDto,
        GrammarModelItemDto,
        GrammarModelsOverviewDto,
        LuaActionDto,
        RimeDictPreviewDto,
        SpeechModelStatusDto,
        TinyAsrDownloadDto,
        TinyAsrLanguageDto,
        TinyAsrStatusDto,
        WanxiangGrammarStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

import 'view_fixture.dart' show ViewController;

DeployProgressDto _legacyDeployProgress(String message) => DeployProgressDto(
  packageKey: 'keytao',
  packageName: '键道',
  index: 1,
  total: 1,
  step: DeployStepDto.compile,
  legacyMessage: message,
  queuedPackageKeys: const [],
);

const installedLocal = LocalSchemaDto(
  installed: true,
  deployed: false,
  version: 'local',
  schemas: ['keytao'],
);
const deployedLocal = LocalSchemaDto(
  installed: true,
  deployed: true,
  version: 'local',
  schemas: ['keytao'],
);
const release = ReleaseInfoDto(
  version: 'new',
  name: 'Release',
  publishedAt: '',
  body: 'Release notes',
  downloadUrl: 'offline-keytao',
);
const extracted = <String, Object>{
  'mergedSchemas': ['custom'],
  'logs': ['[MERGED] default.custom.yaml'],
  'verify': [
    {'path': 'custom.schema.yaml', 'ok': false, 'note': 'missing'},
  ],
};
const result = InstallResultDto(
  mergedSchemas: ['custom'],
  logs: ['[MERGED] default.custom.yaml'],
  verify: [
    VerifyEntryDto(path: 'custom.schema.yaml', ok: false, note: 'missing'),
  ],
);
const emptyLog = DebugLogFileDto(lines: [], truncated: false);
const missingAddon = AddonStatusDto(
  englishAvailable: false,
  installed: false,
  deployed: false,
  version: '1',
);
const installedAddon = AddonStatusDto(
  englishAvailable: true,
  installed: true,
  deployed: true,
  version: '1',
);
const addonUpdate = AddonStatusDto(
  englishAvailable: true,
  installed: true,
  deployed: true,
  version: '1',
  latestVersion: '2',
);

final _fakeCandidatePanelThemes = jsonDecode(
  File('test/fixtures/candidate_panel_themes.json').readAsStringSync(),
) as Map<String, dynamic>;

// Only the external contract is mocked: no native libraries, HTTP or live roots.
class FakeCore implements RustLibApi {
  final calls = <String>[];
  final deployedPackages = <(String?, String?)>[];
  final preparedAddedWords = <(String, List<UserWordDto>)>[];
  final events = StreamController<BridgeEvent>.broadcast();
  LocalSchemaDto local = installedLocal;
  final latestRequests = <Completer<ReleaseInfoDto>>[];
  final schemeRequests = <String, Completer<SchemeReleaseDto>>{};
  List<SchemeUpdateDto> schemeUpdates = [];
  Completer<String>? schemeSyncState;
  final schemeSettings = <String, dynamic>{};
  final addonUpdateRequests = <String, Completer<AddonStatusDto>>{};
  AddonStatusDto addonStatus = missingAddon;
  AddonStatusDto wanxiangStatus = missingAddon;
  WanxiangGrammarStatusDto wanxiangGrammarStatus = WanxiangGrammarStatusDto(
    available: true,
    installed: false,
    version: '',
    size: BigInt.zero,
    enabledPackages: const [],
  );
  AddonStatusDto rimeIceStatus = missingAddon;
  AddonStatusDto rimeMintStatus = missingAddon;
  AddonStatusDto rimeFrostStatus = missingAddon;
  AddonStatusDto rimeLsspStatus = missingAddon;
  AddonStatusDto kagiroiStatus = missingAddon;
  AddonStatusDto jaroomajiStatus = missingAddon;
  AddonStatusDto bopomofoStatus = missingAddon;
  Completer<AddonStatusDto>? kagiroiManageGate;
  bool delayAddonUpdates = false;
  bool addonUpdateFails = false;
  bool delayReleases = false;
  bool updateFails = false;
  bool addonDeployProgress = false;
  String? addonPublicWarning;
  String? installFailure;
  final logFailures = <String>{};
  Completer<void>? logGate;
  Completer<void>? deployGate;
  final deployStarted = Completer<void>();
  String? deployFailure;
  String? deployWarning;
  EnglishModeDto english = EnglishModeDto.schema;
  AndroidImeInputSettingsDto? mobileInputSettings;
  bool inputEngineEnabled = true;
  SchemaListDto previewSchemaList = const SchemaListDto(current: null, schemas: []);
  int? configuredCandidatePageSize;
  CloudPredictionSettingsDto cloudPredictionSettings =
      const CloudPredictionSettingsDto(
        enabled: false,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 650,
        digitSelect: false,
        contextChars: 24,
      );
  String? previewResult;
  int previewCalls = 0;
  RimeDictPreviewDto Function(String text)? previewRimeDict;
  int onboardingWrites = 0;
  bool onboardingCompleted = true;
  Completer<void>? onboardingGate;
  SpeechModelStatusDto speechModelStatus = SpeechModelStatusDto(
    id: 'sensevoice-small',
    kind: 'none',
    installed: false,
    done: BigInt.zero,
    total: BigInt.zero,
    availableSize: BigInt.from(254208320),
  );
  Completer<SpeechModelStatusDto>? speechModelDownloadGate;
  Completer<void>? speechModelRemoteGate;
  String iosVoiceEngine = 'sensevoice';
  TinyAsrStatusDto tinyAsrStatus = defaultTinyAsrStatus();
  Completer<TinyAsrStatusDto>? tinyAsrLanguageGate;
  Completer<void>? tinyAsrRemoteGate;
  Future<TinyAsrStatusDto> Function(String id, bool enabled)?
  onSetTinyAsrLanguage;
  Future<TinyAsrStatusDto> Function(bool traditional)? onSetTinyAsrTraditional;
  Future<TinyAsrStatusDto> Function(String pack)? onDeleteTinyAsrPack;
  void Function()? onCancelSpeechModelDownload;
  void Function(String action, String key)? onSetDesktopAiShortcut;
  void Function(String key)? onSetDesktopVoiceHotkey;
  void Function(String engine)? onSetDesktopVoiceEngine;

  static TinyAsrStatusDto defaultTinyAsrStatus({
    Set<String> enabled = const {},
    Set<String> installedPacks = const {},
    bool traditional = false,
    bool withSizes = true,
    TinyAsrDownloadDto? downloading,
  }) {
    const specs = [
      ('zh', '中文', 'zh', 37248428, 49852403),
      ('yue', '粤语', 'yue', 39728127, 44359429),
      ('en', '英语', 'en-es-it-pt', 32201841, 36923569),
      ('ja', '日语', 'ja', 38764152, 43302166),
      ('ko', '韩语', 'ko', 37771646, 42241406),
    ];
    final packs = {...installedPacks};
    for (final (id, _, pack, _, _) in specs) {
      if (enabled.contains(id)) packs.add(pack);
    }
    var unpackedTotal = 0;
    for (final (_, _, pack, _, unpacked) in specs) {
      if (packs.contains(pack)) unpackedTotal += unpacked;
    }
    if (packs.isNotEmpty) {
      unpackedTotal += 4443098 + 2204103;
    }
    return TinyAsrStatusDto(
      languages: [
        for (final (id, name, pack, packed, _) in specs)
          TinyAsrLanguageDto(
            id: id,
            name: name,
            pack: pack,
            enabled: enabled.contains(id),
            installed: packs.contains(pack),
            size: withSizes ? BigInt.from(packed) : null,
          ),
      ],
      traditional: traditional,
      installedSize: BigInt.from(unpackedTotal),
      downloading: downloading,
      modelPath: enabled.isNotEmpty ? '/models/tinyasr/v1/tinyasr.json' : null,
      version: enabled.isNotEmpty ? 'v1' : null,
    );
  }

  Future<void> emitAddonDeployProgress() async {
    if (!addonDeployProgress) return;
    for (final message in ['正在部署 librime...', '部署完成', '已通知系统输入法重载']) {
      events.add(
        BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: _legacyDeployProgress(message),
        ),
      );
    }
    if (addonPublicWarning case final warning?) {
      events.add(
        BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: _legacyDeployProgress('系统搜索框方案未更新：$warning'),
        ),
      );
    }
    await settle();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected bridge call: ${invocation.memberName}');
  @override
  Stream<BridgeEvent> crateApiCoreCoreEvents() async* {
    yield const BridgeEvent(kind: BridgeEventKind.ready);
    yield* events.stream;
  }

  InputMemoryStateDto inputMemoryState = const InputMemoryStateDto(
    enabled: true,
    localCount: 0,
    consent: 'none',
    otherAccount: false,
    syncing: false,
  );
  CloudUsageDto? cloudUsage;
  Object? cloudUsageError;
  final Map<String, List<CloudItemDto>> cloudItems = {
    'theme': [],
    'keyboard': [],
  };
  Completer<InputMemoryStateDto>? syncInputMemoryGate;
  Completer<CloudItemsSyncResultDto>? syncCloudItemsGate;
  CloudItemsSyncResultDto? syncCloudItemsResult;
  bool applySyncedKeyboardResult = true;

  @override
  Future<LocalSchemaDto> crateApiCoreCheckLocalSchema() async => local;
  @override
  Future<InputMemoryStateDto> crateApiCoreGetInputMemoryState() async {
    calls.add('getInputMemoryState');
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreSetInputMemoryEnabled({
    required bool enabled,
  }) async {
    calls.add('setInputMemoryEnabled:$enabled');
    inputMemoryState = InputMemoryStateDto(
      enabled: enabled,
      localCount: inputMemoryState.localCount,
      cloudCount: inputMemoryState.cloudCount,
      lastSyncedAt: inputMemoryState.lastSyncedAt,
      consent: inputMemoryState.consent,
      otherAccount: inputMemoryState.otherAccount,
      syncing: inputMemoryState.syncing,
      error: inputMemoryState.error,
      reminder: inputMemoryState.reminder,
    );
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreAnswerCloudConsent({
    required bool allow,
  }) async {
    calls.add('answerCloudConsent:$allow');
    inputMemoryState = InputMemoryStateDto(
      enabled: inputMemoryState.enabled,
      localCount: inputMemoryState.localCount,
      cloudCount: inputMemoryState.cloudCount,
      lastSyncedAt: inputMemoryState.lastSyncedAt,
      consent: allow ? 'yes' : 'no',
      otherAccount: false,
      syncing: inputMemoryState.syncing,
      error: inputMemoryState.error,
      reminder: inputMemoryState.reminder,
    );
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreSyncInputMemory({
    required bool force,
  }) async {
    calls.add('syncInputMemory:$force');
    if (syncInputMemoryGate case final gate?) {
      return gate.future;
    }
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreClearInputMemory() async {
    calls.add('clearInputMemory');
    inputMemoryState = InputMemoryStateDto(
      enabled: inputMemoryState.enabled,
      localCount: 0,
      cloudCount: inputMemoryState.cloudCount != null ? 0 : null,
      lastSyncedAt: inputMemoryState.lastSyncedAt,
      consent: inputMemoryState.consent,
      otherAccount: inputMemoryState.otherAccount,
      syncing: false,
      error: null,
      reminder: null,
    );
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreDismissInputMemoryReminder({
    required int step,
  }) async {
    calls.add('dismissInputMemoryReminder:$step');
    inputMemoryState = InputMemoryStateDto(
      enabled: inputMemoryState.enabled,
      localCount: inputMemoryState.localCount,
      cloudCount: inputMemoryState.cloudCount,
      lastSyncedAt: inputMemoryState.lastSyncedAt,
      consent: inputMemoryState.consent,
      otherAccount: inputMemoryState.otherAccount,
      syncing: inputMemoryState.syncing,
      error: inputMemoryState.error,
      reminder: null,
    );
    return inputMemoryState;
  }

  @override
  Future<CloudUsageDto> crateApiCoreGetCloudUsage() async {
    calls.add('getCloudUsage');
    if (cloudUsageError case final err?) throw err;
    return cloudUsage ??
        const CloudUsageDto(
          tier: 'free',
          themes: CloudUsageCountDto(used: 0, limit: 3),
          keyboards: CloudUsageCountDto(used: 0, limit: 3),
          schemes: CloudUsageCountDto(used: 0, limit: 3),
        );
  }

  @override
  Future<List<CloudItemDto>> crateApiCoreListCloudItems({
    required String kind,
  }) async {
    calls.add('listCloudItems:$kind');
    return List<CloudItemDto>.from(cloudItems[kind] ?? const []);
  }

  @override
  Future<CloudItemDto> crateApiCoreSetCloudItemSynced({
    required String kind,
    required String key,
    required bool synced,
  }) async {
    calls.add('setCloudItemSynced:$kind:$key:$synced');
    final list = cloudItems[kind] ?? const <CloudItemDto>[];
    final current = list.firstWhere((item) => item.key == key);
    final updated = CloudItemDto(
      kind: current.kind,
      key: current.key,
      name: current.name,
      local: current.local,
      cloud: synced,
      synced: synced,
      size: current.size,
      updatedAt: current.updatedAt,
      hasImage: current.hasImage,
      state: synced ? 'changed' : 'off',
    );
    cloudItems[kind] = [
      for (final item in list) item.key == key ? updated : item,
    ];
    return updated;
  }

  @override
  Future<CloudItemDto> crateApiCoreDownloadCloudItem({
    required String kind,
    required String key,
  }) async {
    calls.add('downloadCloudItem:$kind:$key');
    final list = cloudItems[kind] ?? const <CloudItemDto>[];
    final current = list.firstWhere((item) => item.key == key);
    final updated = CloudItemDto(
      kind: current.kind,
      key: current.key,
      name: current.name,
      local: true,
      cloud: true,
      synced: true,
      size: current.size,
      updatedAt: current.updatedAt,
      hasImage: current.hasImage,
      state: 'synced',
    );
    cloudItems[kind] = [
      for (final item in list) item.key == key ? updated : item,
    ];
    return updated;
  }

  @override
  Future<void> crateApiCoreDeleteCloudItem({
    required String kind,
    required String key,
  }) async {
    calls.add('deleteCloudItem:$kind:$key');
    final list = cloudItems[kind] ?? const <CloudItemDto>[];
    cloudItems[kind] = [
      for (final item in list)
        if (item.key != key || item.local) item,
    ];
  }

  @override
  Future<CloudItemsSyncResultDto> crateApiCoreSyncCloudItems({
    required bool force,
  }) async {
    calls.add('syncCloudItems:$force');
    if (syncCloudItemsGate case final gate?) {
      return gate.future;
    }
    return syncCloudItemsResult ??
        CloudItemsSyncResultDto(
          items: [
            ...?cloudItems['theme'],
            ...?cloudItems['keyboard'],
          ],
          themesChanged: false,
          keyboardsChanged: false,
        );
  }

  @override
  Future<bool> crateApiCoreApplySyncedKeyboard({required String id}) async {
    calls.add('applySyncedKeyboard:$id');
    return applySyncedKeyboardResult;
  }
  @override
  Future<String> crateApiCoreInputEngine() async => 'rime';
  @override
  Future<bool> crateApiCoreInputEngineEnabled() async => inputEngineEnabled;
  @override
  Future<void> crateApiCoreSetInputEngineEnabled({required bool enabled}) async {
    inputEngineEnabled = enabled;
  }
  @override
  Future<LibjdStatusDto> crateApiCoreLibjdStatus() async =>
      const LibjdStatusDto(available: false);
  @override
  Future<String?> crateApiCoreActiveSchemaLogoPath() async => null;
  @override
  Future<List<SchemaSwitchDto>> crateApiCoreGetSchemaSwitches() async => [];
  @override
  Future<SchemaListDto> crateApiCoreGetSchemas() async => previewSchemaList;
  void Function(String schemaId)? onSelectSchema;
  @override
  Future<void> crateApiCoreSelectSchema({required String schemaId}) async {
    calls.add('selectSchema:$schemaId');
    onSelectSchema?.call(schemaId);
  }
  @override
  RimeDictPreviewDto crateApiCorePreviewRimeDictText({required String text}) =>
      previewRimeDict?.call(text) ??
      const RimeDictPreviewDto(validCount: 1, invalidCount: 0);

  @override
  Future<String> crateApiCorePreviewCandidates({int? size}) async {
    previewCalls++;
    return previewResult ?? (throw StateError('Preview unavailable'));
  }

  @override
  String crateApiCoreResolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double fontSize,
    required bool systemDark,
    double? cornerRadius,
    required String backgroundColor,
  }) {
    final dark =
        colorScheme == UiColorSchemeDto.dark ||
        (colorScheme == UiColorSchemeDto.auto && systemDark);
    return jsonEncode(_fakeCandidatePanelThemes[dark ? 'dark' : 'light']);
  }
  @override
  Future<int?> crateApiCoreGetCandidatePageSize() async =>
      configuredCandidatePageSize;
  @override
  Future<int?> crateApiCoreSetCandidatePageSize({int? size}) async => size;
  @override
  Future<CloudPredictionSettingsDto>
  crateApiCoreGetCloudPredictionSettings() async => cloudPredictionSettings;
  @override
  Future<CloudPredictionSettingsDto> crateApiCoreSetCloudPredictionSettings({
    required CloudPredictionSettingsDto settings,
  }) async {
    cloudPredictionSettings = settings;
    return settings;
  }
  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async =>
      [];
  @override
  Future<List<IsolatedPackageDto>> crateApiCoreIsolatedPackages() async => [];
  @override
  Future<List<SchemeUpdateDto>> crateApiCoreCheckSchemeUpdates({String? schemeKey}) async =>
      schemeUpdates.where((row) => schemeKey == null || row.schemeKey == schemeKey).toList();
  @override
  Future<Map<String, BigInt>> crateApiCoreSchemeDownloadSizes() async => {};
  @override
  Future<Map<String, String>> crateApiCoreGetDismissedSchemeUpdates() async =>
      {};
  @override
  Future<AddonStatusDto> crateApiCoreAddonSchemaStatus({
    required String id,
  }) async => addonStatus;
  @override
  Future<AddonStatusDto> crateApiCoreWanxiangStatus() async =>
      wanxiangStatus;
  @override
  Future<WanxiangGrammarStatusDto> crateApiCoreWanxiangGrammarStatus() async =>
      wanxiangGrammarStatus;
  @override
  Future<WanxiangGrammarStatusDto> crateApiCoreManageWanxiangGrammar({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('wanxiangGrammar:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return wanxiangGrammarStatus = WanxiangGrammarStatusDto(
      available: true,
      installed: installed,
      version: installed ? 'LTS' : '',
      size: BigInt.zero,
      enabledPackages: installed ? wanxiangGrammarStatus.enabledPackages : const [],
    );
  }
  @override
  Future<WanxiangGrammarStatusDto> crateApiCoreSetPackageWanxiangGrammar({
    required String packageKey,
    required bool enabled,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('pkgWanxiangGrammar:$packageKey:$enabled');
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    final updated = {...wanxiangGrammarStatus.enabledPackages};
    if (enabled) {
      updated.add(packageKey);
    } else {
      updated.remove(packageKey);
    }
    return wanxiangGrammarStatus = WanxiangGrammarStatusDto(
      available: wanxiangGrammarStatus.available,
      installed: wanxiangGrammarStatus.installed,
      version: wanxiangGrammarStatus.version,
      size: wanxiangGrammarStatus.size,
      enabledPackages: updated.toList()..sort(),
    );
  }
  @override
  Future<GrammarModelsOverviewDto> crateApiCoreGrammarModelsStatus({
    required FutureOr<String> Function() androidDeploy,
  }) async =>
      GrammarModelsOverviewDto(
        available: wanxiangGrammarStatus.available,
        models: [
          GrammarModelItemDto(
            id: 'wanxiang-lts-zh-hans',
            name: '万象语法模型（简体）',
            shortName: '万象·简体',
            description: '简体大语料模型',
            repoUrl: 'https://github.com/amzxyz/rime-wanxiang-data',
            installed: wanxiangGrammarStatus.installed,
            version: wanxiangGrammarStatus.version,
            size: wanxiangGrammarStatus.size,
          ),
        ],
        packageModels: {
          for (final pkg in wanxiangGrammarStatus.enabledPackages)
            pkg: 'wanxiang-lts-zh-hans',
        },
      );
  @override
  Future<GrammarModelsOverviewDto> crateApiCoreManageGrammarModel({
    required String modelId,
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('grammarModel:$modelId:$installed');
    return crateApiCoreGrammarModelsStatus(androidDeploy: androidDeploy);
  }
  @override
  Future<GrammarModelsOverviewDto> crateApiCoreSetPackageGrammarModel({
    String? schemaId,
    required String packageKey,
    String? modelId,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('pkgGrammarModel:$packageKey:${modelId ?? 'off'}');
    return crateApiCoreGrammarModelsStatus(androidDeploy: androidDeploy);
  }
  @override
  Future<void> crateApiCoreCancelWanxiangGrammarDownload() async {
    calls.add('cancelWanxiangGrammar');
  }
  @override
  Future<void> crateApiCoreCancelSchemeDownload() async {
    calls.add('cancelSchemeDownload');
    if (kagiroiManageGate case final gate? when !gate.isCompleted) {
      gate.completeError(StateError(AppStrings.downloadCancelled));
    }
  }
  @override
  Future<AddonStatusDto> crateApiCoreRimeIceStatus() async => rimeIceStatus;
  @override
  Future<AddonStatusDto> crateApiCoreRimeMintStatus() async => rimeMintStatus;
  @override
  Future<AddonStatusDto> crateApiCoreRimeFrostStatus() async => rimeFrostStatus;
  @override
  Future<AddonStatusDto> crateApiCoreRimeLsspStatus() async => rimeLsspStatus;
  @override
  Future<AddonStatusDto> crateApiCoreKagiroiStatus() async => kagiroiStatus;
  @override
  Future<AddonStatusDto> crateApiCoreJaroomajiStatus() async => jaroomajiStatus;
  @override
  Future<AddonStatusDto> crateApiCoreBopomofoStatus() async => bopomofoStatus;
  @override
  Future<AddonStatusDto> crateApiCoreCheckAddonUpdate({required String id}) async {
    calls.add('addonUpdate:$id');
    if (addonUpdateFails) throw StateError('offline add-on update');
    if (delayAddonUpdates) {
      final request = Completer<AddonStatusDto>();
      addonUpdateRequests[id] = request;
      return request.future;
    }
    return addonUpdate;
  }
  @override
  Future<MacosImeStatusDto> crateApiCoreMacosImeStatus() async =>
      const MacosImeStatusDto(
        installed: true,
        message: '',
      );
  @override
  Future<ComponentVersionsDto> crateApiCoreGetComponentVersions() async =>
      const ComponentVersionsDto(appVersion: 'test');
  @override
  Future<ImeUiSettingsDto> crateApiCoreGetImeUiSettings() async =>
      const ImeUiSettingsDto(
        colorScheme: UiColorSchemeDto.auto,
        effectiveColorScheme: EffectiveColorSchemeDto.light,
        orientation: PanelOrientationDto.horizontal,
        embeddedComposition: false,
        hideCandidatePanel: false,
        showTrayModeIndicator: true,
        effectiveEmbeddedComposition: false,
        accentColor: '#3B73D9',
        cornerRadius: null,
        backgroundColor: '',
        fontSize: 20,
        themeExists: false,
        message: '',
      );
  @override
  Future<EnglishModeDto> crateApiCoreGetDesktopEnglishMode() async {
    calls.add('englishMode');
    return english;
  }

  @override
  Future<AndroidImeInputSettingsDto>
  crateApiCoreGetAndroidImeInputSettings() async {
    calls.add('mobileEnglishMode');
    return mobileInputSettings!;
  }

  @override
  Future<MobileKeySoundSettingsDto>
  crateApiCoreGetMobileKeySoundSettings() async =>
      const MobileKeySoundSettingsDto(
        enabled: true,
        volume: 100,
        profile: 'system',
        library_: [],
        soundsDir: '/tmp/key-sounds',
        message: '',
      );

  @override
  Future<String> crateApiCoreGetMobileToolbarButtons() async => '[]';

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      const [];

  @override
  Future<ActiveKeyboardStatusDto> crateApiCoreGetActiveKeyboardStatus() async =>
      const ActiveKeyboardStatusDto(
        id: 'keytao.qwerty26',
        name: '标准 26 键',
      );

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async => null;

  String desktopSwitchKey = 'schema';
  List<String> desktopSchemaSwitchKeys = const ['Shift_L'];
  void Function(String key)? onSetDesktopEnglishSwitchKey;

  @override
  Future<DesktopEnglishSwitchKeyDto>
  crateApiCoreGetDesktopEnglishSwitchKey() async => DesktopEnglishSwitchKeyDto(
    key: desktopSwitchKey,
    schemaKeys: desktopSchemaSwitchKeys,
  );

  @override
  Future<DesktopEnglishSwitchKeyDto> crateApiCoreSetDesktopEnglishSwitchKey({
    required String key,
  }) async {
    calls.add('setDesktopEnglishSwitchKey:$key');
    desktopSwitchKey = key;
    onSetDesktopEnglishSwitchKey?.call(key);
    return DesktopEnglishSwitchKeyDto(
      key: desktopSwitchKey,
      schemaKeys: desktopSchemaSwitchKeys,
    );
  }

  String desktopSwitcherHotkey = 'schema';
  List<String> desktopSchemaSwitcherHotkeys = const ['Control+grave'];
  void Function(String key)? onSetDesktopSwitcherHotkey;
  String desktopAiAssistantHotkey = 'Control+Alt+a';
  String desktopAiLiveTranslateHotkey = 'Control+Alt+t';
  String desktopAiLivePolishHotkey = 'Control+Alt+p';
  String desktopVoiceHotkey = 'Control+Alt+r';
  String desktopVoiceEngine = 'system';

  @override
  Future<DesktopSwitcherHotkeyDto>
  crateApiCoreGetDesktopSwitcherHotkey() async => DesktopSwitcherHotkeyDto(
    key: desktopSwitcherHotkey,
    schemaKeys: desktopSchemaSwitcherHotkeys,
  );

  @override
  Future<DesktopSwitcherHotkeyDto> crateApiCoreSetDesktopSwitcherHotkey({
    required String key,
  }) async {
    calls.add('setDesktopSwitcherHotkey:$key');
    desktopSwitcherHotkey = key;
    onSetDesktopSwitcherHotkey?.call(key);
    return DesktopSwitcherHotkeyDto(
      key: desktopSwitcherHotkey,
      schemaKeys: desktopSchemaSwitcherHotkeys,
    );
  }

  @override
  Future<DesktopAiShortcutsDto> crateApiCoreGetDesktopAiShortcuts() async {
    calls.add('getDesktopAiShortcuts');
    return DesktopAiShortcutsDto(
      assistant: desktopAiAssistantHotkey,
      liveTranslate: desktopAiLiveTranslateHotkey,
      livePolish: desktopAiLivePolishHotkey,
    );
  }

  @override
  Future<DesktopAiShortcutsDto> crateApiCoreSetDesktopAiShortcut({
    required String action,
    required String key,
  }) async {
    calls.add('setDesktopAiShortcut:$action:$key');
    switch (action) {
      case 'assistant':
        desktopAiAssistantHotkey = key;
      case 'live_translate':
        desktopAiLiveTranslateHotkey = key;
      case 'live_polish':
        desktopAiLivePolishHotkey = key;
    }
    onSetDesktopAiShortcut?.call(action, key);
    return DesktopAiShortcutsDto(
      assistant: desktopAiAssistantHotkey,
      liveTranslate: desktopAiLiveTranslateHotkey,
      livePolish: desktopAiLivePolishHotkey,
    );
  }

  @override
  Future<DesktopVoiceSettingsDto> crateApiCoreGetDesktopVoiceSettings() async {
    calls.add('getDesktopVoiceSettings');
    return DesktopVoiceSettingsDto(
      hotkey: desktopVoiceHotkey,
      engine: desktopVoiceEngine,
    );
  }

  @override
  Future<DesktopVoiceSettingsDto> crateApiCoreSetDesktopVoiceHotkey({
    required String key,
  }) async {
    calls.add('setDesktopVoiceHotkey:$key');
    desktopVoiceHotkey = key;
    onSetDesktopVoiceHotkey?.call(key);
    return DesktopVoiceSettingsDto(
      hotkey: desktopVoiceHotkey,
      engine: desktopVoiceEngine,
    );
  }

  @override
  Future<DesktopVoiceSettingsDto> crateApiCoreSetDesktopVoiceEngine({
    required String engine,
  }) async {
    calls.add('setDesktopVoiceEngine:$engine');
    desktopVoiceEngine = engine;
    onSetDesktopVoiceEngine?.call(engine);
    return DesktopVoiceSettingsDto(
      hotkey: desktopVoiceHotkey,
      engine: desktopVoiceEngine,
    );
  }

  @override
  Future<String> crateApiCoreGetVoiceEngine() async {
    calls.add('getVoiceEngine');
    return iosVoiceEngine;
  }

  @override
  Future<String> crateApiCoreSetVoiceEngine({required String engine}) async {
    calls.add('setVoiceEngine:$engine');
    iosVoiceEngine = engine;
    return iosVoiceEngine;
  }

  @override
  Future<TinyAsrStatusDto> crateApiCoreTinyAsrStatus({
    required bool checkRemote,
  }) async {
    calls.add('tinyAsrStatus:$checkRemote');
    final status = tinyAsrStatus;
    if (checkRemote) await tinyAsrRemoteGate?.future;
    return status;
  }

  @override
  Future<TinyAsrStatusDto> crateApiCoreSetTinyAsrLanguage({
    required String id,
    required bool enabled,
  }) async {
    calls.add('setTinyAsrLanguage:$id:$enabled');
    if (onSetTinyAsrLanguage case final handler?) {
      return tinyAsrStatus = await handler(id, enabled);
    }
    if (tinyAsrLanguageGate case final gate?) {
      tinyAsrLanguageGate = null;
      return tinyAsrStatus = await gate.future;
    }
    final nextEnabled = {
      for (final lang in tinyAsrStatus.languages)
        if (lang.enabled) lang.id,
    };
    final nextPacks = {
      for (final lang in tinyAsrStatus.languages)
        if (lang.installed) lang.pack,
    };
    if (enabled) {
      nextEnabled.add(id);
      for (final lang in tinyAsrStatus.languages) {
        if (lang.id == id) nextPacks.add(lang.pack);
      }
    } else {
      nextEnabled.remove(id);
    }
    return tinyAsrStatus = defaultTinyAsrStatus(
      enabled: nextEnabled,
      installedPacks: nextPacks,
      traditional: tinyAsrStatus.traditional,
      withSizes: tinyAsrStatus.languages.any((lang) => lang.size != null),
    );
  }

  @override
  Future<TinyAsrStatusDto> crateApiCoreSetTinyAsrTraditional({
    required bool traditional,
  }) async {
    calls.add('setTinyAsrTraditional:$traditional');
    if (onSetTinyAsrTraditional case final handler?) {
      return tinyAsrStatus = await handler(traditional);
    }
    return tinyAsrStatus = TinyAsrStatusDto(
      languages: tinyAsrStatus.languages,
      traditional: traditional,
      installedSize: tinyAsrStatus.installedSize,
      downloading: tinyAsrStatus.downloading,
      modelPath: tinyAsrStatus.modelPath,
      version: tinyAsrStatus.version,
    );
  }

  @override
  Future<TinyAsrStatusDto> crateApiCoreDeleteTinyAsrPack({
    required String pack,
  }) async {
    calls.add('deleteTinyAsrPack:$pack');
    if (onDeleteTinyAsrPack case final handler?) {
      return tinyAsrStatus = await handler(pack);
    }
    if (tinyAsrStatus.languages.any((lang) => lang.pack == pack && lang.enabled)) {
      throw StateError('无法删除使用中的语言包');
    }
    final nextEnabled = {
      for (final lang in tinyAsrStatus.languages)
        if (lang.enabled) lang.id,
    };
    final nextPacks = {
      for (final lang in tinyAsrStatus.languages)
        if (lang.installed && lang.pack != pack) lang.pack,
    };
    return tinyAsrStatus = defaultTinyAsrStatus(
      enabled: nextEnabled,
      installedPacks: nextPacks,
      traditional: tinyAsrStatus.traditional,
      withSizes: tinyAsrStatus.languages.any((lang) => lang.size != null),
    );
  }

  @override
  Future<SpeechModelStatusDto> crateApiCoreSpeechModelStatus({
    required bool checkRemote,
  }) async {
    calls.add('speechModelStatus:$checkRemote');
    final status = speechModelStatus;
    if (checkRemote) await speechModelRemoteGate?.future;
    return status;
  }

  @override
  Future<SpeechModelStatusDto> crateApiCoreDownloadSpeechModel() async {
    calls.add('downloadSpeechModel');
    if (speechModelDownloadGate case final gate?) {
      speechModelStatus = await gate.future;
      return speechModelStatus;
    }
    final size = speechModelStatus.availableSize ?? BigInt.from(254208320);
    return speechModelStatus = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'ready',
      installed: true,
      done: BigInt.zero,
      total: BigInt.zero,
      version: '2026-06-21-test',
      size: size,
      installedVersion: '2026-06-21-test',
      installedSize: size,
      availableVersion: '2026-06-21-test',
      availableSize: size,
    );
  }

  @override
  Future<void> crateApiCoreCancelSpeechModelDownload() async {
    calls.add('cancelSpeechModelDownload');
    onCancelSpeechModelDownload?.call();
  }

  @override
  Future<SpeechModelStatusDto> crateApiCoreDeleteSpeechModel() async {
    calls.add('deleteSpeechModel');
    final size =
        speechModelStatus.availableSize ??
        speechModelStatus.installedSize ??
        BigInt.from(254208320);
    return speechModelStatus = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'none',
      installed: false,
      done: BigInt.zero,
      total: BigInt.zero,
      availableVersion: '2026-06-21-test',
      availableSize: size,
    );
  }

  @override
  Future<AppUpdateDto> crateApiCoreCheckAppUpdate() async {
    calls.add('update');
    if (updateFails) throw StateError('offline update');
    return const AppUpdateDto(
      hasUpdate: true,
      latestVersion: '2',
      currentVersion: '1',
      releaseUrl: 'offline-update',
    );
  }

  @override
  Future<ReleaseInfoDto> crateApiCoreFetchLatestRelease() {
    calls.add('latest');
    if (!delayReleases) return Future.value(release);
    final request = Completer<ReleaseInfoDto>();
    latestRequests.add(request);
    return request.future;
  }

  @override
  Future<SchemeReleaseDto> crateApiCoreFetchSchemeRelease({
    required String scheme,
  }) {
    calls.add('release:$scheme');
    return (schemeRequests[scheme] = Completer<SchemeReleaseDto>()).future;
  }

  @override
  Future<String> crateApiCoreGetSchemeSyncState() =>
      schemeSyncState?.future ??
      Future.value(jsonEncode({'settings': schemeSettings}));

  @override
  Future<String> crateApiCoreApplySchemeProfile({
    required String profileJson,
  }) async => profileJson;

  @override
  Future<List<PackageSchemaDto>> crateApiCorePackageSchemas({
    required String schemeKey,
    bool? includeModelTranslators,
  }) async => const [
    PackageSchemaDto(id: 'default', name: 'Default', selected: true),
  ];

  @override
  Future<void> crateApiCoreRemoveDownloadedArchive({
    required String path,
  }) async {
    calls.add('remove:$path');
  }

  @override
  Future<InstallResultDto> crateApiCoreFinishAndroidInstall({
    required String resultJson,
    required String schemeKey,
    String? version,
  }) async {
    calls.add('finish');
    expect(jsonDecode(resultJson), extracted);
    return result;
  }

  @override
  Future<InstallResultDto> crateApiCoreInstallSchemeFromUrl({
    required String url,
    required String schemeKey,
    String? version,
  }) async {
    calls.add('install:$url');
    if (installFailure != null) throw StateError(installFailure!);
    return result;
  }

  @override
  Future<AddonStatusDto> crateApiCoreAddonSchemaInstall({
    required String id,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('addonInstall:$id');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return addonStatus = installedAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreAddonSchemaUninstall({
    required String id,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('addonUninstall:$id');
    await emitAddonDeployProgress();
    english = EnglishModeDto.ascii;
    return addonStatus = missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageWanxiang({
    required bool installed,
    required String variant,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('wanxiang:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return AddonStatusDto(
      installed: installed,
      deployed: installed,
      version: '1',
      englishAvailable: false,
      variant: installed ? variant : null,
    );
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeIce({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('rimeIce:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return rimeIceStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeMint({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('rimeMint:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return rimeMintStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeFrost({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('rimeFrost:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return rimeFrostStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeLssp({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('rimeLssp:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return rimeLsspStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageKagiroi({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('kagiroi:$installed');
    if (kagiroiManageGate case final gate?) {
      return await gate.future;
    }
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return kagiroiStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageJaroomaji({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('jaroomaji:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return jaroomajiStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageBopomofo({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    calls.add('bopomofo:$installed');
    await emitAddonDeployProgress();
    final failure = await androidDeploy();
    calls.add('callback:$failure');
    if (failure.isNotEmpty) throw StateError(failure);
    return bopomofoStatus = installed ? installedAddon : missingAddon;
  }

  @override
  Future<void> crateApiCoreDeployAndroid({
    required FutureOr<String> Function() androidDeploy,
  }) async {
    final failure = await androidDeploy();
    if (failure.isNotEmpty) throw StateError(failure);
  }

  @override
  Future<DeployResultDto> crateApiCoreDeployDefault() async {
    calls.add('deployDefault');
    if (!deployStarted.isCompleted) deployStarted.complete();
    await deployGate?.future;
    if (deployFailure != null) throw StateError(deployFailure!);
    local = deployedLocal;
    return DeployResultDto(
      success: true,
      message: 'done',
      warning: deployWarning,
    );
  }

  @override
  Future<void> crateApiCorePrepareQuickAddDeploy({required String packageKey, required List<UserWordDto> words}) async {
    preparedAddedWords.add((packageKey, words));
  }

  @override
  Future<DeployResultDto> crateApiCoreDeployActivePackage({
    required FutureOr<String> Function() androidDeploy,
    String? packageKey,
    String? schemaId,
  }) async {
    deployedPackages.add((packageKey, schemaId));
    calls.add('deployActivePackage');
    if (!deployStarted.isCompleted) deployStarted.complete();
    await deployGate?.future;
    if (deployFailure != null) throw StateError(deployFailure!);
    final failure = await androidDeploy();
    if (failure.isNotEmpty) throw StateError(failure);
    local = deployedLocal;
    return DeployResultDto(
      success: true,
      message: 'done',
      warning: deployWarning,
    );
  }

  @override
  Future<LuaActionDto?> crateApiCoreClaimPendingLuaAction() async => null;

  @override
  Future<BatchAddUserWordsDto> crateApiCoreAddUserWordsBatch({
    required String schemeKey,
    required String text,
  }) async => BatchAddUserWordsDto(
    addedCount: BigInt.zero,
    duplicateCount: BigInt.zero,
    invalidLines: const [],
    addedEntries: const [],
  );

  @override
  Future<OnboardingDto> crateApiCoreOnboarding() async {
    calls.add('onboarding');
    await onboardingGate?.future;
    return OnboardingDto(completed: onboardingCompleted);
  }

  @override
  Future<void> crateApiCoreCompleteOnboarding() async {
    onboardingWrites++;
    onboardingCompleted = true;
  }

  @override
  Future<RuntimeLogSettingsDto> crateApiCoreGetRuntimeLogSettings() async {
    calls.add('settings');
    if (logFailures.contains('settings')) throw StateError('settings');
    return RuntimeLogSettingsDto(
      enabled: true,
      level: RuntimeLogLevelDto.info,
      logDir: '/logs',
      files: [RuntimeLogFileInfoDto(name: 'test.log', size: BigInt.from(2048))],
      fileCount: 1,
      totalBytes: BigInt.from(2048),
    );
  }

  @override
  Future<DebugLogFileDto> crateApiCoreReadRuntimeLog({int? maxLines}) async {
    calls.add('runtime');
    expect(maxLines, isNull);
    await logGate?.future;
    if (logFailures.contains('runtime')) throw StateError('runtime');
    return const DebugLogFileDto(lines: ['runtime'], truncated: true);
  }

  @override
  Future<DebugLogsDto> crateApiCoreReadDebugLogs() async {
    calls.add('system');
    if (logFailures.contains('system')) throw StateError('system');
    return const DebugLogsDto(
      ime: DebugLogFileDto(lines: ['ime'], truncated: true),
      app: emptyLog,
    );
  }
}

class FakeAndroid extends AndroidHost {
  FakeAndroid(this.calls);
  final List<String> calls;
  final progress = StreamController<InstallProgressDto>.broadcast();
  Map<String, dynamic> permission = {'granted': true, 'writable': true};
  bool failDeploy = false;
  bool deployed = true;
  @override
  Stream<InstallProgressDto> get installProgress => progress.stream;
  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async {
    calls.add('permission');
    return permission;
  }

  @override
  Future<Map<String, dynamic>> imeStatus() async => {
    'enabled': true,
    'selected': true,
  };

  final selectedVoiceEngines = <String?>[];
  Map<String, dynamic>? voiceStatusOverride;
  Map<String, dynamic> Function(String? component)? onSetVoiceEngine;

  @override
  Future<Map<String, dynamic>> voiceInputStatus() async {
    calls.add('voiceInputStatus');
    return voiceStatusOverride ??
        {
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

  @override
  Future<Map<String, dynamic>> setVoiceEngine(String? component) async {
    calls.add('setVoiceEngine:${component ?? 'system'}');
    selectedVoiceEngines.add(component);
    if (onSetVoiceEngine case final handler?) {
      return voiceStatusOverride = handler(component);
    }
    return voiceStatusOverride = {
      ...(voiceStatusOverride ?? await voiceInputStatus()),
      'preferredEngineComponent': component,
      'usesSenseVoice': component == 'keytao:sensevoice',
      'usesSystemDefault': component == null,
    };
  }
  @override
  Future<void> openStoragePermissionSettings() async {
    calls.add('permissionSettings');
  }

  @override
  Future<Map<String, dynamic>> deployImeData() async {
    calls.add('deployImeData');
    if (failDeploy) {
      throw PlatformException(code: 'deploy', message: 'deploy failed');
    }
    return {'deployed': deployed, 'message': ''};
  }
}

Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeCore core;
  late FakeAndroid android;
  late AppController controller;
  AppController create({bool mobile = true}) => AppController(
    info: BridgeInfo(
      platform: mobile ? BridgePlatform.android : BridgePlatform.macOs,
      appVersion: 'test',
      userRoot: '/isolated/key tao',
    ),
    android: android,
  );

  setUp(() {
    core = FakeCore();
    android = FakeAndroid(core.calls);
    RustLib.initMock(api: core);
    controller = create();
  });
  tearDown(() async {
    controller.dispose();
    await core.events.close();
    await android.progress.close();
    RustLib.dispose();
  });

  test('deployment keeps its lock while independent actions wait in order', () async {
    final release = Completer<void>();
    final actions = <String>[];
    final deploy = controller.run(() async {
      controller.operation = OperationKind.deploy;
      await release.future;
      controller.operation = null;
      actions.add('deployed');
    });
    final refresh = controller.run(
      () async => actions.add('refreshed'),
      waitForDeployment: true,
    );
    final model = controller.run(
      () async => actions.add('model downloaded'),
      waitForDeployment: true,
    );
    expect(controller.busy, isTrue);
    expect(controller.busyOutsideDeployment, isFalse);
    expect(controller.canSaveTheme, isTrue);
    expect(await controller.run(() async => actions.add('engine changed')), isFalse);
    expect(actions, isEmpty);
    release.complete();
    expect(await deploy, isTrue);
    expect(await refresh, isTrue);
    expect(await model, isTrue);
    expect(actions, ['deployed', 'refreshed', 'model downloaded']);
    expect(controller.busy, isFalse);
  });

  test('algorithm toggle preserves the preferred engine and clears preview', () async {
    controller.dispose();
    controller = create(mobile: false)
      ..inputEngine = 'libjd_engine'
      ..candidatePreviewCandidates = [(text: '候选', comment: '')];
    expect(await controller.setInputEngineEnabled(false), isTrue);
    expect(core.inputEngineEnabled, isFalse);
    expect(controller.candidatePreviewCandidates, isEmpty);
    expect(controller.prefersLibjd, isTrue);
    expect(await controller.setInputEngineEnabled(true), isTrue);
    expect(core.inputEngineEnabled, isTrue);
  });

  test('every managed scheme uses the download action label', () {
    controller.addon = controller.wanxiang = missingAddon;
    for (final slot in controller.rimeAddons.values) {
      slot.status = missingAddon;
    }
    expect([
      controller.installButtonLabel,
      controller.addonButtonLabel,
      controller.wanxiangButtonLabel,
      ...controller.rimeAddons.values.map((slot) => slot.buttonLabel),
    ], everyElement(AppStrings.download));
    controller.wanxiang = installedAddon;
    controller.selectWanxiangVariant('pure');
    expect(controller.wanxiangButtonLabel, AppStrings.download);
  });

  test('add-on status uses the same installed and active vocabulary', () {
    expect(controller.rimeAddonStatusText('rime_ice'), AppStrings.checking);
    controller.rimeAddons['rime_ice']!.status = missingAddon;
    expect(controller.rimeAddonStatusText('rime_ice'), AppStrings.notInstalled);
    controller.rimeAddons['rime_ice']!.status = installedAddon;
    controller.local = deployedLocal;
    expect(controller.rimeAddonStatusText('rime_ice'), '已安装 · 1');
    controller.rimeAddons['rime_ice']!.latestVersion = '2';
    expect(controller.rimeAddonStatusText('rime_ice'), '可更新 · 1');
    controller.local = const LocalSchemaDto(
      installed: true,
      deployed: true,
      schemas: ['rime_ice'],
    );
    expect(controller.rimeAddonStatusText('rime_ice'), '使用中 · 1');
    controller.rimeAddons['rime_ice']!.status = const AddonStatusDto(
      installed: true,
      deployed: false,
      version: '1',
      englishAvailable: false,
    );
    expect(controller.rimeAddonStatusText('rime_ice'), '待部署 · 1');
    controller.local = deployedLocal;
    controller.rimeAddons['rime_ice']!.latestVersion = null;
    expect(controller.rimeAddonStatusText('rime_ice'), '待部署 · 1');
  });

  Future<File> prepareIosUpgrade() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(IosHost.channel, (call) async {
      return switch (call.method) {
        'keyboardStatus' => {'enabled': true, 'fullAccess': true},
        'voiceStatus' => {
          'enabled': true,
          'permission': 'granted',
          'warmUntil': null,
          'recording': false,
        },
        _ => throw StateError('Unexpected iOS method: ${call.method}'),
      };
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(IosHost.channel, null),
    );
    final root = await Directory.systemTemp.createTemp('keytao-ios-upgrade-');
    addTearDown(() => root.delete(recursive: true));
    final shared = await Directory('${root.path}/rime-data').create();
    final stamp = File('${shared.path}/.bundled-version');
    await stamp.writeAsString('2/20');
    controller.dispose();
    controller = AppController(
      info: BridgeInfo(
        platform: BridgePlatform.ios,
        appVersion: '2',
        userRoot: root.path,
      ),
    );
    return stamp;
  }

  test(
    'iOS startup deploys stale data once without concurrent user deploy',
    () async {
      await prepareIosUpgrade();
      core.deployGate = Completer<void>();
      final startup = controller.refreshState();
      await core.deployStarted.future.timeout(const Duration(seconds: 2));
      expect(controller.busy, isTrue);
      expect(await controller.deploy(), isFalse);
      expect(await controller.refreshState(), isFalse);
      controller.onResume();
      core.deployGate!.complete();
      expect(await startup, isTrue);
      await settle();
      expect(controller.local?.deployed, isTrue);
      expect(await controller.refreshState(), isTrue);
      expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
    },
  );

  test('iOS resume waits for a user deploy and does not repeat it', () async {
    await prepareIosUpgrade();
    core.deployGate = Completer<void>();
    controller.local = installedLocal;
    final deploying = controller.deploy();
    await core.deployStarted.future;
    controller.onResume();
    expect(await controller.refreshState(), isFalse);
    core.deployGate!.complete();
    expect(await deploying, isTrue);
    await settle();
    expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
  });

  test('candidate preview is reused on resume and page changes', () async {
    controller.dispose();
    controller = create(mobile: false);
    core.local = deployedLocal;
    core.previewSchemaList = const SchemaListDto(current: 'keytao', schemas: []);
    core.previewResult = '{"page_size":5,"candidates":[]}';
    expect(await controller.refreshState(), isTrue);
    await settle();
    expect(controller.candidatePreviewPageSize, 5);
    expect(core.previewCalls, 1);

    controller.onResume();
    await settle();
    controller.selectPage(AppPage.about);
    controller.selectPage(AppPage.input);
    await settle();
    expect(core.previewCalls, 1);

    core.previewSchemaList = const SchemaListDto(current: 'keytao_alt', schemas: []);
    controller.onResume();
    await settle();
    expect(controller.currentSchemaId, 'keytao_alt');
    expect(core.previewCalls, 2);

    expect(await controller.deploy(), isTrue);
    await settle();
    expect(core.previewCalls, 3);

    core.configuredCandidatePageSize = 7;
    core.previewResult = '{"page_size":7,"candidates":[]}';
    controller.onResume();
    await settle();
    expect(controller.candidatePreviewPageSize, 7);
    expect(core.previewCalls, 4);

    core.inputEngineEnabled = false;
    controller.onResume();
    await settle();
    expect(controller.candidatePreviewPageSize, isNull);
    expect(core.previewCalls, 4);

    core.inputEngineEnabled = true;
    controller.onResume();
    await settle();
    expect(controller.candidatePreviewPageSize, 7);
    expect(core.previewCalls, 5);
  });

  test('iOS failed upgrade retries only for a new bundle stamp', () async {
    final stamp = await prepareIosUpgrade();
    core.deployFailure = 'deploy failed';
    expect(await controller.refreshState(), isFalse);
    expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
    expect(await controller.refreshState(), isTrue);
    expect(await controller.refreshState(), isTrue);
    expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
    await stamp.writeAsString('3/30');
    core.deployFailure = null;
    expect(await controller.refreshState(), isTrue);
    expect(core.calls.where((call) => call == 'deployDefault'), hasLength(2));
    expect(controller.local?.deployed, isTrue);
  });

  test('a failed automatic deployment keeps the build and stops retrying', () async {
    controller.dispose();
    controller = create(mobile: false);
    core.local = const LocalSchemaDto(
      installed: true,
      deployed: false,
      buildAvailable: true,
      installedScheme: 'keytao',
      schemas: ['keytao'],
    );
    core.deployFailure = 'invalid YAML';
    await controller.refreshSchemas();
    await core.deployStarted.future;
    await settle();
    expect(controller.hasUsableBuild, isTrue);
    expect(controller.isDeploying, isFalse);
    expect(controller.deploySteps.last.message, contains('invalid YAML'));
    await controller.refreshSchemas();
    expect(core.calls.where((call) => call == 'deployDefault'), hasLength(1));
    core.deployFailure = null;
    expect(await controller.deploy(), isTrue);
    expect(controller.local?.deployed, isTrue);
  });

  test('desktop theme saves share one slot during deployment', () async {
    controller.dispose();
    controller = create(mobile: false);
    final deployGate = Completer<void>();
    final deployment = controller.run(() => deployGate.future);
    final themeGate = Completer<void>();
    final themeWrite = controller.themeLibraryAction(() => themeGate.future);
    try {
      expect(controller.busy, isTrue);
      expect(controller.savingTheme, isTrue);
      expect(controller.canSaveTheme, isFalse);
      await expectLater(
        controller.themeLibraryAction(() async => fail('overlapping write')),
        throwsStateError,
      );
    } finally {
      themeGate.complete();
      deployGate.complete();
      await themeWrite;
      await deployment;
    }
    expect(controller.canSaveTheme, isTrue);
  });

  test(
    'only explicit deploy operations receive deploy progress steps',
    () async {
      controller.dispose();
      controller = create(mobile: false)..local = installedLocal;
      await controller.connectEvents();
      await settle();
      core.addonDeployProgress = true;
      for (final previousDeploy in [false, true]) {
        controller.deploySteps.clear();
        if (previousDeploy) expect(await controller.deploy(), isTrue);
        final previousSteps = List<DeployStep>.of(controller.deploySteps);
        for (final action in [
          controller.installAddon,
          controller.uninstallAddon,
          () => controller.manageWanxiang(true),
          () => controller.manageWanxiang(false),
          () => controller.manageRimeAddon('rime_ice', true),
          () => controller.manageRimeAddon('rime_ice', false),
          () => controller.manageRimeAddon('rime_mint', true),
          () => controller.manageRimeAddon('rime_mint', false),
          () => controller.manageRimeAddon('rime_frost', true),
          () => controller.manageRimeAddon('rime_frost', false),
          () => controller.manageRimeAddon('triple_pinyin_lssp', true),
          () => controller.manageRimeAddon('triple_pinyin_lssp', false),
          () => controller.manageRimeAddon('bopomofo', true),
          () => controller.manageRimeAddon('bopomofo', false),
          () => controller.manageRimeAddon('kagiroi', true),
          () => controller.manageRimeAddon('kagiroi', false),
          () => controller.manageRimeAddon('jaroomaji', true),
          () => controller.manageRimeAddon('jaroomaji', false),
        ]) {
          controller.clearOperationLogs();
          expect(await action(), isTrue);
          expect(controller.deploySteps, previousSteps);
          expect(controller.operationLogs, everyElement(contains('[ADDON]')));
        }
        core.events.add(
          BridgeEvent(
            kind: BridgeEventKind.deployProgress,
            deployProgress: _legacyDeployProgress('late event'),
          ),
        );
        await settle();
        expect(controller.deploySteps, previousSteps);
      }
    },
  );

  test('implicit deployments retain nonblocking public schema warnings', () async {
    controller.dispose();
    controller = create(mobile: false)..local = installedLocal;
    await controller.connectEvents();
    await settle();
    core.addonDeployProgress = true;
    core.addonPublicWarning = 'publish public schemas: access denied';
    const warningMessage =
        '系统搜索框方案未更新：publish public schemas: access denied';
    for (final action in [
      controller.installAddon,
      controller.uninstallAddon,
      () => controller.manageWanxiang(true),
      () => controller.manageWanxiangGrammar(true),
      () => controller.manageWanxiangGrammar(false),
      () => controller.manageWanxiang(false),
      () => controller.manageRimeAddon('rime_ice', true),
      () => controller.manageRimeAddon('rime_ice', false),
      () => controller.manageRimeAddon('rime_mint', true),
      () => controller.manageRimeAddon('rime_mint', false),
      () => controller.manageRimeAddon('rime_frost', true),
      () => controller.manageRimeAddon('rime_frost', false),
      () => controller.manageRimeAddon('triple_pinyin_lssp', true),
      () => controller.manageRimeAddon('triple_pinyin_lssp', false),
      () => controller.manageRimeAddon('bopomofo', true),
      () => controller.manageRimeAddon('bopomofo', false),
      () => controller.manageRimeAddon('kagiroi', true),
      () => controller.manageRimeAddon('kagiroi', false),
      () => controller.manageRimeAddon('jaroomaji', true),
      () => controller.manageRimeAddon('jaroomaji', false),
    ]) {
      controller.deploySteps.clear();
      controller.clearOperationLogs();
      expect(await action(), isTrue);
      expect(controller.error, isNull);
      expect(controller.deploySteps, hasLength(1));
      expect(controller.deploySteps.single.message, warningMessage);
      expect(controller.deploySteps.single.state, DeployStepState.neutral);
      expect(
        controller.operationLogs.where((line) => line.contains('[WARN]')),
        [contains(warningMessage)],
      );
    }
  });

  test(
    'install progress updates state without appending operation logs',
    () async {
      await controller.connectEvents();
      await settle();
      controller.addOperationLogs(['[MERGED] existing result']);
      final logs = List<String>.of(controller.operationLogs);
      for (final operation in [
        OperationKind.install,
        OperationKind.addon,
        OperationKind.wanxiang,
        OperationKind.wanxiangGrammar,
        OperationKind.rimeIce,
        OperationKind.rimeMint,
        OperationKind.rimeFrost,
        OperationKind.rimeLssp,
        OperationKind.bopomofo,
        OperationKind.kagiroi,
        OperationKind.jaroomaji,
      ]) {
        controller.operation = operation;
        const progress = InstallProgressDto(
          stage: 'downloading',
          percent: 42,
          message: 'download tick',
        );
        core.events.add(
          const BridgeEvent(
            kind: BridgeEventKind.installProgress,
            installProgress: progress,
          ),
        );
        await settle();
        expect(controller.installProgress, same(progress));
        expect(controller.installFraction, .42);
        expect(controller.operationLogs, logs);
        if (operation == OperationKind.addon) {
          expect(controller.addonProgress, same(progress));
        }
        if (operation == OperationKind.wanxiang) {
          expect(controller.wanxiangProgress, same(progress));
        }
        if (operation == OperationKind.wanxiangGrammar) {
          expect(controller.wanxiangGrammarProgress, same(progress));
        }
        for (final slot in controller.rimeAddons.values) {
          if (operation == slot.operation) expect(slot.progress, same(progress));
        }
      }
      var changes = 0;
      var progressChanges = 0;
      controller.addListener(() => changes++);
      controller.progressListenable.addListener(() => progressChanges++);
      android.progress.add(
        const InstallProgressDto(
          stage: 'downloading',
          percent: 42,
          message: 'latest download tick',
        ),
      );
      await settle();
      expect(controller.progress, 'latest download tick');
      expect(changes, 0);
      expect(progressChanges, 0);
      android.progress.add(
        const InstallProgressDto(
          stage: 'extracting',
          percent: 42,
          message: 'extract tick',
        ),
      );
      await settle();
      expect(changes, 1);
      expect(progressChanges, 1);
      android.progress.add(
        const InstallProgressDto(
          stage: 'extracting',
          percent: 80,
          message: 'latest extract tick',
        ),
      );
      await settle();
      expect(controller.installFraction, .8);
      expect(changes, 1);
      expect(progressChanges, 2);
      expect(controller.operationLogs, logs);
    },
  );

  test('cloud transfer notifies once per percentage and transfer', () async {
    await controller.connectEvents();
    await settle();
    var changes = 0;
    var progressChanges = 0;
    controller.addListener(() => changes++);
    controller.progressListenable.addListener(() => progressChanges++);
    for (final (direction, key, bytes, total, expectedState, expectedProgress) in [
      ('upload', 'keytao', 0, 0, 1, 1),
      ('upload', 'keytao', 0, 1000, 1, 2),
      ('upload', 'keytao', 9, 1000, 1, 2),
      ('upload', 'keytao', 10, 1000, 1, 3),
      ('upload', 'rime_ice', 10, 1000, 2, 4),
      ('download', 'rime_ice', 10, 1000, 3, 5),
    ]) {
      final progress = CloudTransferProgressDto(
        direction: direction,
        schemeKey: key,
        bytesTransferred: BigInt.from(bytes),
        totalBytes: BigInt.from(total),
      );
      core.events.add(
        BridgeEvent(
          kind: BridgeEventKind.cloudTransferProgress,
          cloudTransferProgress: progress,
        ),
      );
      await settle();
      expect(controller.cloudTransferProgress, same(progress));
      expect(changes, expectedState);
      expect(progressChanges, expectedProgress);
    }
  });

  test('grammar download cancels only during its download stage', () async {
    await controller.connectEvents();
    await settle();
    controller.operation = OperationKind.wanxiangGrammar;
    controller.busy = true;
    for (final stage in [
      'wanxiang-grammar-download',
      'wanxiang-grammar-deploy',
    ]) {
      core.events.add(
        BridgeEvent(
          kind: BridgeEventKind.installProgress,
          installProgress: InstallProgressDto(
            stage: stage,
            percent: 40,
            message: stage,
          ),
        ),
      );
      await settle();
      expect(
        controller.canCancelWanxiangGrammarDownload,
        stage == 'wanxiang-grammar-download',
      );
      await controller.cancelWanxiangGrammarDownload();
    }
    expect(core.calls.where((call) => call == 'cancelWanxiangGrammar'), [
      'cancelWanxiangGrammar',
    ]);
    expect(await controller.manageWanxiangGrammar(true), isFalse);
  });

  test('obsolete last-page settings leave startup on the input page', () async {
    controller.dispose();
    controller = create(mobile: false);
    core.schemeSettings['last_page'] = 'extension';
    expect(await controller.refreshState(), isTrue);
    await settle();
    expect(controller.activePage, AppPage.input);
    expect(controller.error, isNull);
    expect(controller.schemeSyncError, isNull);
  });

  test(
    'startup checks once and stale scheme releases cannot enable install',
    () async {
      controller.dispose();
      controller = create(mobile: false);
      core.delayReleases = true;
      core.updateFails = true;
      expect(await controller.install(), isFalse);
      await controller.refreshState();
      await settle();
      expect(controller.appUpdate, isNull);
      expect(controller.error, isNull);
      expect(controller.releaseLoading, isTrue);
      controller.selectScheme('xmjd');
      core.latestRequests[0].complete(release);
      core.schemeRequests['xmjd']!.complete(
        const SchemeReleaseDto(
          scheme: 'xmjd',
          label: 'xmjd',
          version: '3',
          name: '',
          downloadUrl: 'offline-xmjd',
          assetName: 'xmjd6.zip',
        ),
      );
      await settle();
      expect(controller.downloadUrl, 'offline-xmjd');
      expect(controller.releaseError, isNull);
      expect(controller.canInstall, isTrue);
      await controller.refreshState();
      expect(core.calls.where((c) => c == 'update').length, 1);
      final request = controller.refreshRelease();
      core.schemeRequests['xmjd']!.completeError(StateError('offline'));
      expect(await request, isFalse);
      expect(controller.releaseError, '获取版本信息失败：offline');
      expect(controller.canInstall, isFalse);
    },
  );

  test(
    'startup restores the selected scheme release and rejects the old request',
    () async {
      controller.dispose();
      controller = create(mobile: false);
      core.delayReleases = true;
      core.schemeSyncState = Completer<String>();
      expect(await controller.refreshState(), isTrue);
      await settle();
      expect(core.latestRequests, hasLength(1));

      core.schemeSyncState!.complete(
        jsonEncode({
          'settings': {'selected_scheme': 'txjx'},
        }),
      );
      await settle();
      expect(controller.scheme, 'txjx');
      expect(core.schemeRequests, contains('txjx'));
      expect(controller.latestRelease, isNull);

      core.schemeRequests['txjx']!.complete(
        const SchemeReleaseDto(
          scheme: 'txjx',
          label: 'txjx',
          version: '3',
          name: '',
          downloadUrl: 'offline-txjx',
          assetName: 'txjx.zip',
        ),
      );
      core.latestRequests.single.complete(release);
      await settle();
      expect(controller.latestRelease, isNull);
      expect(controller.releaseVersion, '3');
      expect(controller.downloadUrl, 'offline-txjx');
      expect(controller.canInstall, isTrue);
    },
  );

  test('cloud settings refresh a changed scheme release only once', () async {
    controller.dispose();
    controller = create(mobile: false);
    expect(await controller.refreshState(), isTrue);
    await settle();
    expect(controller.latestRelease, same(release));
    controller.pendingCloudProfile = {
      'settings': {'selected_scheme': 'txjx'},
    };
    expect(await controller.applyCloudProfile(), isTrue);
    expect(controller.scheme, 'txjx');
    expect(controller.latestRelease, isNull);
    expect(core.schemeRequests, contains('txjx'));

    core.schemeRequests['txjx']!.complete(
      const SchemeReleaseDto(
        scheme: 'txjx',
        label: 'txjx',
        version: '3',
        name: '',
        downloadUrl: 'offline-txjx',
        assetName: 'txjx.zip',
      ),
    );
    await settle();
    final selectedRelease = controller.schemeRelease;
    controller.pendingCloudProfile = {
      'settings': {'selected_scheme': 'txjx'},
    };
    expect(await controller.applyCloudProfile(), isTrue);
    core.schemeSettings['selected_scheme'] = 'txjx';
    await controller.loadSchemeSyncState();
    expect(controller.schemeRelease, same(selectedRelease));
    expect(core.calls.where((call) => call == 'release:txjx'), hasLength(1));
    expect(controller.canInstall, isTrue);
  });

  test('a switcher key used by an AI shortcut does not stop a cloud restore', () async {
    controller.dispose();
    controller = create(mobile: false);
    expect(await controller.refreshState(), isTrue);
    core.onSetDesktopSwitcherHotkey = (_) =>
        throw Exception('已用于「AI 润色与翻译」');
    final before = controller.desktopSwitcherHotkey;
    controller.pendingCloudProfile = {
      'settings': {'desktop_switcher_hotkey': 'F4'},
    };
    expect(await controller.applyCloudProfile(), isTrue);
    expect(controller.desktopSwitcherHotkey, before);
    expect(controller.pendingCloudProfile, isNull);
  });

  test('uninstalled catalogue versions survive partial refreshes without offering an update', () async {
    SchemeUpdateDto available(String id, String version) => SchemeUpdateDto(
      schemeKey: id, installedVersion: '', latestVersion: version, hasUpdate: false,
    );
    core.schemeUpdates = [available('txjx', ' v2 '), available('keydo', 'unknown')];
    await controller.refreshSchemeUpdates();
    expect(controller.latestSchemeVersionFor('txjx'), 'v2');
    expect(controller.latestSchemeVersionFor('keydo'), isNull);
    expect(controller.hasSchemeUpdates, isFalse);
    core.schemeUpdates = [available('snow_jiandao', 'nightly'), available('txjx', ' ')];
    await controller.refreshSchemeUpdates();
    expect(controller.latestSchemeVersionFor('txjx'), 'v2');
    expect(controller.latestSchemeVersionFor('snow_jiandao'), 'nightly');
    expect(controller.visibleSchemeUpdates, isEmpty);
  });

  test('uninstalled home add-ons fetch versions only once and retry after an offline refresh', () async {
    core.addonUpdateFails = true;
    await controller.refreshState();
    await controller.refreshState();
    await settle();
    expect(core.calls.where((call) => call.startsWith('addonUpdate:')),
        ['addonUpdate:easy_en', 'addonUpdate:rime_ice']);
    core.addonUpdateFails = false;
    await controller.refreshSchemeUpdates();
    await controller.refreshSchemeUpdates();
    await settle();
    expect(core.calls.where((call) => call.startsWith('addonUpdate:')),
        ['addonUpdate:easy_en', 'addonUpdate:rime_ice', 'addonUpdate:easy_en', 'addonUpdate:rime_ice']);
    expect(controller.addonLatestVersion, '2');
    expect(controller.rimeAddons['rime_ice']!.latestVersion, '2');
    expect(controller.addonHasUpdate, isFalse);
    expect(controller.rimeAddons['rime_ice']!.hasUpdate, isFalse);
  });

  test('a manual update check says why it failed and works again', () async {
    await controller.refreshState();
    await settle();
    core.addonUpdateFails = true;
    controller.takePendingToast();
    await controller.refreshSchemeUpdates();
    await settle();
    expect(controller.takePendingToast(), isNull, reason: 'in the background');
    const failed = '检查更新失败：offline add-on update';
    await controller.checkSchemePackageUpdate('easy_en');
    expect(controller.takePendingToast(), failed);
    await controller.refreshSchemeLibrary();
    expect(controller.takePendingToast(), failed);
    core.addonUpdateFails = false;
    await controller.refreshSchemeLibrary();
    expect(controller.takePendingToast(), isNull);
    await controller.checkSchemePackageUpdate('easy_en');
    expect(controller.takePendingToast(), contains('发现新版本 2'));
  });

  test('add-on update checks run once per installed scheme per session', () async {
    core.addonStatus = installedAddon;
    core.delayAddonUpdates = true;
    await controller.refreshState();
    final request = core.addonUpdateRequests['easy_en']!;
    await controller.refreshState();
    expect(
      core.calls.where((call) => call.startsWith('addonUpdate:')),
      ['addonUpdate:easy_en', 'addonUpdate:rime_ice'],
    );
    request.complete(addonUpdate);
    await settle();
    expect(controller.addonLatestVersion, '2');
    core.wanxiangStatus = installedAddon;
    await controller.refreshState();
    core.addonUpdateRequests['wanxiang']!.complete(addonUpdate);
    await settle();
    await controller.refreshState();
    expect(
      core.calls.where((call) => call.startsWith('addonUpdate:')),
      ['addonUpdate:easy_en', 'addonUpdate:rime_ice', 'addonUpdate:wanxiang'],
    );
    expect(controller.wanxiangLatestVersion, '2');
    core.rimeIceStatus = installedAddon;
    await controller.refreshState();
    core.addonUpdateRequests['rime_ice']!.complete(addonUpdate);
    await settle();
    await controller.refreshState();
    expect(
      core.calls.where((call) => call == 'addonUpdate:rime_ice'),
      hasLength(1),
    );
    expect(controller.rimeAddons['rime_ice']!.latestVersion, '2');
    expect(controller.rimeAddons['rime_ice']!.hasUpdate, isTrue);
    core.rimeMintStatus = installedAddon;
    core.rimeFrostStatus = installedAddon;
    core.rimeLsspStatus = installedAddon;
    core.bopomofoStatus = installedAddon;
    core.kagiroiStatus = installedAddon;
    core.jaroomajiStatus = installedAddon;
    await controller.refreshState();
    core.addonUpdateRequests['rime_mint']!.complete(addonUpdate);
    core.addonUpdateRequests['rime_frost']!.complete(addonUpdate);
    core.addonUpdateRequests['triple_pinyin_lssp']!.complete(addonUpdate);
    core.addonUpdateRequests['bopomofo']!.complete(addonUpdate);
    core.addonUpdateRequests['kagiroi']!.complete(addonUpdate);
    core.addonUpdateRequests['jaroomaji']!.complete(addonUpdate);
    await settle();
    await controller.refreshState();
    for (final id in [
      'rime_mint',
      'rime_frost',
      'triple_pinyin_lssp',
      'bopomofo',
      'kagiroi',
      'jaroomaji',
    ]) {
      expect(
        core.calls.where((call) => call == 'addonUpdate:$id'),
        hasLength(1),
      );
      expect(controller.rimeAddons[id]!.latestVersion, '2');
      expect(controller.rimeAddons[id]!.hasUpdate, isTrue);
    }
  });

  test('add-on update check failures remain nonblocking for the session', () async {
    controller.dispose();
    controller = create(mobile: false);
    core.addonStatus = installedAddon;
    core.wanxiangStatus = installedAddon;
    core.rimeIceStatus = installedAddon;
    core.rimeMintStatus = installedAddon;
    core.rimeFrostStatus = installedAddon;
    core.addonUpdateFails = true;
    expect(await controller.refreshState(), isTrue);
    expect(await controller.refreshState(), isTrue);
    await settle();
    expect(
      core.calls.where((call) => call.startsWith('addonUpdate:')),
      [
        'addonUpdate:easy_en',
        'addonUpdate:wanxiang',
        'addonUpdate:rime_ice',
        'addonUpdate:rime_mint',
        'addonUpdate:rime_frost',
      ],
    );
    expect(controller.error, isNull);
    expect(controller.addonError, isNull);
    expect(controller.wanxiangError, isNull);
    expect(controller.rimeAddons['rime_ice']!.error, isNull);
    expect(controller.rimeAddons['rime_mint']!.error, isNull);
    expect(controller.rimeAddons['rime_frost']!.error, isNull);
    expect(controller.addonLatestVersion, isNull);
    expect(controller.wanxiangLatestVersion, isNull);
    expect(controller.rimeAddons['rime_ice']!.latestVersion, isNull);
    expect(controller.rimeAddons['rime_mint']!.latestVersion, isNull);
    expect(controller.rimeAddons['rime_frost']!.latestVersion, isNull);
  });

  test('add-on update checks discard results across install and uninstall', () async {
    for (final installed in [true, false]) {
      controller.dispose();
      controller = create(mobile: false);
      core.addonStatus = installedAddon;
      core.wanxiangStatus = installedAddon;
      core.rimeIceStatus = installedAddon;
      core.rimeMintStatus = installedAddon;
      core.rimeFrostStatus = installedAddon;
      core.rimeLsspStatus = installedAddon;
      core.bopomofoStatus = installedAddon;
      core.kagiroiStatus = installedAddon;
      core.jaroomajiStatus = installedAddon;
      core.delayAddonUpdates = true;
      await controller.refreshState();
      final easyEnRequest = core.addonUpdateRequests['easy_en']!;
      final wanxiangRequest = core.addonUpdateRequests['wanxiang']!;
      final rimeIceRequest = core.addonUpdateRequests['rime_ice']!;
      final rimeMintRequest = core.addonUpdateRequests['rime_mint']!;
      final rimeFrostRequest = core.addonUpdateRequests['rime_frost']!;
      final rimeLsspRequest = core.addonUpdateRequests['triple_pinyin_lssp']!;
      final bopomofoRequest = core.addonUpdateRequests['bopomofo']!;
      final kagiroiRequest = core.addonUpdateRequests['kagiroi']!;
      final jaroomajiRequest = core.addonUpdateRequests['jaroomaji']!;
      expect(
        await (installed
            ? controller.installAddon()
            : controller.uninstallAddon()),
        isTrue,
      );
      expect(await controller.manageRimeAddon('rime_ice', installed), isTrue);
      expect(await controller.manageRimeAddon('rime_mint', installed), isTrue);
      expect(await controller.manageRimeAddon('rime_frost', installed), isTrue);
      expect(await controller.manageRimeAddon('triple_pinyin_lssp', installed), isTrue);
      expect(await controller.manageRimeAddon('bopomofo', installed), isTrue);
      expect(await controller.manageRimeAddon('kagiroi', installed), isTrue);
      expect(await controller.manageRimeAddon('jaroomaji', installed), isTrue);
      easyEnRequest.complete(addonUpdate);
      wanxiangRequest.complete(addonUpdate);
      rimeIceRequest.complete(addonUpdate);
      rimeMintRequest.complete(addonUpdate);
      rimeFrostRequest.complete(addonUpdate);
      rimeLsspRequest.complete(addonUpdate);
      bopomofoRequest.complete(addonUpdate);
      kagiroiRequest.complete(addonUpdate);
      jaroomajiRequest.complete(addonUpdate);
      await settle();
      expect(controller.addonLatestVersion, installed ? '1' : null);
      expect(controller.wanxiangLatestVersion, '2');
      expect(controller.rimeAddons['rime_ice']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['rime_mint']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['rime_frost']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['triple_pinyin_lssp']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['bopomofo']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['kagiroi']!.latestVersion, installed ? '1' : null);
      expect(controller.rimeAddons['jaroomaji']!.latestVersion, installed ? '1' : null);
      if (!installed) {
        core.addonUpdateRequests['easy_en']!.complete(addonUpdate);
        core.addonUpdateRequests['rime_ice']!.complete(addonUpdate);
        await settle();
        expect(controller.addonLatestVersion, '2');
        expect(controller.rimeAddons['rime_ice']!.latestVersion, '2');
        expect(controller.addonHasUpdate, isFalse);
        expect(controller.rimeAddons['rime_ice']!.hasUpdate, isFalse);
      }
    }
  });

  test('cancelled installs stay inline and never deploy, allowing retry', () async {
    controller.dispose();
    controller = create(mobile: false)
      ..latestRelease = release
      ..local = installedLocal;
    core.installFailure = AppStrings.downloadCancelled;
    expect(await controller.install(), isFalse);
    expect(controller.installError, isNull);
    expect(controller.error, isNull);
    expect(controller.progress, AppStrings.downloadCancelled);
    expect(controller.canInstall, isTrue);
    expect(controller.busy, isFalse);
    expect(controller.operation, isNull);
    expect(
      controller.operationLogs.any((line) => line.contains('[ERROR]')),
      isFalse,
    );
    expect(core.calls.where((call) => call.startsWith('install:')), hasLength(1));
    expect(core.calls, isNot(contains('deployDefault')));
  });

  test(
    'language add-ons gate on Android storage permission and support cancel with progress',
    () async {
      // Android storage permission gate blocks install without calling bridge manage*.
      android.permission = {'granted': false, 'writable': false, 'message': ''};
      for (final id in const ['kagiroi', 'jaroomaji', 'bopomofo']) {
        core.calls.clear();
        expect(await controller.manageRimeAddon(id, true), isFalse);
        expect(core.calls, ['permission']);
        expect(controller.rimeAddons[id]!.error, AppStrings.storagePermission);
      }

      // With storage granted, download progress is cancelable until extraction (>=52%),
      // and cancel leaves no error on the card.
      android.permission = {'granted': true, 'writable': true};
      await controller.connectEvents();
      await settle();
      final gate = Completer<AddonStatusDto>();
      core.kagiroiManageGate = gate;
      core.calls.clear();

      final pending = controller.manageRimeAddon('kagiroi', true);
      await settle();
      expect(controller.operation, OperationKind.kagiroi);
      expect(controller.installingSchemeKey, 'kagiroi');
      expect(controller.canCancelDownload, isTrue);

      core.events.add(
        const BridgeEvent(
          kind: BridgeEventKind.installProgress,
          installProgress: InstallProgressDto(
            stage: 'kagiroi-download',
            percent: 32,
            message: '正在下载附加方案…',
          ),
        ),
      );
      await settle();
      expect(controller.rimeAddons['kagiroi']!.progress?.percent, 32);
      expect(controller.canCancelDownload, isTrue);

      await controller.cancelDownload();
      expect(await pending, isFalse);
      expect(core.calls, contains('cancelSchemeDownload'));
      expect(controller.rimeAddons['kagiroi']!.error, isNull);
      expect(controller.error, isNull);
      expect(controller.progress, AppStrings.downloadCancelled);
      expect(controller.installingSchemeKey, isNull);
      expect(controller.canCancelDownload, isFalse);

      // Extraction phase (52%+) is no longer cancelable.
      final extractGate = Completer<AddonStatusDto>();
      core.kagiroiManageGate = extractGate;
      final extracting = controller.manageRimeAddon('kagiroi', true);
      await settle();
      core.events.add(
        const BridgeEvent(
          kind: BridgeEventKind.installProgress,
          installProgress: InstallProgressDto(
            stage: 'kagiroi-download',
            percent: 52,
            message: '正在校验并解压カギロイ…',
          ),
        ),
      );
      await settle();
      expect(controller.canCancelDownload, isFalse);
      extractGate.complete(installedAddon);
      expect(await extracting, isTrue);
      expect(controller.rimeAddons['kagiroi']!.installed, isTrue);
    },
  );

  test(
    'storage gates downloads and permits deployment once granted and writable',
    () async {
      controller.latestRelease = release;
      android.permission = {'granted': false, 'writable': false, 'message': ''};
      expect(await controller.install(), isFalse);
      expect(core.calls, ['permission', 'permissionSettings']);
      expect(controller.installError, '需要文件访问权限');
      expect(
        controller.operationLogs.first,
        contains('[ANDROID PERMISSION] 需要文件访问权限'),
      );
      android.permission = {'granted': true, 'writable': false};
      core.calls.clear();
      expect(await controller.install(), isFalse);
      expect(core.calls, ['permission', 'permissionSettings']);
      expect(SetupStep.storage.isComplete(controller), isFalse);

      android.permission = {'granted': true, 'writable': true};
      controller.local = installedLocal;
      core.local = deployedLocal;
      core.calls.clear();
      expect(await controller.deploy(), isTrue);
      expect(
        core.calls,
        containsAllInOrder(['permission', 'deployImeData']),
      );
      expect(SetupStep.storage.isComplete(controller), isTrue);
      expect(controller.setupReady, isTrue);
      expect(
        controller.deploySteps.any((step) => step.state == DeployStepState.failed),
        isFalse,
      );
    },
  );

  test('Android completes setup without a scheme after a queued resume check', () async {
    core.local = const LocalSchemaDto(
      installed: false,
      deployed: false,
      schemas: [],
    );
    final gate = Completer<void>();
    final action = controller.run(() => gate.future);
    controller.onResume();
    expect(controller.setupReady, isFalse);
    gate.complete();
    expect(await action, isTrue);
    await settle();

    expect(controller.setupReady, isTrue);
    expect(controller.local!.installed, isFalse);
    expect(core.onboardingWrites, 0);
    expect(await controller.finishOnboarding(), isTrue);
    expect(core.onboardingWrites, 1);
    expect(core.calls, isNot(contains('deployImeData')));
  });

  test('add-ons install without a main scheme and report callback failures', () async {
    core.local = const LocalSchemaDto(
      installed: false,
      deployed: false,
      schemas: [],
    );
    expect(controller.local, isNull);
    expect(controller.canInstallAddon, isTrue);
    expect(controller.canInstallWanxiang, isTrue);
    expect(await controller.manageRimeAddon('rime_ice', true), isTrue);
    expect(await controller.manageRimeAddon('rime_mint', true), isTrue);
    expect(await controller.manageRimeAddon('rime_frost', true), isTrue);
    expect(await controller.manageRimeAddon('triple_pinyin_lssp', true), isTrue);
    expect(await controller.manageRimeAddon('bopomofo', true), isTrue);
    expect(await controller.manageRimeAddon('kagiroi', true), isTrue);
    expect(await controller.manageRimeAddon('jaroomaji', true), isTrue);
    expect(await controller.manageWanxiang(true), isTrue);
    core.calls.clear();
    final fixture = ViewController(BridgePlatform.android);
    core.mobileInputSettings = fixture.androidSettings;
    fixture.dispose();
    expect(await controller.installAddon(), isTrue);
    expect(
      core.calls,
      containsAllInOrder([
        'permission',
        'addonInstall:easy_en',
        'deployImeData',
        'callback:',
        'mobileEnglishMode',
      ]),
    );
    android.failDeploy = true;
    expect(await controller.manageWanxiang(true), isFalse);
    expect(core.calls, contains('callback:deploy failed'));
    expect(controller.wanxiangError, 'deploy failed');
    expect(await controller.manageRimeAddon('rime_ice', true), isFalse);
    expect(controller.rimeAddons['rime_ice']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('rime_mint', true), isFalse);
    expect(controller.rimeAddons['rime_mint']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('rime_frost', true), isFalse);
    expect(controller.rimeAddons['rime_frost']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('triple_pinyin_lssp', true), isFalse);
    expect(controller.rimeAddons['triple_pinyin_lssp']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('bopomofo', true), isFalse);
    expect(controller.rimeAddons['bopomofo']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('kagiroi', true), isFalse);
    expect(controller.rimeAddons['kagiroi']!.error, 'deploy failed');
    expect(await controller.manageRimeAddon('jaroomaji', true), isFalse);
    expect(controller.rimeAddons['jaroomaji']!.error, 'deploy failed');
    android.failDeploy = false;
    android.deployed = false;
    expect(await controller.manageWanxiang(true), isFalse);
    expect(core.calls, contains('callback:部署未完成'));
    expect(await controller.manageRimeAddon('rime_ice', true), isFalse);
    expect(controller.rimeAddons['rime_ice']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('rime_mint', true), isFalse);
    expect(controller.rimeAddons['rime_mint']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('rime_frost', true), isFalse);
    expect(controller.rimeAddons['rime_frost']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('triple_pinyin_lssp', true), isFalse);
    expect(controller.rimeAddons['triple_pinyin_lssp']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('bopomofo', true), isFalse);
    expect(controller.rimeAddons['bopomofo']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('kagiroi', true), isFalse);
    expect(controller.rimeAddons['kagiroi']!.error, '部署未完成');
    expect(await controller.manageRimeAddon('jaroomaji', true), isFalse);
    expect(controller.rimeAddons['jaroomaji']!.error, '部署未完成');
    controller.dispose();
    controller = create(mobile: false)
      ..desktopEnglishMode = EnglishModeDto.schema;
    expect(await controller.uninstallAddon(), isTrue);
    expect(controller.desktopEnglishMode, EnglishModeDto.ascii);
    expect(
      core.calls,
      containsAllInOrder(['addonUninstall:easy_en', 'englishMode']),
    );
  });

  test(
    'deploy progress retains ordered steps and persistent operation logs',
    () async {
      controller.dispose();
      controller = create(mobile: false)..local = installedLocal;
      await controller.connectEvents();
      await settle();
      core.deployGate = Completer<void>();
      controller.addOperationLogs(['earlier']);
      final deploy = controller.deploy();
      core.events.add(
        BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: _legacyDeployProgress('compile'),
        ),
      );
      core.events.add(
        BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: _legacyDeployProgress('reload'),
        ),
      );
      await settle();
      expect(controller.deploySteps.map((step) => step.message), [
        '正在部署 librime…',
        'compile',
        'reload',
      ]);
      expect(controller.deploySteps.last.state, DeployStepState.neutral);
      core.deployGate!.complete();
      expect(await deploy, isTrue);
      expect(
        controller.deploySteps
            .take(controller.deploySteps.length - 1)
            .every((step) => step.state == DeployStepState.neutral),
        isTrue,
      );
      expect(controller.deploySteps.last.state, DeployStepState.ok);
      expect(controller.operationLogs.first, contains('earlier'));
    },
  );

  test('public schema warning preserves private deployment success', () async {
    const warningMessage =
        '系统搜索框方案未更新：compile public schema: invalid dictionary';
    for (final withProgress in [false, true]) {
      controller.dispose();
      controller = create(mobile: false)..local = installedLocal;
      core.deployWarning = warningMessage;
      core.deployGate = Completer<void>();
      await controller.connectEvents();
      await settle();
      final deploying = controller.deploy();
      if (withProgress) {
        core.events.add(
          BridgeEvent(
            kind: BridgeEventKind.deployProgress,
            deployProgress: _legacyDeployProgress(warningMessage),
          ),
        );
        await settle();
      }
      core.deployGate!.complete();

      expect(await deploying, isTrue);
      expect(controller.error, isNull);
      expect(controller.local?.deployed, isTrue);
      expect(
        controller.deploySteps.where((step) => step.state == DeployStepState.ok),
        hasLength(1),
      );
      final warnings = controller.deploySteps.where(
        (step) => step.message == warningMessage,
      );
      expect(warnings, hasLength(1));
      expect(warnings.single.state, DeployStepState.neutral);
      expect(controller.progress, 'done');
      expect(controller.operationLogs, contains(contains('[WARN] $warningMessage')));
    }
  });

  test(
    'package progress tracks the ordered queue and scoped failure',
    () async {
      controller.dispose();
      controller = create(mobile: false)..local = installedLocal;
      await controller.connectEvents();
      await settle();
      core.deployGate = Completer<void>();
      final deployment = controller.deploy();

      Future<void> step(
        String key,
        String name,
        int index,
        DeployStepDto step, {
        String? error,
        List<String> queued = const [],
      }) async {
        core.events.add(
          BridgeEvent(
            kind: BridgeEventKind.deployProgress,
            deployProgress: DeployProgressDto(
              packageKey: key,
              packageName: name,
              index: index,
              total: 2,
              step: step,
              error: error,
              queuedPackageKeys: queued,
            ),
          ),
        );
        await settle();
      }

      await step(
        'keytao',
        '键道',
        1,
        DeployStepDto.materialize,
        queued: ['rime_ice'],
      );
      expect(controller.packageDeployLabel('keytao'), '部署中');
      expect(controller.packageDeployLabel('rime_ice'), '等待部署');
      expect(controller.progress, '正在部署 键道（1/2）');

      await step('keytao', '键道', 1, DeployStepDto.done);
      await step('rime_ice', '雾凇', 2, DeployStepDto.compile);
      expect(controller.packageDeployLabel('keytao'), isNull);
      expect(controller.packageDeployLabel('rime_ice'), '部署中');
      expect(controller.progress, '正在部署 雾凇（2/2）');

      await step(
        'rime_ice',
        '雾凇',
        2,
        DeployStepDto.failed,
        error: 'invalid yaml',
      );
      expect(controller.packageDeployLabel('rime_ice'), isNull);
      expect(controller.packageDeployError('keytao'), isNull);
      expect(controller.packageDeployError('rime_ice'), 'invalid yaml');
      expect(controller.deploySteps.map((step) => step.packageKey), [
        'keytao',
        'rime_ice',
      ]);
      core.deployFailure = '雾凇：invalid yaml';
      core.deployGate!.complete();
      expect(await deployment, isFalse);
      expect(controller.packageDeployError('rime_ice'), 'invalid yaml');
    },
  );

  test(
    'each debug read survives failures in the other sources on every visit',
    () async {
      for (final failure in ['settings', 'runtime', 'system']) {
        core.logFailures
          ..clear()
          ..add(failure);
        core.calls.clear();
        controller.logSettings = null;
        controller.runtimeLog = null;
        controller.systemLogs = null;
        controller.selectPage(AppPage.input);
        controller.selectPage(AppPage.about);
        await settle();
        expect(core.calls, containsAll(['settings', 'runtime', 'system']));
        expect(controller.logSettings != null, failure != 'settings');
        expect(controller.runtimeLog != null, failure != 'runtime');
        expect(controller.systemLogs != null, failure != 'system');
        expect(controller.debugError, contains(failure));
      }
      final gate = Completer<void>();
      controller.selectPage(AppPage.input);
      final running = controller.run(() => gate.future);
      core.logFailures.clear();
      core.calls.clear();
      controller.selectPage(AppPage.about);
      await settle();
      expect(controller.busy, isTrue);
      expect(core.calls, containsAll(['settings', 'runtime', 'system']));
      expect(controller.debugError, isNull);
      gate.complete();
      await running;
    },
  );

  test('a folder that cannot be opened is told after the logs are read', () async {
    controller.dispose();
    controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: 'test',
        userRoot: '/isolated/keytao',
      ),
      runDesktopOpen: (_, _) async => ProcessResult(0, 1, '', '没有这个目录'),
    );
    for (final failure in [null, 'runtime']) {
      await controller.refreshLogs();
      expect(controller.debugError, isNull);
      core
        ..logGate = Completer()
        ..logFailures.addAll([?failure]);
      final reading = controller.refreshLogs();
      expect(await controller.openLogDirectory(), isFalse);
      expect(controller.logsLoading, isTrue);
      core.logGate!.complete();
      await reading;
      expect(controller.debugError, contains('没有这个目录'));
      if (failure != null) expect(controller.debugError, contains(failure));
      core
        ..logGate = null
        ..logFailures.clear();
    }
  });

  test('AndroidHost forwards native progress through a cancellable broadcast stream', () async {
    const host = AndroidHost();
    final messages = <InstallProgressDto>[];
    final subscription = host.installProgress.listen(messages.add);
    const codec = StandardMethodCodec();
    final complete = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'keytao/android',
          codec.encodeMethodCall(
            const MethodCall('installProgress', {
              'stage': 'extracting',
              'percent': 99,
              'message': 'last file',
            }),
          ),
          (_) => complete.complete(),
        );
    await complete.future;
    await settle();
    expect(messages.single.percent, 99);
    expect(messages.single.message, 'last file');
    await subscription.cancel();
  });

  test(
    'auto app update rechecks on resume after interval and retries after silent failure',
    () async {
      var now = DateTime(2026, 11, 30, 12);
      controller.dispose();
      controller = create(mobile: false);
      controller.appUpdateClock = () => now;
      core.updateFails = true;
      core.calls.clear();

      await controller.refreshState();
      await settle();
      expect(core.calls.where((call) => call == 'update').length, 1);
      expect(controller.appUpdate, isNull);
      expect(controller.appUpdateError, isNull);

      // Resuming before the retry interval does not spam update checks.
      controller.onPause();
      now = now.add(const Duration(minutes: 2));
      controller.onResume();
      await settle();
      expect(core.calls.where((call) => call == 'update').length, 1);

      // Resuming after the retry interval retries and surfaces the update.
      core.updateFails = false;
      controller.onPause();
      now = now.add(const Duration(minutes: 4));
      controller.onResume();
      await settle();
      expect(core.calls.where((call) => call == 'update').length, 2);
      expect(controller.appUpdate?.latestVersion, '2');

      // Resuming before the 6-hour check interval skips redundant checks.
      controller.onPause();
      now = now.add(const Duration(hours: 5));
      controller.onResume();
      await settle();
      expect(core.calls.where((call) => call == 'update').length, 2);

      // Resuming once 6 hours have elapsed checks again.
      controller.onPause();
      now = now.add(const Duration(hours: 1));
      controller.onResume();
      await settle();
      expect(core.calls.where((call) => call == 'update').length, 3);
    },
  );

  test(
    'rereads desktop AI shortcuts after switcher hotkey, English switch key, and active scheme changes',
    () async {
      controller.dispose();
      controller = create(mobile: false);
      core.local = deployedLocal;
      await controller.refreshState();
      expect(controller.desktopAiAssistantHotkey, 'Control+Alt+a');

      // Switcher hotkey change -> shadowed by schema default, then restored.
      core.onSetDesktopSwitcherHotkey = (key) {
        core.desktopAiAssistantHotkey = key == 'schema' ? 'disabled' : 'F4';
      };
      expect(await controller.saveDesktopSwitcherHotkey('schema'), isTrue);
      expect(controller.desktopAiAssistantHotkey, 'disabled');
      expect(await controller.saveDesktopSwitcherHotkey('disabled'), isTrue);
      expect(controller.desktopAiAssistantHotkey, 'F4');

      // English switch key change -> shadowed, then restored.
      core.onSetDesktopEnglishSwitchKey = (key) {
        core.desktopAiLiveTranslateHotkey = key == 'Control+Alt+t'
            ? 'disabled'
            : 'Control+Alt+t';
      };
      expect(
        await controller.saveDesktopEnglishSwitchKey('Control+Alt+t'),
        isTrue,
      );
      expect(controller.desktopAiLiveTranslateHotkey, 'disabled');
      expect(await controller.saveDesktopEnglishSwitchKey('Shift_L'), isTrue);
      expect(controller.desktopAiLiveTranslateHotkey, 'Control+Alt+t');

      // Active scheme change -> shadowed by schema key_binder, then restored.
      core.onSelectSchema = (schemaId) {
        core.desktopAiLivePolishHotkey = schemaId == 'conflict'
            ? 'disabled'
            : 'Control+Alt+p';
      };
      expect(await controller.selectSchema('conflict'), isTrue);
      expect(controller.desktopAiLivePolishHotkey, 'disabled');
      expect(await controller.selectSchema('clean'), isTrue);
      expect(controller.desktopAiLivePolishHotkey, 'Control+Alt+p');
    },
  );

  test(
    'manually picking another voice engine during SenseVoice download clears selectWhenDone',
    () async {
      final gate = Completer<SpeechModelStatusDto>();
      core.speechModelDownloadGate = gate;

      final downloadFuture = controller.downloadSpeechModel(selectWhenDone: true);
      await settle();
      expect(controller.speechModelBusy, isTrue);

      // User manually picks a system engine while the model is downloading.
      expect(await controller.setVoiceEngine('com.google.android.tts/.Svc'), isTrue);
      expect(android.selectedVoiceEngines, ['com.google.android.tts/.Svc']);

      // Download finishes -> must NOT override the user's manual engine choice with SenseVoice.
      gate.complete(
        SpeechModelStatusDto(
          id: 'sensevoice-small',
          kind: 'ready',
          installed: true,
          done: BigInt.zero,
          total: BigInt.zero,
        ),
      );
      expect(await downloadFuture, isTrue);
      expect(android.selectedVoiceEngines, ['com.google.android.tts/.Svc']);
      expect(controller.voiceInput?['usesSenseVoice'], isNot(true));
    },
  );

  test(
    'each of the four desktop shortcut saves refreshes the other shortcut lists',
    () async {
      controller.dispose();
      controller = create(mobile: false);
      core.local = deployedLocal;
      await controller.refreshState();

      // 1. Saving English switch key refreshes both AI shortcuts and voice settings.
      core.calls.clear();
      core.onSetDesktopEnglishSwitchKey = (key) {
        core.desktopAiAssistantHotkey = 'disabled';
        core.desktopVoiceHotkey = 'disabled';
      };
      expect(
        await controller.saveDesktopEnglishSwitchKey('Control+Alt+r'),
        isTrue,
      );
      expect(core.calls, contains('getDesktopAiShortcuts'));
      expect(core.calls, contains('getDesktopVoiceSettings'));
      expect(controller.desktopAiAssistantHotkey, 'disabled');
      expect(controller.desktopVoiceHotkey, 'disabled');

      // 2. Saving switcher hotkey refreshes both AI shortcuts and voice settings.
      core.calls.clear();
      core.onSetDesktopSwitcherHotkey = (key) {
        core.desktopAiLiveTranslateHotkey = 'Control+Alt+t';
        core.desktopVoiceHotkey = 'Control+Alt+r';
      };
      expect(await controller.saveDesktopSwitcherHotkey('F4'), isTrue);
      expect(core.calls, contains('getDesktopAiShortcuts'));
      expect(core.calls, contains('getDesktopVoiceSettings'));
      expect(controller.desktopAiLiveTranslateHotkey, 'Control+Alt+t');
      expect(controller.desktopVoiceHotkey, 'Control+Alt+r');

      // 3. Saving an AI shortcut refreshes voice settings.
      core.calls.clear();
      core.onSetDesktopAiShortcut = (action, key) {
        core.desktopVoiceHotkey = 'disabled';
      };
      expect(
        await controller.saveDesktopAiShortcut('assistant', 'Control+Alt+r'),
        isTrue,
      );
      expect(core.calls, contains('getDesktopVoiceSettings'));
      expect(controller.desktopVoiceHotkey, 'disabled');

      // 4. Saving the voice hotkey refreshes AI shortcuts.
      core.calls.clear();
      core.onSetDesktopVoiceHotkey = (key) {
        core.desktopAiLivePolishHotkey = 'Control+Alt+p';
      };
      expect(
        await controller.saveDesktopVoiceHotkey('Control+Alt+v'),
        isTrue,
      );
      expect(core.calls, contains('getDesktopAiShortcuts'));
      expect(controller.desktopVoiceHotkey, 'Control+Alt+v');
      expect(controller.desktopAiLivePolishHotkey, 'Control+Alt+p');
    },
  );

  test(
    'deleteSpeechModel falls back engine on macOS and Android and keeps sensevoice on Windows and Linux',
    () async {
      // macOS: active sensevoice falls back to system; already system does not rewrite engine.
      final mac = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      )..desktopVoiceEngine = 'sensevoice';
      addTearDown(mac.dispose);
      core.desktopVoiceEngine = 'sensevoice';
      core.calls.clear();
      expect(await mac.deleteSpeechModel(), isTrue);
      expect(core.calls, contains('deleteSpeechModel'));
      expect(core.calls, contains('setDesktopVoiceEngine:system'));
      expect(mac.desktopVoiceEngine, 'system');
      expect(mac.speechModel?.installed, isFalse);

      core.calls.clear();
      expect(await mac.deleteSpeechModel(), isTrue);
      expect(
        core.calls.where((c) => c.startsWith('setDesktopVoiceEngine:')),
        isEmpty,
      );

      // Windows & Linux: SenseVoice is the only engine, so delete does not fall back to system.
      for (final platform in [BridgePlatform.windows, BridgePlatform.linux]) {
        final c = AppController(
          info: BridgeInfo(
            platform: platform,
            appVersion: 'test',
            userRoot: '/isolated/keytao',
          ),
        )..desktopVoiceEngine = 'sensevoice';
        addTearDown(c.dispose);
        core.desktopVoiceEngine = 'sensevoice';
        core.calls.clear();
        expect(await c.deleteSpeechModel(), isTrue);
        expect(core.calls, contains('deleteSpeechModel'));
        expect(
          core.calls.where((call) => call.startsWith('setDesktopVoiceEngine:')),
          isEmpty,
          reason: '${platform.name} must not switch to system engine',
        );
        expect(c.desktopVoiceEngine, 'sensevoice');
        expect(c.speechModel?.installed, isFalse);
      }

      // Android: active SenseVoice returns to follow system (null); non-SenseVoice only refreshes status.
      android.selectedVoiceEngines.clear();
      android.voiceStatusOverride = {
        'enabled': true,
        'ready': true,
        'usesSenseVoice': true,
        'senseVoiceInstalled': true,
        'preferredEngineComponent': 'keytao:sensevoice',
      };
      final droid = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
        android: android,
      )..voiceInput = android.voiceStatusOverride;
      addTearDown(droid.dispose);
      core.calls.clear();
      expect(await droid.deleteSpeechModel(), isTrue);
      expect(core.calls, contains('deleteSpeechModel'));
      expect(android.selectedVoiceEngines, [null]);
      expect(droid.voiceInput?['usesSenseVoice'], isFalse);

      android.selectedVoiceEngines.clear();
      core.calls.clear();
      expect(await droid.deleteSpeechModel(), isTrue);
      expect(android.selectedVoiceEngines, isEmpty);
      expect(core.calls, contains('voiceInputStatus'));
    },
  );

  test(
    'downloadSpeechModel with selectWhenDone selects sensevoice on desktop and Android and respects cancel',
    () async {
      // macOS: selectWhenDone=true selects sensevoice after download completes.
      final mac = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      )..desktopVoiceEngine = 'system';
      addTearDown(mac.dispose);
      core.desktopVoiceEngine = 'system';
      core.calls.clear();
      expect(await mac.downloadSpeechModel(selectWhenDone: true), isTrue);
      expect(core.calls, contains('downloadSpeechModel'));
      expect(core.calls, contains('setDesktopVoiceEngine:sensevoice'));
      expect(mac.desktopVoiceEngine, 'sensevoice');
      expect(mac.speechModel?.installed, isTrue);

      // macOS: selectWhenDone=false leaves engine unchanged.
      mac.desktopVoiceEngine = 'system';
      core.desktopVoiceEngine = 'system';
      core.calls.clear();
      expect(await mac.downloadSpeechModel(selectWhenDone: false), isTrue);
      expect(
        core.calls.where((c) => c.startsWith('setDesktopVoiceEngine:')),
        isEmpty,
      );
      expect(mac.desktopVoiceEngine, 'system');

      // macOS: cancel clears selectWhenDone and leaves engine unchanged.
      final gate = Completer<SpeechModelStatusDto>();
      core.speechModelDownloadGate = gate;
      core.onCancelSpeechModelDownload = () {
        if (!gate.isCompleted) gate.completeError(StateError('已取消'));
      };
      core.calls.clear();
      final pending = mac.downloadSpeechModel(selectWhenDone: true);
      await settle();
      expect(mac.speechModelBusy, isTrue);
      await mac.cancelSpeechModelDownload();
      expect(await pending, isFalse);
      expect(core.calls, contains('cancelSpeechModelDownload'));
      expect(mac.speechModelError, isNull);
      expect(mac.desktopVoiceEngine, 'system');
      core.speechModelDownloadGate = null;
      core.onCancelSpeechModelDownload = null;

      // Android: selectWhenDone=true selects keytao:sensevoice via AndroidHost.
      android.selectedVoiceEngines.clear();
      android.voiceStatusOverride = {
        'enabled': true,
        'ready': true,
        'usesSenseVoice': false,
        'senseVoiceInstalled': false,
      };
      final droid = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
        android: android,
      )..voiceInput = android.voiceStatusOverride;
      addTearDown(droid.dispose);
      expect(await droid.downloadSpeechModel(selectWhenDone: true), isTrue);
      expect(android.selectedVoiceEngines, ['keytao:sensevoice']);
      expect(droid.voiceInput?['usesSenseVoice'], isTrue);
    },
  );
}
