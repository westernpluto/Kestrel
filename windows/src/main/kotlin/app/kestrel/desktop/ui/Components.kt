package app.kestrel.desktop.ui

import androidx.compose.foundation.ContextMenuArea
import androidx.compose.foundation.ContextMenuItem
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.hoverable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridScope
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.kestrel.core.Category
import app.kestrel.core.Channel
import app.kestrel.core.Format
import app.kestrel.core.LiveStream
import app.kestrel.core.TwitchApi
import app.kestrel.core.Video
import app.kestrel.data.WatchHistory

/** Cards wide enough for a readable thumbnail, as many across as fit. */
val CardColumns = GridCells.Adaptive(290.dp)
val GridPadding = PaddingValues(start = 24.dp, end = 24.dp, top = 8.dp, bottom = 32.dp)

@Composable
fun PageHeader(title: String, back: Boolean = false, trailing: @Composable () -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().padding(start = if (back) 12.dp else 24.dp, end = 24.dp, top = 18.dp, bottom = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (back) {
            IconButton(onClick = { Nav.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
            Spacer(Modifier.width(4.dp))
        }
        Text(title, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
        trailing()
    }
}

@Composable
fun SectionTitle(text: String, modifier: Modifier = Modifier) {
    Text(text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = modifier.padding(top = 12.dp, bottom = 4.dp))
}

fun LazyGridScope.fullWidth(key: Any? = null, content: @Composable () -> Unit) {
    item(key = key, span = { GridItemSpan(maxLineSpan) }) { content() }
}

@Composable
fun Loading(modifier: Modifier = Modifier) {
    Box(modifier.fillMaxWidth().padding(48.dp), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(Modifier.size(32.dp), color = AccentTeal, strokeWidth = 3.dp)
    }
}

@Composable
fun Message(text: String, modifier: Modifier = Modifier, action: String? = null, onAction: () -> Unit = {}) {
    Column(modifier.fillMaxWidth().padding(48.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(text, color = Secondary, style = MaterialTheme.typography.bodyLarge)
        if (action != null) {
            Spacer(Modifier.height(16.dp))
            Button(onClick = onAction) { Text(action) }
        }
    }
}

/** Loads the next page when the grid is scrolled near its end. */
@Composable
fun LoadMoreWhenNearEnd(state: LazyGridState, enabled: Boolean, load: () -> Unit) {
    LaunchedEffect(state, enabled) {
        if (!enabled) return@LaunchedEffect
        snapshotFlow {
            val info = state.layoutInfo
            val last = info.visibleItemsInfo.lastOrNull()?.index ?: 0
            info.totalItemsCount > 0 && last >= info.totalItemsCount - 8
        }.collect { near -> if (near) load() }
    }
}

@Composable
fun Avatar(url: String?, size: Int, modifier: Modifier = Modifier) {
    RemoteImage(url, null, modifier.size(size.dp).clip(CircleShape))
}

@Composable
fun LiveBadge(modifier: Modifier = Modifier) {
    Text(
        "LIVE",
        color = Color.White,
        fontSize = 11.sp,
        fontWeight = FontWeight.Bold,
        modifier = modifier.background(LiveRed, RoundedCornerShape(4.dp)).padding(horizontal = 6.dp, vertical = 2.dp),
    )
}

@Composable
private fun OverlayLabel(text: String, modifier: Modifier = Modifier) {
    Text(
        text,
        color = Color.White,
        fontSize = 12.sp,
        fontWeight = FontWeight.SemiBold,
        modifier = modifier.background(Color.Black.copy(alpha = 0.72f), RoundedCornerShape(4.dp)).padding(horizontal = 6.dp, vertical = 2.dp),
    )
}

/** A card that grows a touch under the pointer. */
@Composable
private fun Hoverable(onClick: () -> Unit, menu: List<ContextMenuItem>, content: @Composable (hovered: Boolean) -> Unit) {
    val interaction = remember { MutableInteractionSource() }
    val hovered by interaction.collectIsHoveredAsState()
    ContextMenuArea(items = { menu }) {
        Box(
            Modifier
                .hoverable(interaction)
                .pointerHoverIcon(PointerIcon.Hand)
                .clickable(interactionSource = interaction, indication = null, onClick = onClick),
        ) { content(hovered) }
    }
}

@Composable
fun StreamCard(stream: LiveStream, showChannel: Boolean = true) {
    Hoverable(
        onClick = { Nav.play(stream) },
        menu = listOf(ContextMenuItem("Open channel") { Nav.openChannel(stream.channel) }),
    ) { hovered ->
        Column(Modifier.padding(6.dp)) {
            Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f).clip(RoundedCornerShape(10.dp))) {
                RemoteImage(
                    TwitchApi.image(stream.previewImageURL, 640, 360),
                    stream.title,
                    Modifier.fillMaxSize().scale(if (hovered) 1.04f else 1f),
                )
                LiveBadge(Modifier.align(Alignment.TopStart).padding(8.dp))
                OverlayLabel("${Format.viewers(stream.viewers)} viewers", Modifier.align(Alignment.BottomStart).padding(8.dp))
                Format.uptime(stream.startedAt)?.let { OverlayLabel(it, Modifier.align(Alignment.BottomEnd).padding(8.dp)) }
            }
            Row(Modifier.padding(top = 10.dp)) {
                if (showChannel) {
                    Avatar(stream.channel.profileImageURL, 36)
                    Spacer(Modifier.width(10.dp))
                }
                Column(Modifier.weight(1f)) {
                    Text(
                        stream.title,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        color = if (hovered) AccentTeal else Color.White,
                        fontSize = 14.sp,
                    )
                    if (showChannel) Text(stream.channel.name, color = Secondary, fontSize = 13.sp, maxLines = 1)
                    stream.category?.let { Text(it.name, color = Tertiary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                }
            }
        }
    }
}

@Composable
fun CategoryCard(category: Category) {
    Hoverable(onClick = { Nav.open(Route.CategoryPage(category)) }, menu = emptyList()) { hovered ->
        Column(Modifier.padding(6.dp)) {
            RemoteImage(
                TwitchApi.image(category.boxArtURL, 285, 380),
                category.name,
                Modifier.fillMaxWidth().aspectRatio(3f / 4f).clip(RoundedCornerShape(10.dp)).scale(if (hovered) 1.03f else 1f),
            )
            Text(
                category.name,
                fontWeight = FontWeight.SemiBold,
                fontSize = 14.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = if (hovered) AccentTeal else Color.White,
                modifier = Modifier.padding(top = 8.dp),
            )
            if (category.viewers > 0) Text("${Format.viewers(category.viewers)} viewers", color = Secondary, fontSize = 13.sp)
        }
    }
}

@Composable
fun VideoCard(video: Video) {
    Hoverable(
        onClick = { Nav.play(video) },
        menu = listOfNotNull(video.owner?.let { owner -> ContextMenuItem("Open channel") { Nav.openChannel(owner) } }),
    ) { hovered ->
        Column(Modifier.padding(6.dp)) {
            Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f).clip(RoundedCornerShape(10.dp))) {
                RemoteImage(TwitchApi.image(video.previewURL, 640, 360), video.title, Modifier.fillMaxSize().scale(if (hovered) 1.04f else 1f))
                OverlayLabel(Format.duration(video.lengthSeconds.toLong()), Modifier.align(Alignment.BottomEnd).padding(8.dp))
                video.createdAt?.let { OverlayLabel(Format.relative(it), Modifier.align(Alignment.BottomStart).padding(8.dp)) }
                WatchHistory.progress(video)?.let { progress ->
                    Box(Modifier.align(Alignment.BottomStart).fillMaxWidth().height(3.dp).background(Color.White.copy(alpha = 0.25f))) {
                        Box(Modifier.fillMaxWidth(progress.toFloat()).height(3.dp).background(AccentTeal))
                    }
                }
            }
            Text(
                video.title,
                fontWeight = FontWeight.SemiBold,
                fontSize = 14.sp,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                color = if (hovered) AccentTeal else Color.White,
                modifier = Modifier.padding(top = 8.dp),
            )
            val details = listOfNotNull(video.owner?.name, video.categoryName, "${Format.viewers(video.viewCount)} views")
            Text(details.joinToString(" · "), color = Secondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** A channel in a list: picture, name, and a line about it. */
@Composable
fun ChannelRow(channel: Channel, subtitle: String?, live: Boolean, onClick: () -> Unit) {
    val interaction = remember { MutableInteractionSource() }
    val hovered by interaction.collectIsHoveredAsState()
    ContextMenuArea(items = {
        listOf(ContextMenuItem("Open channel") { Nav.openChannel(channel) }, ContextMenuItem("Play") { Nav.play(channel) })
    }) {
        Row(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(if (hovered) Surface2 else Color.Transparent)
                .hoverable(interaction)
                .pointerHoverIcon(PointerIcon.Hand)
                .clickable(interactionSource = interaction, indication = null, onClick = onClick)
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box {
                Avatar(channel.profileImageURL, 40)
                if (live) Box(Modifier.align(Alignment.BottomEnd).size(12.dp).background(Color.Black, CircleShape).padding(2.dp).background(LiveRed, CircleShape))
            }
            Column(Modifier.weight(1f)) {
                Text(channel.name, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
                if (!subtitle.isNullOrEmpty()) Text(subtitle, color = Secondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
fun CardGrid(state: LazyGridState = rememberLazyGridState(), content: LazyGridScope.() -> Unit) {
    LazyVerticalGrid(CardColumns, state = state, contentPadding = GridPadding, modifier = Modifier.fillMaxSize(), content = content)
}
