plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android Gradle plugin.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.chaquo.python")
}

android {
    namespace = "com.agent.my_agent_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.agent.my_agent_app"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Chaquopy 的 CPython 3.12 只支持 64 位；必须在这里就定死，
        // 放到 afterEvaluate 里会晚于 Chaquopy 的 variant 校验。
        // 真机默认 arm64-v8a；模拟器调试时设 POCKET_TARGET_ABI=x86_64。
        ndk {
            abiFilters.clear()
            abiFilters.add(
                System.getenv("POCKET_TARGET_ABI")?.trim()?.takeIf { it.isNotEmpty() } ?: "arm64-v8a"
            )
        }

        val jniDir = layout.projectDirectory.dir("src/main/jni").asFile.path
        val opencvDir = project.findProperty("opencvMobileDir") as? String
            ?: "$jniDir/opencv-mobile-2.4.13.7-android"
        val ncnnDir = project.findProperty("ncnnSdkDir") as? String
            ?: "$jniDir/ncnn-20260113-android-vulkan"

        externalNativeBuild {
            cmake {
                arguments("-DOPENCV_MOBILE_DIR=$opencvDir", "-DNCNN_SDK_DIR=$ncnnDir")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/jni/CMakeLists.txt")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

configurations.all {
    exclude(group = "org.apache.logging.log4j", module = "log4j-api")
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // 高德地图 SDK 11.3（3D地图 + 导航 + 搜索 + 定位，离线 jar + jniLibs）
    implementation(files("libs/AMap3D_11.3.300.jar"))
    implementation("androidx.recyclerview:recyclerview:1.3.2")
    implementation("androidx.documentfile:documentfile:1.0.1")
    // OCR: using standalone PaddleOCR+ncnn (no ML Kit needed)
    implementation("org.apache.poi:poi:5.2.5") { exclude(group = "org.apache.logging.log4j", module = "log4j-api") }
    implementation("org.apache.poi:poi-scratchpad:5.2.5")
    // POI transitive deps (explicit for reliability in poor network environments)
    implementation("org.apache.commons:commons-collections4:4.4")
    implementation("org.apache.commons:commons-compress:1.26.2")
    implementation("commons-codec:commons-codec:1.17.1")
    implementation("commons-io:commons-io:2.17.0")
}

flutter {
    source = "../.."
}

// ── 内嵌 CPython（Chaquopy）──
// 用于执行 skills 里的 Python 脚本。pip 只在构建期跑，运行时不能装包。
// buildPython 必须与本机 Python 的 major.minor 一致，且与下面 version 相同。
chaquopy {
    defaultConfig {
        version = "3.12"
        buildPython("C:/Users/Administrator/AppData/Local/Programs/Python/Python312/python.exe")
        pip {
            // 纯 Python 依赖（requests/bs4 足以覆盖抓网页+解析这类技能脚本）
            options("--index-url", "https://pypi.tuna.tsinghua.edu.cn/simple")
            install("requests")
            install("beautifulsoup4")
        }
    }
}

// Remove x86 from build — 真机只用 arm64（模拟器设 POCKET_TARGET_ABI=x86_64）
afterEvaluate {
    android {
        defaultConfig {
            ndk {
                abiFilters.clear()
                abiFilters.add(
                    System.getenv("POCKET_TARGET_ABI")?.trim()?.takeIf { it.isNotEmpty() } ?: "arm64-v8a"
                )
            }
        }
    }
}
