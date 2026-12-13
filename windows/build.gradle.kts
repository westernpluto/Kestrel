import org.jetbrains.compose.desktop.application.dsl.TargetFormat

plugins {
    kotlin("jvm") version "2.0.20"
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.20"
    id("org.jetbrains.compose") version "1.7.0"
}

group = "app.kestrel"

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        freeCompilerArgs.addAll(
            "-opt-in=androidx.compose.material3.ExperimentalMaterial3Api",
            "-opt-in=androidx.compose.foundation.ExperimentalFoundationApi",
            "-opt-in=androidx.compose.foundation.layout.ExperimentalLayoutApi",
            "-opt-in=androidx.compose.ui.ExperimentalComposeUiApi",
        )
    }
}

// Twitch, playlists, ad handling and chat are the Android app's own code, compiled here as is (one
// copy to fix). Its Android-only pieces (HTTP setup, settings storage, logging) have desktop
// versions in src/main/kotlin with the same names.
val shared = "../android/app/src/main/java/app/kestrel"
val sharedSources = tasks.register<Sync>("sharedSources") {
    from(shared) {
        include(
            "core/Hls.kt", "core/Models.kt", "core/Playback.kt", "core/StreamSession.kt", "core/Timeline.kt",
            "core/TwitchApi.kt", "core/TwitchAuth.kt", "core/DeviceLogin.kt",
            "chat/Chat.kt", "chat/Emotes.kt", "chat/ChatController.kt",
        )
    }
    into(layout.buildDirectory.dir("shared/app/kestrel"))
}
sourceSets.main {
    kotlin.srcDir(sharedSources.map { layout.buildDirectory.dir("shared").get() })
}
tasks.named("compileKotlin") { dependsOn(sharedSources) }

dependencies {
    implementation(compose.desktop.currentOs)
    implementation(compose.material3)
    implementation(compose.materialIconsExtended)
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-swing:1.8.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("org.json:json:20240303")
    // Video: libVLC (shipped with the app on Windows), its frames drawn by Compose.
    implementation("uk.co.caprica:vlcj:4.8.3")
    testImplementation(kotlin("test"))
}

// 1.0.<CI build number>, like the phone apps (MSI versions are numbers only, at most 255.255.65535).
val appVersion = "1.0." + ((System.getenv("BUILD_NUMBER") ?: "1").toIntOrNull() ?: 1)

compose.desktop {
    application {
        mainClass = "app.kestrel.desktop.MainKt"
        jvmArgs += listOf("-Xmx768m", "-Dkestrel.version=$appVersion")
        nativeDistributions {
            targetFormats(TargetFormat.Msi, TargetFormat.Exe)
            packageName = "Kestrel"
            packageVersion = appVersion
            description = "A fast Twitch player"
            vendor = "Kestrel"
            // What `gradle suggestRuntimeModules` lists, plus elliptic-curve TLS (most HTTPS) and
            // screen-reader support.
            modules("java.instrument", "jdk.httpserver", "jdk.unsupported", "jdk.crypto.ec", "jdk.accessibility")
            // libVLC, unpacked by CI into resources/windows/vlc, goes in the app's own folder.
            appResourcesRootDir.set(project.layout.projectDirectory.dir("resources"))
            windows {
                menuGroup = "Kestrel"
                shortcut = true
                dirChooser = true
                perUserInstall = true
                // Fixed, so a new version installs over the old one.
                upgradeUuid = "4b3f6f0e-6a0c-4c5e-9a57-2f8a3c1d7e21"
                iconFile.set(project.file("icon.ico"))
            }
        }
    }
}

// A command-line check of live playback (needs VLC installed): gradle probe --args="<channel>"
tasks.register<JavaExec>("probe") {
    classpath = sourceSets.main.get().runtimeClasspath
    mainClass.set("app.kestrel.desktop.player.PlaybackProbe")
    environment("KESTREL_VLC_ARGS", "--aout=dummy")
}
