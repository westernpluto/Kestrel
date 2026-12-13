package app.kestrel.desktop.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.Chat
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.Fullscreen
import androidx.compose.material.icons.filled.FullscreenExit
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.onPointerEvent
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.kestrel.core.AdState
import app.kestrel.core.Format
import app.kestrel.data.AppSettings
import app.kestrel.desktop.player.PlayerModel
import app.kestrel.desktop.player.VideoPlayer
import kotlinx.coroutines.delay
import org.jetbrains.skia.Paint
import org.jetbrains.skia.Rect
import org.jetbrains.skia.SamplingMode

@Composable
fun PlayerScreen(model: PlayerModel) {
    Row(Modifier.fillMaxSize().background(Color.Black)) {
        Box(Modifier.weight(1f).fillMaxHeight()) { VideoArea(model) }
        val chat = model.chat
        if (chat != null && AppSettings.chatVisible) {
            ChatDivider()
            ChatPanel(chat, Modifier.width(AppSettings.chatWidth.dp).fillMaxHeight())
        }
    }
}

/** Drag to make the chat wider or narrower. */
@Composable
private fun ChatDivider() {
    val density = LocalDensity.current
    Box(
        Modifier
            .width(5.dp)
            .fillMaxHeight()
            .background(Surface2)
            .pointerHoverIcon(PointerIcon(java.awt.Cursor(java.awt.Cursor.E_RESIZE_CURSOR)))
            .pointerInput(Unit) {
                detectHorizontalDragGestures { _, amount ->
                    val dp = with(density) { amount.toDp().value }
                    AppSettings.chatWidth = (AppSettings.chatWidth - dp).coerceIn(240f, 640f)
                }
            },
    )
}

@Composable
private fun VideoArea(model: PlayerModel) {
    val video = model.video
    var controlsVisible by remember { mutableStateOf(true) }
    var lastMove by remember { mutableStateOf(System.currentTimeMillis()) }
    var menuOpen by remember { mutableStateOf(false) }
    // Controls fade out a few seconds after the pointer stops (while playing).
    LaunchedEffect(lastMove, video.isPlaying, menuOpen) {
        controlsVisible = true
        if (!video.isPlaying || menuOpen) return@LaunchedEffect
        delay(3000)
        controlsVisible = false
    }
    Box(
        Modifier
            .fillMaxSize()
            .onPointerEvent(PointerEventType.Move) { lastMove = System.currentTimeMillis() }
            .pointerHoverIcon(if (controlsVisible) PointerIcon.Default else PointerIcon(emptyCursor))
            .pointerInput(Unit) {
                detectTapGestures(
                    onDoubleTap = { Nav.fullscreen = !Nav.fullscreen },
                    onTap = { video.togglePause() },
                )
            },
    ) {
        VideoSurface(video, Modifier.fillMaxSize())
        when (val phase = model.phase) {
            PlayerModel.Phase.Loading -> Spinner()
            PlayerModel.Phase.Offline -> Centered("${model.target.channel?.name ?: "This channel"} is offline.")
            is PlayerModel.Phase.Failed -> Centered(phase.message, "Try again") { model.retry() }
            PlayerModel.Phase.Playing -> {
                video.error?.let { Centered(it, "Try again") { model.retry() } }
                if (video.error == null && (video.isBuffering || video.frameCount == 0L)) Spinner()
                if (video.ended && !model.isLive) Centered("The end.")
            }
        }
        if (model.adState == AdState.Covering) Centered("Ad break: the stream comes back when it's over.")
        AnimatedVisibility(controlsVisible, enter = fadeIn(), exit = fadeOut(), modifier = Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxSize()) {
                TopBar(model, Modifier.align(Alignment.TopStart))
                BottomBar(model, menuOpen, { menuOpen = it }, Modifier.align(Alignment.BottomStart))
            }
        }
    }
}

private val emptyCursor: java.awt.Cursor by lazy {
    val image = java.awt.image.BufferedImage(1, 1, java.awt.image.BufferedImage.TYPE_INT_ARGB)
    java.awt.Toolkit.getDefaultToolkit().createCustomCursor(image, java.awt.Point(0, 0), "none")
}

@Composable
private fun Spinner() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(Modifier.size(44.dp), color = Color.White, strokeWidth = 3.dp)
    }
}

