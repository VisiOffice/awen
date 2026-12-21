package app.visioffice.awen.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.rememberTransformableState
import androidx.compose.foundation.gestures.transformable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Forward
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import app.visioffice.awen.data.*
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenAgentCyan
import app.visioffice.awen.ui.theme.AwenBgSidebar
import app.visioffice.awen.ui.theme.AwenBgSurface
import app.visioffice.awen.ui.theme.AwenGreen
import coil.compose.AsyncImage
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val quickReactions = listOf("👍", "❤️", "😂", "🔥", "👀", "🎉")

fun formatShortTime(unixSeconds: Long): String {
    if (unixSeconds <= 0L) return ""
    val fmt = SimpleDateFormat("MMM d, h:mm a", Locale.getDefault())
    return fmt.format(Date(unixSeconds * 1000L))
}

@Composable
fun PresenceAvatar(
    actor: Actor?,
    fallbackLabel: String,
    isOnline: Boolean,
    size: Dp = 32.dp,
    showPresenceDot: Boolean = true,
) {
    Box(modifier = Modifier.size(size)) {
        val initials = (actor?.displayName ?: fallbackLabel)
            .trim()
            .take(1)
            .uppercase()
            .ifEmpty { "?" }

        if (!actor?.avatarUrl.isNullOrBlank()) {
            AsyncImage(
                model = actor?.avatarUrl,
                contentDescription = actor?.displayName ?: fallbackLabel,
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .fillMaxSize()
                    .clip(CircleShape)
                    .background(AwenBgSurface),
            )
        } else {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .clip(CircleShape)
                    .background(if (actor?.isAgent == true) AwenAgentCyan.copy(alpha = 0.22f) else AwenAccent.copy(alpha = 0.28f)),
                contentAlignment = Alignment.Center,
            ) {
                if (actor?.isAgent == true) {
                    Icon(
                        Icons.Default.SmartToy,
                        contentDescription = null,
                        tint = AwenAgentCyan,
                        modifier = Modifier.size(size * 0.56f),
                    )
                } else {
                    Text(
                        text = initials,
                        fontWeight = FontWeight.Bold,
                        fontSize = (size.value * 0.42f).sp,
                        color = Color.White,
                    )
                }
            }
        }

        if (showPresenceDot) {
            Box(
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .size(10.dp)
                    .clip(CircleShape)
                    .background(if (isOnline) AwenGreen else Color(0xFF6B7280))
                    .border(1.5.dp, AwenBgSidebar, CircleShape),
            )
        }
    }
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalLayoutApi::class)
@Composable
fun MessageCard(
    msg: Message,
    author: Actor?,
    isOnline: Boolean,
    isHighlighted: Boolean,
    isPinned: Boolean,
    isBookmarked: Boolean,
    reactions: List<Reaction>,
    actorsById: Map<String, Actor>,
    onOpenThread: () -> Unit,
    onOpenActions: () -> Unit,
    onToggleReaction: (String) -> Unit,
    onImageClick: (Attachment) -> Unit,
    onDismissUnfurls: () -> Unit,
    onInspectAgent: ((Actor) -> Unit)? = null,
) {
    val grouped = reactions.groupBy { it.emoji }
    val bgColor = if (isHighlighted) AwenAccent.copy(alpha = 0.22f) else Color.Transparent
    val borderMod = if (isHighlighted) {
        Modifier.border(1.dp, AwenAccent, RoundedCornerShape(10.dp))
    } else {
        Modifier
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(bgColor)
            .then(borderMod)
            .combinedClickable(
                onClick = onOpenThread,
                onLongClick = onOpenActions,
            )
            .padding(horizontal = 8.dp, vertical = 7.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Box(
                modifier = Modifier.clickable(enabled = author?.isAgent == true && onInspectAgent != null) {
                    if (author != null && author.isAgent) onInspectAgent?.invoke(author)
                },
            ) {
                PresenceAvatar(
                    actor = author,
                    fallbackLabel = msg.authorId,
                    isOnline = isOnline,
                    size = 34.dp,
                )
            }

            Column(modifier = Modifier.weight(1f)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = author?.displayName ?: msg.authorId,
                        fontWeight = FontWeight.Bold,
                        fontSize = 14.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier
                            .weight(1f, fill = false)
                            .clickable(enabled = author?.isAgent == true && onInspectAgent != null) {
                                if (author != null && author.isAgent) onInspectAgent?.invoke(author)
                            },
                    )
                    if (!author?.statusEmoji.isNullOrBlank()) {
                        Text(author!!.statusEmoji!!, fontSize = 13.sp)
                    }
                    if (author?.isAgent == true) {
                        AgentAIBadge()
                    }
                    if (msg.proactive) {
                        ProactiveMessageBadge()
                    }
                    if (msg.createdAt > 0L) {
                        Text(
                            formatShortTime(msg.createdAt),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f),
                            maxLines = 1,
                        )
                    }
                    if (msg.editedAt != null && msg.editedAt > 0L) {
                        Text(
                            "(edited)",
                            style = MaterialTheme.typography.labelSmall,
                            fontStyle = FontStyle.Italic,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.45f),
                            maxLines = 1,
                        )
                    }
                }

                msg.approval?.let { approval ->
                    MessageApprovalAttribution(
                        approval = approval,
                        actorsById = actorsById,
                        modifier = Modifier.padding(top = 2.dp),
                    )
                }

                msg.externalThread?.let { ext ->
                    ExternalThreadBadge(
                        externalThread = ext,
                        modifier = Modifier.padding(top = 4.dp),
                    )
                }

                // Status badges (pinned / bookmarked / thread broadcast)
                if (isPinned || isBookmarked || msg.alsoSendToChannel) {
                    Row(
                        modifier = Modifier.padding(top = 2.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (msg.alsoSendToChannel) {
                            Text(
                                "Also sent to channel",
                                style = MaterialTheme.typography.labelSmall,
                                color = AwenAccent,
                                fontWeight = FontWeight.Medium,
                            )
                        }
                        if (isPinned) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                                Icon(Icons.Default.PushPin, contentDescription = null, modifier = Modifier.size(11.dp), tint = Color(0xFFF59E0B))
                                Text("Pinned", style = MaterialTheme.typography.labelSmall, color = Color(0xFFF59E0B))
                            }
                        }
                        if (isBookmarked) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                                Icon(Icons.Default.Bookmark, contentDescription = null, modifier = Modifier.size(11.dp), tint = AwenAccent)
                                Text("Saved", style = MaterialTheme.typography.labelSmall, color = AwenAccent)
                            }
                        }
                    }
                }

                if (msg.body.isNotBlank()) {
                    Text(
                        msg.body,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(top = 3.dp),
                    )
                }

                // Attachments
                msg.attachments.forEach { att ->
                    if (att.isImage && !att.downloadUrl.isNullOrBlank()) {
                        AsyncImage(
                            model = att.downloadUrl,
                            contentDescription = att.filename,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier
                                .padding(top = 6.dp)
                                .fillMaxWidth()
                                .heightIn(max = 220.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .clickable { onImageClick(att) },
                        )
                    } else {
                        Surface(
                            modifier = Modifier.padding(top = 6.dp),
                            shape = RoundedCornerShape(8.dp),
                            color = AwenBgSurface,
                            border = BorderStroke(1.dp, MaterialTheme.colorScheme.onSurface.copy(alpha = 0.1f)),
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                Icon(Icons.Default.AttachFile, contentDescription = null, modifier = Modifier.size(15.dp), tint = AwenAccent)
                                Text(att.filename, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }

                // Link Unfurl cards
                if (msg.unfurls.isNotEmpty()) {
                    Column(
                        modifier = Modifier.padding(top = 6.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        msg.unfurls.forEachIndexed { idx, unfurl ->
                            LinkUnfurlCard(
                                unfurl = unfurl,
                                showDismiss = idx == 0,
                                onDismiss = onDismissUnfurls,
                            )
                        }
                    }
                }

                // Reactions
                if (grouped.isNotEmpty()) {
                    FlowRow(
                        modifier = Modifier.padding(top = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        grouped.forEach { (emoji, list) ->
                            AssistChip(
                                onClick = { onToggleReaction(emoji) },
                                label = { Text("$emoji ${list.size}", fontSize = 12.sp) },
                            )
                        }
                    }
                }

                // Thread summary bar
                if (msg.replyCount > 0) {
                    Surface(
                        modifier = Modifier
                            .padding(top = 6.dp)
                            .clip(RoundedCornerShape(8.dp))
                            .clickable(onClick = onOpenThread),
                        shape = RoundedCornerShape(8.dp),
                        color = AwenAccent.copy(alpha = 0.12f),
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Icon(Icons.Default.Forum, contentDescription = null, modifier = Modifier.size(14.dp), tint = AwenAccent)
                            Text(
                                text = "${msg.replyCount} ${if (msg.replyCount == 1) "reply" else "replies"}",
                                style = MaterialTheme.typography.labelMedium,
                                color = AwenAccent,
                                fontWeight = FontWeight.SemiBold,
                            )
                            val names = msg.threadParticipantIds
                                .mapNotNull { actorsById[it]?.displayName?.substringBefore(" ") }
                                .distinct()
                                .take(3)
                            if (names.isNotEmpty()) {
                                Text(
                                    text = "· ${names.joinToString(", ")}",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if ((msg.lastReplyAt ?: 0L) > 0L) {
                                Text(
                                    text = "· ${formatShortTime(msg.lastReplyAt!!)}",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f),
                                    maxLines = 1,
                                )
                            }
                        }
                    }
                }
            }

            IconButton(
                onClick = onOpenActions,
                modifier = Modifier.size(26.dp),
            ) {
                Icon(
                    Icons.Default.MoreVert,
                    contentDescription = "Message actions",
                    modifier = Modifier.size(16.dp),
                    tint = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                )
            }
        }
    }
}

@Composable
fun LinkUnfurlCard(
    unfurl: LinkUnfurl,
    showDismiss: Boolean,
    onDismiss: () -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(8.dp),
        color = AwenBgSurface,
        border = BorderStroke(1.dp, AwenAccent.copy(alpha = 0.35f)),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Link, contentDescription = null, modifier = Modifier.size(13.dp), tint = AwenAccent)
                Spacer(Modifier.width(4.dp))
                Text(
                    text = unfurl.siteName?.takeIf { it.isNotBlank() } ?: unfurl.url,
                    style = MaterialTheme.typography.labelSmall,
                    color = AwenAccent,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (showDismiss) {
                    IconButton(onClick = onDismiss, modifier = Modifier.size(22.dp)) {
                        Icon(
                            Icons.Default.Close,
                            contentDescription = "Dismiss link preview",
                            modifier = Modifier.size(14.dp),
                            tint = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                        )
                    }
                }
            }
            unfurl.title?.takeIf { it.isNotBlank() }?.let { title ->
                Text(
                    text = title,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            unfurl.description?.takeIf { it.isNotBlank() }?.let { description ->
                Text(
                    text = description,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.72f),
                    maxLines = 3,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (!unfurl.imageUrl.isNullOrBlank()) {
                AsyncImage(
                    model = unfurl.imageUrl,
                    contentDescription = unfurl.title ?: unfurl.url,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .padding(top = 4.dp)
                        .fillMaxWidth()
                        .heightIn(max = 150.dp)
                        .clip(RoundedCornerShape(6.dp)),
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MessageActionsSheet(
    message: Message,
    isMine: Boolean,
    isPinned: Boolean,
    isBookmarked: Boolean,
    onDismiss: () -> Unit,
    onReact: (String) -> Unit,
    onReplyInThread: () -> Unit,
    onQuoteReply: () -> Unit,
    onTogglePin: () -> Unit,
    onToggleBookmark: () -> Unit,
    onForward: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            // Quick reactions row
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = 8.dp),
                horizontalArrangement = Arrangement.SpaceEvenly,
            ) {
                quickReactions.forEach { emoji ->
                    FilledTonalIconButton(
                        onClick = {
                            onReact(emoji)
                            onDismiss()
                        },
                    ) {
                        Text(emoji, fontSize = 18.sp)
                    }
                }
            }
            HorizontalDivider()

            ActionSheetRow(
                icon = { Icon(Icons.AutoMirrored.Filled.Reply, contentDescription = null) },
                label = "Reply in Thread",
                onClick = {
                    onDismiss()
                    onReplyInThread()
                },
            )
            ActionSheetRow(
                icon = { Icon(Icons.Default.FormatQuote, contentDescription = null) },
                label = "Quote Reply",
                onClick = {
                    onDismiss()
                    onQuoteReply()
                },
            )
            ActionSheetRow(
                icon = { Icon(Icons.Default.PushPin, contentDescription = null) },
                label = if (isPinned) "Unpin Message" else "Pin Message",
                onClick = {
                    onDismiss()
                    onTogglePin()
                },
            )
            ActionSheetRow(
                icon = { Icon(if (isBookmarked) Icons.Default.Bookmark else Icons.Default.BookmarkBorder, contentDescription = null) },
                label = if (isBookmarked) "Remove from Later" else "Save for Later",
                onClick = {
                    onDismiss()
                    onToggleBookmark()
                },
            )
            ActionSheetRow(
                icon = { Icon(Icons.AutoMirrored.Filled.Forward, contentDescription = null) },
                label = "Forward to Channel…",
                onClick = {
                    onDismiss()
                    onForward()
                },
            )
            if (isMine) {
                HorizontalDivider()
                ActionSheetRow(
                    icon = { Icon(Icons.Default.Edit, contentDescription = null) },
                    label = "Edit Message",
                    onClick = {
                        onDismiss()
                        onEdit()
                    },
                )
                ActionSheetRow(
                    icon = { Icon(Icons.Default.Delete, contentDescription = null, tint = MaterialTheme.colorScheme.error) },
                    label = "Delete Message",
                    textColor = MaterialTheme.colorScheme.error,
                    onClick = {
                        onDismiss()
                        onDelete()
                    },
                )
            }
        }
    }
}

@Composable
private fun ActionSheetRow(
    icon: @Composable () -> Unit,
    label: String,
    textColor: Color = MaterialTheme.colorScheme.onSurface,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        icon()
        Text(label, style = MaterialTheme.typography.bodyLarge, color = textColor)
    }
}

@Composable
fun ImageLightboxDialog(
    attachment: Attachment,
    onDismiss: () -> Unit,
) {
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    val transformState = rememberTransformableState { zoomChange, panChange, _ ->
        val nextScale = (scale * zoomChange).coerceIn(1f, 5f)
        scale = nextScale
        offset = if (nextScale > 1f) offset + panChange else Offset.Zero
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = 0.94f)),
        ) {
            AsyncImage(
                model = attachment.downloadUrl,
                contentDescription = attachment.filename,
                contentScale = ContentScale.Fit,
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer(
                        scaleX = scale,
                        scaleY = scale,
                        translationX = offset.x,
                        translationY = offset.y,
                    )
                    .transformable(state = transformState),
            )
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.TopCenter)
                    .background(Color.Black.copy(alpha = 0.55f))
                    .padding(horizontal = 14.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    attachment.filename,
                    color = Color.White,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                IconButton(onClick = onDismiss) {
                    Icon(Icons.Default.Close, contentDescription = "Close lightbox", tint = Color.White)
                }
            }
        }
    }
}

