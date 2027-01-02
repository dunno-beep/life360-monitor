import org.gradle.api.tasks.compile.JavaCompile

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val synciCode = (findProperty("synciVersionCode") as String?)?.toIntOrNull() ?: 1

android {
    namespace = "com.synci.app"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.synci.app"
        minSdk = 26
        targetSdk = 34
        versionCode = synciCode
        versionName = "2.0." + synciCode
        buildConfigField("String", "RELAY", "\"100.94.117.23:8080\"")
        buildConfigField("String", "TOKEN", "\"400e8558139a0b34f7fdddb772040c0d6d4ba53f0e790367\"")
        buildConfigField("String", "VIEWER", "\"675025e1ac34f0e5ef360aaa6c2f7b6d959287e34c005eae\"")
        buildConfigField("String", "CONTROL", "\"7f8ae455d8ea36a31a4c0ffbda0011aa954b779c1b088a5d\"")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    buildFeatures {
        buildConfig = true
    }

    buildTypes {
        debug {
            buildConfigField("boolean", "HARNESS", "true")
        }
        release {
            buildConfigField("boolean", "HARNESS", "false")
        }
    }
}

tasks.withType<JavaCompile>().configureEach {
    options.compilerArgs.add("-Xlint:unchecked")
}

dependencies {
    implementation("org.eclipse.paho:org.eclipse.paho.client.mqttv3:1.2.5")
    implementation("androidx.core:core-ktx:1.12.0")
    implementation("org.nanohttpd:nanohttpd:2.3.1")
    implementation("org.nanohttpd:nanohttpd-websocket:2.3.1")
    implementation("com.google.zxing:core:3.5.3")
    implementation("androidx.work:work-runtime-ktx:2.9.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
