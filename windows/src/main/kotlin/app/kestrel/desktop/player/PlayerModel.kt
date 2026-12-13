package app.kestrel.desktop.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.kestrel.chat.ChatController
import app.kestrel.core.ActivityLog
import app.kestrel.core.AdState
import app.kestrel.core.Channel
import app.kestrel.core.Hls
import app.kestrel.core.HlsMaster
import app.kestrel.core.HlsVariant
import app.kestrel.core.Http
import app.kestrel.core.Kestrel
import app.kestrel.core.LiveStream
import app.kestrel.core.StreamRoute
import app.kestrel.core.StreamSession
import app.kestrel.core.StreamStartException
import app.kestrel.core.TwitchApi
import app.kestrel.core.TwitchAuth
import app.kestrel.core.Usher
import app.kestrel.core.Video
import app.kestrel.core.VodPlaylists
import app.kestrel.core.fetch
import app.kestrel.data.AppSettings
import app.kestrel.data.WatchHistory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** One thing playing: a live channel or a VOD, its qualities, its chat. UI thread only. */
class PlayerModel(val target: Target) {
    sealed class Target {
        data class Live(val liveChannel: Channel, val stream: LiveStream?) : Target()
        data class Vod(val video: Video) : Target()

        val channel: Channel?
            get() = when (this) {
                is Live -> liveChannel
                is Vod -> video.owner
            }
    }

    sealed class Phase {
        object Loading : Phase()
        object Playing : Phase()
        object Offline : Phase()
        data class Failed(val message: String) : Phase()
    }

    data class Quality(val index: Int, val label: String)

    val video = VideoPlayer()
    val isLive: Boolean get() = target is Target.Live

    var phase by mutableStateOf<Phase>(Phase.Loading)
        private set
    var qualities by mutableStateOf<List<Quality>>(emptyList())
        private set
    var selectedQuality by mutableStateOf(0)
        private set
    var adState by mutableStateOf<AdState>(AdState.None)
        private set
    var route by mutableStateOf<StreamRoute?>(null)
        private set

    /** The latest about the stream (title, viewers, category), refreshed while watching. */
    var stream by mutableStateOf((target as? Target.Live)?.stream)
        private set

    val chat: ChatController? = target.channel?.let { channel ->
        ChatController(channel, replayVideoId = (target as? Target.Vod)?.video?.id)
    }

    private var session: StreamSession? = null
    private var vodSource: VodPlaylists? = null
    private val jobs = ArrayList<Job>()
    private var closed = false

    fun start() {
        video.changeVolume(AppSettings.volume.toInt())
        video.changeMuted(AppSettings.muted)
        chat?.start()
        jobs += Kestrel.scope.launch {
            when (target) {
                is Target.Live -> startLive(target.liveChannel)
                is Target.Vod -> startVod(target.video)
            }
        }
        if (target is Target.Live) jobs += Kestrel.scope.launch { keepInfoFresh(target.liveChannel) }
        if (target is Target.Vod) jobs += Kestrel.scope.launch { followVod(target.video) }
    }

    fun retry() {
        if (closed) return
        teardown()
        phase = Phase.Loading
        jobs += Kestrel.scope.launch {
            when (target) {
                is Target.Live -> startLive(target.liveChannel)
                is Target.Vod -> startVod(target.video)
            }
        }
    }

    private fun teardown() {
        video.stop()
        session?.let {
            it.close()
            PlaylistServer.remove(it.id)
        }
        session = null
        vodSource?.let { PlaylistServer.remove(it.id) }
        vodSource = null
    }

    // MARK: Live

    private suspend fun startLive(channel: Channel) {
        val config = AppSettings.sessionConfig(AppSettings.adFreeProxyHosts, TwitchAuth.session != null)
        val newSession = StreamSession(channel.login, config, AppSettings.playbackClient(8)) { state, _ ->
            Kestrel.scope.launch { if (!closed) adState = state }
        }
        try {
            val variants = newSession.start()
            if (closed) {
                newSession.close()
                return
            }
            session = newSession
            route = newSession.route
            PlaylistServer.register(newSession)
            qualities = variants.mapIndexed { i, v -> Quality(i, v.label) }
            // The best quality unless another was picked last time and is on offer.
            val preferred = preferredQuality?.let { label -> variants.indexOfFirst { it.label == label }.takeIf { it >= 0 } }
            selectedQuality = preferred ?: 0
            video.play(PlaylistServer.masterUrl(newSession.id, selectedQuality), live = true)
            phase = Phase.Playing
        } catch (e: StreamStartException.Offline) {
            newSession.close()
            phase = Phase.Offline
        } catch (e: Exception) {
            newSession.close()
            if (e is CancellationException) throw e
            phase = Phase.Failed(e.message ?: "Couldn't start the stream.")
        }
    }

