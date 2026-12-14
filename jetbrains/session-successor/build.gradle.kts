import org.jetbrains.intellij.platform.gradle.IntelliJPlatformType

plugins {
    id("org.jetbrains.kotlin.jvm") version "2.4.10"
    id("org.jetbrains.intellij.platform") version "2.19.0"
}

group = "dev.andy.sessionsuccessor"
version = "0.2.0"

repositories {
    mavenCentral()
    intellijPlatform {
        defaultRepositories()
    }
}

dependencies {
    intellijPlatform {
        // -PlocalIde=/path/to/ide builds against an installed IDE; otherwise WebStorm is downloaded.
        val localIde = providers.gradleProperty("localIde").orNull
        if (localIde != null) local(localIde) else webstorm("2026.2.3")
        bundledPlugin("org.jetbrains.plugins.terminal")
    }
    // Plain unit tests for the note rules (Notes.kt); they don't start the IDE.
    testImplementation(platform("org.junit:junit-bom:5.13.4"))
    testImplementation(kotlin("test"))
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test {
    useJUnitPlatform()
}

intellijPlatform {
    buildSearchableOptions = false
    pluginConfiguration {
        ideaVersion {
            // The terminal tab API this plugin uses exists from 2026.2 (build 262).
            sinceBuild = "262"
            untilBuild = provider { null }
        }
    }
    // JetBrains Marketplace runs the Plugin Verifier on every upload; run it first with verifyPlugin.
    pluginVerification {
        ides {
            val localIde = providers.gradleProperty("localIde").orNull
            if (localIde != null) local(localIde) else create(IntelliJPlatformType.WebStorm, "2026.2.3")
        }
    }
    // Marketplace wants the author's signature too. Keep the key outside the repo; see the README.
    signing {
        certificateChain = providers.environmentVariable("CERTIFICATE_CHAIN")
        privateKey = providers.environmentVariable("PRIVATE_KEY")
        password = providers.environmentVariable("PRIVATE_KEY_PASSWORD")
    }
    // A Marketplace token (your profile → My Tokens); used by publishPlugin from the second version on.
    publishing {
        token = providers.environmentVariable("PUBLISH_TOKEN")
    }
}

// verifyPluginSignature reads the zip signPlugin writes but doesn't declare it, and Gradle 9 refuses to
// run both in one go without a declared order. mustRunAfter (not dependsOn) keeps the check runnable
// on its own, without the private key.
tasks.named("verifyPluginSignature") { mustRunAfter("signPlugin") }
