plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

// 只有真实客户端入口包含前台服务和麦克风权限，旧预览仍用原宿主。
val connected = providers.gradleProperty("target").orNull
    ?.replace('\\', '/')?.endsWith("lib/live_main.dart") == true

android {
    namespace = "com.roomguard.monitor"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    defaultConfig {
        applicationId = if (connected) "com.roomguard.monitor.local" else "com.roomguard.monitor.preview"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }
    if (connected) {
        sourceSets.getByName("main") {
            manifest.srcFile("src/live/AndroidManifest.xml")
            java.srcDir("src/live/java")
            kotlin.srcDir("src/live/kotlin")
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
