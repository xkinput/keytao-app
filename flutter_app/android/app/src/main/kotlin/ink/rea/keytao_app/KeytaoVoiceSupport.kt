package ink.rea.keytao_app

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.os.Build
import android.provider.Settings
import android.speech.RecognitionService
import android.speech.SpeechRecognizer
import dalvik.system.BaseDexClassLoader
import ink.rea.keytao_app.speech.KeytaoSpeechConnection
import ink.rea.keytao_app.speech.SpeechModelSpec
import org.json.JSONObject
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.FileNotFoundException

internal enum class OfflineVoiceEngine(
    val engineId: String,
    val modelId: String,
    val displayName: String,
) {
    SENSEVOICE(
        engineId = KeytaoVoiceSupport.senseVoiceEngineId,
        modelId = "sensevoice-small",
        displayName = "SenseVoice",
    ),
    TINYASR(
        engineId = KeytaoVoiceSupport.tinyAsrEngineId,
        modelId = "tinyasr",
        displayName = "TinyASR",
    );

    companion object {
        fun fromEngineId(component: String?): OfflineVoiceEngine? =
            entries.firstOrNull { it.engineId == component }
    }
}

internal data class VoiceEngineInfo(
    val label: String,
    val packageName: String,
    val component: String,
    val settingsActivity: String? = null,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "label" to label,
        "component" to component,
    )
}

internal data class VoiceInputStatus(
    val enabled: Boolean,
    val recognitionAvailable: Boolean,
    val engineInstalled: Boolean,
    val engineSelected: Boolean,
    val usesSystemDefault: Boolean,
    val usesSenseVoice: Boolean = false,
    val senseVoiceSupported: Boolean = true,
    val senseVoiceInstalled: Boolean = false,
    val usesTinyAsr: Boolean = false,
    val tinyAsrSupported: Boolean = true,
    val tinyAsrInstalled: Boolean = false,
    val selectionInvalid: Boolean,
    val preferredEngineComponent: String?,
    val selectedEngineName: String?,
    val selectedEngineComponent: String?,
    val hasModelSettings: Boolean,
    val permissionGranted: Boolean,
    val permissionPermanentlyDenied: Boolean,
    val engines: List<VoiceEngineInfo>,
) {
    val ready: Boolean
        get() = enabled && permissionGranted && when {
            usesSenseVoice -> senseVoiceSupported && senseVoiceInstalled
            usesTinyAsr -> tinyAsrSupported && tinyAsrInstalled
            else -> recognitionAvailable && engineInstalled && engineSelected
        }

    fun toMap(): Map<String, Any?> = mapOf(
        "enabled" to enabled,
        "ready" to ready,
        "recognitionAvailable" to recognitionAvailable,
        "engineInstalled" to engineInstalled,
        "engineSelected" to engineSelected,
        "usesSystemDefault" to usesSystemDefault,
        "usesSenseVoice" to usesSenseVoice,
        "senseVoiceSupported" to senseVoiceSupported,
        "senseVoiceInstalled" to senseVoiceInstalled,
        "usesTinyAsr" to usesTinyAsr,
        "tinyAsrSupported" to tinyAsrSupported,
        "tinyAsrInstalled" to tinyAsrInstalled,
        "selectionInvalid" to selectionInvalid,
        "preferredEngineComponent" to preferredEngineComponent,
        "selectedEngineName" to selectedEngineName,
        "hasModelSettings" to hasModelSettings,
        "permissionGranted" to permissionGranted,
        "permissionPermanentlyDenied" to permissionPermanentlyDenied,
        "engines" to engines.map(VoiceEngineInfo::toMap),
    )
}

internal object KeytaoVoiceSupport {
    const val senseVoiceEngineId = "keytao:sensevoice"
    const val tinyAsrEngineId = "keytao:tinyasr"
    private const val disabledFlagFileName = "voice-input-disabled"
    private const val voiceRecognitionServiceSetting = "voice_recognition_service"
    private const val androidXmlNamespace = "http://schemas.android.com/apk/res/android"
    private enum class AutomaticRecognizer { SYSTEM, ON_DEVICE }

    // The settings activity and the IME read this preference from separate processes.
    private fun engineFile(context: Context) = File(context.noBackupFilesDir, "voice-recognition-engine")

    private fun preferredEngine(context: Context): String? = try {
        engineFile(context).readText().trim().ifEmpty { null }
    } catch (_: FileNotFoundException) {
        null
    }