    /** Back to the live edge (after a pause). */
    fun goLive() {
        val current = session ?: return
        video.play(PlaylistServer.masterUrl(current.id, selectedQuality), live = true)
    }

    private suspend fun keepInfoFresh(channel: Channel) {
        while (Kestrel.scope.isActive && !closed) {
            runCatching { TwitchApi.channelPage(channel.login) }.getOrNull()?.stream?.let { stream = it }
            delay(60_000)
        }
    }

    // MARK: VODs

    private suspend fun startVod(video: Video) {
        try {
            val token = TwitchApi.videoToken(video.id)
            val url = Usher.vod(video.id, token, AppSettings.codecs)
            val result = Http.withTimeout(10).fetch(Http.playlist(url))
            if (result.code != 200 || !Hls.looksLikePlaylist(result.body)) {
                throw IllegalStateException(
                    if (result.code == 403) "This video is restricted (subscribers only or region locked)." else "Twitch returned HTTP ${result.code}.",
                )
            }
            val master = HlsMaster.parse(result.body, result.url)
            val variants: List<HlsVariant> = master.videoVariants + listOfNotNull(master.audioVariant)
            if (variants.isEmpty()) throw IllegalStateException("No playable qualities were found.")
            val resume = runCatching { WatchHistory.resumePosition(video) }.getOrNull()
            if (closed) return
            val source = VodPlaylists(variants, Http.withTimeout(10))
            PlaylistServer.register(source)
            vodSource = source
            qualities = variants.mapIndexed { i, v -> Quality(i, v.label) }
            selectedQuality = 0
            val length = video.lengthSeconds.toDouble()
            val start = if (resume != null && resume > 15 && (length <= 0 || resume < length - 20)) resume else 0.0
            this.video.play(PlaylistServer.masterUrl(source.id, 0), start, live = false)
            phase = Phase.Playing
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            phase = Phase.Failed(e.message ?: "Couldn't play this video.")
        }
    }

    /** Chat replay follows the video, and where you are is saved now and then. */
    private suspend fun followVod(target: Video) {
        var lastSaved = 0L
        while (!closed) {
            delay(250)
            if (phase != Phase.Playing) continue
            val seconds = video.timeMs / 1000.0
            if (video.isPlaying) chat?.replay(seconds)
            val now = System.currentTimeMillis()
            if (video.isPlaying && now - lastSaved > 15_000 && seconds > 5) {
                lastSaved = now
                WatchHistory.save(target.id, seconds, target.lengthSeconds.toDouble(), syncToTwitch = true)
            }
        }
    }

    // MARK: Controls

    fun selectQuality(index: Int) {
        if (index == selectedQuality || index !in qualities.indices) return
        selectedQuality = index
        preferredQuality = qualities[index].label
        val position = video.timeMs / 1000.0
        session?.let { video.play(PlaylistServer.masterUrl(it.id, index), live = true) }
        vodSource?.let { video.play(PlaylistServer.masterUrl(it.id, index), position, live = false) }
    }

    fun setVolume(value: Int) {
        video.changeVolume(value)
        AppSettings.volume = video.volume.toFloat()
        AppSettings.muted = video.muted
    }

    fun toggleMute() {
        video.changeMuted(!video.muted)
        AppSettings.muted = video.muted
    }

    /** Seconds forward (or back, negative) in a VOD. */
    fun skip(seconds: Int) {
        if (isLive) return
        val length = video.lengthMs
        var target = video.timeMs + seconds * 1000L
        if (length > 0) target = target.coerceAtMost(length - 1000)
        video.seek(target.coerceAtLeast(0))
    }

    fun close() {
        if (closed) return
        closed = true
        (target as? Target.Vod)?.video?.let { v ->
            val seconds = video.timeMs / 1000.0
            if (seconds > 5) WatchHistory.save(v.id, seconds, v.lengthSeconds.toDouble(), syncToTwitch = true)
        }
        jobs.forEach { it.cancel() }
        chat?.stop()
        teardown()
        video.release()
        ActivityLog.add("Stopped playing")
    }

    companion object {
        /** The quality picked in the menu, used for the next stream too while it's offered. */
        private var preferredQuality: String? = null
    }
}
