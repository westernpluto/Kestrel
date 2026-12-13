package app.kestrel.desktop.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameMillis
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asComposeImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import app.kestrel.core.Http
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.async
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.Codec
import org.jetbrains.skia.Data
import org.jetbrains.skia.Image as SkiaImage

/** A picture: one frame, or an animation (an emote) with each frame's duration in ms. */
class Picture(val frames: List<ImageBitmap>, val durations: List<Int>) {
    val width: Int get() = frames.first().width
    val height: Int get() = frames.first().height
    val animated: Boolean get() = frames.size > 1
}

/** Pictures from the web (thumbnails, avatars, emotes, badges), kept in memory while they're used a lot. */
@OptIn(DelicateCoroutinesApi::class)
object Pictures {
    private const val MAX_BYTES = 256L * 1024 * 1024
    private val cache = object : LinkedHashMap<String, Picture>(256, 0.75f, true) {}
    private var bytes = 0L
    private val loading = HashMap<String, kotlinx.coroutines.Deferred<Picture?>>()
    private val failed = HashMap<String, Long>()
    private val downloads = Semaphore(10)

    fun cached(url: String): Picture? = synchronized(cache) { cache[url] }

    suspend fun load(url: String): Picture? {
        cached(url)?.let { return it }
        synchronized(cache) {
            failed[url]?.let { if (System.currentTimeMillis() - it < 60_000) return null }
        }
        val job = synchronized(loading) {
            loading.getOrPut(url) {
                GlobalScope.async(Dispatchers.IO) { fetch(url) }
            }
        }
        val picture = try {
            job.await()
        } finally {
            synchronized(loading) { if (loading[url] === job) loading.remove(url) }
        }
        synchronized(cache) {
            if (picture == null) {
                failed[url] = System.currentTimeMillis()
                return null
            }
            if (cache[url] == null) {
                cache[url] = picture
                bytes += size(picture)
                val iterator = cache.entries.iterator()
                while (bytes > MAX_BYTES && iterator.hasNext()) {
                    val oldest = iterator.next()
                    bytes -= size(oldest.value)
                    iterator.remove()
                }
            }
        }
        return picture
    }

    private fun size(picture: Picture): Long = picture.frames.sumOf { it.width.toLong() * it.height * 4 }

    private suspend fun fetch(url: String): Picture? = downloads.withPermit {
        val data = runCatching {
            Http.client.newCall(Http.get(url)).execute().use { response ->
                if (!response.isSuccessful) null else response.body?.bytes()
            }
        }.getOrNull() ?: return@withPermit null
        withContext(Dispatchers.Default) { decode(data) }
    }

    private fun decode(data: ByteArray): Picture? = runCatching {
        val codec = Codec.makeFromData(Data.makeFromBytes(data))
        if (codec.frameCount > 1) {
            val frames = ArrayList<ImageBitmap>(codec.frameCount)
            val durations = ArrayList<Int>(codec.frameCount)
            val infos = codec.framesInfo
            for (i in 0 until minOf(codec.frameCount, 200)) {
                val bitmap = Bitmap()
                bitmap.allocPixels(codec.imageInfo)
                codec.readPixels(bitmap, i)
                bitmap.setImmutable()
                frames.add(bitmap.asComposeImageBitmap())
                durations.add(infos.getOrNull(i)?.duration?.takeIf { it > 10 } ?: 100)
            }
            codec.close()
            Picture(frames, durations)
        } else {
            codec.close()
            Picture(listOf(SkiaImage.makeFromEncoded(data).toComposeImageBitmap()), listOf(0))
        }
    }.getOrNull()
}

/** A picture from `url`, animated when it is; `placeholder` until it's in. */
@Composable
fun RemoteImage(
    url: String?,
    contentDescription: String?,
    modifier: Modifier = Modifier,
    contentScale: ContentScale = ContentScale.Crop,
    placeholder: Color = Surface2,
) {
    val picture by produceState(url?.let { Pictures.cached(it) }, url) {
        if (url != null && value == null) value = Pictures.load(url)
    }
    val current = picture
    if (current == null) {
        Box(modifier.background(placeholder))
        return
    }
    if (!current.animated) {
        Image(current.frames[0], contentDescription, modifier, contentScale = contentScale)
        return
    }
    var index by remember(current) { mutableIntStateOf(0) }
    LaunchedEffect(current) {
        var elapsed = 0L
        var last = withFrameMillis { it }
        while (true) {
            val now = withFrameMillis { it }
            elapsed += now - last
            last = now
            var i = index
            while (elapsed >= current.durations[i]) {
                elapsed -= current.durations[i]
                i = (i + 1) % current.frames.size
            }
            if (i != index) index = i
        }
    }
    Image(current.frames[index], contentDescription, modifier, contentScale = contentScale)
}

/** Remembers which emotes are wider than tall (for inline placement in chat). */
object EmoteAspects {
    private val ratios = HashMap<String, Float>()
    fun ratio(url: String): Float = synchronized(ratios) { ratios[url] } ?: Pictures.cached(url)?.let { it.width.toFloat() / it.height } ?: 1f
    fun learn(url: String, picture: Picture) {
        if (picture.height > 0) synchronized(ratios) { ratios[url] = picture.width.toFloat() / picture.height }
    }
}
