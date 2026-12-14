plugins { id("com.android.application"); id("org.jetbrains.kotlin.android") }
android {
    namespace = "com.you.l360agent"
    compileSdk = 34
    defaultConfig { applicationId = "com.you.l360agent"; minSdk = 26; targetSdk = 33; versionCode = 1; versionName = "1.0" }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    kotlinOptions { jvmTarget = "17" }
}
