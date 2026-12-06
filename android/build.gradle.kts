val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    buildscript {
        repositories {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
            maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
            google()
            mavenCentral()
        }
    }
    repositories {
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/central") }
        maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
        google()
        mavenCentral()
    }
}

subprojects {
    afterEvaluate {
        // 老插件硬编码低 compileSdk 时强制提升到 36（依赖校验要求）
        try {
            val android = extensions.findByName("android")
            if (android != null) {
                val current = android.javaClass.getMethod("getCompileSdkVersion").invoke(android) as? String
                val num = current?.removePrefix("android-")?.toIntOrNull() ?: 0
                if (num in 1..35) {
                    android.javaClass.getMethod("setCompileSdkVersion", String::class.java)
                        .invoke(android, "android-36")
                    println("[build] compileSdk forced to android-36 for $name (was $current)")
                }
            }
        } catch (e: Exception) {
            println("[build] compileSdk patch skipped for $name: " + e.message)
        }

        // 统一所有子项目的 Java 和 Kotlin JVM 目标
        try {
            val android = extensions.findByName("android")
            if (android != null) {
                val compileOptions = android.javaClass.getMethod("getCompileOptions").invoke(android)
                val javaVersion = JavaVersion.VERSION_17
                compileOptions.javaClass.getMethod("setSourceCompatibility", JavaVersion::class.java).invoke(compileOptions, javaVersion)
                compileOptions.javaClass.getMethod("setTargetCompatibility", JavaVersion::class.java).invoke(compileOptions, javaVersion)
            }
        } catch (_: Exception) {}
        tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
            compilerOptions {
                jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
            }
        }
    }
}

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