@Composable
fun ForwardMessageDialog(
    message: Message,
    channels: List<Channel>,
    onDismiss: () -> Unit,
    onForward: (targetChannelId: String, note: String) -> Unit,
) {
    var selectedChannelId by remember { mutableStateOf(channels.firstOrNull { it.id != message.channelId }?.id ?: channels.firstOrNull()?.id.orEmpty()) }
    var note by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Forward Message") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = AwenBgSurface,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        text = message.body.ifBlank { "(Attachment)" },
                        style = MaterialTheme.typography.bodySmall,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(10.dp),
                    )
                }
                OutlinedTextField(
                    value = note,
                    onValueChange = { note = it },
                    label = { Text("Optional note") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Text("Select destination", style = MaterialTheme.typography.labelMedium)
                LazyColumn(modifier = Modifier.heightIn(max = 200.dp)) {
                    items(channels, key = { it.id }) { ch ->
                        val selected = ch.id == selectedChannelId
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(8.dp))
                                .background(if (selected) AwenAccent.copy(alpha = 0.18f) else Color.Transparent)
                                .clickable { selectedChannelId = ch.id }
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                if (ch.isDM) Icons.Default.ChatBubbleOutline else if (ch.isPrivate) Icons.Default.Lock else Icons.Default.Tag,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                            Text(ch.name, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (selected) {
                                Icon(Icons.Default.Check, contentDescription = null, tint = AwenAccent, modifier = Modifier.size(16.dp))
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = selectedChannelId.isNotBlank(),
                onClick = { onForward(selectedChannelId, note) },
            ) { Text("Forward") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Composable
fun EditMessageDialog(
    message: Message,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var body by remember(message.id) { mutableStateOf(message.body) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Edit Message") },
        text = {
            OutlinedTextField(
                value = body,
                onValueChange = { body = it },
                label = { Text("Message") },
                modifier = Modifier.fillMaxWidth(),
                maxLines = 6,
            )
        },
        confirmButton = {
            Button(
                enabled = body.isNotBlank(),
                onClick = { onSave(body.trim()) },
            ) { Text("Save") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Composable
fun ExternalThreadBadge(
    externalThread: ExternalThread,
    modifier: Modifier = Modifier,
) {
    val uriHandler = LocalUriHandler.current
    val stateColor = when (externalThread.state) {
        "waiting" -> Color(0xFFF59E0B)
        "active" -> Color(0xFF22C55E)
        else -> Color(0xFF94A3B8)
    }
    Surface(
        shape = RoundedCornerShape(99.dp),
        color = stateColor.copy(alpha = 0.14f),
        border = BorderStroke(1.dp, stateColor.copy(alpha = 0.35f)),
        modifier = modifier,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(
                modifier = Modifier
                    .size(6.dp)
                    .clip(CircleShape)
                    .background(stateColor),
            )
            Text(
                text = buildString {
                    append(externalThread.stateDisplayLabel)
                    if (externalThread.label.isNotBlank()) {
                        append(" · ")
                        append(externalThread.label)
                    }
                },
                style = MaterialTheme.typography.labelSmall,
                color = stateColor,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            val safeUrl = externalThread.safeUrl
            if (safeUrl != null) {
                Icon(
                    imageVector = Icons.Default.OpenInNew,
                    contentDescription = "Open external thread",
                    tint = stateColor,
                    modifier = Modifier
                        .size(12.dp)
                        .clickable { runCatching { uriHandler.openUri(safeUrl) } },
                )
            }
        }
    }
}

@Composable
fun ExternalThreadBanner(
    externalThread: ExternalThread,
    isInternalNote: Boolean,
    modifier: Modifier = Modifier,
) {
    val uriHandler = LocalUriHandler.current
    val amber = Color(0xFFF59E0B)
    val sky = Color(0xFF38BDF8)
    val slate = Color(0xFF94A3B8)
    val (bg, border, iconTint) = when {
        isInternalNote -> Triple(amber.copy(alpha = 0.14f), amber.copy(alpha = 0.42f), amber)
        externalThread.state == "waiting" -> Triple(amber.copy(alpha = 0.09f), amber.copy(alpha = 0.3f), amber)
        externalThread.state == "resolved" -> Triple(slate.copy(alpha = 0.12f), slate.copy(alpha = 0.3f), slate)
        else -> Triple(sky.copy(alpha = 0.1f), sky.copy(alpha = 0.28f), sky)
    }
    val text = when {
        isInternalNote -> "Internal note — visible only to your team, not sent to visitor"
        externalThread.state == "resolved" -> "Resolved ${externalThread.label} — replying will reopen and message externally"
        else -> "External ${externalThread.label} — replies are sent to the visitor"
    }
    Surface(
        shape = RoundedCornerShape(8.dp),
        color = bg,
        border = BorderStroke(1.dp, border),
        modifier = modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 7.dp),
            horizontalArrangement = Arrangement.spacedBy(7.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                imageVector = if (isInternalNote) Icons.Default.Lock else Icons.Default.Public,
                contentDescription = null,
                tint = iconTint,
                modifier = Modifier.size(14.dp),
            )
            Text(
                text = text,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.weight(1f),
            )
            val safeUrl = externalThread.safeUrl
            if (!isInternalNote && safeUrl != null) {
                Text(
                    text = "Open",
                    style = MaterialTheme.typography.labelSmall,
                    color = AwenAccent,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.clickable { runCatching { uriHandler.openUri(safeUrl) } },
                )
            }
        }
    }
}

@Composable
fun InternalNoteBadge(modifier: Modifier = Modifier) {
    val amber = Color(0xFFF59E0B)
    Surface(
        shape = RoundedCornerShape(99.dp),
        color = amber.copy(alpha = 0.15f),
        border = BorderStroke(1.dp, amber.copy(alpha = 0.35f)),
        modifier = modifier,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                imageVector = Icons.Default.Lock,
                contentDescription = null,
                tint = amber,
                modifier = Modifier.size(10.dp),
            )
            Text(
                text = "Internal note — not sent to visitor",
                style = MaterialTheme.typography.labelSmall,
                color = amber,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
            )
        }
    }
}
