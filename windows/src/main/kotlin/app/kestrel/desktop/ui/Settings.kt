package app.kestrel.desktop.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.kestrel.core.ActivityLog
import app.kestrel.core.TwitchDeviceLogin
import app.kestrel.data.AdBlocking
import app.kestrel.data.AppSettings
import app.kestrel.data.TwitchAccount
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** The version Kestrel was built as (set by the installer build; "dev" from source). */
val AppVersion: String = System.getProperty("kestrel.version") ?: "dev"

@Composable
private fun Card(title: String, content: @Composable () -> Unit) {
    Column(Modifier.widthIn(max = 760.dp).fillMaxWidth().padding(bottom = 18.dp)) {
        Text(title, color = Secondary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 4.dp, bottom = 8.dp))
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Surface2).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            content()
        }
    }
}

@Composable
private fun Toggle(title: String, detail: String?, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title)
            if (detail != null) Text(detail, color = Secondary, fontSize = 13.sp)
        }
        Spacer(Modifier.width(12.dp))
        Switch(checked, onChange)
    }
}

@Composable
fun SettingsScreen() {
    Column(Modifier.fillMaxSize()) {
        PageHeader("Settings")
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp)) {
            Card("Twitch account") {
                val session = TwitchAccount.session
                if (session == null) {
                    Text("Signed out. Sign in to see who you follow, chat, and have Twitch treat you as you (subscriptions and Turbo mean no ads).", color = Secondary)
                    Button(onClick = { SignIn.show = true }) { Text("Sign in with Twitch") }
                } else {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("Signed in as ${session.login}", fontWeight = FontWeight.SemiBold)
                            if (TwitchAccount.hasTurbo == true) Text("Turbo: no ads", color = Secondary, fontSize = 13.sp)
                        }
                        OutlinedButton(onClick = { TwitchAccount.signOut() }) { Text("Sign out") }
                    }
                }
            }
            Card("Playback") {
                Toggle(
                    "Low latency",
                    "Closer to live (a few seconds behind the streamer). Off: a little further back, steadier on a weak connection.",
                    AppSettings.lowLatency,
                ) { AppSettings.lowLatency = it }
            }
            Card("Ads") {
                AdBlocking.all.forEach { mode ->
                    Row(
                        Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).selectable(AppSettings.adBlocking == mode, onClick = { AppSettings.adBlocking = mode }),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(AppSettings.adBlocking == mode, onClick = { AppSettings.adBlocking = mode })
                        Column {
                            Text(mode.title)
                            Text(
                                when (mode) {
                                    AdBlocking.Automatic -> "Streams come through ad-free servers in countries without Twitch ads (the best one is picked)."
                                    AdBlocking.CustomProxy -> "Your own HTTP proxy in a country without Twitch ads."
                                    AdBlocking.Basic -> "Straight from Twitch: ads are swapped for an ad-free copy of the stream, or hidden."
                                },
                                color = Secondary,
                                fontSize = 13.sp,
                            )
                        }
                    }
                }
                if (AppSettings.adBlocking == AdBlocking.CustomProxy) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(AppSettings.proxyHost, { AppSettings.proxyHost = it }, label = { Text("Host") }, singleLine = true, modifier = Modifier.weight(2f))
                        OutlinedTextField(AppSettings.proxyPort, { AppSettings.proxyPort = it.filter(Char::isDigit) }, label = { Text("Port") }, singleLine = true, modifier = Modifier.weight(1f))
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(AppSettings.proxyUsername, { AppSettings.proxyUsername = it }, label = { Text("Username (optional)") }, singleLine = true, modifier = Modifier.weight(1f))
                        OutlinedTextField(AppSettings.proxyPassword, { AppSettings.proxyPassword = it }, label = { Text("Password (optional)") }, singleLine = true, modifier = Modifier.weight(1f))
                    }
                }
            }
            Card("Chat") {
                Text("Text size: ${AppSettings.chatFontSize.toInt()}")
                Slider(AppSettings.chatFontSize, { AppSettings.chatFontSize = it }, valueRange = 11f..22f, steps = 10)
                Toggle("Show times", null, AppSettings.chatTimestamps) { AppSettings.chatTimestamps = it }
            }
            Card("Keyboard") {
                listOf(
                    "Space or K" to "Play / pause",
                    "F or double-click" to "Full screen",
                    "M" to "Mute",
                    "C" to "Show or hide chat",
                    "← / →" to "Back / forward 10 seconds (videos)",
                    "↑ / ↓" to "Volume",
                    "Esc" to "Leave full screen, then close the player",
                ).forEach { (key, what) ->
                    Row {
                        Text(key, fontWeight = FontWeight.SemiBold, modifier = Modifier.width(170.dp))
                        Text(what, color = Secondary)
                    }
                }
            }
            Card("Activity log") { ActivityLogView() }
            Text("Kestrel $AppVersion for Windows", color = Tertiary, fontSize = 13.sp, modifier = Modifier.padding(start = 4.dp, bottom = 32.dp))
        }
    }
}

