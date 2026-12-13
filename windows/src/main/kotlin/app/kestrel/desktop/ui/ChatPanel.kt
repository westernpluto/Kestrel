package app.kestrel.desktop.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.EmojiEmotions
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import app.kestrel.chat.ChatController
import app.kestrel.chat.ChatFragment
import app.kestrel.chat.ChatMessage
import app.kestrel.chat.NamedEmote
import app.kestrel.data.AppSettings
import app.kestrel.data.TwitchAccount
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val palette = listOf(
    Color(0xFFFF453A), Color(0xFFFF9F0A), Color(0xFFFFD60A), Color(0xFF32D74B),
    Color(0xFF64D2FF), Color(0xFF0A84FF), Color(0xFFBF5AF2), Color(0xFFFF375F),
)
private val chatAccent = Color(0xFF9161FF)
private val timeFormat = SimpleDateFormat("H:mm", Locale.getDefault())

/** A chatter's color, lightened if it's too dark for the dark background. */
fun nameColor(hex: String?, seed: String): Color {
    if (hex != null && hex.startsWith("#") && hex.length == 7) {
        val value = hex.substring(1).toLongOrNull(16)
        if (value != null) {
            var r = ((value shr 16) and 0xFF) / 255f
            var g = ((value shr 8) and 0xFF) / 255f
            var b = (value and 0xFF) / 255f
            val luminance = 0.299f * r + 0.587f * g + 0.114f * b
            if (luminance < 0.45f) {
                val boost = 0.45f - luminance
                r = minOf(1f, r + boost)
                g = minOf(1f, g + boost)
                b = minOf(1f, b + boost)
            }
            return Color(r, g, b)
        }
    }
    var hash = 7
    for (c in seed) hash = hash * 31 + c.code
    return palette[Math.floorMod(hash, palette.size)]
}

private data class Rendered(val text: AnnotatedString, val inline: Map<String, InlineTextContent>, val highlighted: Boolean)

private fun render(message: ChatMessage, chat: ChatController, fontSize: Float, me: String?, timestamps: Boolean): Rendered {
    val inline = HashMap<String, InlineTextContent>()
    fun picture(builder: AnnotatedString.Builder, url: String, height: Float, alternate: String) {
        val id = "img:$height:$url"
        if (!inline.containsKey(id)) {
            val ratio = EmoteAspects.ratio(url)
            inline[id] = InlineTextContent(Placeholder((height * ratio).sp, height.sp, PlaceholderVerticalAlign.Center)) {
                RemoteImage(url, alternate, Modifier.fillMaxSize(), contentScale = ContentScale.Fit, placeholder = Color.Transparent)
            }
        }
        builder.appendInlineContent(id, alternate)
    }
    if (message.kind == ChatMessage.Kind.Notice) {
        return Rendered(AnnotatedString(message.text, SpanStyle(color = Secondary)), emptyMap(), false)
    }
    val text = buildAnnotatedString {
        if (timestamps) withStyle(SpanStyle(color = Tertiary)) { append(timeFormat.format(Date(message.timestamp)) + " ") }
        message.systemText?.let { system ->
            withStyle(SpanStyle(color = chatAccent, fontWeight = FontWeight.Bold)) { append(system) }
            if (message.text.isNotEmpty()) append("\n")
        }
        if (message.systemText != null && message.text.isEmpty()) return@buildAnnotatedString
        for (badge in message.badges) {
            val info = chat.badges[badge] ?: continue
            picture(this, info.imageURL, fontSize + 3f, info.title)
            append(" ")
        }
        val color = nameColor(message.color, message.login)
        withStyle(SpanStyle(color = color, fontWeight = FontWeight.Bold)) { append(message.displayName) }
        if (message.isDeleted) {
            withStyle(SpanStyle(color = Tertiary)) { append(": <message deleted>") }
            return@buildAnnotatedString
        }
        append(if (message.kind == ChatMessage.Kind.Action) " " else ": ")
        val body = if (message.kind == ChatMessage.Kind.Action) SpanStyle(color = color) else SpanStyle(color = Color.White)
        for (fragment in message.fragments(chat.thirdParty)) {
            when (fragment) {
                is ChatFragment.Text -> withStyle(body) { append(fragment.text) }
                is ChatFragment.Emote -> picture(this, fragment.url, fontSize * 1.75f, fragment.name)
            }
        }
    }
    return Rendered(text, inline, message.systemText != null || (me != null && message.mentions(me)))
}

