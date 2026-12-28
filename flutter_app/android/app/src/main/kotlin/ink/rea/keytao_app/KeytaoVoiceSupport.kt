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
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.FileNotFoundException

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
    val senseVoiceInstalled: Boolean = false,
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
        get() = enabled && permissionGranted && (
            if (usesSenseVoice) {
                senseVoiceInstalled
            } else {
                recognitionAvailable && engineInstalled && engineSelected
            }
        )

    fun toMap(): Map<String, Any?> = mapOf(
        "enabled" to enabled,
        "ready" to ready,
        "recognitionAvailable" to recognitionAvailable,
        "engineInstalled" to engineInstalled,
        "engineSelected" to engineSelected,
        "usesSystemDefault" to usesSystemDefault,
        "usesSenseVoice" to usesSenseVoice,
        "senseVoiceInstalled" to senseVoiceInstalled,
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
    private const val senseVoiceEngineName = "SenseVoice"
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

    fun isSenseVoiceSelected(context: Context): Boolean =
        preferredEngine(context) == senseVoiceEngineId

    fun isSenseVoiceInstalled(context: Context): Boolean = runCatching {
        KeytaoNativeBridge.speechModelPath(KeytaoAndroidPaths.appDataDir(context).absolutePath) != null
    }.getOrDefault(false)

    fun setVoiceEngine(context: Context, component: String?) {
        val normalized = component?.trim()?.ifEmpty { null }
        val value = when (normalized) {
            null -> ""
            senseVoiceEngineId -> senseVoiceEngineId
            else -> queryInstalledEngines(context).firstOrNull { it.component == normalized }?.component
                ?: throw IllegalArgumentException("语音引擎已不可用，请重新选择")
        }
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

    fun createRecognizer(context: Context): SpeechRecognizer {
        val name = preferredEngine(context)
        if (name == senseVoiceEngineId) {
            throw IllegalStateException("SenseVoice 离线语音引擎不通过系统识别器创建")
        }
        if (name != null) {
            val component = requireNotNull(ComponentName.unflattenFromString(name)) { "语音引擎已不可用，请重新选择" }
            return SpeechRecognizer.createSpeechRecognizer(context, component)
        }
        val recognizer = checkNotNull(automaticRecognizer(context, configuredEngine(context))) { "没有可用的系统语音引擎" }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && recognizer == AutomaticRecognizer.ON_DEVICE) {
            SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
        } else {
            SpeechRecognizer.createSpeechRecognizer(context)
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
            when {
                preferred == senseVoiceEngineId -> isSenseVoiceInstalled(context)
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
        val senseVoiceInstalled = isSenseVoiceInstalled(context)
        val usesSenseVoice = preferred == senseVoiceEngineId
        val automatic = if (preferred == null) automaticRecognizer(context, configured) else null
        val recognitionAvailable = when {
            usesSenseVoice -> senseVoiceInstalled
            preferred != null -> canResolveEngine(context, preferred)
            else -> automatic != null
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
            senseVoiceInstalled = senseVoiceInstalled,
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
        senseVoiceInstalled: Boolean = false,
    ): VoiceInputStatus {
        val usesSenseVoice = preferredComponent == senseVoiceEngineId
        if (usesSenseVoice) {
            return VoiceInputStatus(
                enabled = enabled,
                recognitionAvailable = senseVoiceInstalled,
                engineInstalled = engines.isNotEmpty() || senseVoiceInstalled,
                engineSelected = senseVoiceInstalled,
                usesSystemDefault = false,
                usesSenseVoice = true,
                senseVoiceInstalled = senseVoiceInstalled,
                selectionInvalid = false,
                preferredEngineComponent = senseVoiceEngineId,
                selectedEngineName = senseVoiceEngineName,
                selectedEngineComponent = senseVoiceEngineId,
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
            senseVoiceInstalled = senseVoiceInstalled,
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
