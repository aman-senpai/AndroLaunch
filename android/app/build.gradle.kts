plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.senpai.androlaunch.companion"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.senpai.androlaunch.companion"
        minSdk = 26
        targetSdk = 33
        versionCode = 2
        versionName = "1.0.1"
    }

    // Never silently sign a production APK with the development identity.
    signingConfigs {
        if (rootProject.file("debug.keystore").exists()) {
            getByName("debug").storeFile = rootProject.file("debug.keystore")
        }
        System.getenv("COMPANION_KEYSTORE")?.let { path ->
            create("production") {
                storeFile = file(path)
                storePassword = requireNotNull(System.getenv("COMPANION_STORE_PASSWORD"))
                keyAlias = requireNotNull(System.getenv("COMPANION_KEY_ALIAS"))
                keyPassword = requireNotNull(System.getenv("COMPANION_KEY_PASSWORD"))
            }
        }
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("debug")
        }
        release {
            isMinifyEnabled = false
            isDebuggable = false
            signingConfig = signingConfigs.findByName("production")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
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

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2024.10.01"))
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")

    debugImplementation("androidx.compose.ui:ui-tooling")
}
