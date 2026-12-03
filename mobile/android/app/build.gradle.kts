plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.karaoke.karaoke_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.karaoke.karaoke_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // 一期只随包携带 arm64-v8a 的 Rust 动态库（core/ 交叉编译产出）。
        // 若不限定，APK 会同时包含 armeabi-v7a / x86_64，但这两者没有
        // libkaraoke_core.so，装上去会在 dlopen 阶段失败。等补齐其它 ABI
        // 的交叉编译产物后再放开。
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // 伴奏 / 原唱双实例播放。MediaPlayer 的 prepare() 同步解码整个文件
    // （15MB FLAC 实测冻结主线程约 12s），且切轨必须重新 prepare，
    // 无法支撑演唱中随时切原唱。详见 ADR-005「播放底座」一节。
    implementation("androidx.media3:media3-exoplayer:1.5.1")

    // 录音 WAV 的字节布局是纯计算（偏移 / 头），用 JVM 单测就能锁住，
    // 不需要跑模拟器。写错位置只会让回放"人声有点飘"，很难靠听发现。
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
