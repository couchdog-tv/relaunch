plugins {
    // Finds (or downloads) the Java 17 the tests run on, where it isn't installed.
    id("org.gradle.toolchains.foojay-resolver-convention") version "1.0.0"
}

rootProject.name = "relaunch"
