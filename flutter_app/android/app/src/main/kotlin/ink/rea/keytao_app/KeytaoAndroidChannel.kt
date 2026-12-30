package ink.rea.keytao_app

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.view.inputmethod.InputMethodInfo
import android.view.inputmethod.InputMethodManager
import androidx.core.app.ActivityCompat
import androidx.core.content.FileProvider
import androidx.documentfile.provider.DocumentFile
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class KeytaoAndroidChannel(
    private val activity: Activity,
) : MethodChannel.MethodCallHandler {
    private val mainHandler = Handler(Looper.getMainLooper())
    // Both legacy permission flows share one dialog without losing pending replies.
    private val pendingStoragePermissions = mutableListOf<Pair<Reply, (Reply) -> Unit>>()
    private val pendingVoicePermissions = mutableListOf<Reply>()
    private var voicePermissionRationaleBeforeRequest: Boolean? = null
    private var pendingDirectoryPick: Reply? = null
    private var pendingArchivePick: Reply? = null
    private var pendingFontPick: Reply? = null
    private var pendingSchemeExport: Pair<Reply, File>? = null
    private val documentPickerOpen: Boolean
        get() = pendingDirectoryPick != null ||
            pendingArchivePick != null ||
            pendingFontPick != null ||
            pendingSchemeExport != null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val reply = Reply(result, mainHandler)
        try {
            when (call.method) {
                "paths" -> paths(reply)
                "imeStatus" -> imeStatus(reply)
                "voiceInputStatus" -> voiceInputStatus(reply)
                "setVoiceInputEnabled" -> {
                    val enabled = requireNotNull(call.argument<Boolean>("enabled"))
                    KeytaoVoiceSupport.setVoiceInputEnabled(activity, enabled)
                    voiceInputStatus(reply)
                }
                "requestVoicePermission" -> requestVoicePermission(reply)
                "setVoiceEngine" -> {
                    KeytaoVoiceSupport.setVoiceEngine(activity, call.argument<String>("component"))
                    voiceInputStatus(reply)
                }
                "openVoiceModelSettings" -> openVoiceModelSettings(reply)
                "storagePermissionStatus" -> storagePermissionStatus(reply)
                "openStoragePermissionSettings" -> openStoragePermissionSettings(reply)
                "openInputMethodSettings" -> openInputMethodSettings(reply)
                "showInputMethodPicker" -> showInputMethodPicker(reply)
                "resetKeyboardLayout" -> resetKeyboardLayout(reply)
                "setKeyboardFlushBottom" -> {
                    val enabled = requireNotNull(call.argument<Boolean>("enabled"))
                    KeytaoKeyboardLayoutStateStore(activity).flushBottom = enabled
                    reply.success()
                }
                "importLocalSchemeDirectory" -> pickDirectory(reply)
                "importLocalSchemeArchive" -> pickArchive(reply)
                "pickFontFiles" -> pickFontFiles(reply)
                "saveSchemeZip" -> saveSchemeZip(call, reply)
                "smartExtractZipToPrivate" -> smartExtractZipToPrivate(call, reply)
                "prepareRimeData" -> prepareRimeData(reply)
                "deployImeData" -> deployImeData(reply)
                "adoptAppLogger" -> adoptAppLogger(reply)
                "openUrl" -> openUrl(call, reply)
                "appUpdateSource" -> reply.success(appUpdateSource())
                "openAppUpdatePackage" -> openAppUpdatePackage(call, reply)
                "shareRuntimeLog" -> shareRuntimeLog(reply)
                "shareThemeFile" -> shareThemeFile(call, reply)
                "previewKeySound" -> previewKeySound(call, reply)
                "syncSystemPalette" -> Thread {
                    reply.success(runCatching { KeytaoSystemPalette.sync(activity) }.getOrDefault(false))
                }.start()
                else -> reply.notImplemented()
            }
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to execute ${call.method}")
        }
    }

    private var previewSoundPool: android.media.SoundPool? = null
    private val previewSoundCache = java.util.concurrent.ConcurrentHashMap<String, Int>()
    private val previewSoundReady = java.util.concurrent.ConcurrentHashMap.newKeySet<Int>()
    private val previewPendingPlays = java.util.concurrent.ConcurrentHashMap<Int, Float>()
    private var previewMediaPlayer: android.media.MediaPlayer? = null

    fun dispose() {
        runCatching { previewMediaPlayer?.release() }
        previewMediaPlayer = null
        previewSoundCache.clear()
        previewSoundReady.clear()
        previewPendingPlays.clear()
        runCatching { previewSoundPool?.release() }
        previewSoundPool = null
    }

    private fun ensurePreviewSoundPool(): android.media.SoundPool {
        previewSoundPool?.let { return it }
        val attrs = android.media.AudioAttributes.Builder()
            .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
            .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val pool = android.media.SoundPool.Builder()
            .setMaxStreams(4)
            .setAudioAttributes(attrs)
            .build()
        pool.setOnLoadCompleteListener { sp, sampleId, status ->
            if (status == 0 && sampleId != 0) {
                previewSoundReady.add(sampleId)
                val vol = previewPendingPlays.remove(sampleId)
                if (vol != null && vol > 0f) {
                    runCatching { sp.play(sampleId, vol, vol, 1, 0, 1f) }
                }
            } else if (sampleId != 0) {
                previewPendingPlays.remove(sampleId)
            }
        }
        previewSoundPool = pool
        return pool
    }

    private fun playPreviewWithMediaPlayer(file: File, volume: Float): Boolean {
        return runCatching {
            runCatching { previewMediaPlayer?.release() }
            previewMediaPlayer = null
            val attrs = android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val mp = android.media.MediaPlayer()
            mp.setAudioAttributes(attrs)
            mp.setDataSource(file.absolutePath)
            mp.setVolume(volume, volume)
            mp.setOnCompletionListener { player ->
                runCatching { player.release() }
                if (previewMediaPlayer === player) previewMediaPlayer = null
            }
            mp.setOnErrorListener { player, _, _ ->
                runCatching { player.release() }
                if (previewMediaPlayer === player) previewMediaPlayer = null
                true
            }
            mp.prepare()
            mp.start()
            previewMediaPlayer = mp
            true
        }.getOrDefault(false)
    }

    private fun previewKeySound(call: MethodCall, reply: Reply) {
        val rawPath = call.argument<String>("path")?.trim().orEmpty()
        val volume = (call.argument<Number>("volume")?.toFloat() ?: 1.0f).coerceIn(0f, 1f)
        if (volume <= 0f) {
            reply.success(true)
            return
        }
        val file = if (rawPath.isEmpty()) {
            KeytaoKeySoundPlayer.ensureFallbackSystemClickWav(activity, "standard")
        } else {
            File(rawPath).takeIf { it.isFile }
                ?: KeytaoKeySoundPlayer.ensureFallbackSystemClickWav(activity, "standard")
        }
        if (file == null || !file.isFile) {
            val am = activity.getSystemService(android.content.Context.AUDIO_SERVICE) as? android.media.AudioManager
            runCatching { am?.playSoundEffect(android.media.AudioManager.FX_KEYPRESS_STANDARD, volume) }
            reply.success(true)
            return
        }
        // Larger custom clips (e.g. > 256 KB or non-WAV formats) play most reliably via MediaPlayer.
        val ext = file.extension.lowercase(Locale.ROOT)
        if (file.length() > 256L * 1024L || ext != "wav") {
            if (playPreviewWithMediaPlayer(file, volume)) {
                reply.success(true)
                return
            }
        }
        val played = runCatching {
            val pool = ensurePreviewSoundPool()
            val key = "${file.absolutePath}:${file.lastModified()}:${file.length()}"
            val cachedId = previewSoundCache[key]
            if (cachedId != null) {
                if (previewSoundReady.contains(cachedId)) {
                    pool.play(cachedId, volume, volume, 1, 0, 1f) != 0
                } else {
                    previewPendingPlays[cachedId] = volume
                    true
                }
            } else {
                val sampleId = pool.load(file.absolutePath, 1)
                if (sampleId != 0) {
                    previewSoundCache[key] = sampleId
                    previewPendingPlays[sampleId] = volume
                    true
                } else {
                    false
                }
            }
        }.getOrDefault(false)
        if (!played) {
            playPreviewWithMediaPlayer(file, volume)
        }
        reply.success(true)
    }

    private class Reply(
        private val result: MethodChannel.Result,
        private val handler: Handler,
    ) {
        private val completed = AtomicBoolean(false)

        private fun complete(deliver: () -> Unit) {
            if (completed.compareAndSet(false, true)) {
                handler.post { deliver() }
            }
        }

        fun success(value: Any? = null) = complete { result.success(value) }
        fun error(message: String) = complete { result.error("keytao", message, null) }
        fun notImplemented() = complete { result.notImplemented() }
    }

    private fun paths(reply: Reply) {
        KeytaoNativeBridge.configureLibjd(activity.dataDir.absolutePath)
        val inputHabitsDir = activity.noBackupFilesDir.absolutePath
        KeytaoNativeBridge.setInputHabitsDir(inputHabitsDir)
        // These are path lookups only; never resolve or probe the shared directory.
        reply.success(mapOf(
            "dataDir" to KeytaoAndroidPaths.appDataDir(activity).absolutePath,
            "cacheDir" to activity.cacheDir.absolutePath,
            "keytaoRoot" to KeytaoAndroidPaths.sharedRoot().absolutePath,
            "inputHabitsDir" to inputHabitsDir,
        ))
    }

    private fun adoptAppLogger(reply: Reply) {
        KeytaoRuntimeLog.adoptAppLoggerIfEnabled()
        reply.success()
    }

    private fun resetKeyboardLayout(reply: Reply) {
        Thread {
            try {
                KeytaoAndroidImeConfig.resetDefaultKeyboard(activity)
                KeytaoKeyboardLayoutStateStore(activity).resetFlushBottom()
                reply.success()
            } catch (ex: Exception) {
                reply.error(ex.message ?: "恢复默认键盘失败")
            }
        }.start()
    }

    private fun openUrl(call: MethodCall, reply: Reply) {
        val url = call.argument<String>("url") ?: return reply.error("Missing url")
        try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            // Starting directly also works with Android package-visibility restrictions.
            activity.startActivity(intent)
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to open URL")
        }
    }

    private fun updatePackageArch(): String? =
        when (File(activity.applicationInfo.nativeLibraryDir).name) {
            "arm" -> "arm"
            "arm64" -> "arm64"
            "x86_64" -> "x86_64"
            else -> null
        }

    @Suppress("DEPRECATION")
    private fun appUpdateSource(): String {
        if (BuildConfig.GOOGLE_PLAY_DISTRIBUTION) return "play"
        val packageManager = activity.packageManager
        val packageName = activity.packageName
        val installer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            packageManager.getInstallSourceInfo(packageName).installingPackageName
        } else {
            packageManager.getInstallerPackageName(packageName)
        }
        if (installer == "com.android.vending") return "play"
        val permissions = packageManager.getPackageInfo(packageName, PackageManager.GET_PERMISSIONS)
            .requestedPermissions.orEmpty()
        return if (updatePackageArch() != null && Manifest.permission.REQUEST_INSTALL_PACKAGES in permissions) {
            "package"
        } else {
            "link"
        }
    }

    private fun openAppUpdatePackage(call: MethodCall, reply: Reply) {
        val path = requireNotNull(call.argument<String>("path"))
        val version = requireNotNull(call.argument<String>("version"))
        require(Regex("[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?").matches(version)) {
            "升级版本无效"
        }
        Thread {
            try {
                check(appUpdateSource() == "package") { "当前安装来源不支持打开升级包" }
                val file = File(path)
                val name = "keytao-app-$version-android-${updatePackageArch()}-release.apk"
                val cache = activity.cacheDir
                val expected = File(cache, "app-updates/$name")
                require(file == expected &&
                    file.canonicalFile == File(cache.canonicalFile, "app-updates/$name") &&
                    file.isFile) { "升级包路径无效" }
                verifyAppUpdatePackage(file, version)

                mainHandler.post {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !activity.packageManager.canRequestPackageInstalls()) {
                            val source = Uri.fromParts("package", activity.packageName, null)
                            activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, source))
                            reply.success(false)
                        } else {
                            val uri = FileProvider.getUriForFile(
                                activity, "${activity.packageName}.fileprovider", file,
                            )
                            activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                            reply.success(true)
                        }
                    } catch (error: Exception) {
                        reply.error(error.message ?: "无法打开升级包")
                    }
                }
            } catch (error: Exception) {
                reply.error(error.message ?: "无法验证升级包")
            }
        }.start()
    }

    @Suppress("DEPRECATION")
    private fun verifyAppUpdatePackage(file: File, version: String) {
        val packageManager = activity.packageManager
        val useSigningInfo = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        val flags = if (useSigningInfo) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val archive = requireNotNull(packageManager.getPackageArchiveInfo(file.absolutePath, flags)) {
            "升级包无法读取"
        }
        val installed = packageManager.getPackageInfo(activity.packageName, flags)
        require(archive.packageName == installed.packageName && archive.versionName == version &&
            archive.versionName != installed.versionName) { "升级包应用标识或版本不匹配" }
        val archiveCode = if (useSigningInfo) archive.longVersionCode else archive.versionCode.toLong()
        val installedCode = if (useSigningInfo) installed.longVersionCode else installed.versionCode.toLong()
        // Prereleases and their final release share the same version code.
        require(archiveCode >= installedCode) { "升级包版本低于已安装版本" }
        val archiveSigners = if (useSigningInfo) archive.signingInfo?.apkContentsSigners else archive.signatures
        val installedSigners = if (useSigningInfo) installed.signingInfo?.apkContentsSigners else installed.signatures
        require(!archiveSigners.isNullOrEmpty() && !installedSigners.isNullOrEmpty() &&
            archiveSigners.toSet() == installedSigners.toSet()) { "升级包签名与已安装应用不一致" }
    }

    private fun requestStoragePermission(reply: Reply, callback: (Reply) -> Unit) {
        val request = reply to callback
        pendingStoragePermissions.add(request)
        if (pendingStoragePermissions.size > 1) return
        try {
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                storagePermissionRequestCode,
            )
        } catch (ex: Exception) {
            pendingStoragePermissions.remove(request)
            throw ex
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String> = emptyArray(),
        grantResults: IntArray = IntArray(0),
    ): Boolean {
        if (requestCode == voicePermissionRequestCode) {
            val pending = pendingVoicePermissions.toList()
            pendingVoicePermissions.clear()
            val granted = KeytaoVoiceSupport.hasRecordAudioPermission(activity)
            val denied = !granted && grantResults.firstOrNull() == PackageManager.PERMISSION_DENIED
            val rationaleAfter = activity.shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO)
            val preferences = activity.getSharedPreferences(voicePermissionPreferencesName, Context.MODE_PRIVATE)
            if (granted) {
                preferences.edit().remove(voicePermissionPermanentlyDeniedKey).apply()
            } else if (KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(
                    denied = denied,
                    rationaleBeforeRequest = voicePermissionRationaleBeforeRequest,
                    rationaleAfterRequest = rationaleAfter,
                )
            ) {
                preferences.edit().putBoolean(voicePermissionPermanentlyDeniedKey, true).apply()
            }
            voicePermissionRationaleBeforeRequest = null
            for (reply in pending) {
                try {
                    reply.success(resolveVoiceInputStatus())
                } catch (ex: Exception) {
                    reply.error(ex.message ?: "Failed to read Android voice input status")
                }
            }
            return true
        }
        if (requestCode != storagePermissionRequestCode) return false
        val pending = pendingStoragePermissions.toList()
        pendingStoragePermissions.clear()
        for ((reply, callback) in pending) {
            try {
                // Re-check the actual permission, matching the original callbacks.
                callback(reply)
            } catch (ex: Exception) {
                reply.error(ex.message ?: "Failed to open Android storage permission settings")
            }
        }
        return true
    }

    private fun voiceInputStatus(reply: Reply) {
        try {
            reply.success(resolveVoiceInputStatus())
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to read Android voice input status")
        }
    }

    private fun isVoicePermissionPermanentlyDenied(): Boolean {
        if (KeytaoVoiceSupport.hasRecordAudioPermission(activity)) {
            activity.getSharedPreferences(voicePermissionPreferencesName, Context.MODE_PRIVATE)
                .edit()
                .remove(voicePermissionPermanentlyDeniedKey)
                .apply()
            return false
        }
        val preferences = activity.getSharedPreferences(voicePermissionPreferencesName, Context.MODE_PRIVATE)
        val requestedBefore = preferences.getBoolean(voicePermissionRequestedKey, false)
        val markedDenied = preferences.getBoolean(voicePermissionPermanentlyDeniedKey, false)
        return markedDenied || (requestedBefore && !activity.shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO))
    }

    private fun resolveVoiceInputStatus(): Map<String, Any?> {
        return KeytaoVoiceSupport.inspectStatus(
            context = activity,
            permissionPermanentlyDenied = isVoicePermissionPermanentlyDenied(),
        ).toMap()
    }

    private fun requestVoicePermission(reply: Reply) {
        try {
            if (KeytaoVoiceSupport.hasRecordAudioPermission(activity)) {
                reply.success(resolveVoiceInputStatus())
                return
            }
            if (isVoicePermissionPermanentlyDenied()) {
                openApplicationDetailsSettings()
                reply.success(resolveVoiceInputStatus())
                return
            }
            val preferences = activity.getSharedPreferences(voicePermissionPreferencesName, Context.MODE_PRIVATE)
            preferences.edit().putBoolean(voicePermissionRequestedKey, true).apply()
            pendingVoicePermissions.add(reply)
            if (pendingVoicePermissions.size > 1) return
            voicePermissionRationaleBeforeRequest =
                activity.shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO)
            try {
                ActivityCompat.requestPermissions(
                    activity,
                    arrayOf(Manifest.permission.RECORD_AUDIO),
                    voicePermissionRequestCode,
                )
            } catch (ex: Exception) {
                pendingVoicePermissions.remove(reply)
                voicePermissionRationaleBeforeRequest = null
                throw ex
            }
        } catch (ex: Exception) {
            reply.error(ex.message ?: "无法请求录音权限")
        }
    }

    private fun openVoiceModelSettings(reply: Reply) {
        try {
            KeytaoVoiceSupport.openVoiceModelSettings(activity)
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "无法打开语音模型设置")
        }
    }

    private fun imeStatus(reply: Reply) {
        try {
            reply.success(resolveImeStatus())
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to read Android input method status")
        }
    }

    private fun shareRuntimeLog(reply: Reply) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
        ) {
            requestStoragePermission(reply, ::handleLogExportPermission)
            return
        }
        prepareRuntimeLogShare(reply)
    }

    private fun shareThemeFile(call: MethodCall, reply: Reply) {
        val fileName = call.argument<String>("fileName") ?: return reply.error("缺少分享文件名")
        val json = call.argument<String>("json") ?: return reply.error("缺少分享内容")
        val (suffix, maxBytes, chooserTitle) = when {
            fileName.endsWith(".keytao-theme.json") -> Triple(".keytao-theme.json", 64 * 1024, "分享主题")
            fileName.endsWith(".keytao-keyboard.json") -> Triple(".keytao-keyboard.json", 384 * 1024, "分享键盘配置")
            else -> throw IllegalArgumentException("分享文件名无效")
        }
        val id = fileName.removeSuffix(suffix)
        require(id.length in 3..64 &&
            id.matches(Regex("[a-z0-9][a-z0-9_-]*(\\.[a-z0-9_-]+)*"))) { "分享文件名无效" }
        val bytes = json.toByteArray(Charsets.UTF_8)
        require(bytes.size <= maxBytes) { "分享内容超出大小限制" }
        val directory = File(activity.cacheDir, "theme-share/${UUID.randomUUID()}")
        check(directory.mkdirs()) { "无法创建分享文件" }
        val file = File(directory, fileName)
        try {
            file.writeBytes(bytes)
            val uri = runtimeLogFileUri(file)
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "application/json"
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newUri(activity.contentResolver, fileName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(Intent.createChooser(intent, chooserTitle).apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            reply.success()
        } catch (ex: Exception) {
            file.delete()
            directory.delete()
            throw ex
        }
    }

    private fun handleLogExportPermission(reply: Reply) {
        if (activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            reply.error("保存到下载目录需要存储权限")
            return
        }
        prepareRuntimeLogShare(reply)
    }

    private fun prepareRuntimeLogShare(reply: Reply) {
        Thread {
            try {
                cleanOldRuntimeLogExports()
                val logDir = File(KeytaoAndroidPaths.requireRoot(activity), "log")
                val logFiles = logDir.listFiles()
                    ?.filter { it.isFile && it.name.matches(Regex("""keytao-.*\.log.*""")) }
                    ?.sortedBy { it.name }
                    .orEmpty()
                if (logFiles.isEmpty()) {
                    return@Thread reply.error("No runtime logs available")
                }
                val name = "keytao-runtime-log-${SimpleDateFormat("yyyyMMdd-HHmm", Locale.ROOT).format(Date())}.zip"
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                        put(MediaStore.MediaColumns.MIME_TYPE, "application/zip")
                        put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/KeyTao")
                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                    }
                    val resolver = activity.contentResolver
                    // Only insertion failure uses the cache/FileProvider fallback.
                    val uri = runCatching {
                        resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    }.getOrNull()
                    if (uri == null) {
                        val cacheDir = File(activity.cacheDir, "runtime-log-share")
                        val archive = writeRuntimeLogFile(cacheDir, name, logFiles)
                        presentRuntimeLogShare(reply, archive.absolutePath, runtimeLogFileUri(archive))
                        return@Thread
                    }
                    val savedName = try {
                        val output = resolver.openOutputStream(uri, "w")
                            ?: throw IllegalStateException("Failed to open runtime log export")
                        writeRuntimeLogZip(output, logFiles)
                        // MediaStore can rename a second export made in the same minute.
                        val actualName = resolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)
                            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
                            ?: throw IllegalStateException("Failed to read saved runtime log name")
                        val published = resolver.update(uri, ContentValues().apply {
                            put(MediaStore.MediaColumns.IS_PENDING, 0)
                        }, null, null)
                        check(published == 1) { "Failed to publish runtime log export" }
                        actualName
                    } catch (ex: Exception) {
                        runCatching { resolver.delete(uri, null, null) }
                        throw ex
                    }
                    presentRuntimeLogShare(reply, "Download/KeyTao/$savedName", uri)
                } else {
                    val directory = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "KeyTao")
                    val archive = writeRuntimeLogFile(directory, name, logFiles)
                    MediaScannerConnection.scanFile(activity, arrayOf(archive.absolutePath), arrayOf("application/zip")) { _, uri ->
                        try {
                            // A null scan URI means the legacy MediaStore insertion failed.
                            presentRuntimeLogShare(reply, "Download/KeyTao/${archive.name}", uri ?: runtimeLogFileUri(archive))
                        } catch (ex: Exception) {
                            reply.error(ex.message ?: "Failed to share saved runtime logs")
                        }
                    }
                }
            } catch (ex: Exception) {
                reply.error(ex.message ?: "Failed to prepare runtime log archive")
            }
        }.start()
    }

    private fun writeRuntimeLogZip(output: OutputStream, logFiles: List<File>) {
        ZipOutputStream(output.buffered()).use { zip ->
            for (file in logFiles) {
                file.inputStream().use { input ->
                    zip.putNextEntry(ZipEntry(file.name))
                    input.copyTo(zip)
                    zip.closeEntry()
                }
            }
        }
    }

    private fun writeRuntimeLogFile(directory: File, name: String, logFiles: List<File>): File {
        check(directory.isDirectory || directory.mkdirs()) { "Failed to create runtime log export directory" }
        var archive = File(directory, name)
        var suffix = 1
        // Reserve a unique path so repeated shares never overwrite an in-flight attachment.
        while (!archive.createNewFile()) {
            archive = File(directory, "${name.removeSuffix(".zip")} (${suffix++}).zip")
        }
        try {
            writeRuntimeLogZip(archive.outputStream(), logFiles)
        } catch (ex: Exception) {
            archive.delete()
            throw ex
        }
        return archive
    }

    private fun runtimeLogFileUri(file: File): Uri = FileProvider.getUriForFile(
        activity, "${activity.packageName}.fileprovider", file,
    )

    private fun presentRuntimeLogShare(reply: Reply, path: String, uri: Uri) {
        activity.runOnUiThread {
            val result = mutableMapOf<String, Any?>().apply {
                put("path", path)
            }
            try {
                val intent = Intent(Intent.ACTION_SEND).apply {
                    type = "application/zip"
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newUri(activity.contentResolver, "KeyTao runtime log", uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                val chooser = Intent.createChooser(intent, "分享运行日志").apply {
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                activity.startActivity(chooser)
            } catch (ex: Exception) {
                // Keep the saved file and its path available even without a share target.
                result.put("shareError", ex.message ?: "Failed to open runtime log share sheet")
            }
            reply.success(result)
        }
    }

    private fun cleanOldRuntimeLogExports() {
        val cutoff = System.currentTimeMillis() - 7L * 24 * 60 * 60 * 1000
        val exportName = Regex("""keytao-runtime-log-\d{8}-\d{4}( \(\d+\))?\.zip""")
        // Retention is best effort; inaccessible files must not block a fresh export.
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
                val resolver = activity.contentResolver
                resolver.query(collection, arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME),
                    "${MediaStore.MediaColumns.RELATIVE_PATH} IN (?, ?) AND ${MediaStore.MediaColumns.DATE_ADDED} < ? AND ${MediaStore.MediaColumns.OWNER_PACKAGE_NAME} = ?",
                    arrayOf("Download/KeyTao", "Download/KeyTao/", (cutoff / 1000).toString(), activity.packageName), null,
                )?.use { cursor ->
                    while (cursor.moveToNext()) {
                        if (exportName.matches(cursor.getString(1).orEmpty())) {
                            runCatching { resolver.delete(ContentUris.withAppendedId(collection, cursor.getLong(0)), null, null) }
                        }
                    }
                }
            } else {
                val directory = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "KeyTao")
                directory.listFiles()?.filter { it.isFile && exportName.matches(it.name) && it.lastModified() < cutoff }
                    ?.forEach { file ->
                        if (file.delete()) {
                            runCatching { activity.contentResolver.delete(MediaStore.Files.getContentUri("external"),
                                "${MediaStore.MediaColumns.DATA} = ?", arrayOf(file.absolutePath)) }
                        }
                    }
            }
        }
        File(activity.cacheDir, "runtime-log-share").listFiles()
            ?.filter { it.isFile && exportName.matches(it.name) && it.lastModified() < cutoff }
            ?.forEach { it.delete() }
    }

    private fun storagePermissionStatus(reply: Reply) {
        Thread {
            try {
                reply.success(resolveStoragePermissionStatus())
            } catch (ex: Exception) {
                reply.error(ex.message ?: "Failed to read Android storage permission status")
            }
        }.start()
    }

    private fun openStoragePermissionSettings(reply: Reply) {
        try {
            if (KeytaoAndroidPaths.hasStorageAccess(activity)) {
                KeytaoAndroidPaths.retryResolution()
                reply.success()
                return
            }
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                val preferences = activity.getSharedPreferences("keytao-storage-permission", Context.MODE_PRIVATE)
                if (preferences.getBoolean("requested", false) &&
                    !activity.shouldShowRequestPermissionRationale(Manifest.permission.WRITE_EXTERNAL_STORAGE)) {
                    openApplicationDetailsSettings()
                    reply.success()
                    return
                }
                preferences.edit().putBoolean("requested", true).apply()
                requestStoragePermission(reply, ::handleStoragePermission)
                return
            }
            openStoragePermissionSettings()
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to open Android storage permission settings")
        }
    }

    private fun handleStoragePermission(reply: Reply) {
        try {
            if (KeytaoAndroidPaths.hasStorageAccess(activity)) {
                KeytaoAndroidPaths.retryResolution()
            } else if (!activity.shouldShowRequestPermissionRationale(Manifest.permission.WRITE_EXTERNAL_STORAGE)) {
                openApplicationDetailsSettings()
            }
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to open Android storage permission settings")
        }
    }

    private fun openInputMethodSettings(reply: Reply) {
        try {
            val intent = Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to open Android input method settings")
        }
    }

    private fun showInputMethodPicker(reply: Reply) {
        try {
            val status = resolveImeStatus()
            if (status["enabled"] != true) {
                return reply.error("KeyTao 输入法尚未启用")
            }
            val imm = inputMethodManager()
                ?: return reply.error("InputMethodManager is unavailable")
            imm.showInputMethodPicker()
            reply.success()
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to show Android input method picker")
        }
    }

    private fun pickDirectory(reply: Reply) {
        if (documentPickerOpen) {
            return reply.error("文件选择器已打开")
        }
        pendingDirectoryPick = reply
        try {
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), directoryPickRequestCode)
        } catch (ex: Exception) {
            pendingDirectoryPick = null
            throw ex
        }
    }

    private fun pickArchive(reply: Reply) {
        if (documentPickerOpen) {
            return reply.error("文件选择器已打开")
        }
        pendingArchivePick = reply
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(
                    Intent.EXTRA_MIME_TYPES,
                    arrayOf(
                        "application/zip",
                        "application/x-zip-compressed",
                        "application/x-7z-compressed",
                        "multipart/x-zip",
                        "application/octet-stream",
                    ),
                )
            }
            activity.startActivityForResult(intent, archivePickRequestCode)
        } catch (ex: Exception) {
            pendingArchivePick = null
            throw ex
        }
    }

    private fun pickFontFiles(reply: Reply) {
        if (documentPickerOpen) {
            return reply.error("文件选择器已打开")
        }
        pendingFontPick = reply
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                putExtra(
                    Intent.EXTRA_MIME_TYPES,
                    arrayOf(
                        "font/*",
                        "font/ttf",
                        "font/otf",
                        "font/collection",
                        "font/woff",
                        "font/woff2",
                        "application/x-font-ttf",
                        "application/x-font-otf",
                        "application/x-font-opentype",
                        "application/x-font-truetype",
                        "application/font-sfnt",
                        "application/font-woff",
                        "application/font-woff2",
                        "application/x-font-woff",
                        "application/vnd.ms-opentype",
                        "application/octet-stream",
                    ),
                )
            }
            activity.startActivityForResult(intent, fontPickRequestCode)
        } catch (ex: Exception) {
            pendingFontPick = null
            throw ex
        }
    }

    private fun saveSchemeZip(call: MethodCall, reply: Reply) {
        if (documentPickerOpen) return reply.error("文件选择器已打开")
        val source = File(requireNotNull(call.argument<String>("path"))).canonicalFile
        require(
            source.isFile && source.extension == "zip" &&
                source.parentFile?.name?.startsWith("keytao-scheme-export-") == true,
        ) { "方案导出文件无效" }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/zip"
            putExtra(Intent.EXTRA_TITLE, source.name)
        }
        pendingSchemeExport = reply to source
        try {
            activity.startActivityForResult(intent, schemeExportRequestCode)
        } catch (ex: Exception) {
            pendingSchemeExport = null
            throw ex
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == schemeExportRequestCode) {
            val (reply, source) = pendingSchemeExport ?: return false
            pendingSchemeExport = null
            val destination = data?.data
            if (resultCode != Activity.RESULT_OK) {
                reply.success(false)
            } else if (destination == null) {
                reply.error("未返回保存位置")
            } else {
                Thread {
                    try {
                        val output = activity.contentResolver.openOutputStream(destination, "wt")
                            ?: error("无法写入所选位置")
                        output.use { target -> source.inputStream().use { it.copyTo(target) } }
                        reply.success(true)
                    } catch (ex: Exception) {
                        reply.error(ex.message ?: "保存方案失败")
                    }
                }.start()
            }
            return true
        }
        if (requestCode == fontPickRequestCode) {
            val reply = pendingFontPick ?: return false
            pendingFontPick = null
            try {
                importPickedFontFiles(reply, resultCode, data)
            } catch (ex: Exception) {
                reply.error(ex.message ?: "无法读取所选字体")
            }
            return true
        }
        if (requestCode == archivePickRequestCode) {
            val reply = pendingArchivePick ?: return false
            pendingArchivePick = null
            try {
                importLocalSchemeArchive(reply, resultCode, data)
            } catch (ex: Exception) {
                reply.error(ex.message ?: "无法导入所选压缩包")
            }
            return true
        }
        if (requestCode != directoryPickRequestCode) return false
        val reply = pendingDirectoryPick ?: return false
        pendingDirectoryPick = null
        try {
            importLocalSchemeDirectory(reply, resultCode, data)
        } catch (ex: Exception) {
            reply.error(ex.message ?: "Failed to pick directory")
        }
        return true
    }

    private fun queryDocumentDisplayName(uri: Uri, fallback: String): String {
        var fileName = fallback
        activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val candidate = cursor.getString(0)?.trim()
                if (!candidate.isNullOrEmpty()) {
                    fileName = candidate
                }
            }
        }
        return fileName
    }

    private fun copyDocumentUriToFile(
        uri: Uri,
        destination: File,
        maxBytes: Long,
        missingMessage: String,
    ): Long {
        val input = activity.contentResolver.openInputStream(uri)
            ?: throw IllegalStateException(missingMessage)
        return input.use { source ->
            destination.outputStream().use { target ->
                copyStreamWithLimit(source, target, maxBytes)
            }
        }
    }

    private fun importPickedFontFiles(reply: Reply, resultCode: Int, data: Intent?) {
        if (resultCode != Activity.RESULT_OK) return reply.success(null)
        val uris = mutableListOf<Uri>()
        val clip = data?.clipData
        if (clip != null && clip.itemCount > 0) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { uris.add(it) }
            }
        } else {
            data?.data?.let { uris.add(it) }
        }
        if (uris.isEmpty()) return reply.success(null)
        Thread {
            val temporaryRoot = File(activity.cacheDir, "keytao-font-import-${UUID.randomUUID()}")
            try {
                check(temporaryRoot.mkdir()) { "无法创建临时目录" }
                val paths = mutableListOf<String>()
                val failed = mutableListOf<Map<String, String>>()
                for ((index, uri) in uris.withIndex()) {
                    val rawName = runCatching { queryDocumentDisplayName(uri, "") }.getOrNull()
                    val fileName = sanitizePickedFontFileName(rawName, index)
                    val slot = File(temporaryRoot, index.toString())
                    try {
                        check(slot.mkdir()) { "无法创建临时目录" }
                        val output = safePrivateFile(slot, fileName)
                        copyDocumentUriToFile(uri, output, MAX_FONT_IMPORT_BYTES, "读取失败")
                        paths.add(output.absolutePath)
                    } catch (_: StreamLimitExceededException) {
                        slot.deleteRecursively()
                        failed.add(mapOf("fileName" to fileName, "reason" to "文件太大"))
                    } catch (_: Exception) {
                        slot.deleteRecursively()
                        failed.add(mapOf("fileName" to fileName, "reason" to "读取失败"))
                    }
                }
                if (paths.isEmpty()) {
                    temporaryRoot.deleteRecursively()
                    reply.success(mapOf(
                        "paths" to emptyList<String>(),
                        "temporaryDirectory" to null,
                        "failed" to failed,
                    ))
                } else {
                    reply.success(mapOf(
                        "paths" to paths,
                        "temporaryDirectory" to temporaryRoot.absolutePath,
                        "failed" to failed,
                    ))
                }
            } catch (ex: Exception) {
                temporaryRoot.deleteRecursively()
                reply.error(ex.message ?: "无法读取所选字体")
            }
        }.start()
    }

    private fun importLocalSchemeArchive(reply: Reply, resultCode: Int, data: Intent?) {
        if (resultCode != Activity.RESULT_OK) return reply.success(null)
        val uri = data?.data ?: return reply.error("未返回所选压缩包")
        Thread {
            val temporaryRoot = File(activity.cacheDir, "local-scheme-${UUID.randomUUID()}")
            try {
                val fileName = queryDocumentDisplayName(uri, "scheme.zip")
                validateDirectoryEntryName(fileName)
                check(temporaryRoot.mkdir()) { "无法创建临时目录" }
                val output = safePrivateFile(temporaryRoot, fileName)
                val maxStagingBytes = 1024L * 1024 * 1024
                try {
                    copyDocumentUriToFile(uri, output, maxStagingBytes, "无法读取所选压缩包：$fileName")
                } catch (_: StreamLimitExceededException) {
                    throw IllegalStateException(
                        "方案压缩包过大（单包暂不支持超过 1 GB，解压过滤 build 目录后上限为 512 MB）。请选择纯 Rime 文件夹或 ZIP、7z 方案压缩包"
                    )
                }
                val displayName = if (output.extension.lowercase(Locale.ROOT) in setOf("zip", "7z")) {
                    output.nameWithoutExtension.ifEmpty { fileName }
                } else {
                    fileName
                }
                reply.success(mapOf(
                    "path" to output.absolutePath,
                    "name" to displayName,
                    "temporaryDirectory" to temporaryRoot.absolutePath,
                ))
            } catch (ex: Exception) {
                temporaryRoot.deleteRecursively()
                reply.error(ex.message ?: "无法导入所选压缩包")
            }
        }.start()
    }

    private fun importLocalSchemeDirectory(reply: Reply, resultCode: Int, data: Intent?) {
        if (resultCode != Activity.RESULT_OK) return reply.success(null)
        val uri = data?.data ?: return reply.error("未返回所选目录")
        Thread {
            val temporaryRoot = File(activity.cacheDir, "local-scheme-${UUID.randomUUID()}")
            try {
                val root = DocumentFile.fromTreeUri(activity, uri)
                    ?: throw IllegalStateException("无法读取所选目录")
                val name = root.name ?: throw IllegalStateException("无法读取目录名称")
                validateDirectoryEntryName(name)
                check(temporaryRoot.mkdir()) { "无法创建临时目录" }
                val destination = safePrivateFile(temporaryRoot, name)
                check(destination.mkdir()) { "无法创建临时目录" }
                copyTreeDirectory(uri, DocumentsContract.getTreeDocumentId(uri), destination, mutableSetOf())
                reply.success(mapOf(
                    "path" to destination.absolutePath,
                    "name" to name,
                    "temporaryDirectory" to temporaryRoot.absolutePath,
                ))
            } catch (ex: Exception) {
                temporaryRoot.deleteRecursively()
                reply.error(ex.message ?: "无法导入所选目录")
            }
        }.start()
    }

    private fun copyTreeDirectory(
        treeUri: Uri,
        documentId: String,
        destination: File,
        visited: MutableSet<String>,
        totalBytes: Long = 0,
        topLevel: Boolean = true,
    ): Long {
        var copiedBytes = totalBytes
        check(visited.add(documentId)) { "所选目录包含循环引用" }
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, documentId)
        val resolver = activity.contentResolver
        val cursor = resolver.query(children, arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        ), null, null, null) ?: throw IllegalStateException("无法读取所选目录")
        cursor.use {
            while (cursor.moveToNext()) {
                val childId = cursor.getString(0) ?: throw IllegalStateException("无法读取目录项")
                val name = cursor.getString(1) ?: throw IllegalStateException("无法读取目录项名称")
                validateDirectoryEntryName(name)
                val lower = name.lowercase(Locale.ROOT)
                if ((topLevel && name in setOf("build", "sync", "log", "logs", "installation.yaml", "user.yaml", "__MACOSX")) ||
                    (name.startsWith(".") && name != ".nomedia") ||
                    name in setOf("__MACOSX", "default-custom.yaml", "user_dict.txt") ||
                    lower in setOf("system volume information", "\$recycle.bin", "app-state.json") ||
                    name.endsWith(".userdb") || name.endsWith(".leveldb") || name.endsWith(".custom.yaml") ||
                    name.endsWith(".user.dict.yaml") || name.endsWith(".user.yaml") ||
                    name.endsWith("_user.txt")) continue
                val output = safePrivateFile(destination, name)
                if (cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) {
                    check(output.mkdir()) { "无法创建目录：$name" }
                    copiedBytes = copyTreeDirectory(treeUri, childId, output, visited, copiedBytes, false)
                } else {
                    check(output.createNewFile()) { "目录中存在重名文件：$name" }
                    val childUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, childId)
                    try {
                        copiedBytes += copyDocumentUriToFile(
                            childUri,
                            output,
                            512L * 1024 * 1024 - copiedBytes,
                            "无法读取文件：$name",
                        )
                    } catch (_: StreamLimitExceededException) {
                        throw IllegalStateException(
                            "方案体积超过 512 MB 限制（在 $name 处超出）。请选择纯 Rime 文件夹或 ZIP、7z 方案压缩包（系统会自动过滤 build 目录）"
                        )
                    }
                }
            }
        }
        return copiedBytes
    }

    private fun validateDirectoryEntryName(name: String) {
        require(name.isNotEmpty() && name != "." && name != ".." &&
            !name.contains('/') && !name.contains('\\') && !name.contains('\u0000')) {
            "目录中存在无效文件名"
        }
    }

    private fun smartExtractZipToPrivate(call: MethodCall, reply: Reply) {
        val zipPath = call.argument<String>("zipPath") ?: return reply.error("Missing zipPath")
        val root = KeytaoAndroidPaths.requireRoot(activity)
        if (!KeytaoAndroidPaths.isWritable(root)) {
            return reply.error("无法写入 ${root.absolutePath}，请检查设备存储空间后重试")
        }
        // Core owns extraction, generated files, and rollback as one transaction.
        reply.success(mapOf(
            "coreInstall" to true,
            "packageZipPath" to zipPath,
            "packageRoot" to root.absolutePath,
        ))
    }

    private fun prepareRimeData(reply: Reply) {
        Thread {
            try {
                val root = KeytaoAndroidPaths.requireRoot(activity)
                KeytaoImeEngine.prepareBundledSharedData(activity, root)
                reply.success()
            } catch (ex: Exception) {
                reply.error(ex.message ?: "Android RIME 资源准备失败")
            }
        }.start()
    }

    private fun deployImeData(reply: Reply) {
        Thread {
            try {
                val root = KeytaoAndroidPaths.requireRoot(activity)
                KeytaoImeEngine.prepareBundledSharedData(activity, root)
                KeytaoRimeDeployClient.deploy(activity, hasPlan = true) { result ->
                    try {
                        if (result.success) {
                            reply.success(mutableMapOf<String, Any?>().apply {
                                put("path", result.path)
                                put("schemaName", result.schemaName)
                                put("deployed", result.deployed)
                                put("warning", result.warning)
                            })
                        } else {
                            reply.error(result.error.ifBlank { "Android RIME 部署失败" })
                        }
                    } catch (ex: Exception) {
                        reply.error(ex.message ?: "Android RIME 部署失败")
                    }
                }
            } catch (ex: Exception) {
                reply.error(ex.message ?: "Android RIME 部署失败")
            }
        }.start()
    }

    companion object {
        private const val storagePermissionRequestCode = 0x4B54
        private const val directoryPickRequestCode = 0x4B55
        private const val archivePickRequestCode = 0x4B56
        private const val voicePermissionRequestCode = 0x4B57
        private const val schemeExportRequestCode = 0x4B58
        private const val fontPickRequestCode = 0x4B59
        private const val voicePermissionPreferencesName = "keytao-voice-permission"
        private const val voicePermissionRequestedKey = "requested"
        private const val voicePermissionPermanentlyDeniedKey = "permanently_denied"
    }

    private fun safePrivateFile(root: File, relativePath: String): File {
        val rootPath = root.canonicalFile.toPath()
        val output = File(root, relativePath).canonicalFile
        if (!output.toPath().startsWith(rootPath)) {
            throw Exception("Unsafe zip entry: $relativePath")
        }
        return output
    }

    private fun inputMethodManager(): InputMethodManager? {
        return activity.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
    }

    private fun isKeytaoInputMethod(info: InputMethodInfo): Boolean {
        val serviceName = KeytaoInputMethodService::class.java.name
        return info.packageName == activity.packageName &&
            (info.serviceName == serviceName || info.serviceName.endsWith(".KeytaoInputMethodService"))
    }

    private fun resolveImeStatus(): Map<String, Any?> {
        val imm = inputMethodManager()
        val installedInfo = imm?.inputMethodList?.firstOrNull(::isKeytaoInputMethod)
        val enabledInfo = imm?.enabledInputMethodList?.firstOrNull(::isKeytaoInputMethod)
        val info = installedInfo ?: enabledInfo
        val inputMethodId = info?.id
        val defaultInputMethod = Settings.Secure.getString(
            activity.contentResolver,
            Settings.Secure.DEFAULT_INPUT_METHOD
        )
        val enabled = enabledInfo != null
        val selected = enabled && inputMethodId != null && inputMethodId == defaultInputMethod
        val message = when {
            selected -> "KeyTao 输入法已启用并正在使用"
            enabled -> "KeyTao 输入法已启用，尚未切换为当前输入法"
            installedInfo != null -> "KeyTao 输入法已随应用安装，尚未在系统中启用"
            else -> "系统尚未识别 KeyTao 输入法服务"
        }

        return mutableMapOf<String, Any?>().apply {
            put("enabled", enabled)
            put("selected", selected)
            put("canShowPicker", enabled)
            put("keyboardFlushBottom", KeytaoKeyboardLayoutStateStore(activity).flushBottom)
            put("message", message)
        }
    }

    private fun resolveStoragePermissionStatus(): Map<String, Any?> {
        val granted = KeytaoAndroidPaths.hasStorageAccess(activity)
        val root = if (granted) KeytaoAndroidPaths.userRootOrNull(activity) else null
        val writable = root != null && KeytaoAndroidPaths.isWritable(root)
        return mutableMapOf<String, Any?>().apply {
            put("path", "/sdcard/keytao")
            put("granted", granted)
            put("writable", writable)
            put("canOpenSettings", true)
            put("message", when {
                !granted -> "需要文件访问权限"
                !writable -> "文件访问权限已授权，但暂时无法写入 /sdcard/keytao"
                else -> ""
            })
        }
    }

    private fun openStoragePermissionSettings() {
        val packageUri = Uri.parse("package:${activity.packageName}")
        val intent = Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, packageUri)
        try {
            activity.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            try {
                activity.startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            } catch (_: ActivityNotFoundException) {
                openApplicationDetailsSettings()
            }
        }
    }

    private fun openApplicationDetailsSettings() {
        activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${activity.packageName}")))
    }

}

internal const val MAX_FONT_IMPORT_BYTES: Long = 100L * 1024 * 1024

internal class StreamLimitExceededException(val limitBytes: Long) :
    IOException("Stream exceeded $limitBytes bytes")

internal fun copyStreamWithLimit(
    source: InputStream,
    target: OutputStream,
    maxBytes: Long,
    bufferSize: Int = 64 * 1024,
): Long {
    var copiedBytes = 0L
    val buffer = ByteArray(bufferSize)
    while (true) {
        val count = source.read(buffer)
        if (count < 0) break
        if (count.toLong() > maxBytes - copiedBytes) {
            throw StreamLimitExceededException(maxBytes)
        }
        copiedBytes += count
        target.write(buffer, 0, count)
    }
    return copiedBytes
}

internal fun sanitizePickedFontFileName(rawName: String?, index: Int): String {
    val tail = rawName
        ?.substringAfterLast('/')
        ?.substringAfterLast('\\')
        ?.replace(Regex("[\\u0000-\\u001F]"), "")
        ?.trim()
        .orEmpty()
    return if (tail.isEmpty() || tail == "." || tail == "..") "font-$index" else tail
}
