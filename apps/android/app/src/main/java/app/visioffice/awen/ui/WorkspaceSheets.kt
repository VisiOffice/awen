package app.visioffice.awen.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import app.visioffice.awen.data.*
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenBgSurface
import app.visioffice.awen.ui.theme.AwenGreen
import coil.compose.AsyncImage
import io.livekit.android.renderer.TextureViewRenderer
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChannelDetailsSheet(
    channel: Channel,
    state: AwenUiState,
    onDismiss: () -> Unit,
    onJumpToMessage: (channelId: String, seq: Long, messageId: String) -> Unit,
    onUnpin: (String) -> Unit,
    onAddMember: (String) -> Unit,
    onRemoveMember: (String) -> Unit,
    onImageClick: (Attachment) -> Unit,
    onInspectAgent: ((Actor) -> Unit)? = null,
) {
    var tab by remember { mutableIntStateOf(0) }
    var showAddMember by remember { mutableStateOf(false) }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 340.dp, max = 560.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Text(
                text = if (channel.isDM) channel.name else "#${channel.name}",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
            )
            if (channel.topic.isNotBlank()) {
                Text(
                    channel.topic,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                    modifier = Modifier.padding(top = 2.dp, bottom = 8.dp),
                )
            } else {
                Spacer(Modifier.height(8.dp))
            }

            TabRow(selectedTabIndex = tab) {
                Tab(selected = tab == 0, onClick = { tab = 0 }, text = { Text("Pins (${state.channelPins.size})") })
                Tab(selected = tab == 1, onClick = { tab = 1 }, text = { Text("Members (${state.channelMembers.size})") })
                Tab(selected = tab == 2, onClick = { tab = 2 }, text = { Text("Files (${state.channelFiles.size})") })
            }

            Spacer(Modifier.height(10.dp))

            when (tab) {
                0 -> {
                    if (state.channelPins.isEmpty()) {
                        EmptySheetPlaceholder("No pinned messages in this channel yet.")
                    } else {
                        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(state.channelPins, key = { it.messageId }) { pin ->
                                val author = state.actorsById[pin.message.authorId]
                                Surface(
                                    shape = RoundedCornerShape(8.dp),
                                    color = AwenBgSurface,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable {
                                            onDismiss()
                                            onJumpToMessage(pin.channelId, pin.message.seq, pin.messageId)
                                        },
                                ) {
                                    Row(
                                        modifier = Modifier.padding(10.dp),
                                        verticalAlignment = Alignment.Top,
                                    ) {
                                        Column(modifier = Modifier.weight(1f)) {
                                            Text(
                                                author?.displayName ?: pin.message.authorId,
                                                fontWeight = FontWeight.SemiBold,
                                                style = MaterialTheme.typography.labelMedium,
                                            )
                                            Text(
                                                pin.message.body.ifBlank { "(Attachment)" },
                                                style = MaterialTheme.typography.bodySmall,
                                                maxLines = 3,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        IconButton(onClick = { onUnpin(pin.messageId) }, modifier = Modifier.size(28.dp)) {
                                            Icon(Icons.Default.Close, contentDescription = "Unpin", modifier = Modifier.size(16.dp))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                1 -> {
                    Column(modifier = Modifier.fillMaxWidth()) {
                        if (!channel.isDM) {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp),
                                horizontalArrangement = Arrangement.End,
                            ) {
                                FilledTonalButton(onClick = { showAddMember = !showAddMember }) {
                                    Icon(Icons.Default.PersonAdd, contentDescription = null, modifier = Modifier.size(16.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text(if (showAddMember) "Done" else "Add Member")
                                }
                            }
                        }
                        if (showAddMember) {
                            val memberIds = state.channelMembers.map { it.actor.id }.toSet()
                            val candidates = state.actors.filter { !it.isRevoked && it.id !in memberIds }
                            if (candidates.isEmpty()) {
                                Text(
                                    "All workspace members are already in this channel.",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                    modifier = Modifier.padding(bottom = 8.dp),
                                )
                            } else {
                                LazyColumn(
                                    modifier = Modifier.heightIn(max = 180.dp).padding(bottom = 8.dp),
                                    verticalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    items(candidates, key = { it.id }) { actor ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clip(RoundedCornerShape(8.dp))
                                                .background(AwenBgSurface)
                                                .clickable { onAddMember(actor.id) }
                                                .padding(horizontal = 10.dp, vertical = 8.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            PresenceAvatar(actor, actor.displayName, actor.id in state.onlineActorIds, size = 28.dp)
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text(actor.displayName, style = MaterialTheme.typography.bodyMedium)
                                                Text("@${actor.handle}", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f))
                                            }
                                            Icon(Icons.Default.Add, contentDescription = "Add", tint = AwenAccent)
                                        }
                                    }
                                }
                                HorizontalDivider(modifier = Modifier.padding(bottom = 8.dp))
                            }
                        }

                        if (state.channelMembers.isEmpty()) {
                            EmptySheetPlaceholder("No members listed.")
                        } else {
                            val memberPairs = state.channelMembers.map { info ->
                                info to (state.actorsById[info.actor.id] ?: info.actor)
                            }
                            val humanMembers = memberPairs.filter { !it.second.isAgent }
                            val agentMembers = memberPairs.filter { it.second.isAgent }
                            LazyColumn(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                if (humanMembers.isNotEmpty()) {
                                    item(key = "hdr_people") {
                                        Text(
                                            "PEOPLE (${humanMembers.size})",
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                                            modifier = Modifier.padding(top = 2.dp, bottom = 2.dp),
                                        )
                                    }
                                    items(humanMembers, key = { it.second.id }) { (_, actor) ->
                                        val isOnline = actor.id in state.onlineActorIds
                                        Row(
                                            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            PresenceAvatar(actor, actor.displayName, isOnline, size = 32.dp)
                                            Column(modifier = Modifier.weight(1f)) {
                                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                                    Text(
                                                        actor.displayName,
                                                        fontWeight = FontWeight.Medium,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                        modifier = Modifier.weight(1f, fill = false),
                                                    )
                                                    if (!actor.statusEmoji.isNullOrBlank()) {
                                                        Text(actor.statusEmoji!!, fontSize = 13.sp)
                                                    }
                                                }
                                                val subtitle = buildString {
                                                    append("@${actor.handle}")
                                                    if (!actor.statusText.isNullOrBlank()) append(" · ${actor.statusText}")
                                                }
                                                Text(
                                                    subtitle,
                                                    style = MaterialTheme.typography.labelSmall,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            if (!channel.isDM && actor.id != state.me?.id) {
                                                IconButton(onClick = { onRemoveMember(actor.id) }, modifier = Modifier.size(28.dp)) {
                                                    Icon(
                                                        Icons.Default.Delete,
                                                        contentDescription = "Remove member",
                                                        modifier = Modifier.size(16.dp),
                                                        tint = MaterialTheme.colorScheme.error,
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                                if (agentMembers.isNotEmpty()) {
                                    item(key = "hdr_agents") {
                                        Text(
                                            "AGENTS (${agentMembers.size})",
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                                            modifier = Modifier.padding(top = 8.dp, bottom = 2.dp),
                                        )
                                    }
                                    items(agentMembers, key = { "ag_${it.second.id}" }) { (_, actor) ->
                                        val isPaused = state.agentState.isAgentPaused(actor.id)
                                        val isWorking = state.agentState.isAgentWorking(actor.id)
                                        val roleSummary = getAgentRoleSummary(state.agentState.profilesById[actor.id])
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clip(RoundedCornerShape(8.dp))
                                                .clickable(enabled = onInspectAgent != null) {
                                                    onDismiss()
                                                    onInspectAgent?.invoke(actor)
                                                }
                                                .padding(vertical = 4.dp, horizontal = 2.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            PresenceAvatar(actor, actor.displayName, isOnline = isWorking, size = 32.dp, showPresenceDot = false)
                                            Column(modifier = Modifier.weight(1f)) {
                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                                ) {
                                                    Text(
                                                        actor.displayName,
                                                        fontWeight = FontWeight.Medium,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                        modifier = Modifier.weight(1f, fill = false),
                                                    )
                                                    AgentAIBadge()
                                                    if (isPaused) AgentPausedBadge()
                                                    else if (isWorking) AgentWorkingBadge()
                                                }
                                                val subtitle = buildString {
                                                    append("@${actor.handle}")
                                                    if (roleSummary.isNotEmpty()) append(" · $roleSummary")
                                                }
                                                Text(
                                                    subtitle,
                                                    style = MaterialTheme.typography.labelSmall,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            if (!channel.isDM) {
                                                IconButton(onClick = { onRemoveMember(actor.id) }, modifier = Modifier.size(28.dp)) {
                                                    Icon(
                                                        Icons.Default.Delete,
                                                        contentDescription = "Remove agent",
                                                        modifier = Modifier.size(16.dp),
                                                        tint = MaterialTheme.colorScheme.error,
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                else -> {
                    if (state.channelFiles.isEmpty()) {
                        EmptySheetPlaceholder("No shared files in this channel yet.")
                    } else {
                        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(state.channelFiles, key = { it.id }) { att ->
                                Surface(
                                    shape = RoundedCornerShape(8.dp),
                                    color = AwenBgSurface,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable {
                                            if (att.isImage && !att.downloadUrl.isNullOrBlank()) {
                                                onImageClick(att)
                                            }
                                        },
                                ) {
                                    Row(
                                        modifier = Modifier.padding(10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                                    ) {
                                        if (att.isImage && !att.downloadUrl.isNullOrBlank()) {
                                            AsyncImage(
                                                model = att.downloadUrl,
                                                contentDescription = att.filename,
                                                contentScale = ContentScale.Crop,
                                                modifier = Modifier.size(44.dp).clip(RoundedCornerShape(6.dp)),
                                            )
                                        } else {
                                            Icon(Icons.Default.AttachFile, contentDescription = null, tint = AwenAccent)
                                        }
                                        Column(modifier = Modifier.weight(1f)) {
                                            Text(att.filename, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                            Text(
                                                "${att.mimeType} · ${(att.byteSize / 1024L).coerceAtLeast(1L)} KB",
                                                style = MaterialTheme.typography.labelSmall,
                                                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ThreadsSheet(
    threads: List<ThreadSummary>,
    actorsById: Map<String, Actor>,
    onDismiss: () -> Unit,
    onSelectThread: (ThreadSummary) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 280.dp, max = 560.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Text("Threads", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(10.dp))
            if (threads.isEmpty()) {
                EmptySheetPlaceholder("No active threads yet.")
            } else {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(threads, key = { it.root.id }) { item ->
                        val author = actorsById[item.root.authorId]
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = AwenBgSurface,
                            border = if (item.unread) BorderStroke(1.dp, AwenAccent) else null,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    onDismiss()
                                    onSelectThread(item)
                                },
                        ) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        if (item.channelKind == "dm" || item.channelKind == "group_dm") item.channelName else "#${item.channelName}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = AwenAccent,
                                        fontWeight = FontWeight.SemiBold,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Text(
                                        "${item.root.replyCount} replies",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                    )
                                }
                                Text(
                                    "${author?.displayName ?: item.root.authorId}: ${item.root.body}",
                                    style = MaterialTheme.typography.bodyMedium,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                item.recentReplies.lastOrNull()?.let { latest ->
                                    val repAuthor = actorsById[latest.authorId]
                                    Text(
                                        "Latest · ${repAuthor?.displayName ?: latest.authorId}: ${latest.body}",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ActivitySheet(
    items: List<ActivityItem>,
    actorsById: Map<String, Actor>,
    onDismiss: () -> Unit,
    onJumpToMessage: (channelId: String, seq: Long, messageId: String) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 280.dp, max = 560.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Text("Activity", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(10.dp))
            if (items.isEmpty()) {
                EmptySheetPlaceholder("No recent mentions or reactions.")
            } else {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(items, key = { it.id }) { item ->
                        val actor = actorsById[item.actorId]
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = AwenBgSurface,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    onDismiss()
                                    onJumpToMessage(item.channelId, item.message.seq, item.message.id)
                                },
                        ) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    val actionLabel = if (item.kind == "reaction") {
                                        "${actor?.displayName ?: item.actorId} reacted ${item.emoji.orEmpty()}"
                                    } else {
                                        "${actor?.displayName ?: item.actorId} mentioned you"
                                    }
                                    Text(actionLabel, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                                    Text(
                                        if (item.channelKind == "dm" || item.channelKind == "group_dm") item.channelName else "#${item.channelName}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = AwenAccent,
                                    )
                                }
                                Text(
                                    item.message.body.ifBlank { "(Attachment)" },
                                    style = MaterialTheme.typography.bodySmall,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LaterSheet(
    bookmarks: List<BookmarkItem>,
    actorsById: Map<String, Actor>,
    onDismiss: () -> Unit,
    onJumpToMessage: (channelId: String, seq: Long, messageId: String) -> Unit,
    onRemoveBookmark: (String) -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 280.dp, max = 560.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Text("Saved for Later", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(10.dp))
            if (bookmarks.isEmpty()) {
                EmptySheetPlaceholder("Long-press any message to save it for later.")
            } else {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(bookmarks, key = { it.messageId }) { item ->
                        val author = actorsById[item.message.authorId]
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = AwenBgSurface,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    onDismiss()
                                    onJumpToMessage(item.channelId, item.message.seq, item.messageId)
                                },
                        ) {
                            Row(modifier = Modifier.padding(12.dp), verticalAlignment = Alignment.Top) {
                                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                    Text(
                                        "${author?.displayName ?: item.message.authorId} · ${if (item.channelKind == "dm" || item.channelKind == "group_dm") item.channelName else "#${item.channelName}"}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = AwenAccent,
                                    )
                                    Text(
                                        item.message.body.ifBlank { "(Attachment)" },
                                        style = MaterialTheme.typography.bodyMedium,
                                        maxLines = 3,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                IconButton(onClick = { onRemoveBookmark(item.messageId) }, modifier = Modifier.size(28.dp)) {
                                    Icon(Icons.Default.Close, contentDescription = "Remove bookmark", modifier = Modifier.size(16.dp))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
fun GroupDmPickerDialog(
    actors: List<Actor>,
    myActorId: String?,
    onlineActorIds: Set<String>,
    onDismiss: () -> Unit,
    onCreateDm: (List<String>) -> Unit,
) {
    val eligible = remember(actors, myActorId) {
        actors.filter { !it.isRevoked && it.id != myActorId }
    }
    var selectedIds by remember { mutableStateOf<Set<String>>(emptySet()) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("New Direct or Group Message") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    "Select one or more workspace members",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                )
                LazyColumn(modifier = Modifier.heightIn(max = 280.dp)) {
                    items(eligible, key = { it.id }) { actor ->
                        val checked = actor.id in selectedIds
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(8.dp))
                                .clickable {
                                    selectedIds = if (checked) selectedIds - actor.id else selectedIds + actor.id
                                }
                                .padding(horizontal = 6.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Checkbox(
                                checked = checked,
                                onCheckedChange = { isChecked ->
                                    selectedIds = if (isChecked) selectedIds + actor.id else selectedIds - actor.id
                                },
                            )
                            PresenceAvatar(actor, actor.displayName, actor.id in onlineActorIds, size = 28.dp)
                            Column(modifier = Modifier.weight(1f)) {
                                Text(actor.displayName, style = MaterialTheme.typography.bodyMedium)
                                Text("@${actor.handle}", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f))
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = selectedIds.isNotEmpty(),
                onClick = { onCreateDm(selectedIds.toList()) },
            ) {
                Text(if (selectedIds.size > 1) "Start Group DM (${selectedIds.size})" else "Start DM")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun StatusAndDndDialog(
    me: Actor?,
    dndUntil: Long,
    onDismiss: () -> Unit,
    onSaveStatus: (text: String, emoji: String) -> Unit,
    onClearStatus: () -> Unit,
    onSetDnd: (minutes: Int) -> Unit,
) {
    val presets = listOf("💬", "🎯", "📅", "🌴", "🎧", "☕", "🚀", "🤒")
    var emoji by remember(me) { mutableStateOf(me?.statusEmoji.orEmpty()) }
    var text by remember(me) { mutableStateOf(me?.statusText.orEmpty()) }
    val isDndActive = dndUntil > System.currentTimeMillis() / 1000L

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Status & Do Not Disturb") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("Quick Emoji", style = MaterialTheme.typography.labelMedium)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    presets.forEach { preset ->
                        FilterChip(
                            selected = emoji == preset,
                            onClick = { emoji = if (emoji == preset) "" else preset },
                            label = { Text(preset) },
                        )
                    }
                }
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it },
                    label = { Text("What's your status?") },
                    placeholder = { Text("In a meeting, Deep focus…") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                HorizontalDivider()
                Text(
                    if (isDndActive) "Do Not Disturb active until ${formatShortTime(dndUntil)}" else "Do Not Disturb",
                    style = MaterialTheme.typography.labelMedium,
                    color = if (isDndActive) Color(0xFFF59E0B) else MaterialTheme.colorScheme.onSurface,
                )
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    AssistChip(onClick = { onSetDnd(30) }, label = { Text("30m") })
                    AssistChip(onClick = { onSetDnd(60) }, label = { Text("1h") })
                    AssistChip(onClick = { onSetDnd(120) }, label = { Text("2h") })
                    AssistChip(onClick = { onSetDnd(0) }, label = { Text("Off") })
                }
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    onSaveStatus(text, emoji)
                    onDismiss()
                },
            ) { Text("Save") }
        },
        dismissButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                TextButton(
                    onClick = {
                        onClearStatus()
                        onDismiss()
                    },
                ) { Text("Clear") }
                TextButton(onClick = onDismiss) { Text("Close") }
            }
        },
    )
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun RemindersAndScheduledSheet(
    reminders: List<Reminder>,
    scheduledMessages: List<ScheduledMessage>,
    channels: List<Channel>,
    activeChannelId: String?,
    onDismiss: () -> Unit,
    onCreateReminder: (channelId: String, text: String, remindAt: Long) -> Unit,
    onDeleteReminder: (String) -> Unit,
    onCancelScheduled: (String) -> Unit,
) {
    var tab by remember { mutableIntStateOf(0) }
    var reminderText by remember { mutableStateOf("") }
    var delayMinutes by remember { mutableIntStateOf(30) }
    val channelMap = remember(channels) { channels.associateBy { it.id } }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 340.dp, max = 560.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Text("Reminders & Scheduled", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(8.dp))
            TabRow(selectedTabIndex = tab) {
                Tab(selected = tab == 0, onClick = { tab = 0 }, text = { Text("Reminders (${reminders.size})") })
                Tab(selected = tab == 1, onClick = { tab = 1 }, text = { Text("Scheduled (${scheduledMessages.size})") })
            }
            Spacer(Modifier.height(10.dp))

            if (tab == 0) {
                // Quick + Reminder form
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = AwenBgSurface,
                    modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp),
                ) {
                    Column(modifier = Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(
                            value = reminderText,
                            onValueChange = { reminderText = it },
                            label = { Text("New reminder") },
                            placeholder = { Text("Follow up on deploy…") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            FlowRow(
                                modifier = Modifier.weight(1f),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                listOf(15 to "15m", 30 to "30m", 60 to "1h", 1440 to "1d").forEach { (mins, lbl) ->
                                    FilterChip(
                                        selected = delayMinutes == mins,
                                        onClick = { delayMinutes = mins },
                                        label = { Text(lbl) },
                                    )
                                }
                            }
                            Button(
                                enabled = reminderText.isNotBlank() && activeChannelId != null,
                                onClick = {
                                    val targetCid = activeChannelId ?: return@Button
                                    val remindAt = (System.currentTimeMillis() / 1000L) + delayMinutes * 60L
                                    onCreateReminder(targetCid, reminderText.trim(), remindAt)
                                    reminderText = ""
                                },
                            ) { Text("Add") }
                        }
                    }
                }

                if (reminders.isEmpty()) {
                    EmptySheetPlaceholder("No active reminders. Try /remind 15m check build.")
                } else {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        items(reminders, key = { it.id }) { rem ->
                            val ch = channelMap[rem.channelId]
                            Surface(shape = RoundedCornerShape(8.dp), color = AwenBgSurface, modifier = Modifier.fillMaxWidth()) {
                                Row(modifier = Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Icon(Icons.Default.Alarm, contentDescription = null, tint = AwenAccent, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(10.dp))
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(rem.text, fontWeight = FontWeight.Medium)
                                        Text(
                                            "${formatShortTime(rem.remindAt)}${ch?.let { " · #${it.name}" }.orEmpty()}",
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                        )
                                    }
                                    IconButton(onClick = { onDeleteReminder(rem.id) }) {
                                        Icon(Icons.Default.Delete, contentDescription = "Delete reminder", tint = MaterialTheme.colorScheme.error)
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                if (scheduledMessages.isEmpty()) {
                    EmptySheetPlaceholder("No scheduled messages. Tap the clock button in the composer to schedule one.")
                } else {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        items(scheduledMessages, key = { it.id }) { sm ->
                            val ch = channelMap[sm.channelId]
                            Surface(shape = RoundedCornerShape(8.dp), color = AwenBgSurface, modifier = Modifier.fillMaxWidth()) {
                                Row(modifier = Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Icon(Icons.Default.Schedule, contentDescription = null, tint = AwenAccent, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(10.dp))
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(sm.body, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                        Text(
                                            "Sends ${formatShortTime(sm.sendAt)}${ch?.let { " · #${it.name}" }.orEmpty()}",
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                        )
                                    }
                                    IconButton(onClick = { onCancelScheduled(sm.id) }) {
                                        Icon(Icons.Default.Close, contentDescription = "Cancel scheduled message", tint = MaterialTheme.colorScheme.error)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SearchDialog(
    onSearch: suspend (String) -> List<SearchHit>,
    onDismiss: () -> Unit,
    onJumpToHit: (SearchHit) -> Unit,
) {
    var query by remember { mutableStateOf("") }
    var hits by remember { mutableStateOf<List<SearchHit>>(emptyList()) }

    LaunchedEffect(query) {
        hits = if (query.isBlank()) emptyList() else onSearch(query.trim())
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Search Messages & Syncs") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = query,
                    onValueChange = { query = it },
                    label = { Text("Search query") },
                    placeholder = { Text("from:@alex in:#general has:link") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    listOf("from:@", "in:#", "has:file", "has:link").forEach { token ->
                        AssistChip(
                            onClick = {
                                val sep = if (query.isBlank() || query.endsWith(" ")) "" else " "
                                query = "$query$sep$token"
                            },
                            label = { Text(token, fontSize = 11.sp) },
                        )
                    }
                }
                LazyColumn(modifier = Modifier.heightIn(max = 260.dp)) {
                    items(hits) { h ->
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(6.dp))
                                .clickable {
                                    onJumpToHit(h)
                                    onDismiss()
                                }
                                .padding(vertical = 7.dp, horizontal = 4.dp),
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(if (h.source == "jam_transcript") "Sync Transcript" else "Message", style = MaterialTheme.typography.labelSmall, color = AwenAccent, modifier = Modifier.weight(1f))
                                if (h.createdAt > 0L) {
                                    Text(
                                        formatShortTime(h.createdAt),
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f),
                                    )
                                }
                            }
                            Text(h.snippet, style = MaterialTheme.typography.bodySmall, maxLines = 3, overflow = TextOverflow.Ellipsis)
                        }
                        HorizontalDivider(color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f))
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text("Close") } },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ThreadSheet(
    root: Message,
    channelName: String,
    actors: List<Actor>,
    actorsById: Map<String, Actor>,
    onlineActorIds: Set<String>,
    agentState: AgentWorkspaceState,
    threadTypingLabels: Map<String, String> = emptyMap(),
    myActorId: String?,
    canResolveDrafts: Boolean,
    onTyping: () -> Unit = {},
    onLoadReplies: suspend () -> List<Message>,
    onSendReply: suspend (body: String, alsoSendToChannel: Boolean, internal: Boolean) -> Message?,
    onSendDraft: suspend (draftId: String, channelId: String, editedBody: String?) -> Result<DraftSendResponse>,
    onDiscardDraft: suspend (draftId: String, channelId: String) -> Result<Unit>,
    onStaleDraft: (channelId: String, draftId: String, notice: String) -> Unit,
    onAcceptSuggestion: suspend (AgentSuggestion) -> Result<SuggestionAcceptResponse>,
    onDismissSuggestion: suspend (AgentSuggestion) -> Result<Unit>,
    onStaleSuggestion: (channelId: String, suggestionId: String, notice: String) -> Unit,
    onInspectAgent: (Actor) -> Unit,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var replies by remember(root.id) { mutableStateOf<List<Message>>(emptyList()) }
    var replyDraft by remember(root.id) { mutableStateOf("") }
    var alsoSendToChannel by remember(root.id) { mutableStateOf(false) }
    var isInternalNote by remember(root.id) { mutableStateOf(false) }
    val externalThread = root.externalThread
    val isExternalThread = externalThread != null

    val threadDrafts = remember(agentState, root.channelId, root.id) {
        agentState.pendingDraftsForThread(root.channelId, root.id)
    }
    val threadSuggestions = remember(agentState, root.channelId, root.id) {
        agentState.pendingSuggestionsForThread(root.channelId, root.id)
    }
    val threadStatuses = remember(agentState, root.channelId, root.id) {
        agentState.activeStatusesFor(root.channelId, root.id)
    }
    val threadAccepted = remember(agentState, root.channelId, root.id) {
        agentState.acceptedSuggestionsFor(root.channelId, root.id)
    }
    val mentionMatch = remember(replyDraft) { extractTrailingMentionQuery(replyDraft) }
    val mentionCandidates = remember(mentionMatch, actors, agentState.profilesById, myActorId) {
        if (mentionMatch == null) emptyList()
        else filterMentionCandidates(actors, mentionMatch.query, agentState.profilesById, excludeActorId = myActorId)
    }

    LaunchedEffect(root.id) {
        replies = onLoadReplies()
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 340.dp, max = 600.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text("Thread", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            val rootAuthor = actorsById[root.authorId]
            Surface(shape = RoundedCornerShape(10.dp), color = AwenBgSurface, modifier = Modifier.fillMaxWidth()) {
                Row(modifier = Modifier.padding(10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    PresenceAvatar(rootAuthor, root.authorId, root.authorId in onlineActorIds, size = 30.dp)
                    Column(modifier = Modifier.weight(1f)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                rootAuthor?.displayName ?: root.authorId,
                                fontWeight = FontWeight.SemiBold,
                                style = MaterialTheme.typography.labelLarge,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            if (rootAuthor?.isAgent == true) AgentAIBadge()
                            if (root.proactive) ProactiveMessageBadge()
                        }
                        root.approval?.let { approval ->
                            MessageApprovalAttribution(approval = approval, actorsById = actorsById)
                        }
                        externalThread?.let { ext ->
                            ExternalThreadBadge(
                                externalThread = ext,
                                modifier = Modifier.padding(vertical = 3.dp),
                            )
                        }
                        Text(root.body, style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            HorizontalDivider()
            LazyColumn(
                modifier = Modifier.weight(1f, fill = false).heightIn(max = 280.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                items(replies, key = { it.id }) { r ->
                    val author = actorsById[r.authorId]
                    val isNote = r.internal
                    val noteBg = Color(0x1FF59E0B)
                    val noteBorder = Color(0x66F59E0B)
                    Surface(
                        shape = RoundedCornerShape(8.dp),
                        color = if (isNote) noteBg else Color.Transparent,
                        border = if (isNote) BorderStroke(1.dp, noteBorder) else null,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Row(
                            modifier = Modifier.padding(if (isNote) 8.dp else 0.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.Top,
                        ) {
                            Box(
                                modifier = Modifier.clickable(enabled = author?.isAgent == true) {
                                    if (author != null && author.isAgent) onInspectAgent(author)
                                },
                            ) {
                                PresenceAvatar(author, r.authorId, r.authorId in onlineActorIds, size = 26.dp)
                            }
                            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        author?.displayName ?: r.authorId,
                                        fontWeight = FontWeight.SemiBold,
                                        style = MaterialTheme.typography.labelMedium,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier
                                            .weight(1f, fill = false)
                                            .clickable(enabled = author?.isAgent == true) {
                                                if (author != null && author.isAgent) onInspectAgent(author)
                                            },
                                    )
                                    if (author?.isAgent == true) AgentAIBadge()
                                    if (r.proactive) ProactiveMessageBadge()
                                    if (r.alsoSendToChannel) {
                                        Text("broadcast", style = MaterialTheme.typography.labelSmall, color = AwenAccent, maxLines = 1)
                                    }
                                }
                                if (isNote) {
                                    InternalNoteBadge()
                                }
                                r.approval?.let { approval ->
                                    MessageApprovalAttribution(approval = approval, actorsById = actorsById)
                                }
                                Text(r.body, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
                items(threadDrafts, key = { "tdraft_${it.id}" }) { draft ->
                    AgentDraftCard(
                        draft = draft,
                        agent = actorsById[draft.agentActorId],
                        canResolve = canResolveDrafts,
                        showThreadLink = false,
                        onInspectAgent = onInspectAgent,
                        onSendDraft = { editedBody ->
                            onSendDraft(draft.id, draft.channelId, editedBody).onSuccess { res ->
                                res.message?.let { msg ->
                                    if (replies.none { it.id == msg.id }) replies = replies + msg
                                }
                            }
                        },
                        onDiscardDraft = { onDiscardDraft(draft.id, draft.channelId) },
                        onStaleDraft = { notice -> onStaleDraft(draft.channelId, draft.id, notice) },
                    )
                }
                items(threadSuggestions, key = { "tsug_${it.id}" }) { sug ->
                    AgentSuggestionCard(
                        suggestion = sug,
                        agent = actorsById[sug.agentActorId],
                        canResolve = canResolveDrafts,
                        showThreadLink = false,
                        onInspectAgent = onInspectAgent,
                        onAcceptSuggestion = { onAcceptSuggestion(sug) },
                        onDismissSuggestion = { onDismissSuggestion(sug) },
                        onStaleSuggestion = { notice -> onStaleSuggestion(sug.channelId, sug.id, notice) },
                    )
                }
                items(threadAccepted, key = { "tacc_${it.suggestionId}" }) { notice ->
                    AcceptedSuggestionNoticeRow(
                        notice = notice,
                        agent = actorsById[notice.agentActorId],
                    )
                }
            }

            ChannelActivityStatusBar(
                typingActorIds = threadTypingLabels.keys,
                agentStatuses = threadStatuses,
                actorsById = actorsById,
                typingLabelOverrides = threadTypingLabels,
            )

            if (mentionMatch != null && mentionCandidates.isNotEmpty()) {
                MentionAutocompleteBar(
                    candidates = mentionCandidates,
                    profilesById = agentState.profilesById,
                    onlineActorIds = onlineActorIds,
                    pausedAgentIds = agentState.pausedAgentIds,
                    onSelect = { actor ->
                        replyDraft = applyMentionCompletion(replyDraft, mentionMatch, actor.handle)
                    },
                )
            }

            if (externalThread != null) {
                ExternalThreadBanner(
                    externalThread = externalThread,
                    isInternalNote = isInternalNote,
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    FilterChip(
                        selected = !isInternalNote,
                        onClick = { isInternalNote = false },
                        label = { Text("Reply", style = MaterialTheme.typography.labelMedium) },
                    )
                    FilterChip(
                        selected = isInternalNote,
                        onClick = {
                            isInternalNote = true
                            alsoSendToChannel = false
                        },
                        leadingIcon = {
                            Icon(Icons.Default.Lock, contentDescription = null, modifier = Modifier.size(14.dp))
                        },
                        label = { Text("Internal note", style = MaterialTheme.typography.labelMedium) },
                    )
                }
            }

            if (!(isExternalThread && isInternalNote)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.clickable { alsoSendToChannel = !alsoSendToChannel },
                ) {
                    Checkbox(checked = alsoSendToChannel, onCheckedChange = { alsoSendToChannel = it })
                    Text("Also send to #$channelName", style = MaterialTheme.typography.bodySmall)
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                val composerPlaceholder = when {
                    isExternalThread && isInternalNote -> "Write an internal note… (not sent to visitor)"
                    isExternalThread && externalThread?.state == "resolved" -> "Reply to reopen & message visitor… (// for note)"
                    isExternalThread -> "Reply to visitor… (type // for internal note)"
                    else -> "Reply in thread…"
                }
                OutlinedTextField(
                    value = replyDraft,
                    onValueChange = { next ->
                        if (isExternalThread && !isInternalNote && next.startsWith("// ")) {
                            isInternalNote = true
                            alsoSendToChannel = false
                            replyDraft = next.removePrefix("// ")
                        } else {
                            replyDraft = next
                            // Internal notes are never announced as typing.
                            if (!isInternalNote && next.isNotBlank()) onTyping()
                        }
                    },
                    placeholder = { Text(composerPlaceholder) },
                    modifier = Modifier.weight(1f),
                    maxLines = 3,
                )
                FilledIconButton(
                    enabled = replyDraft.isNotBlank(),
                    onClick = {
                        var txt = replyDraft.trim()
                        var sendInternal = isExternalThread && isInternalNote
                        if (isExternalThread && !sendInternal && txt.startsWith("//")) {
                            sendInternal = true
                            txt = txt.removePrefix("//").trimStart()
                        }
                        if (txt.isBlank()) return@FilledIconButton
                        val broadcast = if (sendInternal) false else alsoSendToChannel
                        replyDraft = ""
                        alsoSendToChannel = false
                        scope.launch {
                            onSendReply(txt, broadcast, sendInternal)?.let { created ->
                                if (replies.none { it.id == created.id }) replies = replies + created
                            }
                        }
                    },
                ) {
                    Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send reply")
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun JamDialog(
    jam: JamJoinResponse,
    transcripts: List<JamTranscript>,
    actorsById: Map<String, Actor> = emptyMap(),
    onLeave: () -> Unit,
    onEnd: () -> Unit,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val controller = remember(jam.jam.id) { LiveKitJamController(context.applicationContext, scope) }
    val audioState by controller.audio.collectAsState()
    var gridMode by remember { mutableStateOf(false) }

    val micPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        controller.connect(jam.livekitUrl, jam.token, enableMic = granted)
    }
    val cameraPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        controller.toggleCamera(hasCameraPermission = granted)
    }

    LaunchedEffect(jam.jam.id) {
        val hasMic = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (hasMic) {
            controller.connect(jam.livekitUrl, jam.token, enableMic = true)
        } else {
            micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
        }
    }
    DisposableEffect(jam.jam.id) {
        onDispose { controller.disconnect() }
    }

    AlertDialog(
        onDismissRequest = {
            controller.disconnect()
            onDismiss()
        },
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(jam.jam.title, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (audioState.videoTiles.size > 1) {
                    IconButton(onClick = { gridMode = !gridMode }, modifier = Modifier.size(30.dp)) {
                        Icon(
                            if (gridMode) Icons.Default.FeaturedVideo else Icons.Default.GridView,
                            contentDescription = if (gridMode) "Presenter view" else "Grid view",
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    when {
                        audioState.connected -> "Connected · ${audioState.participants.size} in Sync"
                        audioState.connecting -> "Connecting to LiveKit…"
                        else -> "Disconnected"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = if (audioState.connected) AwenGreen else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f),
                )
                if (audioState.participants.isNotEmpty()) {
                    Text(
                        audioState.participants.joinToString(", "),
                        style = MaterialTheme.typography.labelMedium,
                        color = AwenGreen,
                    )
                }
                if (jam.jam.listeningAgentIds.isNotEmpty()) {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        jam.jam.listeningAgentIds.forEach { aid ->
                            val ag = actorsById[aid]
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                                modifier = Modifier
                                    .background(AwenBgSurface, RoundedCornerShape(12.dp))
                                    .padding(horizontal = 8.dp, vertical = 3.dp),
                            ) {
                                Text(
                                    ag?.displayName ?: aid,
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = FontWeight.Medium,
                                )
                                AgentListeningBadge()
                            }
                        }
                    }
                }

                // Video & Screen Share stage
                if (audioState.videoTiles.isNotEmpty()) {
                    if (!gridMode || audioState.videoTiles.size == 1) {
                        val primary = audioState.videoTiles.first()
                        LiveKitVideoTileView(
                            tile = primary,
                            controller = controller,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(180.dp),
                        )
                        val secondary = audioState.videoTiles.drop(1)
                        if (secondary.isNotEmpty()) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                secondary.take(3).forEach { tile ->
                                    LiveKitVideoTileView(
                                        tile = tile,
                                        controller = controller,
                                        modifier = Modifier
                                            .weight(1f)
                                            .height(84.dp),
                                    )
                                }
                            }
                        }
                    } else {
                        val rows = audioState.videoTiles.chunked(2)
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            rows.take(2).forEach { pair ->
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    pair.forEach { tile ->
                                        LiveKitVideoTileView(
                                            tile = tile,
                                            controller = controller,
                                            modifier = Modifier
                                                .weight(1f)
                                                .height(110.dp),
                                        )
                                    }
                                    if (pair.size == 1) {
                                        Spacer(Modifier.weight(1f))
                                    }
                                }
                            }
                        }
                    }
                }

                audioState.screenShareHint?.let { hint ->
                    Surface(shape = RoundedCornerShape(8.dp), color = AwenBgSurface) {
                        Text(
                            hint,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.8f),
                            modifier = Modifier.padding(8.dp),
                        )
                    }
                }

                audioState.error?.let { err ->
                    Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }

                // Controls: Mic, Camera, Screen Share info
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
                    FilledTonalButton(
                        enabled = audioState.connected,
                        onClick = { controller.toggleMicrophone() },
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                    ) {
                        Icon(
                            if (audioState.micEnabled) Icons.Default.Mic else Icons.Default.MicOff,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(if (audioState.micEnabled) "Mute" else "Unmute", fontSize = 12.sp)
                    }
                    FilledTonalButton(
                        enabled = audioState.connected,
                        onClick = {
                            if (audioState.cameraEnabled) {
                                controller.toggleCamera(hasCameraPermission = true)
                            } else {
                                val hasCam = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
                                if (hasCam) {
                                    controller.toggleCamera(hasCameraPermission = true)
                                } else {
                                    cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
                                }
                            }
                        },
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                    ) {
                        Icon(
                            if (audioState.cameraEnabled) Icons.Default.Videocam else Icons.Default.VideocamOff,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(if (audioState.cameraEnabled) "Cam On" else "Cam", fontSize = 12.sp)
                    }
                    FilledTonalIconButton(
                        enabled = audioState.connected,
                        onClick = { controller.toggleScreenShareHint() },
                    ) {
                        Icon(Icons.Default.ScreenShare, contentDescription = "Screen Share info", modifier = Modifier.size(18.dp))
                    }
                }

                HorizontalDivider()
                LazyColumn(modifier = Modifier.heightIn(max = 150.dp)) {
                    items(transcripts) { tr ->
                        Text("${tr.speakerLabel}: ${tr.text}", style = MaterialTheme.typography.bodySmall)
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = {
                controller.disconnect()
                onLeave()
            }) { Text("Leave") }
        },
        dismissButton = {
            TextButton(onClick = {
                controller.disconnect()
                onEnd()
            }) { Text("End Sync", color = MaterialTheme.colorScheme.error) }
        },
    )
}

@Composable
private fun LiveKitVideoTileView(
    tile: JamVideoTile,
    controller: LiveKitJamController,
    modifier: Modifier = Modifier,
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(Color.Black),
    ) {
        key(tile.id, tile.track) {
            AndroidView(
                factory = { ctx ->
                    TextureViewRenderer(ctx).also { renderer ->
                        controller.initVideoRenderer(renderer)
                        tile.track.addRenderer(renderer)
                    }
                },
                onRelease = { renderer ->
                    runCatching { tile.track.removeRenderer(renderer) }
                    runCatching { renderer.release() }
                },
                modifier = Modifier.fillMaxSize(),
            )
        }
        Surface(
            color = Color.Black.copy(alpha = 0.65f),
            shape = RoundedCornerShape(6.dp),
            modifier = Modifier
                .align(Alignment.BottomStart)
                .padding(6.dp),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (tile.isScreenShare) {
                    Icon(Icons.Default.ScreenShare, contentDescription = null, tint = AwenGreen, modifier = Modifier.size(12.dp))
                }
                Text(
                    tile.label,
                    color = Color.White,
                    style = MaterialTheme.typography.labelSmall,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun EmptySheetPlaceholder(text: String) {
    Box(
        modifier = Modifier.fillMaxWidth().padding(vertical = 28.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = text,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
        )
    }
}
