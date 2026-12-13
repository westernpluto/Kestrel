// Desktop version of android/.../data/Settings.kt.
package app.kestrel.data

import app.kestrel.core.AdFreeProxy
import app.kestrel.core.BoolPref
import app.kestrel.core.FloatPref
import app.kestrel.core.Http
import app.kestrel.core.HttpProxy
import app.kestrel.core.StreamSessionConfig
import app.kestrel.core.StringPref
import app.kestrel.core.TwitchApi
import okhttp3.OkHttpClient

/** How Kestrel keeps ads out. */
sealed class AdBlocking {
    /** Ad-free proxy servers, the best available one picked automatically. */
    object Automatic : AdBlocking()

    /** The user's own HTTP proxy (in a country without Twitch ads). */
    object CustomProxy : AdBlocking()

    /** No proxy: switch to an ad-free copy of the stream, else hide the ad. */
    object Basic : AdBlocking()

    val stored: String
        get() = when (this) {
            Automatic -> "auto"
            CustomProxy -> "custom"
            Basic -> "off"
        }

    val title: String
        get() = when (this) {
            Automatic -> "Ad-free servers"
            CustomProxy -> "My own proxy"
            Basic -> "Basic"
        }

    companion object {
        val all = listOf(Automatic, CustomProxy, Basic)
        fun fromStored(value: String?): AdBlocking = when (value) {
            "custom" -> CustomProxy
            "off" -> Basic
            else -> Automatic
        }
    }
}

object AppSettings {
    var lowLatency by BoolPref("lowLatency", true)
    var showVideoStats by BoolPref("showVideoStats", false)
    var chatFontSize by FloatPref("chatFontSize", 14f)
    var chatVisible by BoolPref("chatVisible", true)
    var chatWidth by FloatPref("chatWidth", 340f)
    var volume by FloatPref("volume", 100f)
    var muted by BoolPref("muted", false)
    var chatTimestamps by BoolPref("chatTimestamps", false)

    private var adBlockingStored by StringPref("adBlocking", "auto")
    var adBlocking: AdBlocking
        get() = AdBlocking.fromStored(adBlockingStored)
        set(value) {
            adBlockingStored = value.stored
            applyProxy()
        }

    private var storedProxyHost by StringPref("proxyHost", "")
    private var storedProxyPort by StringPref("proxyPort", "")
    private var storedProxyUsername by StringPref("proxyUsername", "")
    private var storedProxyPassword by StringPref("proxyPassword", "")

    var proxyHost: String
        get() = storedProxyHost
        set(value) {
            storedProxyHost = value
            applyProxy()
        }
    var proxyPort: String
        get() = storedProxyPort
        set(value) {
            storedProxyPort = value
            applyProxy()
        }
    var proxyUsername: String
        get() = storedProxyUsername
        set(value) {
            storedProxyUsername = value
            applyProxy()
        }
    var proxyPassword: String
        get() = storedProxyPassword
        set(value) {
            storedProxyPassword = value
            applyProxy()
        }

    val adFreeProxyHosts: List<String>
        get() = if (adBlocking == AdBlocking.Automatic) AdFreeProxy.automaticHosts else emptyList()

    val playbackProxy: HttpProxy?
        get() {
            val host = proxyHost.trim()
            val port = proxyPort.trim().toIntOrNull() ?: return null
            if (adBlocking != AdBlocking.CustomProxy || host.isEmpty() || port <= 0) return null
            return HttpProxy(host, port, proxyUsername.ifEmpty { null }, proxyPassword.ifEmpty { null })
        }

    fun playbackClient(timeoutSeconds: Long = 8): OkHttpClient = Http.playback(playbackProxy, timeoutSeconds)

    fun applyProxy() {
        TwitchApi.playbackClient = playbackProxy?.let { Http.playback(it, 12) }
    }

    /** VLC plays H.264 everywhere; newer codecs aren't asked for. */
    const val codecs = "h264"

    fun sessionConfig(proxies: List<String>, checkAccountFirst: Boolean): StreamSessionConfig = StreamSessionConfig(
        lowLatency = lowLatency,
        fastBread = true,
        backupStreams = true,
        allowLowQualityBackup = true,
        codecs = codecs,
        adFreeProxies = proxies,
        checkAccountFirst = checkAccountFirst,
    )
}
