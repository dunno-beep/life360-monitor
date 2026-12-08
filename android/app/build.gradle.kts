plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.you.life360monitor"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.you.life360monitor"
        minSdk = 26
        targetSdk = 33
        versionCode = 100
        versionName = "1.0"
        buildConfigField("String", "RELAY", "\"100.94.117.23:8080\"")
        buildConfigField("String", "TOKEN", "\"f6ab49d305655e5b85d5384e0cfe03dcbc04b64c06c4fb1e\"")
        buildConfigField("String", "VIEWER", "\"39fafcec3ecf4a61709f705f5b79e407aa620b55abbc2838\"")
        buildConfigField("String", "CONTROL", "\"068985220a827c67d1f0387d730c3f4b04d8c06024ccbcc9\"")
    }

    signingConfigs {
        getByName("debug") {
            storeFile = rootProject.file("debug.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildFeatures { buildConfig = true }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("org.eclipse.paho:org.eclipse.paho.client.mqttv3:1.2.5")
    implementation("androidx.core:core-ktx:1.12.0")
    implementation("org.nanohttpd:nanohttpd:2.3.1")
    implementation("org.nanohttpd:nanohttpd-websocket:2.3.1")
}