    fun offlineEngineFor(component: String?): OfflineVoiceEngine? =
        OfflineVoiceEngine.fromEngineId(component)

    /**
     * Checks whether `libkeytao_speech.so` is packaged for the current ABI without loading it
     * into the keyboard or App process.
     */
    fun isOfflineSpeechNativeAvailable(context: Context): Boolean = runCatching {
        val loader = context.classLoader as? BaseDexClassLoader
        if (loader?.findLibrary("keytao_speech") != null) {
            true
        } else {
            File(context.applicationInfo.nativeLibraryDir, "libkeytao_speech.so").isFile
        }
    }.getOrDefault(false)

    internal fun resolveModelSpecFromPath(path: String): SpeechModelSpec {
        val modelFile = File(path)
        val versionDir = modelFile.parentFile
        val manifestFile = versionDir?.parentFile?.let { File(it, "installed.json") }
        val version = runCatching {
            manifestFile?.takeIf { it.isFile }?.let { file ->
                val json = JSONObject(file.readText())
                val dir = json.optString("dir").trim()
                val dirMatches = dir.isEmpty() || dir == versionDir.name
                if (dirMatches) json.optString("version").trim() else ""
            }
        }.getOrNull()?.takeIf { it.isNotEmpty() }
            ?: versionDir?.name
            ?: path
        return SpeechModelSpec(path = path, version = version)
    }

    fun resolveOfflineModel(context: Context, engine: OfflineVoiceEngine): SpeechModelSpec? = runCatching {
        val path = KeytaoNativeBridge.speechModelPath(
            dataDir = KeytaoAndroidPaths.appDataDir(context).absolutePath,
            modelId = engine.modelId,
        ) ?: return@runCatching null
        resolveModelSpecFromPath(path)
    }.getOrNull()

    fun isOfflineEngineInstalled(context: Context, engine: OfflineVoiceEngine): Boolean =
        isOfflineSpeechNativeAvailable(context) && resolveOfflineModel(context, engine) != null

    internal fun validateVoiceEngineSelection(
        component: String?,
        offlineSupported: Boolean,
        findSystemEngine: (String) -> String?,
    ): String {
        val normalized = component?.trim()?.ifEmpty { null } ?: return ""
        val offline = OfflineVoiceEngine.fromEngineId(normalized)
        if (offline != null) {
            if (!offlineSupported) {
                throw IllegalArgumentException("当前架构不支持 ${offline.displayName} 离线语音引擎")
            }
            return offline.engineId
        }
        return findSystemEngine(normalized)
            ?: throw IllegalArgumentException("语音引擎已不可用，请重新选择")
    }

    fun setVoiceEngine(context: Context, component: String?) {
        val value = validateVoiceEngineSelection(
            component = component,
            offlineSupported = isOfflineSpeechNativeAvailable(context),
            findSystemEngine = { target ->
                queryInstalledEngines(context).firstOrNull { it.component == target }?.component
            },
        )
        val file = engineFile(context)
        file.parentFile?.mkdirs()
        val temporary = File.createTempFile("voice-engine-", ".tmp", file.parentFile)
        try {
            temporary.writeText(value)
            check(temporary.renameTo(file)) { "无法保存语音引擎" }
        } finally {
            temporary.delete()
        }
    }

    internal sealed interface SelectedRecognizerKind {
        data class Offline(val engine: OfflineVoiceEngine) : SelectedRecognizerKind
        data object SystemComponent : SelectedRecognizerKind
        data object SystemDefault : SelectedRecognizerKind
    }

    internal fun selectRecognizerKind(
        preferred: String?,
        offlineSupported: Boolean,
        isOfflineInstalled: (OfflineVoiceEngine) -> Boolean,
    ): SelectedRecognizerKind {
        val offline = OfflineVoiceEngine.fromEngineId(preferred)
        if (offline != null) {
            check(offlineSupported) { "当前架构不支持 ${offline.displayName} 离线语音引擎" }
            check(isOfflineInstalled(offline)) { "${offline.displayName} 离线模型未安装" }
            return SelectedRecognizerKind.Offline(offline)
        }
        return if (preferred != null) {
            SelectedRecognizerKind.SystemComponent
        } else {
            SelectedRecognizerKind.SystemDefault
        }
    }

