package app.kestrel.desktop

import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.WindowPlacement
import androidx.compose.ui.window.application
import androidx.compose.ui.window.rememberWindowState
import app.kestrel.core.ActivityLog
import app.kestrel.core.Prefs
import app.kestrel.data.AppSettings
import app.kestrel.data.TwitchAccount
import app.kestrel.desktop.ui.App
import app.kestrel.desktop.ui.AppVersion
import app.kestrel.desktop.ui.KestrelTheme
import app.kestrel.desktop.ui.Nav

fun main() {
    // Smooth video and text on Windows (Direct3D), and one look on every computer.
    System.setProperty("skiko.renderApi", System.getProperty("skiko.renderApi") ?: if (isWindows) "DIRECT3D" else "OPENGL")
    ActivityLog.add("Kestrel $AppVersion started")
    TwitchAccount.load()
    AppSettings.applyProxy()
    application {
        val state = rememberWindowState(size = DpSize(1360.dp, 840.dp))
        Window(
            onCloseRequest = {
                Nav.closePlayer()
                Prefs.flush()
                exitApplication()
            },
            title = Nav.player?.target?.channel?.name?.let { "$it · Kestrel" } ?: "Kestrel",
            icon = painterResource("icon.png"),
            state = state,
            onPreviewKeyEvent = { keys(it) },
        ) {
            window.minimumSize = java.awt.Dimension(900, 560)
            LaunchedEffect(Nav.fullscreen) {
                state.placement = if (Nav.fullscreen) WindowPlacement.Fullscreen else WindowPlacement.Floating
            }
            KestrelTheme { App() }
        }
    }
}

private val isWindows = System.getProperty("os.name").orEmpty().startsWith("Windows")

/** Player shortcuts (not while typing in a text box: those keys go to the box). */
private fun keys(event: KeyEvent): Boolean {
    if (event.type != KeyEventType.KeyDown) return false
    val player = Nav.player
    if (app.kestrel.desktop.ui.SignIn.show) return false
    if (event.key == Key.Escape) {
        if (Nav.fullscreen) {
            Nav.fullscreen = false
            return true
        }
        return Nav.back()
    }
    if (player == null || typing()) return false
    val video = player.video
    when (event.key) {
        Key.Spacebar, Key.K -> video.togglePause()
        Key.F -> Nav.fullscreen = !Nav.fullscreen
        Key.M -> player.toggleMute()
        Key.C -> AppSettings.chatVisible = !AppSettings.chatVisible
        Key.DirectionLeft -> player.skip(-10)
        Key.DirectionRight -> player.skip(10)
        Key.DirectionUp -> player.setVolume(video.volume + 5)
        Key.DirectionDown -> player.setVolume(video.volume - 5)
        else -> return false
    }
    return true
}

/** A text box has the keyboard (the chat box, search). */
private fun typing(): Boolean = TextFocus.active

/** Set by text boxes while they have focus. */
object TextFocus {
    @Volatile var active = false
}