@Composable
private fun Centered(text: String, action: String? = null, onAction: () -> Unit = {}) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.clip(RoundedCornerShape(14.dp)).background(Color.Black.copy(alpha = 0.7f)).padding(24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Text(text, color = Color.White, fontSize = 16.sp)
            if (action != null) {
                Spacer(Modifier.height(14.dp))
                Button(onClick = onAction) { Text(action) }
            }
        }
    }
}

/** The video, letterboxed, drawn from VLC's newest frame. */
@Composable
fun VideoSurface(video: VideoPlayer, modifier: Modifier) {
    val paint = remember { Paint() }
    val sampling = remember { SamplingMode.LINEAR as SamplingMode }
    Canvas(modifier.background(Color.Black)) {
        video.frameCount // redraws for each new frame
        video.withFrame { image ->
            if (image == null) return@withFrame
            // VLC pads some heights (1080 arrives as 1088 or 1090): show the 16:9 picture.
            var sourceHeight = image.height.toFloat()
            val sixteenNine = image.width * 9f / 16f
            if (sourceHeight > sixteenNine && sourceHeight - sixteenNine <= 16f) sourceHeight = sixteenNine
            val scale = minOf(size.width / image.width, size.height / sourceHeight)
            val w = image.width * scale
            val h = sourceHeight * scale
            val left = (size.width - w) / 2
            val top = (size.height - h) / 2
            drawIntoCanvas { canvas ->
                canvas.nativeCanvas.drawImageRect(
                    image,
                    Rect.makeWH(image.width.toFloat(), sourceHeight),
                    Rect.makeXYWH(left, top, w, h),
                    sampling,
                    paint,
                    true,
                )
            }
        }
    }
}

/** Clicks on the control bars stay there (not a pause or full screen on the video behind). */
private fun Modifier.absorbTaps(): Modifier = pointerInput(Unit) { detectTapGestures(onDoubleTap = {}, onTap = {}) }

private val scrim = Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.75f), Color.Transparent))
private val scrimUp = Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.8f)))