    fun createRecognizer(context: Context): KeytaoVoiceRecognizer {
        val name = preferredEngine(context)
        val kind = selectRecognizerKind(
            preferred = name,
            offlineSupported = isOfflineSpeechNativeAvailable(context),
            isOfflineInstalled = { engine -> resolveOfflineModel(context, engine) != null },
        )
        return when (kind) {
            is SelectedRecognizerKind.Offline -> OfflineSpeechRecognizerClient(
                connection = KeytaoSpeechConnection.shared(context),
                engineName = kind.engine.displayName,
                modelProvider = { resolveOfflineModel(context, kind.engine) },
            )
            SelectedRecognizerKind.SystemComponent -> {
                val component = requireNotNull(ComponentName.unflattenFromString(name!!)) { "语音引擎已不可用，请重新选择" }
                SystemVoiceRecognizer(SpeechRecognizer.createSpeechRecognizer(context, component))
            }
            SelectedRecognizerKind.SystemDefault -> {
                val recognizer = checkNotNull(automaticRecognizer(context, configuredEngine(context))) { "没有可用的系统语音引擎" }
                val delegate = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && recognizer == AutomaticRecognizer.ON_DEVICE) {
                    SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
                } else {
                    SpeechRecognizer.createSpeechRecognizer(context)
                }
                SystemVoiceRecognizer(delegate)
            }
        }
    }

    fun isVoiceInputEnabled(context: Context): Boolean {
        return !File(context.filesDir, disabledFlagFileName).isFile
    }

    fun setVoiceInputEnabled(context: Context, enabled: Boolean) {
        val file = File(context.filesDir, disabledFlagFileName)
        if (enabled) {
            if (file.isFile) {
                check(file.delete()) { "无法保存语音输入开关" }
            }
        } else {
            check(file.createNewFile() || file.isFile) { "无法保存语音输入开关" }
        }
    }

    fun isRecognitionAvailable(context: Context): Boolean {
        return runCatching {
            val preferred = preferredEngine(context)
            val offline = OfflineVoiceEngine.fromEngineId(preferred)
            when {
                offline != null -> isOfflineEngineInstalled(context, offline)
                preferred != null -> canResolveEngine(context, preferred)
                else -> automaticRecognizer(context, configuredEngine(context)) != null
            }
        }.getOrDefault(false)
    }

    private fun configuredEngine(context: Context): String? = runCatching {
        Settings.Secure.getString(context.contentResolver, voiceRecognitionServiceSetting)?.trim()?.ifEmpty { null }
    }.getOrNull()

    private fun canResolveEngine(context: Context, name: String): Boolean = runCatching {
        val component = ComponentName.unflattenFromString(name) ?: return@runCatching false
        val service = Intent(RecognitionService.SERVICE_INTERFACE).setComponent(component)
        context.packageManager.resolveService(service, 0)?.serviceInfo != null
    }.getOrDefault(false)

    private fun automaticRecognizer(context: Context, configured: String?): AutomaticRecognizer? {
        if (configured != null && canResolveEngine(context, configured)) return AutomaticRecognizer.SYSTEM
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            runCatching { SpeechRecognizer.isOnDeviceRecognitionAvailable(context) }.getOrDefault(false)
        ) {
            return AutomaticRecognizer.ON_DEVICE
        }
        return AutomaticRecognizer.SYSTEM.takeIf {
            configured == null && runCatching { SpeechRecognizer.isRecognitionAvailable(context) }.getOrDefault(false)
        }
    }

    fun hasRecordAudioPermission(context: Context): Boolean {
        return context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    }

    fun inspectStatus(context: Context, permissionPermanentlyDenied: Boolean = false): VoiceInputStatus {
        val engines = queryInstalledEngines(context)
        val preferred = preferredEngine(context)
        val configured = configuredEngine(context)
        val offlineSupported = isOfflineSpeechNativeAvailable(context)
        val senseVoiceInstalled = offlineSupported && resolveOfflineModel(context, OfflineVoiceEngine.SENSEVOICE) != null
        val tinyAsrInstalled = offlineSupported && resolveOfflineModel(context, OfflineVoiceEngine.TINYASR) != null
        val offlineEngine = OfflineVoiceEngine.fromEngineId(preferred)
        val automatic = if (preferred == null) automaticRecognizer(context, configured) else null
        val recognitionAvailable = when (offlineEngine) {
            OfflineVoiceEngine.SENSEVOICE -> senseVoiceInstalled
            OfflineVoiceEngine.TINYASR -> tinyAsrInstalled
            null -> if (preferred != null) canResolveEngine(context, preferred) else automatic != null
        }
        val permissionGranted = hasRecordAudioPermission(context)
        return resolveStatus(
            enabled = isVoiceInputEnabled(context),
            recognitionAvailable = recognitionAvailable,
            engines = engines,
            configuredComponent = configured,
            preferredComponent = preferred,
            permissionGranted = permissionGranted,
            permissionPermanentlyDenied = !permissionGranted && permissionPermanentlyDenied,
            usesOnDeviceRecognizer = automatic == AutomaticRecognizer.ON_DEVICE,
            senseVoiceSupported = offlineSupported,
            senseVoiceInstalled = senseVoiceInstalled,
            tinyAsrSupported = offlineSupported,
            tinyAsrInstalled = tinyAsrInstalled,
        )
    }

    internal fun resolveStatus(
        enabled: Boolean,
        recognitionAvailable: Boolean,
        engines: List<VoiceEngineInfo>,
        configuredComponent: String?,
        permissionGranted: Boolean,
        permissionPermanentlyDenied: Boolean,
        preferredComponent: String? = null,
        usesOnDeviceRecognizer: Boolean = false,
        senseVoiceSupported: Boolean = true,
        senseVoiceInstalled: Boolean = false,
        tinyAsrSupported: Boolean = senseVoiceSupported,
        tinyAsrInstalled: Boolean = false,
    ): VoiceInputStatus {
        val effectiveSenseVoiceInstalled = senseVoiceSupported && senseVoiceInstalled
        val effectiveTinyAsrInstalled = tinyAsrSupported && tinyAsrInstalled
        val offlineEngine = OfflineVoiceEngine.fromEngineId(preferredComponent)
        if (offlineEngine != null) {
            val selectedSupported = when (offlineEngine) {
                OfflineVoiceEngine.SENSEVOICE -> senseVoiceSupported
                OfflineVoiceEngine.TINYASR -> tinyAsrSupported
            }
            val selectedInstalled = when (offlineEngine) {
                OfflineVoiceEngine.SENSEVOICE -> effectiveSenseVoiceInstalled
                OfflineVoiceEngine.TINYASR -> effectiveTinyAsrInstalled
            }
            return VoiceInputStatus(
                enabled = enabled,
                recognitionAvailable = selectedInstalled,
                engineInstalled = engines.isNotEmpty() || selectedInstalled,
                engineSelected = selectedInstalled,
                usesSystemDefault = false,
                usesSenseVoice = offlineEngine == OfflineVoiceEngine.SENSEVOICE,
                senseVoiceSupported = senseVoiceSupported,
                senseVoiceInstalled = effectiveSenseVoiceInstalled,
                usesTinyAsr = offlineEngine == OfflineVoiceEngine.TINYASR,
                tinyAsrSupported = tinyAsrSupported,
                tinyAsrInstalled = effectiveTinyAsrInstalled,
                selectionInvalid = !selectedSupported,
                preferredEngineComponent = offlineEngine.engineId,
                selectedEngineName = offlineEngine.displayName,
                selectedEngineComponent = offlineEngine.engineId,
                hasModelSettings = false,
                permissionGranted = permissionGranted,
                permissionPermanentlyDenied = !permissionGranted && permissionPermanentlyDenied,
                engines = engines,
            )
        }
        val activeComponent = preferredComponent ?: configuredComponent.takeUnless { usesOnDeviceRecognizer }
        val normalizedConfigured = normalizeComponentName(activeComponent)
        val matched = normalizedConfigured?.let { target ->
            engines.firstOrNull { normalizeComponentName(it.component) == target }
        }
        val usesSystemDefault = preferredComponent == null && recognitionAvailable
        val selectionInvalid = !recognitionAvailable && normalizedConfigured != null &&
            (preferredComponent != null || engines.isNotEmpty())
        val selectedEngine = when {
            !recognitionAvailable -> null
            matched != null -> matched
            usesSystemDefault && normalizedConfigured == null && !usesOnDeviceRecognizer && engines.size == 1 -> engines.first()
            else -> null
        }
        return VoiceInputStatus(
            enabled = enabled,
            recognitionAvailable = recognitionAvailable,
            engineInstalled = engines.isNotEmpty() || recognitionAvailable,
            engineSelected = recognitionAvailable,
            usesSystemDefault = usesSystemDefault,
            usesSenseVoice = false,
            senseVoiceSupported = senseVoiceSupported,
            senseVoiceInstalled = effectiveSenseVoiceInstalled,
            usesTinyAsr = false,
            tinyAsrSupported = tinyAsrSupported,
            tinyAsrInstalled = effectiveTinyAsrInstalled,
            selectionInvalid = selectionInvalid,
            preferredEngineComponent = preferredComponent,
            selectedEngineName = selectedEngine?.label,
            selectedEngineComponent = selectedEngine?.component ?: normalizedConfigured,
            hasModelSettings = selectedEngine?.settingsActivity != null,
            permissionGranted = permissionGranted,
            permissionPermanentlyDenied = !permissionGranted && permissionPermanentlyDenied,
            engines = engines,
        )
    }

    internal fun normalizeComponentName(raw: String?): String? {
        val trimmed = raw?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        val slash = trimmed.indexOf('/')
        if (slash <= 0 || slash >= trimmed.lastIndex) return trimmed
        val pkg = trimmed.substring(0, slash)
        val cls = trimmed.substring(slash + 1)
        val fullCls = if (cls.startsWith('.')) pkg + cls else cls
        return "$pkg/$fullCls"
    }

    internal fun resolveSettingsActivityClass(packageName: String, rawActivity: String?): String? {
        val trimmed = rawActivity?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        return when {
            trimmed.startsWith('.') -> packageName + trimmed
            '.' !in trimmed -> "$packageName.$trimmed"
            else -> trimmed
        }
    }

    @Suppress("DEPRECATION")
    private fun queryInstalledEngines(context: Context): List<VoiceEngineInfo> {
        val pm = context.packageManager
        val intent = Intent(RecognitionService.SERVICE_INTERFACE)
        val resolved: List<ResolveInfo> = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.queryIntentServices(
                    intent,
                    PackageManager.ResolveInfoFlags.of(PackageManager.GET_META_DATA.toLong()),
                )
            } else {
                pm.queryIntentServices(intent, PackageManager.GET_META_DATA)
            }
        }.getOrDefault(emptyList())
        val seen = LinkedHashSet<String>()
        val engines = mutableListOf<VoiceEngineInfo>()
        for (info in resolved) {
            val service = info.serviceInfo ?: continue
            val component = ComponentName(service.packageName, service.name).flattenToString()
            if (!seen.add(component)) continue
            val label = runCatching {
                info.loadLabel(pm).toString().trim().takeIf { it.isNotEmpty() }
            }.getOrNull() ?: runCatching {
                service.applicationInfo?.let { pm.getApplicationLabel(it).toString().trim() }
                    ?.takeIf { it.isNotEmpty() }
            }.getOrNull() ?: service.packageName
            val settingsActivity = parseSettingsActivity(context, info)
            engines.add(
                VoiceEngineInfo(
                    label = label,
                    packageName = service.packageName,
                    component = component,
                    settingsActivity = settingsActivity,
                ),
            )
        }
        return engines
    }

    @Suppress("DEPRECATION")
    private fun parseSettingsActivity(context: Context, info: ResolveInfo): String? {
        val pm = context.packageManager
        val service = info.serviceInfo ?: return null
        return runCatching {
            val parser = service.loadXmlMetaData(pm, RecognitionService.SERVICE_META_DATA) ?: return null
            parser.use { xml ->
                var event = xml.eventType
                while (event != XmlPullParser.END_DOCUMENT) {
                    if (event == XmlPullParser.START_TAG &&
                        (xml.name == "recognition-service" || xml.name == "on-device-recognition-service")
                    ) {
                        val resourceId = xml.getAttributeResourceValue(androidXmlNamespace, "settingsActivity", 0)
                        val raw = if (resourceId == 0) {
                            xml.getAttributeValue(androidXmlNamespace, "settingsActivity")
                        } else {
                            pm.getResourcesForApplication(service.packageName).getString(resourceId)
                        }
                        val name = resolveSettingsActivityClass(service.packageName, raw) ?: return null
                        val target = pm.getActivityInfo(ComponentName(service.packageName, name), 0)
                        val permission = target.permission
                        return name.takeIf {
                            target.exported && target.enabled && target.applicationInfo.enabled &&
                                (permission == null || context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED)
                        }
                    }
                    event = xml.next()
                }
            }
            null
        }.getOrNull()
    }

    fun openVoiceModelSettings(activity: Activity) {
        val status = inspectStatus(activity)
        val engine = status.engines.firstOrNull { it.component == status.selectedEngineComponent }
        val settings = engine?.settingsActivity ?: throw IllegalStateException("当前语音引擎未提供可打开的设置页")
        activity.startActivity(Intent(Intent.ACTION_MAIN).setClassName(engine.packageName, settings))
    }
}
