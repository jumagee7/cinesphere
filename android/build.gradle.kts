allprojects {
    repositories {
        google()
        mavenCentral()
        // FFmpegKitNext is built from source in CI and installed as a local Maven repo.
        maven {
            url = uri("$rootDir/libs-maven")
            content {
                includeGroup("com.arthenica")
            }
        }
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

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