@Composable
fun ChatPanel(chat: ChatController, modifier: Modifier = Modifier) {
    val listState = rememberLazyListState()
    val fontSize = AppSettings.chatFontSize
    val me = TwitchAccount.session?.login
    // Follows new messages while you're at the bottom; scrolled up, it stays put.
    var following by remember { mutableStateOf(true) }
    LaunchedEffect(listState) {
        snapshotFlow { listState.isScrollInProgress to listState.canScrollForward }.collect { (scrolling, more) ->
            if (scrolling) following = !more
        }
    }
    LaunchedEffect(chat.messages.size, following) {
        if (following && chat.messages.isNotEmpty()) listState.scrollToItem(chat.messages.size - 1)
    }
    Column(modifier.background(Surface1)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(if (chat.isReplay) "Chat replay" else "Chat", fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
            val status = chat.status
            if (status is ChatController.Status.Disconnected) Text("Reconnecting…", color = Secondary, fontSize = 12.sp)
            else if (status is ChatController.Status.Connecting) Text("Connecting…", color = Secondary, fontSize = 12.sp)
        }
        chat.roomRules?.let { Text(it, color = Secondary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 14.dp).padding(bottom = 6.dp)) }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            val version = chat.decorationsVersion
            LazyColumn(state = listState, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp), modifier = Modifier.fillMaxSize()) {
                items(chat.messages, key = { it.id }) { message ->
                    val rendered = remember(message, version, fontSize, AppSettings.chatTimestamps) {
                        render(message, chat, fontSize, me, AppSettings.chatTimestamps)
                    }
                    Text(
                        rendered.text,
                        inlineContent = rendered.inline,
                        fontSize = fontSize.sp,
                        lineHeight = (fontSize * 1.45f).sp,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(6.dp))
                            .background(if (rendered.highlighted) chatAccent.copy(alpha = 0.16f) else Color.Transparent)
                            .padding(horizontal = 4.dp, vertical = 3.dp),
                    )
                }
            }
            if (!following) {
                Row(
                    Modifier
                        .align(Alignment.BottomCenter)
                        .padding(10.dp)
                        .clip(RoundedCornerShape(50))
                        .background(Surface3)
                        .clickable { following = true }
                        .pointerHoverIcon(PointerIcon.Hand)
                        .padding(horizontal = 14.dp, vertical = 7.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.Default.ArrowDownward, null, Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Chat paused · back to new messages", fontSize = 13.sp)
                }
            }
        }
        ChatInput(chat)
    }
}

