package app.kestrel.desktop.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.kestrel.core.ActivityLog
import org.jetbrains.skia.ColorAlphaType
import org.jetbrains.skia.ColorType
import org.jetbrains.skia.Image
import org.jetbrains.skia.ImageInfo
import uk.co.caprica.vlcj.factory.MediaPlayerFactory
import uk.co.caprica.vlcj.player.base.MediaPlayer
import uk.co.caprica.vlcj.player.base.MediaPlayerEventAdapter
import uk.co.caprica.vlcj.player.embedded.EmbeddedMediaPlayer
import uk.co.caprica.vlcj.player.embedded.videosurface.callback.BufferFormat
import uk.co.caprica.vlcj.player.embedded.videosurface.callback.BufferFormatCallback
import uk.co.caprica.vlcj.player.embedded.videosurface.callback.RenderCallback
import uk.co.caprica.vlcj.player.embedded.videosurface.callback.format.RV32BufferFormat
import java.nio.ByteBuffer
import javax.swing.SwingUtilities

/**
 * A libVLC player whose frames Compose draws (so the controls and chat can sit over the video).
 * VLC decodes (in hardware where it can) and hands each frame over as BGRA; it's kept as a Skia
 * image for the next redraw.
 */
class VideoPlayer {
    var isPlaying by mutableStateOf(false)
        private set
    var isBuffering by mutableStateOf(true)
        private set
    var ended by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
        private set

    /** Playback position and length (ms; length 0 while unknown or live). */
    var timeMs by mutableStateOf(0L)
        private set
    var lengthMs by mutableStateOf(0L)
        private set

    /** Bumped for each new frame (what the video view redraws for). */
    var frameCount by mutableStateOf(0L)
        private set
    var videoWidth by mutableStateOf(0)
        private set
    var videoHeight by mutableStateOf(0)
        private set

    var volume by mutableStateOf(100)
        private set
    var muted by mutableStateOf(false)
        private set

    private val lock = Any()
    private var frame: Image? = null
    private var pixels = ByteArray(0)
    private var info: ImageInfo? = null
    private var released = false

    private val player: EmbeddedMediaPlayer = Vlc.factory.mediaPlayers().newEmbeddedMediaPlayer()

    init {
        player.videoSurface().set(Vlc.factory.videoSurfaces().newVideoSurface(Formats(), Frames(), true))
        player.events().addMediaPlayerEventListener(Events())
    }

    /** Draws the newest frame (on the UI thread, inside a draw pass). */
    fun <T> withFrame(block: (Image?) -> T): T = synchronized(lock) { block(frame) }

    fun play(url: String, startSeconds: Double = 0.0, live: Boolean) {
        ended = false
        error = null
        isBuffering = true
        val options = mutableListOf(":network-caching=${if (live) 1200 else 2500}")
        if (startSeconds > 0) options.add(":start-time=$startSeconds")
        player.media().play(url, *options.toTypedArray())
        player.audio().setVolume(volume)
        player.audio().isMute = muted
    }

    fun pause() = player.controls().setPause(true)
    fun resume() = player.controls().setPause(false)
    fun togglePause() = if (isPlaying) pause() else resume()

    fun seek(ms: Long) {
        timeMs = ms.coerceAtLeast(0)
        player.controls().setTime(ms.coerceAtLeast(0))
    }

    fun stop() {
        player.controls().stop()
        isPlaying = false
    }

    fun changeVolume(value: Int) {
        volume = value.coerceIn(0, 200)
        player.audio().setVolume(volume)
        if (volume > 0 && muted) changeMuted(false)
    }

    fun changeMuted(value: Boolean) {
        muted = value
        player.audio().isMute = value
    }

    fun setRate(rate: Float) {
        player.controls().setRate(rate)
    }

    fun release() {
        if (released) return
        released = true
        runCatching { player.controls().stop() }
        runCatching { player.release() }
        synchronized(lock) {
            frame?.close()
            frame = null
        }
    }

    private fun ui(block: () -> Unit) = SwingUtilities.invokeLater { if (!released) block() }

    private inner class Formats : BufferFormatCallback {
        override fun getBufferFormat(sourceWidth: Int, sourceHeight: Int): BufferFormat {
            synchronized(lock) {
                info = ImageInfo(sourceWidth, sourceHeight, ColorType.BGRA_8888, ColorAlphaType.OPAQUE)
                pixels = ByteArray(sourceWidth * sourceHeight * 4)
            }
            ui {
                videoWidth = sourceWidth
                videoHeight = sourceHeight
            }
            return RV32BufferFormat(sourceWidth, sourceHeight)
        }

        override fun allocatedBuffers(buffers: Array<out ByteBuffer>) {}
    }

    private inner class Frames : RenderCallback {
        override fun display(mediaPlayer: MediaPlayer, nativeBuffers: Array<out ByteBuffer>, bufferFormat: BufferFormat) {
            val buffer = nativeBuffers.firstOrNull() ?: return
            val imageInfo = info ?: return
            val bytes = pixels
            if (bytes.size != bufferFormat.width * bufferFormat.height * 4) return
            buffer.rewind()
            buffer.get(bytes, 0, minOf(bytes.size, buffer.remaining()))
            val image = Image.makeRaster(imageInfo, bytes, bufferFormat.width * 4)
            synchronized(lock) {
                frame?.close()
                frame = image
            }
            ui { frameCount++ }
        }
    }

    private inner class Events : MediaPlayerEventAdapter() {
        override fun playing(mediaPlayer: MediaPlayer) = ui {
            isPlaying = true
            isBuffering = false
        }

        override fun paused(mediaPlayer: MediaPlayer) = ui { isPlaying = false }
        override fun stopped(mediaPlayer: MediaPlayer) = ui { isPlaying = false }

        override fun buffering(mediaPlayer: MediaPlayer, newCache: Float) = ui { isBuffering = newCache < 100f }

        override fun timeChanged(mediaPlayer: MediaPlayer, newTime: Long) = ui {
            timeMs = newTime
            if (isBuffering) isBuffering = false
        }

        override fun lengthChanged(mediaPlayer: MediaPlayer, newLength: Long) = ui { lengthMs = newLength }

        override fun finished(mediaPlayer: MediaPlayer) = ui {
            isPlaying = false
            ended = true
        }

        override fun error(mediaPlayer: MediaPlayer) = ui {
            isPlaying = false
            error = "The video couldn't be played."
            ActivityLog.add("VLC couldn't play the stream")
        }
    }
}

/** libVLC, loaded once: the copy that ships with Kestrel, else a VLC installed on this computer. */
object Vlc {
    val factory: MediaPlayerFactory by lazy {
        VlcLibrary.load()
        MediaPlayerFactory(
            "--quiet",
            "--no-video-title-show",
            "--no-snapshot-preview",
            "--no-osd",
            "--no-stats",
            // How far behind live VLC starts and stays (its default is 15 s).
            "--adaptive-livedelay=4000",
            "--adaptive-maxbuffer=30000",
            *VlcLibrary.extraArgs.toTypedArray(),
        )
    }
}
