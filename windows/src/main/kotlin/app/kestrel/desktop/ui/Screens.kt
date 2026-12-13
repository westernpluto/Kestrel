package app.kestrel.desktop.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.FavoriteBorder
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SecondaryTabRow
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.kestrel.core.Category
import app.kestrel.core.Channel
import app.kestrel.core.ChannelPage
import app.kestrel.core.ChannelSearchResult
import app.kestrel.core.Format
import app.kestrel.core.LiveStream
import app.kestrel.core.TwitchApi
import app.kestrel.core.Video
import app.kestrel.data.FavoritesStore
import app.kestrel.data.FollowingStore
import app.kestrel.data.SearchHistory
import app.kestrel.data.TwitchAccount
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// MARK: Following

@Composable
fun FollowingScreen() {
    val scope = rememberCoroutineScope()
    LaunchedEffect(TwitchAccount.session?.login) { FollowingStore.refreshIfStale() }
    // Fresh every couple of minutes while it's on screen.
    LaunchedEffect(Unit) {
        while (true) {
            delay(120_000)
            FollowingStore.refresh()
        }
    }
    Column(Modifier.fillMaxSize()) {
        PageHeader("Following") {
            IconButton(onClick = { scope.launch { FollowingStore.refresh(force = true) } }) { Icon(Icons.Default.Refresh, "Refresh") }
        }
        val signedOut = TwitchAccount.session == null
        when {
            signedOut && FavoritesStore.channels.isEmpty() -> Message(
                "Sign in with Twitch to see the channels you follow, or heart channels to keep them here.",
                action = "Sign in",
            ) { SignIn.show = true }
            !FollowingStore.loaded && FollowingStore.isLoading -> Loading()
            else -> CardGrid {
                FollowingStore.error?.let { fullWidth { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(6.dp)) } }
                if (FollowingStore.live.isEmpty() && FollowingStore.loaded) {
                    fullWidth { Text("Nobody you follow is live right now.", color = Secondary, modifier = Modifier.padding(6.dp)) }
                } else {
                    fullWidth { SectionTitle("Live · ${FollowingStore.live.size}", Modifier.padding(start = 6.dp)) }
                    items(FollowingStore.live, key = { "live-" + it.channel.id }) { StreamCard(it) }
                }
                if (FollowingStore.offline.isNotEmpty()) {
                    fullWidth { SectionTitle("Offline", Modifier.padding(start = 6.dp, top = 16.dp)) }
                    items(FollowingStore.offline, key = { "off-" + it.channel.id }) { item ->
                        ChannelRow(
                            item.channel,
                            item.lastLive?.let { "Live ${Format.relative(it)}" },
                            live = false,
                        ) { Nav.openChannel(item.channel) }
                    }
                }
            }
        }
    }
}

private val MaterialTheme = androidx.compose.material3.MaterialTheme

// MARK: Browse

@Composable
fun BrowseScreen() {
    var tab by rememberSaveable { mutableStateOf(0) }
    Column(Modifier.fillMaxSize()) {
        PageHeader("Browse")
        SecondaryTabRow(selectedTabIndex = tab, containerColor = Color.Transparent, modifier = Modifier.padding(horizontal = 24.dp).widthIn(max = 360.dp)) {
            Tab(tab == 0, onClick = { tab = 0 }, text = { Text("Live channels") })
            Tab(tab == 1, onClick = { tab = 1 }, text = { Text("Categories") })
        }
        Spacer(Modifier.height(8.dp))
        if (tab == 0) TopStreams() else TopCategories()
    }
}

/** A list that loads page by page as it's scrolled. */
private class Paged<T>(private val loader: suspend (String?) -> app.kestrel.core.Page<T>) {
    val items = mutableStateListOf<T>()
    var loading by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    var done by mutableStateOf(false)
    private var cursor: String? = null

    suspend fun next() {
        if (loading || done) return
        loading = true
        try {
            val page = loader(cursor)
            val seen = items.toHashSet()
            items.addAll(page.items.filter { it !in seen })
            cursor = page.cursor
            done = !page.hasNextPage || page.cursor == null || page.items.isEmpty()
            error = null
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            error = e.message ?: "Couldn't load."
        } finally {
            loading = false
        }
    }

    suspend fun reload() {
        items.clear()
        cursor = null
        done = false
        next()
    }
}

@Composable
private fun TopStreams() {
    val paged = remember { Paged { after -> TwitchApi.topStreams(after) } }
    val scope = rememberCoroutineScope()
    val state = rememberLazyGridState()
    LaunchedEffect(paged) { if (paged.items.isEmpty()) paged.next() }
    LoadMoreWhenNearEnd(state, !paged.done) { scope.launch { paged.next() } }
    CardGrid(state) {
        items(paged.items, key = { it.channel.id }) { StreamCard(it) }
        footer(paged) { scope.launch { paged.reload() } }
    }
}

private fun <T> androidx.compose.foundation.lazy.grid.LazyGridScope.footer(paged: Paged<T>, retry: () -> Unit) {
    fullWidth {
        when {
            paged.error != null -> Message(paged.error ?: "", action = "Try again", onAction = retry)
            paged.loading -> Loading()
            paged.done && paged.items.isEmpty() -> Message("Nothing here.")
        }
    }
}

