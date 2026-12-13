package app.kestrel.desktop.player

import app.kestrel.core.ActivityLog
import app.kestrel.core.PlaylistSource
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Hands VLC the playlists Kestrel makes (ads taken out, low-latency segments added) from a server
 * on this computer only: `http://127.0.0.1:<port>/s/<source>/master.m3u8`. The video segments
 * themselves come straight from Twitch.
 */
object PlaylistServer {
    private val sources = ConcurrentHashMap<String, PlaylistSource>()

    private val server: HttpServer by lazy {
        HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 16).apply {
            executor = Executors.newCachedThreadPool { r -> Thread(r, "kestrel-playlists").apply { isDaemon = true } }
            createContext("/s/") { exchange -> exchange.use { answer(it) } }
            start()
        }
    }

    val port: Int get() = server.address.port

    fun register(source: PlaylistSource) {
        sources[source.id] = source
    }

    fun remove(id: String) {
        sources.remove(id)
    }

    fun masterUrl(id: String, only: Int?): String = "http://127.0.0.1:$port/s/$id/master.m3u8?v=${only ?: "all"}"

    private fun answer(exchange: HttpExchange) {
        val uri: URI = exchange.requestURI
        // /s/<id>/master.m3u8 or /s/<id>/v/<index>.m3u8
        val parts = uri.path.trim('/').split('/')
        val source = parts.getOrNull(1)?.let { sources[it] }
        if (source == null) {
            exchange.sendResponseHeaders(404, -1)
            return
        }
        val (status, body) = try {
            runBlocking {
                when (parts.getOrNull(2)) {
                    "master.m3u8" -> {
                        val only = uri.query?.split('&')?.firstOrNull { it.startsWith("v=") }?.removePrefix("v=")?.toIntOrNull()
                        200 to source.masterPlaylist(only)
                    }
                    "v" -> source.mediaPlaylist(parts.getOrNull(3)?.removeSuffix(".m3u8")?.toIntOrNull() ?: -1)
                    else -> 404 to ""
                }
            }
        } catch (e: Exception) {
            ActivityLog.add("Playlist request failed: ${e.message ?: e.javaClass.simpleName}")
            502 to ""
        }
        val bytes = body.toByteArray()
        exchange.responseHeaders.add("Content-Type", "application/vnd.apple.mpegurl")
        exchange.responseHeaders.add("Cache-Control", "no-cache")
        if (status != 200) {
            exchange.sendResponseHeaders(status, -1)
            return
        }
        exchange.sendResponseHeaders(200, bytes.size.toLong())
        exchange.responseBody.use { it.write(bytes) }
    }
}
