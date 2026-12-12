plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "app.velum"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "app.velum"
        minSdk = 26
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // Offline decoding only. See assets/licenses/zxing-core in the APK.
    implementation("com.google.zxing:core:3.5.4") {
        version { strictly("3.5.4") }
    }
}

flutter {
    source = "../.."
}

// A missing Go library otherwise produces an installable but unusable APK.
val checkEngine by tasks.registering {
    val engines = listOf("arm64-v8a", "x86_64").map {
        layout.projectDirectory.file("src/main/jniLibs/$it/libvelum.so").asFile
    }
    doLast {
        engines.forEach { engine ->
            check(engine.isFile && engine.length() > 0) {
                "Missing $engine. Run scripts/build-android-core.sh from the repository root."
            }
        }
    }
}
tasks.named("preBuild").configure { dependsOn(checkEngine) }
