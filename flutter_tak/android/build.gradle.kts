allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

subprojects {
    val subproject = this
    if (subproject.state.executed) {
        if (subproject.plugins.hasPlugin("com.android.application") || subproject.plugins.hasPlugin("com.android.library")) {
            val androidObj = subproject.extensions.findByName("android")
            if (androidObj is com.android.build.gradle.BaseExtension) {
                androidObj.compileSdkVersion(34)
            }
        }
    } else {
        subproject.afterEvaluate {
            if (subproject.plugins.hasPlugin("com.android.application") || subproject.plugins.hasPlugin("com.android.library")) {
                val androidObj = subproject.extensions.findByName("android")
                if (androidObj is com.android.build.gradle.BaseExtension) {
                    androidObj.compileSdkVersion(34)
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
