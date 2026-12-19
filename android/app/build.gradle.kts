import java.util.Base64
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing comes from android/key.properties, which CI restores from
// encrypted secrets and which is ignored by Git. Without it, release builds
// fall back to the debug key so local builds keep working.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        keystorePropertiesFile.inputStream().use(::load)
    }
}
val hasReleaseSigning = keystorePropertiesFile.exists()

// Opt-in side-by-side preview build (`--dart-define=SONE_PREVIEW=true` or
// `-PsonePreview=true`). Installs as `dev.sone.sone.preview` ("Sone Preview")
// so it never collides with the GitHub release app (`dev.sone.sone`).
val dartDefines = (project.findProperty("dart-defines") as? String)
    ?.split(',')
    ?.mapNotNull { entry ->
        runCatching { String(Base64.getDecoder().decode(entry), Charsets.UTF_8) }.getOrNull()
    }
    ?: emptyList()
val isPreviewBuild =
    (project.findProperty("sonePreview")?.toString()?.equals("true", ignoreCase = true) == true) ||
        dartDefines.any { it.equals("SONE_PREVIEW=true", ignoreCase = true) }

android {
    namespace = "dev.sone.sone"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.sone.sone"
        if (isPreviewBuild) {
            applicationIdSuffix = ".preview"
        }
        manifestPlaceholders["appName"] = if (isPreviewBuild) "Sone Preview" else "sone"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(
                if (hasReleaseSigning && !isPreviewBuild) "release" else "debug",
            )
        }
    }
}

flutter {
    source = "../.."
}