@Composable
private fun ChatInput(chat: ChatController) {
    if (chat.isReplay) return
    if (TwitchAccount.session == null) {
        Text(
            "Sign in to chat",
            color = AccentTeal,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.fillMaxWidth().clickable { SignIn.show = true }.pointerHoverIcon(PointerIcon.Hand).padding(16.dp),
        )
        return
    }
    var field by remember { mutableStateOf(TextFieldValue("")) }
    var picker by remember { mutableStateOf(false) }
    var warning by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(chat.bounced) {
        val bounced = chat.bounced ?: return@LaunchedEffect
        if (field.text.isEmpty()) field = TextFieldValue(bounced.text, TextRange(bounced.text.length))
        warning = bounced.reason
    }
    // The word being typed, for emote and @name suggestions.
    val word by remember { derivedStateOf { field.text.substring(0, field.selection.start.coerceIn(0, field.text.length)).substringAfterLast(' ') } }
    val suggestions: List<NamedEmote> = remember(word, chat.emoteSections) {
        if (word.length >= 2 && !word.startsWith("@")) chat.emoteSuggestions(word, 12) else emptyList()
    }
    val names: List<String> = remember(word) { if (word.startsWith("@") && word.length >= 2) chat.chatterSuggestions(word.drop(1), 8) else emptyList() }

    fun replaceWord(with: String) {
        val cursor = field.selection.start.coerceIn(0, field.text.length)
        val before = field.text.substring(0, cursor).dropLast(word.length)
        val after = field.text.substring(cursor)
        val text = "$before$with " + after.trimStart()
        field = TextFieldValue(text, TextRange(before.length + with.length + 1))
    }

    fun insert(name: String) {
        val cursor = field.selection.start.coerceIn(0, field.text.length)
        val before = field.text.substring(0, cursor)
        val spacer = if (before.isEmpty() || before.endsWith(" ")) "" else " "
        val text = before + spacer + name + " " + field.text.substring(cursor)
        field = TextFieldValue(text, TextRange(before.length + spacer.length + name.length + 1))
    }

    fun send() {
        val text = field.text.trim()
        if (text.isEmpty() || !chat.canSend) return
        chat.send(text)
        field = TextFieldValue("")
        warning = null
    }

    Column(Modifier.fillMaxWidth().padding(10.dp)) {
        warning?.let { Text(it, color = MaterialTheme.colorScheme.error, fontSize = 12.sp, modifier = Modifier.padding(bottom = 6.dp)) }
        if (suggestions.isNotEmpty() || names.isNotEmpty()) {
            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.padding(bottom = 6.dp)) {
                items(suggestions, key = { "e-" + it.name }) { emote ->
                    Row(
                        Modifier.clip(RoundedCornerShape(8.dp)).background(Surface2).clickable { replaceWord(emote.name) }.padding(horizontal = 8.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RemoteImage(emote.url, emote.name, Modifier.size(22.dp), contentScale = ContentScale.Fit, placeholder = Color.Transparent)
                        Spacer(Modifier.width(6.dp))
                        Text(emote.name, fontSize = 12.sp)
                    }
                }
                items(names, key = { "n-$it" }) { name ->
                    Text(
                        "@$name",
                        fontSize = 12.sp,
                        modifier = Modifier.clip(RoundedCornerShape(8.dp)).background(Surface2).clickable { replaceWord("@$name") }.padding(horizontal = 10.dp, vertical = 6.dp),
                    )
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Surface2).padding(start = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(Modifier.weight(1f).padding(vertical = 10.dp)) {
                if (field.text.isEmpty()) {
                    Text(
                        when {
                            !chat.canSend -> "Joining chat…"
                            chat.emoteOnly -> "Emotes only"
                            else -> "Send a message"
                        },
                        color = Tertiary,
                        fontSize = 14.sp,
                    )
                }
                BasicTextField(
                    field,
                    onValueChange = {
                        field = it
                        if (warning != null) warning = null
                    },
                    enabled = chat.canSend,
                    textStyle = TextStyle(color = Color.White, fontSize = 14.sp),
                    cursorBrush = SolidColor(AccentTeal),
                    maxLines = 4,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 20.dp).onFocusChanged { app.kestrel.desktop.TextFocus.active = it.isFocused }.onPreviewKeyEvent { event ->
                        if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                        when {
                            event.key == Key.Enter && !event.isShiftPressed -> {
                                send()
                                true
                            }
                            event.key == Key.Tab && suggestions.isNotEmpty() -> {
                                replaceWord(suggestions.first().name)
                                true
                            }
                            event.key == Key.Tab && names.isNotEmpty() -> {
                                replaceWord("@" + names.first())
                                true
                            }
                            else -> false
                        }
                    },
                )
            }
            Box {
                IconButton(onClick = { picker = !picker }) { Icon(Icons.Default.EmojiEmotions, "Emotes", tint = if (picker) AccentTeal else Secondary) }
                if (picker) {
                    Popup(
                        alignment = Alignment.BottomEnd,
                        offset = androidx.compose.ui.unit.IntOffset(0, -56),
                        onDismissRequest = { picker = false },
                        properties = PopupProperties(focusable = true),
                    ) { EmotePicker(chat) { insert(it.name) } }
                }
            }
            IconButton(onClick = { send() }, enabled = chat.canSend && field.text.isNotBlank()) {
                Icon(Icons.AutoMirrored.Filled.Send, "Send", tint = if (field.text.isNotBlank()) AccentTeal else Tertiary)
            }
        }
    }
}

@Composable
private fun EmotePicker(chat: ChatController, picked: (NamedEmote) -> Unit) {
    var section by remember { mutableStateOf(0) }
    val sections = chat.emoteSections
    Column(Modifier.width(340.dp).height(380.dp).clip(RoundedCornerShape(14.dp)).background(Surface3)) {
        if (sections.isEmpty()) {
            Text("Loading emotes…", color = Secondary, modifier = Modifier.padding(16.dp))
            return@Column
        }
        LazyRow(contentPadding = PaddingValues(8.dp), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            items(sections.size) { i ->
                val s = sections[i]
                Box(
                    Modifier
                        .size(34.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(if (i == section) Surface1 else Color.Transparent)
                        .clickable { section = i },
                    contentAlignment = Alignment.Center,
                ) {
                    val icon = s.icon ?: s.emotes.firstOrNull()?.url
                    if (icon != null) RemoteImage(icon, s.title, Modifier.size(24.dp), contentScale = ContentScale.Fit, placeholder = Color.Transparent)
                    else Text(s.title.take(2), fontSize = 11.sp)
                }
            }
        }
        val current = sections.getOrNull(section) ?: sections.first()
        Text(current.title, color = Secondary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 12.dp))
        LazyVerticalGrid(GridCells.Adaptive(40.dp), contentPadding = PaddingValues(8.dp), modifier = Modifier.fillMaxSize()) {
            items(current.emotes, key = { it.name + it.url }) { emote ->
                Box(Modifier.size(40.dp).clip(RoundedCornerShape(8.dp)).clickable { picked(emote) }.padding(4.dp), contentAlignment = Alignment.Center) {
                    RemoteImage(emote.url, emote.name, Modifier.fillMaxSize(), contentScale = ContentScale.Fit, placeholder = Color.Transparent)
                }
            }
        }
    }
}
