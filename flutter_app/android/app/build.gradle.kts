import java.util.Properties
import java.util.Base64

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("keystore.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        keystorePropertiesFile.inputStream().use { load(it) }
    }
}
val repoRoot = rootProject.projectDir.resolve("../..").canonicalFile
val androidRuntimeScript = repoRoot.resolve("scripts/android-librime-runtime.sh")
val runtimeAssetsDir = layout.buildDirectory.dir("generated/keytao/assets")
val bundleLibjdEngine = repoRoot.resolve("scripts/bundle-libjd-engine.py")
val flutterAndroidAbis = mapOf(
    "android-arm" to "armeabi-v7a",
    "android-arm64" to "arm64-v8a",
    "android-x64" to "x86_64",
)
val libjdAbis = providers.gradleProperty("target-platform")
    .orElse(flutterAndroidAbis.keys.joinToString(","))
    .get()
    .split(",")
    .map { platform ->
        flutterAndroidAbis[platform] ?: throw GradleException("Invalid Android target platform: $platform")
    }
    .distinct()
    .sorted()
// Keep JNI source sets isolated when alternating between single-ABI and release builds.
val libjdBundleDir = "generated/keytao/libjd-engine/${libjdAbis.joinToString("_")}"
val libjdJniDir = layout.buildDirectory.dir("$libjdBundleDir/jniLibs")
val libjdNoticesDir = layout.buildDirectory.dir("$libjdBundleDir/assets")
val speechOutDir = providers.environmentVariable("KEYTAO_ANDROID_SPEECH_OUT")
    .map { File(it) }
    .orElse(repoRoot.resolve("target/keytao-android-speech"))
    .get()
val speechSourceJniDir = speechOutDir.resolve("jniLibs")
val speechBundleDir = "generated/keytao/speech/${libjdAbis.joinToString("_")}"
val speechJniDir = layout.buildDirectory.dir("$speechBundleDir/jniLibs")
val legacyGooglePlayDistribution = providers.gradleProperty("keytaoGooglePlayDistribution")
    .orElse("false")
    .get()
    .toBooleanStrict()
val billingChannel = providers.gradleProperty("keytaoBillingChannel")
    .orElse(if (legacyGooglePlayDistribution) "google_play" else "direct")
    .get()
require(billingChannel in setOf("direct", "google_play")) { "Invalid keytaoBillingChannel: $billingChannel" }
val googlePlayDistribution = billingChannel == "google_play"
val dartBillingChannel = providers.gradleProperty("dart-defines").orNull.orEmpty()
    .split(",").filter { it.isNotEmpty() }
    .map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
    .lastOrNull { it.startsWith("KEYTAO_BILLING_CHANNEL=") }
    ?.substringAfter("=") ?: "direct"
require(dartBillingChannel == billingChannel) { "KEYTAO_BILLING_CHANNEL must match keytaoBillingChannel" }

android {
    namespace = "ink.rea.keytao_app"
    compileSdk = 36
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "ink.rea.keytao_app"
        minSdk = 24
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        testInstrumentationRunner = "ink.rea.keytao_app.KeytaoAndroidTestRunner"
        buildConfigField("boolean", "GOOGLE_PLAY_DISTRIBUTION", googlePlayDistribution.toString())
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("password")
                storeFile = keystoreProperties.getProperty("storeFile")?.let { file(it) }
                storePassword = keystoreProperties.getProperty("password")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            signingConfig = signingConfigs.getByName(
                if (keystorePropertiesFile.exists()) "release" else "debug",
            )
        }
    }

    buildFeatures {
        buildConfig = true
    }

    sourceSets.getByName("main").assets.srcDirs(
        runtimeAssetsDir.get().asFile,
        libjdNoticesDir.get().asFile,
        repoRoot.resolve("crates/keytao-theme/resources"),
    )
    sourceSets.getByName("main").jniLibs.srcDirs(
        libjdJniDir.get().asFile,
        speechJniDir.get().asFile,
    )
    if (!googlePlayDistribution) {
        sourceSets.getByName("release").manifest.srcFile("src/directRelease/AndroidManifest.xml")
    }
}

kotlin {
    sourceSets.getByName("main").kotlin.srcDir(
        if (googlePlayDistribution) "src/play/kotlin" else "src/direct/kotlin",
    )
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    if (googlePlayDistribution) implementation("com.android.billingclient:billing:9.2.1")
    implementation("androidx.core:core-ktx:1.18.0")
    implementation("androidx.customview:customview:1.2.0")
    implementation("androidx.documentfile:documentfile:1.1.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20261213")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
}

tasks.register<Exec>("syncKeytaoAndroidAssets") {
    group = "keytao"
    description = "Sync imported Android rime-data assets."
    commandLine(
        androidRuntimeScript.absolutePath,
        "sync",
        "--all",
        "--assets-only",
        "--android-app-dir",
        projectDir.absolutePath,
        "--assets-dir",
        runtimeAssetsDir.get().asFile.absolutePath,
    )
}

