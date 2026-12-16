import groovy.json.JsonSlurper

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

fun loadGoogleOAuthClientId(): String {
    val googleServicesFile = file("google-services.json")
    if (!googleServicesFile.exists()) return ""
    return try {
        @Suppress("UNCHECKED_CAST")
        val root = JsonSlurper().parse(googleServicesFile) as Map<String, Any?>
        @Suppress("UNCHECKED_CAST")
        val clients = root["client"] as? List<Map<String, Any?>> ?: return ""
        for (client in clients) {
            @Suppress("UNCHECKED_CAST")
            val services = client["services"] as? Map<String, Any?>
            @Suppress("UNCHECKED_CAST")
            val appInvite = services?.get("appinvite_service") as? Map<String, Any?>
            @Suppress("UNCHECKED_CAST")
            val otherClients = appInvite?.get("other_platform_oauth_client") as? List<Map<String, Any?>>
            val iosClient = otherClients?.firstOrNull { (it["client_type"] as? Number)?.toInt() == 2 }
            val iosClientId = iosClient?.get("client_id") as? String
            if (!iosClientId.isNullOrBlank()) return iosClientId

            @Suppress("UNCHECKED_CAST")
            val oauthClients = client["oauth_client"] as? List<Map<String, Any?>>
            val anyClientId = oauthClients?.firstOrNull()?.get("client_id") as? String
            if (!anyClientId.isNullOrBlank()) return anyClientId
        }
        ""
    } catch (e: Exception) {
        logger.warn("Could not parse google-services.json for OAuth client ID: ${e.message}")
        ""
    }
}

val googleOAuthClientId = loadGoogleOAuthClientId()
val googleOAuthRedirectScheme = if (googleOAuthClientId.contains(".")) {
    googleOAuthClientId.split(".").reversed().joinToString(".")
} else {
    "com.example.manga_tracker.oauth"
}

android {
    namespace = "com.example.manga_tracker"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.example.manga_tracker"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        resValue("string", "google_oauth_client_id", googleOAuthClientId)
        resValue("string", "google_oauth_redirect_scheme", googleOAuthRedirectScheme)
        manifestPlaceholders["googleOAuthRedirectScheme"] = googleOAuthRedirectScheme
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.browser:browser:1.8.0")
}

flutter {
    source = "../.."
}
