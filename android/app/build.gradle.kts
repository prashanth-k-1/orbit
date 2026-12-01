plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "app.orbit"
    compileSdk = 35

    defaultConfig {
        applicationId = "app.orbit"
        minSdk = 29
        targetSdk = 35
        versionCode = 100
        versionName = "9.10"
    }

    // Orbit's own signing key, kept in the project (and in backups/). Android only lets an update
    // install over Orbit if it's signed with the SAME key; Nov 30 the old ~/.android key was lost
    // with an Android Studio reinstall, so the phone had to be reinstalled. Never delete this file.
    // It's not on GitHub: a copy of the code without it builds with the computer's own debug key.
    val orbitKey = rootProject.file("keystore/orbit-debug.keystore")
    if (orbitKey.exists()) signingConfigs {
        getByName("debug") {
            storeFile = orbitKey
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // Personal app: sign release builds with the local debug key.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    buildFeatures {
        compose = true
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")

    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")

    // QR scanner from Google Play services (no camera permission needed).
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
}