@Composable
private fun ActivityLogView() {
    val entries by ActivityLog.entries.collectAsState()
    val format = remember { SimpleDateFormat("HH:mm:ss", Locale.getDefault()) }
    if (entries.isEmpty()) {
        Text("Nothing yet.", color = Secondary)
        return
    }
    SelectionContainer {
        LazyColumn(Modifier.fillMaxWidth().heightIn(max = 320.dp)) {
            items(entries.reversed()) { entry ->
                Row(Modifier.padding(vertical = 3.dp)) {
                    Text(format.format(Date(entry.time)), color = Tertiary, fontFamily = FontFamily.Monospace, fontSize = 12.sp, modifier = Modifier.width(76.dp))
                    Text(entry.message, fontSize = 13.sp)
                }
            }
        }
    }
    TextButton(onClick = { ActivityLog.clear() }) { Text("Clear") }
}

/** Signing in with a code: Twitch's TV sign-in (twitch.tv/activate) in your browser. */
object SignIn {
    var show by mutableStateOf(false)
}

@Composable
fun SignInDialog() {
    if (!SignIn.show) return
    var code by remember { mutableStateOf<TwitchDeviceLogin.Code?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var round by remember { mutableIntStateOf(0) }
    var working by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(round) {
        code = null
        problem = null
        val current = try {
            TwitchDeviceLogin.start()
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            problem = "Couldn't reach Twitch (${e.message})."
            return@LaunchedEffect
        }
        code = current
        openInBrowser(current.verificationUri)
        var interval = current.intervalSeconds.coerceAtLeast(2)
        while (true) {
            delay(interval * 1000L)
            if (System.currentTimeMillis() > current.expiresAt) {
                round++
                return@LaunchedEffect
            }
            when (val result = runCatching { TwitchDeviceLogin.poll(current) }.getOrNull() ?: continue) {
                is TwitchDeviceLogin.Poll.Pending -> Unit
                is TwitchDeviceLogin.Poll.SlowDown -> interval += 5
                is TwitchDeviceLogin.Poll.Expired -> {
                    round++
                    return@LaunchedEffect
                }
                is TwitchDeviceLogin.Poll.Refused -> {
                    problem = "Twitch didn't accept the code (${result.message})."
                    return@LaunchedEffect
                }
                is TwitchDeviceLogin.Poll.Done -> {
                    working = true
                    scope.launch {
                        try {
                            TwitchAccount.signIn(result.grant.accessToken, null, viaTwitch = true, refreshToken = result.grant.refreshToken)
                            Nav.player?.chat?.reconnect()
                            SignIn.show = false
                        } catch (e: Exception) {
                            if (e is CancellationException) throw e
                            problem = e.message ?: "Couldn't sign in."
                            working = false
                        }
                    }
                    return@LaunchedEffect
                }
            }
        }
    }
    AlertDialog(
        onDismissRequest = { SignIn.show = false },
        title = { Text("Sign in with Twitch") },
        text = {
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.width(380.dp)) {
                val current = code
                when {
                    problem != null -> Text(problem ?: "", color = androidx.compose.material3.MaterialTheme.colorScheme.error)
                    working || current == null -> Box(Modifier.height(120.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = AccentTeal) }
                    else -> {
                        Text("Your browser opened twitch.tv/activate. Sign in there and enter this code:", color = Secondary)
                        Spacer(Modifier.height(16.dp))
                        SelectionContainer {
                            Text(
                                current.userCode,
                                fontSize = 34.sp,
                                fontWeight = FontWeight.Bold,
                                fontFamily = FontFamily.Monospace,
                                letterSpacing = 4.sp,
                                color = Color.White,
                                modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(Surface3).padding(horizontal = 20.dp, vertical = 10.dp),
                            )
                        }
                        Spacer(Modifier.height(12.dp))
                        Text("Kestrel signs in as soon as you approve it.", color = Tertiary, fontSize = 13.sp)
                    }
                }
            }
        },
        confirmButton = {
            val current = code
            if (problem != null) TextButton(onClick = { round++ }) { Text("Try again") }
            else if (current != null) TextButton(onClick = { openInBrowser(current.verificationUri) }) { Text("Open the page again") }
        },
        dismissButton = { TextButton(onClick = { SignIn.show = false }) { Text("Cancel") } },
        containerColor = Surface2,
    )
}

fun openInBrowser(url: String) {
    runCatching {
        if (java.awt.Desktop.isDesktopSupported()) java.awt.Desktop.getDesktop().browse(java.net.URI(url))
    }.onFailure { ActivityLog.add("Couldn't open the browser: ${it.message}") }
}
