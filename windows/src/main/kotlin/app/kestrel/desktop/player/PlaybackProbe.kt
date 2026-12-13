package app.kestrel.desktop.player

import app.kestrel.core.ActivityLog
import app.kestrel.core.Http
import app.kestrel.core.StreamSession
import app.kestrel.core.StreamSessionConfig
import app.kestrel.core.TwitchApi
import kotlinx.coroutines.runBlocking

/** A check from the command line: plays a live channel for a while and reports what VLC did. */
object PlaybackProbe {
    @JvmStatic
    fun main(args: Array<String>): Unit = runBlocking {
        val login = args.firstOrNull() ?: TwitchApi.topStreams(first = 5).items.first().channel.login
        println("probe: $login")
        val session = StreamSession(login, StreamSessionConfig(adFreeProxies = emptyList()), Http.playback(null, 8)) { state, _ -> println("ad: ${state.statsText}") }
        val variants = session.start()
        println("probe: variants ${variants.map { it.label }} route ${session.route}")
        PlaylistServer.register(session)
        val player = VideoPlayer()
        val started = System.currentTimeMillis()
        player.play(PlaylistServer.masterUrl(session.id, 0), live = true)
        var firstFrame = 0L
        repeat(40) {
            Thread.sleep(500)
            if (firstFrame == 0L && player.frameCount > 0) firstFrame = System.currentTimeMillis() - started
            println("probe: t=${(System.currentTimeMillis() - started) / 1000.0}s frames=${player.frameCount} size=${player.videoWidth}x${player.videoHeight} playing=${player.isPlaying} buffering=${player.isBuffering} time=${player.timeMs}")
        }
        println("probe: first frame after ${firstFrame} ms, ${player.frameCount} frames")
        player.withFrame { println("probe: frame ${it?.width}x${it?.height}") }
        player.release()
        session.close()
        ActivityLog.entries.value.forEach { println("log: ${it.message}") }
        kotlin.system.exitProcess(0)
    }
}