@Composable
private fun TopCategories() {
    val paged = remember { Paged { after -> TwitchApi.topCategories(after) } }
    val scope = rememberCoroutineScope()
    val state = rememberLazyGridState()
    LaunchedEffect(paged) { if (paged.items.isEmpty()) paged.next() }
    LoadMoreWhenNearEnd(state, !paged.done) { scope.launch { paged.next() } }
    LazyVerticalGrid(GridCells.Adaptive(170.dp), state = state, contentPadding = GridPadding, modifier = Modifier.fillMaxSize()) {
        items(paged.items, key = { it.id }) { CategoryCard(it) }
        footer(paged) { scope.launch { paged.reload() } }
    }
}

@Composable
fun CategoryScreen(category: Category) {
    val paged = remember(category.id) { Paged { after -> TwitchApi.categoryStreams(category.id, after) } }
    val scope = rememberCoroutineScope()
    val state = rememberLazyGridState()
    LaunchedEffect(paged) { if (paged.items.isEmpty()) paged.next() }
    LoadMoreWhenNearEnd(state, !paged.done) { scope.launch { paged.next() } }
    Column(Modifier.fillMaxSize()) {
        PageHeader(category.name, back = true)
        CardGrid(state) {
            items(paged.items, key = { it.channel.id }) { StreamCard(it) }
            footer(paged) { scope.launch { paged.reload() } }
        }
    }
}

// MARK: Search

@Composable
fun SearchScreen() {
    var query by rememberSaveable { mutableStateOf("") }
    var channels by remember { mutableStateOf<List<ChannelSearchResult>>(emptyList()) }
    var categories by remember { mutableStateOf<List<Category>>(emptyList()) }
    var searching by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    // As you type, a moment after the last key.
    LaunchedEffect(query) {
        val text = query.trim()
        if (text.length < 2) {
            channels = emptyList()
            categories = emptyList()
            return@LaunchedEffect
        }
        delay(300)
        searching = true
        try {
            channels = runCatching { TwitchApi.searchChannels(text) }.getOrDefault(emptyList())
            categories = runCatching { TwitchApi.searchCategories(text, 12) }.getOrDefault(emptyList())
        } finally {
            searching = false
        }
    }
    Column(Modifier.fillMaxSize()) {
        PageHeader("Search")
        OutlinedTextField(
            query,
            onValueChange = { query = it },
            placeholder = { Text("Channels and categories") },
            leadingIcon = { Icon(Icons.Default.Search, null) },
            trailingIcon = { if (query.isNotEmpty()) IconButton(onClick = { query = "" }) { Icon(Icons.Default.Close, "Clear") } },
            singleLine = true,
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { SearchHistory.remember(query) }),
            shape = RoundedCornerShape(12.dp),
            colors = OutlinedTextFieldDefaults.colors(unfocusedContainerColor = Surface2, focusedContainerColor = Surface2),
            modifier = Modifier.padding(horizontal = 24.dp).widthIn(max = 640.dp).fillMaxWidth().focusRequester(focus).onFocusChanged { app.kestrel.desktop.TextFocus.active = it.isFocused },
        )
        Spacer(Modifier.height(8.dp))
        LazyVerticalGrid(GridCells.Adaptive(320.dp), contentPadding = GridPadding, modifier = Modifier.fillMaxSize()) {
            if (query.trim().length < 2) {
                if (SearchHistory.entries.isNotEmpty()) {
                    fullWidth { SectionTitle("Recent searches", Modifier.padding(start = 6.dp)) }
                    items(SearchHistory.entries.toList(), key = { "h-$it" }) { entry ->
                        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(horizontal = 6.dp)) {
                            TextButton(onClick = { query = entry }, modifier = Modifier.weight(1f)) {
                                Icon(Icons.Default.History, null, tint = Secondary, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(8.dp))
                                Text(entry, color = Color.White, modifier = Modifier.weight(1f))
                            }
                            IconButton(onClick = { SearchHistory.forget(entry) }) { Icon(Icons.Default.Close, "Forget", tint = Tertiary) }
                        }
                    }
                }
                return@LazyVerticalGrid
            }
            if (searching && channels.isEmpty()) fullWidth { Loading() }
            if (channels.isNotEmpty()) {
                fullWidth { SectionTitle("Channels", Modifier.padding(start = 6.dp)) }
                items(channels, key = { "c-" + it.channel.id }) { result ->
                    val subtitle = when {
                        result.liveViewers != null -> "Live · ${Format.viewers(result.liveViewers ?: 0)} viewers"
                        result.followers != null -> "${Format.viewers(result.followers ?: 0)} followers"
                        else -> null
                    }
                    ChannelRow(result.channel, subtitle, live = result.liveViewers != null) {
                        SearchHistory.remember(query)
                        Nav.openChannel(result.channel)
                    }
                }
            }
            if (categories.isNotEmpty()) {
                fullWidth { SectionTitle("Categories", Modifier.padding(start = 6.dp, top = 12.dp)) }
                fullWidth {
                    LazyRowOfCategories(categories) { SearchHistory.remember(query) }
                }
            }
            if (!searching && channels.isEmpty() && categories.isEmpty()) fullWidth { Message("No results.") }
        }
    }
}

