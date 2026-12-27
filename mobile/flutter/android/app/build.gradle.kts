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

fun signingValue(propKey: String, envKey: String): String? {
    val prop = keystoreProperties.getProperty(propKey)
    if (!prop.isNullOrBlank()) return prop
    return System.getenv(envKey)?.takeIf { it.isNotBlank() }
}

val releaseStorePath = signingValue("storeFile", "SERVICERADAR_ANDROID_KEYSTORE_PATH")
val resolvedStoreFile = releaseStorePath
    ?.let { path ->
        val candidate = File(path)
        if (candidate.isAbsolute) candidate else rootProject.file(path)
    }
val releaseStorePassword = signingValue("storePassword", "SERVICERADAR_ANDROID_KEYSTORE_PASSWORD")
val releaseKeyAlias = signingValue("keyAlias", "SERVICERADAR_ANDROID_KEYSTORE_KEY_ALIAS")
val releaseKeyPassword = signingValue("keyPassword", "SERVICERADAR_ANDROID_KEYSTORE_KEY_PASSWORD")
val hasReleaseSigning =
    resolvedStoreFile != null &&
        resolvedStoreFile.isFile &&
        resolvedStoreFile.canRead() &&
        !releaseStorePassword.isNullOrEmpty() &&
        !releaseKeyAlias.isNullOrEmpty() &&
        !releaseKeyPassword.isNullOrEmpty()

val verifyReleaseSigning = tasks.register("verifyReleaseSigning") {
    val signingConfigured = hasReleaseSigning
    doFirst {
        if (!signingConfigured) {
            throw GradleException(
                "Release builds require signing credentials: provide android/key.properties " +
                    "or the SERVICERADAR_ANDROID_KEYSTORE_* environment variables.",
            )
        }
    }
}

tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    dependsOn(verifyReleaseSigning)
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
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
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
