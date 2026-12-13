package app.kestrel.desktop.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.kestrel.core.Category
import app.kestrel.core.Channel
import app.kestrel.core.LiveStream
import app.kestrel.core.Video
import app.kestrel.desktop.player.PlayerModel

enum class Tab(val title: String) { Following("Following"), Browse("Browse"), Search("Search"), Settings("Settings") }

sealed class Route {
    data class TabRoot(val tab: Tab) : Route()
    data class CategoryPage(val category: Category) : Route()
    data class ChannelPage(val channel: Channel) : Route()
}

/** What's on screen: a tab with pages opened from it, and the player over everything. */
object Nav {
    var tab by mutableStateOf(Tab.Following)
        private set
    val stack = mutableStateListOf<Route>(Route.TabRoot(Tab.Following))
    var player by mutableStateOf<PlayerModel?>(null)
        private set

    /** The window is full screen (the player alone). */
    var fullscreen by mutableStateOf(false)

    val current: Route get() = stack.last()

    fun select(tab: Tab) {
        this.tab = tab
        stack.clear()
        stack.add(Route.TabRoot(tab))
    }

    fun open(route: Route) {
        if (stack.lastOrNull() != route) stack.add(route)
    }

    fun back(): Boolean {
        if (player != null) {
            closePlayer()
            return true
        }
        if (stack.size > 1) {
            stack.removeAt(stack.size - 1)
            return true
        }
        return false
    }

    fun openChannel(channel: Channel) {
        closePlayer()
        open(Route.ChannelPage(channel))
    }

    fun play(stream: LiveStream) = play(PlayerModel.Target.Live(stream.channel, stream))
    fun play(channel: Channel) = play(PlayerModel.Target.Live(channel, null))
    fun play(video: Video) = play(PlayerModel.Target.Vod(video))

    private fun play(target: PlayerModel.Target) {
        player?.close()
        player = PlayerModel(target).also { it.start() }
    }

    fun closePlayer() {
        val current = player ?: return
        player = null
        fullscreen = false
        current.close()
    }
}
