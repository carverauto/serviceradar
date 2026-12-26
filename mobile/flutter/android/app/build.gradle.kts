import java.io.File
import java.io.FileInputStream
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}

fun signingValue(propKey: String, vararg envKeys: String): String? {
    val prop = keystoreProperties.getProperty(propKey)?.trim()
    if (!prop.isNullOrEmpty()) return prop
    for (envKey in envKeys) {
        val env = System.getenv(envKey)?.trim()
        if (!env.isNullOrEmpty()) return env
    }
    return null
}

val releaseStorePath = signingValue(
    "storeFile",
    "SERVICERADAR_ANDROID_KEYSTORE_PATH",
    "ANDROID_KEYSTORE_PATH",
)
val resolvedStoreFile = releaseStorePath
    ?.takeIf { it.isNotEmpty() }
    ?.let { path ->
        val candidate = File(path)
        if (candidate.isAbsolute) candidate else rootProject.file(path)
    }
val releaseStorePassword = signingValue(
    "storePassword",
    "SERVICERADAR_ANDROID_KEYSTORE_PASSWORD",
    "ANDROID_KEYSTORE_PASSWORD",
)
val releaseKeyAlias = signingValue(
    "keyAlias",
    "SERVICERADAR_ANDROID_KEY_ALIAS",
    "ANDROID_KEY_ALIAS",
)
val releaseKeyPassword = signingValue(
    "keyPassword",
    "SERVICERADAR_ANDROID_KEY_PASSWORD",
    "ANDROID_KEY_PASSWORD",
)
val requireReleaseSigning =
    System.getenv("SERVICERADAR_REQUIRE_RELEASE_SIGNING")?.equals("true", ignoreCase = true) == true
val hasReleaseSigning =
    resolvedStoreFile != null &&
        resolvedStoreFile.exists() &&
        !releaseStorePassword.isNullOrEmpty() &&
        !releaseKeyAlias.isNullOrEmpty() &&
        !releaseKeyPassword.isNullOrEmpty()

if (requireReleaseSigning && !hasReleaseSigning) {
    throw GradleException(
        "Release signing is required (SERVICERADAR_REQUIRE_RELEASE_SIGNING=true), " +
            "but android/key.properties or SERVICERADAR_ANDROID_KEYSTORE_* env vars are missing.",
    )
}

android {
    namespace = "com.serviceradar.mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.serviceradar.mobile"
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = resolvedStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