tasks.register<Exec>("bundleKeytaoLibjdEngine") {
    val ndk = androidComponents.sdkComponents.ndkDirectory.get().asFile
    val api = android.defaultConfig.minSdk!!
    inputs.files(bundleLibjdEngine)
    inputs.property("androidAbis", libjdAbis)
    inputs.property("androidNdk", ndk.absolutePath)
    inputs.property("androidApi", api)
    outputs.dirs(libjdJniDir, libjdNoticesDir)
    commandLine(
        "python3",
        bundleLibjdEngine.absolutePath,
        "android",
        libjdJniDir.get().asFile.absolutePath,
        libjdNoticesDir.get().asFile.absolutePath,
        "--android-ndk=${ndk.absolutePath}",
        "--android-api=$api",
        *libjdAbis.map { "--android-abi=$it" }.toTypedArray(),
    )
}

tasks.register("stageKeytaoSpeechLibs") {
    group = "keytao"
    description = "Stage prebuilt libkeytao_speech.so libraries and verify 16 KB page alignment."
    val sourceJniRoot = speechSourceJniDir
    val targetJniRoot = speechJniDir.get().asFile
    val requiredAbis = libjdAbis
    val ndkDir = androidComponents.sdkComponents.ndkDirectory.get().asFile
    inputs.property("androidAbis", requiredAbis)
    inputs.property("speechSourceDir", sourceJniRoot.absolutePath)
    for (abi in requiredAbis) {
        val candidate = sourceJniRoot.resolve("$abi/libkeytao_speech.so")
        if (candidate.isFile) {
            inputs.file(candidate)
        }
    }
    outputs.dir(speechJniDir)
    doLast {
        val readelf = ndkDir.resolve("toolchains/llvm/prebuilt")
            .listFiles()
            ?.firstOrNull { it.isDirectory }
            ?.resolve("bin/llvm-readelf")
            ?.takeIf { it.isFile }
        if (targetJniRoot.exists()) {
            targetJniRoot.deleteRecursively()
        }
        targetJniRoot.mkdirs()
        for (abi in requiredAbis) {
            val source = sourceJniRoot.resolve("$abi/libkeytao_speech.so")
            if (!source.isFile || source.length() == 0L) {
                throw GradleException(
                    "Missing libkeytao_speech.so for Android ABI $abi at ${source.absolutePath}. " +
                        "Build it first with scripts/build-android-speech.sh $abi.",
                )
            }
            if (abi == "arm64-v8a" || abi == "x86_64") {
                val tool = readelf ?: throw GradleException(
                    "Missing llvm-readelf in Android NDK at ${ndkDir.absolutePath} to verify 16 KB alignment.",
                )
                val proc = ProcessBuilder(tool.absolutePath, "-lW", source.absolutePath)
                    .redirectErrorStream(true)
                    .start()
                val output = proc.inputStream.bufferedReader().readText()
                val exitCode = proc.waitFor()
                if (exitCode != 0) {
                    throw GradleException("Failed to inspect ELF headers of ${source.absolutePath}: $output")
                }
                val loadLines = output.lineSequence()
                    .map { it.trim() }
                    .filter { it.startsWith("LOAD ") || it.startsWith("LOAD\t") }
                    .toList()
                val aligned = loadLines.isNotEmpty() && loadLines.all { line ->
                    line.split(Regex("\\s+")).lastOrNull()?.matches(Regex("^0x0*4000$")) == true
                }
                if (!aligned) {
                    throw GradleException(
                        "libkeytao_speech.so for $abi at ${source.absolutePath} is not 16 KB page-aligned (expected 0x4000 on every LOAD segment).",
                    )
                }
            }
            val destination = targetJniRoot.resolve("$abi/libkeytao_speech.so")
            destination.parentFile.mkdirs()
            source.copyTo(destination, overwrite = true)
        }
    }
}

tasks.named("preBuild") {
    dependsOn("syncKeytaoAndroidAssets", "bundleKeytaoLibjdEngine")
}

tasks.matching {
    it.name.startsWith("merge") && it.name.endsWith("JniLibFolders") && !it.name.contains("AndroidTest")
}.configureEach {
    dependsOn("stageKeytaoSpeechLibs")
}

// Flutter adds its assets after the merge of the Android assets.
tasks.matching { it.name.startsWith("copyFlutterAssets") }.configureEach {
    val pruneScript = repoRoot.resolve("scripts/prune-unused-flutter-fonts.py")
    val python = if (System.getProperty("os.name").startsWith("Windows")) "python" else "python3"
    doLast {
        for (dir in outputs.files.files) {
            val flutterAssets = File(dir, "flutter_assets")
            if (flutterAssets.isDirectory) {
                val proc = ProcessBuilder(python, pruneScript.absolutePath, "--keep-regular", flutterAssets.absolutePath)
                    .redirectErrorStream(true)
                    .start()
                val output = proc.inputStream.bufferedReader().readText()
                if (proc.waitFor() != 0) {
                    throw GradleException("prune-unused-flutter-fonts.py failed: $output")
                }
            }
        }
    }
}