@Composable
private fun LazyRowOfCategories(categories: List<Category>, opened: () -> Unit) {
    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        items(categories.size) { i ->
            Box(Modifier.width(150.dp)) { CategoryCard(categories[i]) }
        }
    }
}

// MARK: Channel

@Composable
fun ChannelScreen(channel: Channel) {
    var page by remember(channel.login) { mutableStateOf<ChannelPage?>(null) }
    var problem by remember(channel.login) { mutableStateOf<String?>(null) }
    val videos = remember(channel.login) { Paged<Video> { after -> TwitchApi.videos(channel.login, after) } }
    val scope = rememberCoroutineScope()
    val state = rememberLazyGridState()
    LaunchedEffect(channel.login) {
        try {
            page = TwitchApi.channelPage(channel.login)
            if (page == null) problem = "This channel doesn't exist."
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            problem = e.message
        }
        videos.next()
    }
    LoadMoreWhenNearEnd(state, !videos.done) { scope.launch { videos.next() } }
    val shown = page?.channel ?: channel
    Column(Modifier.fillMaxSize()) {
        PageHeader(shown.name, back = true) { FollowButton(shown) }
        CardGrid(state) {
            fullWidth { ChannelHeader(shown, page, problem) }
            page?.stream?.let { stream -> fullWidth { LiveNow(stream) } }
            fullWidth { SectionTitle("Videos", Modifier.padding(start = 6.dp, top = 8.dp)) }
            items(videos.items, key = { it.id }) { VideoCard(it) }
            footer(videos) { scope.launch { videos.reload() } }
        }
    }
}

@Composable
private fun ChannelHeader(channel: Channel, page: ChannelPage?, problem: String?) {
    Column(Modifier.padding(6.dp)) {
        page?.bannerURL?.let { banner ->
            RemoteImage(banner, null, Modifier.fillMaxWidth().aspectRatio(6f).clip(RoundedCornerShape(12.dp)), contentScale = ContentScale.Crop)
            Spacer(Modifier.height(16.dp))
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Avatar(channel.profileImageURL, 72)
            Spacer(Modifier.width(16.dp))
            Column(Modifier.weight(1f)) {
                Text(channel.name, fontSize = 22.sp, fontWeight = FontWeight.Bold)
                val details = listOfNotNull(
                    page?.followers?.let { "${Format.viewers(it)} followers" },
                    if (page != null && page.stream == null) page.lastBroadcast?.let { "Last live ${Format.relative(it)}" } else null,
                )
                if (details.isNotEmpty()) Text(details.joinToString(" · "), color = Secondary)
            }
        }
        page?.description?.takeIf { it.isNotBlank() }?.let {
            Text(it, color = Secondary, modifier = Modifier.padding(top = 12.dp).widthIn(max = 900.dp))
        }
        problem?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(top = 12.dp)) }
    }
}

@Composable
private fun LiveNow(stream: LiveStream) {
    Row(
        Modifier.padding(6.dp).fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Surface2).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        RemoteImage(TwitchApi.image(stream.previewImageURL, 320, 180), null, Modifier.width(220.dp).aspectRatio(16f / 9f).clip(RoundedCornerShape(8.dp)))
        Spacer(Modifier.width(16.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                LiveBadge()
                Spacer(Modifier.width(8.dp))
                Text("${Format.viewers(stream.viewers)} viewers", color = Secondary)
            }
            Text(stream.title, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 6.dp))
            stream.category?.let { Text(it.name, color = Secondary) }
        }
        Spacer(Modifier.width(16.dp))
        Button(onClick = { Nav.play(stream) }) {
            Icon(Icons.Default.PlayArrow, null)
            Spacer(Modifier.width(6.dp))
            Text("Watch")
        }
    }
}

@Composable
fun FollowButton(channel: Channel) {
    val scope = rememberCoroutineScope()
    val signedIn = TwitchAccount.session != null
    val followed = if (signedIn) FollowingStore.isFollowed(channel) || FavoritesStore.contains(channel) else FavoritesStore.contains(channel)
    FilledTonalButton(onClick = {
        if (!signedIn) {
            FavoritesStore.toggle(channel)
            scope.launch { FollowingStore.refresh(force = true) }
        } else if (FavoritesStore.contains(channel) && !FollowingStore.isFollowed(channel)) {
            FavoritesStore.toggle(channel)
        } else {
            scope.launch { FollowingStore.setFollowed(channel, !followed) }
        }
    }) {
        Icon(if (followed) Icons.Default.Favorite else Icons.Default.FavoriteBorder, null, tint = if (followed) LiveRed else Color.White, modifier = Modifier.size(18.dp))
        Spacer(Modifier.width(6.dp))
        Text(if (followed) "Following" else "Follow")
    }
}
