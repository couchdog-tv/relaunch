import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.util.zip.ZipFile

plugins {
    kotlin("jvm") version "2.4.21"
}

repositories {
    mavenCentral()
}

// Java 17 bytecode, compiled against Java 17's API: the oldest LTS that has everything the launcher uses
// (Stream.toList is 16, InputStream.skipNBytes 12), so relaunch.jar runs on any runtime from 17 on, a Java 21 or 25 one
// alike. An app's runtime is usually newer than its launcher needs; the launcher never needs a newer one.
val javaRelease = 17

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.fromTarget("$javaRelease")
        freeCompilerArgs.add("-Xjdk-release=$javaRelease")
    }
}
tasks.withType<JavaCompile>().configureEach { options.release = javaRelease }

dependencies {
    testImplementation(kotlin("test"))
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

// The tests run on Java 17, the oldest the jar promises (whatever runs Gradle), so a call that needs newer fails here.
tasks.test {
    javaLauncher = javaToolchains.launcherFor { languageVersion = JavaLanguageVersion.of(javaRelease) }
    useJUnitPlatform()
    testLogging {
        events("failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

// relaunch.jar: the launcher and Kotlin's standard library, so `java -jar relaunch.jar` needs nothing beside it. Built
// the same way each time (no timestamps, a fixed order), so a release's SHA256SUMS can be checked against a build of
// its tag.
val relaunchJar = tasks.register<Jar>("relaunchJar") {
    archiveFileName = "relaunch.jar"
    destinationDirectory = layout.buildDirectory.dir("dist")
    manifest {
        attributes(
            "Main-Class" to "tv.couchdog.relaunch.MainKt",
            "Implementation-Title" to "relaunch",
            "Implementation-Version" to project.version,
            "Implementation-URL" to "https://github.com/couchdog-tv/relaunch",
        )
    }
    from(sourceSets.main.map { it.output })
    from(configurations.runtimeClasspath.map { files -> files.map { zipTree(it) } }) {
        exclude("META-INF/versions/**", "META-INF/*.kotlin_module", "META-INF/MANIFEST.MF", "module-info.class")
    }
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    isPreserveFileTimestamps = false
    isReproducibleFileOrder = true
}
tasks.assemble { dependsOn(relaunchJar) }

// What relaunch.jar needs of a Java runtime, for an app that makes its own (jlink): these modules and Java 17. The
// README says so; this fails the build when the jar comes to need more, so the README is changed with it.
val runtimeModules = setOf("java.base", "jdk.unsupported")
val checkRuntime = tasks.register("checkRuntime") {
    dependsOn(relaunchJar)
    val jar = relaunchJar.flatMap { it.archiveFile }
    val jdeps = File(System.getProperty("java.home"), if (System.getProperty("os.name").startsWith("Windows")) "bin/jdeps.exe" else "bin/jdeps")
    doLast {
        val process = ProcessBuilder(jdeps.path, "--ignore-missing-deps", "--print-module-deps", "--multi-release", "$javaRelease", jar.get().asFile.path)
            .redirectErrorStream(true).start()
        val output = process.inputStream.bufferedReader().readText()
        check(process.waitFor() == 0) { "jdeps failed: $output" }
        val needs = output.trim().lines().last().split(',').map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        check(needs == runtimeModules) { "relaunch.jar needs the modules $needs, and the README says $runtimeModules: change both" }
        ZipFile(jar.get().asFile).use { zip ->
            val main = zip.getInputStream(zip.getEntry("tv/couchdog/relaunch/MainKt.class")).use { it.readNBytes(8) }
            val major = ((main[6].toInt() and 0xff) shl 8) or (main[7].toInt() and 0xff)
            check(major == javaRelease + 44) { "relaunch.jar's classes are for Java ${major - 44}, not $javaRelease" }
        }
    }
}
tasks.check { dependsOn(checkRuntime) }