@Composable
private fun TopBar(model: PlayerModel, modifier: Modifier) {
    val channel = model.target.channel
    Row(
        modifier.fillMaxWidth().background(scrim).absorbTaps().padding(horizontal = 8.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = { Nav.closePlayer() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = Color.White) }
        Spacer(Modifier.width(4.dp))
        if (channel != null) {
            Box(Modifier.clickable { Nav.openChannel(channel) }.pointerHoverIcon(PointerIcon.Hand)) {
                Avatar(channel.profileImageURL, 40)
            }
            Spacer(Modifier.width(12.dp))
        }
        Column(Modifier.weight(1f)) {
            val title = when (val target = model.target) {
                is PlayerModel.Target.Live -> model.stream?.title ?: target.liveChannel.name
                is PlayerModel.Target.Vod -> target.video.title
            }
            Text(title, color = Color.White, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            val details = when (val target = model.target) {
                is PlayerModel.Target.Live -> listOfNotNull(
                    channel?.name,
                    model.stream?.category?.name,
                    model.stream?.let { "${Format.viewers(it.viewers)} viewers" },
                    Format.uptime(model.stream?.startedAt),
                )
                is PlayerModel.Target.Vod -> listOfNotNull(channel?.name, target.video.categoryName, target.video.createdAt?.let { Format.relative(it) })
            }
            Text(details.joinToString(" · "), color = Color.White.copy(alpha = 0.75f), fontSize = 13.sp, maxLines = 1)
        }
        if (channel != null) FollowButton(channel)
    }
}

@Composable
private fun BottomBar(model: PlayerModel, menuOpen: Boolean, setMenuOpen: (Boolean) -> Unit, modifier: Modifier) {
    val video = model.video
    Column(modifier.fillMaxWidth().background(scrimUp).absorbTaps().padding(horizontal = 12.dp).padding(top = 24.dp, bottom = 6.dp)) {
        if (!model.isLive && video.lengthMs > 0) SeekBar(video)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
            IconButton(onClick = { video.togglePause() }) {
                Icon(if (video.isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow, if (video.isPlaying) "Pause" else "Play", tint = Color.White)
            }
            if (!model.isLive) {
                IconButton(onClick = { model.skip(-10) }) { Icon(Icons.Default.Replay10, "Back 10 seconds", tint = Color.White) }
                IconButton(onClick = { model.skip(10) }) { Icon(Icons.Default.Forward10, "Forward 10 seconds", tint = Color.White) }
            }
            VolumeControl(model)
            Spacer(Modifier.width(8.dp))
            if (model.isLive) {
                Row(
                    Modifier.clip(RoundedCornerShape(4.dp)).clickable { model.goLive() }.pointerHoverIcon(PointerIcon.Hand).padding(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Box(Modifier.size(8.dp).background(LiveRed, RoundedCornerShape(50)))
                    Spacer(Modifier.width(6.dp))
                    Text("LIVE", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                }
            } else {
                Text(
                    "${Format.duration(video.timeMs / 1000)} / ${Format.duration(video.lengthMs / 1000)}",
                    color = Color.White,
                    fontSize = 13.sp,
                )
            }
            Spacer(Modifier.weight(1f))
            if (model.adState != AdState.None) Text(adText(model.adState), color = Color.White.copy(alpha = 0.75f), fontSize = 12.sp)
            Box {
                IconButton(onClick = { setMenuOpen(true) }) { Icon(Icons.Default.Settings, "Quality", tint = Color.White) }
                DropdownMenu(menuOpen, onDismissRequest = { setMenuOpen(false) }) {
                    Text("Quality", color = Secondary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp))
                    model.qualities.forEach { quality ->
                        DropdownMenuItem(
                            text = { Text(quality.label, fontWeight = if (quality.index == model.selectedQuality) FontWeight.Bold else FontWeight.Normal) },
                            onClick = {
                                model.selectQuality(quality.index)
                                setMenuOpen(false)
                            },
                            trailingIcon = { if (quality.index == model.selectedQuality) Text("✓", color = AccentTeal) },
                        )
                    }
                }
            }
            if (model.chat != null) {
                IconButton(onClick = { AppSettings.chatVisible = !AppSettings.chatVisible }) {
                    Icon(if (AppSettings.chatVisible) Icons.Default.Chat else Icons.Outlined.ChatBubbleOutline, "Chat", tint = Color.White)
                }
            }
            IconButton(onClick = { Nav.fullscreen = !Nav.fullscreen }) {
                Icon(if (Nav.fullscreen) Icons.Default.FullscreenExit else Icons.Default.Fullscreen, "Full screen", tint = Color.White)
            }
        }
    }
}

private fun adText(state: AdState): String = when (state) {
    AdState.None -> ""
    AdState.Skipped -> "Ad skipped"
    AdState.Searching -> "Ad break: finding an ad-free copy…"
    is AdState.Replaced -> "Ad break: ad-free copy"
    AdState.Covering -> "Ad break: hidden"
}

@Composable
private fun VolumeControl(model: PlayerModel) {
    val video = model.video
    IconButton(onClick = { model.toggleMute() }) {
        Icon(
            if (video.muted || video.volume == 0) Icons.AutoMirrored.Filled.VolumeOff else Icons.AutoMirrored.Filled.VolumeUp,
            if (video.muted) "Unmute" else "Mute",
            tint = Color.White,
        )
    }
    Slider(
        value = if (video.muted) 0f else video.volume.toFloat(),
        onValueChange = { model.setVolume(it.toInt()) },
        valueRange = 0f..100f,
        colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Color.White, inactiveTrackColor = Color.White.copy(alpha = 0.3f)),
        modifier = Modifier.width(110.dp),
    )
}

@Composable
private fun SeekBar(video: VideoPlayer) {
    var dragging by remember { mutableStateOf(false) }
    var dragValue by remember { mutableFloatStateOf(0f) }
    val length = video.lengthMs.toFloat().coerceAtLeast(1f)
    Slider(
        value = if (dragging) dragValue else video.timeMs.toFloat().coerceIn(0f, length),
        onValueChange = {
            dragging = true
            dragValue = it
        },
        onValueChangeFinished = {
            video.seek(dragValue.toLong())
            dragging = false
        },
        valueRange = 0f..length,
        colors = SliderDefaults.colors(thumbColor = AccentTeal, activeTrackColor = AccentTeal, inactiveTrackColor = Color.White.copy(alpha = 0.3f)),
        modifier = Modifier.fillMaxWidth().height(24.dp),
    )
}
