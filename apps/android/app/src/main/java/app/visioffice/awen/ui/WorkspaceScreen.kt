package app.visioffice.awen.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.visioffice.awen.data.Actor
import app.visioffice.awen.data.Channel
import app.visioffice.awen.data.Message
import app.visioffice.awen.data.applyMentionCompletion
import app.visioffice.awen.data.extractTrailingMentionQuery
import app.visioffice.awen.data.filterMentionCandidates
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenBgSurface
import app.visioffice.awen.ui.theme.AwenGreen
import kotlinx.coroutines.launch
import java.util.Calendar

private fun tomorrowNineAmUnixSeconds(): Long {
    val cal = Calendar.getInstance()
    cal.add(Calendar.DAY_OF_YEAR, 1)
    cal.set(Calendar.HOUR_OF_DAY, 9)
    cal.set(Calendar.MINUTE, 0)
    cal.set(Calendar.SECOND, 0)
    cal.set(Calendar.MILLISECOND, 0)
    return cal.timeInMillis / 1000L
}

private fun resolveDmPeer(channel: Channel, actors: List<Actor>, me: Actor?): Actor? {
    if (channel.kind != "dm") return null
    val dmKey = channel.dmKey.orEmpty()
    if (dmKey.isNotBlank()) {
        val parts = dmKey.removePrefix("dm:").split(":").filter { it.isNotBlank() }
        val peerId = parts.firstOrNull { it != me?.id }
        if (peerId != null) {
            actors.firstOrNull { it.id == peerId }?.let { return it }
        }
    }
    return actors.firstOrNull {
        it.id != me?.id && (it.displayName.equals(channel.name, ignoreCase = true) || it.handle.equals(channel.name, ignoreCase = true))
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspaceScreen(vm: AwenViewModel, state: AwenUiState) {
    val drawerState = rememberDrawerState(DrawerValue.Closed)
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()

    var showSearch by remember { mutableStateOf(false) }
    var showNewChannel by remember { mutableStateOf(false) }
    var showGroupDmPicker by remember { mutableStateOf(false) }
    var showStatusDialog by remember { mutableStateOf(false) }
    var showChannelDetails by remember { mutableStateOf(false) }
    var showThreadsSheet by remember { mutableStateOf(false) }
    var showActivitySheet by remember { mutableStateOf(false) }
    var showLaterSheet by remember { mutableStateOf(false) }
    var showRemindersSheet by remember { mutableStateOf(false) }
    var showJamSheet by remember { mutableStateOf(false) }
    var showCreateAgent by remember { mutableStateOf(false) }
    var settingsTargetAgent by remember { mutableStateOf<Actor?>(null) }

    var threadRoot by remember { mutableStateOf<Message?>(null) }
    var threadChannelName by remember { mutableStateOf("") }
    var threadChannelId by remember { mutableStateOf<String?>(null) }
    var actionTargetMessage by remember { mutableStateOf<Message?>(null) }
    var editingMessage by remember { mutableStateOf<Message?>(null) }

    // Scroll to highlighted message when jumping via around_seq
    LaunchedEffect(state.highlightedMessageId, state.activeMessages) {
        val targetId = state.highlightedMessageId ?: return@LaunchedEffect
        val idx = state.activeMessages.indexOfFirst { it.id == targetId }
        if (idx >= 0) {
            val offset = if (state.hasMoreMessages) idx + 1 else idx
            listState.animateScrollToItem(offset)
        }
    }

    ModalNavigationDrawer(
        drawerState = drawerState,
        drawerContent = {
            ModalDrawerSheet(modifier = Modifier.width(310.dp)) {
                // Workspace Header & Switcher
                var wsExpanded by remember { mutableStateOf(false) }
                Box(modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp)) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(8.dp))
                            .clickable { wsExpanded = true }
                            .padding(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box(
                            modifier = Modifier.size(30.dp).background(AwenAccent, RoundedCornerShape(8.dp)),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                state.activeWorkspace?.name?.take(1)?.uppercase() ?: "A",
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                            )
                        }
                        Spacer(Modifier.width(10.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(state.activeWorkspace?.name ?: "Awen", fontWeight = FontWeight.Bold)
                            Text(
                                state.activeWorkspace?.role ?: "Workspace",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                            )
                        }
                        Icon(Icons.Default.ArrowDropDown, contentDescription = null)
                    }
                    DropdownMenu(expanded = wsExpanded, onDismissRequest = { wsExpanded = false }) {
                        state.workspaces.forEach { ws ->
                            DropdownMenuItem(
                                text = { Text(ws.name) },
                                onClick = {
                                    wsExpanded = false
                                    vm.switchWorkspace(ws)
                                },
                            )
                        }
                        HorizontalDivider()
                        DropdownMenuItem(
                            text = { Text("Sign Out", color = MaterialTheme.colorScheme.error) },
                            onClick = {
                                wsExpanded = false
                                vm.signOut()
                            },
                        )
                    }
                }

                // Status & DND pill
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = AwenBgSurface,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp)
                        .padding(bottom = 10.dp)
                        .clip(RoundedCornerShape(10.dp))
                        .clickable {
                            showStatusDialog = true
                            scope.launch { drawerState.close() }
                        },
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        val me = state.me
                        val emoji = me?.statusEmoji?.takeIf { it.isNotBlank() }
                        if (emoji != null) {
                            Text(emoji, fontSize = 15.sp)
                        } else {
                            Icon(Icons.Default.Mood, contentDescription = null, modifier = Modifier.size(16.dp), tint = AwenAccent)
                        }
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = me?.statusText?.takeIf { it.isNotBlank() } ?: "Set a status",
                                style = MaterialTheme.typography.bodySmall,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (state.isDndActive) {
                                Text(
                                    "DND until ${formatShortTime(state.dndUntil)}",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = Color(0xFFF59E0B),
                                )
                            }
                        }
                        if (state.isDndActive) {
                            Icon(
                                Icons.Default.DoNotDisturbOn,
                                contentDescription = "DND active",
                                tint = Color(0xFFF59E0B),
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                }

                HorizontalDivider()

                LazyColumn(modifier = Modifier.weight(1f).padding(horizontal = 8.dp)) {
                    // Quick nav items
                    item {
                        val unreadThreads = state.threads.count { it.unread }
                        NavigationDrawerItem(
                            label = { Text("Threads") },
                            selected = false,
                            icon = { Icon(Icons.Default.Forum, contentDescription = null) },
                            badge = if (unreadThreads > 0) {
                                { Badge { Text("$unreadThreads") } }
                            } else null,
                            onClick = {
                                vm.refreshThreads()
                                showThreadsSheet = true
                                scope.launch { drawerState.close() }
                            },
                        )
                        NavigationDrawerItem(
                            label = { Text("Activity") },
                            selected = false,
                            icon = { Icon(Icons.Default.Notifications, contentDescription = null) },
                            badge = if (state.activityItems.isNotEmpty()) {
                                { Badge { Text("${state.activityItems.size}") } }
                            } else null,
                            onClick = {
                                vm.refreshActivity()
                                showActivitySheet = true
                                scope.launch { drawerState.close() }
                            },
                        )
                        NavigationDrawerItem(
                            label = { Text("Later") },
                            selected = false,
                            icon = { Icon(Icons.Default.Bookmark, contentDescription = null) },
                            badge = if (state.bookmarks.isNotEmpty()) {
                                { Badge { Text("${state.bookmarks.size}") } }
                            } else null,
                            onClick = {
                                vm.refreshBookmarks()
                                showLaterSheet = true
                                scope.launch { drawerState.close() }
                            },
                        )
                        val schedCount = state.reminders.size + state.scheduledMessages.size
                        NavigationDrawerItem(
                            label = { Text("Reminders & Scheduled") },
                            selected = false,
                            icon = { Icon(Icons.Default.Schedule, contentDescription = null) },
                            badge = if (schedCount > 0) {
                                { Badge { Text("$schedCount") } }
                            } else null,
                            onClick = {
                                vm.refreshRemindersAndScheduled()
                                showRemindersSheet = true
                                scope.launch { drawerState.close() }
                            },
                        )
                        HorizontalDivider(modifier = Modifier.padding(vertical = 6.dp))
                    }

                    // Starred section
                    val starredChannels = state.channels.filter { it.id in state.starredChannelIds }
                    if (starredChannels.isNotEmpty()) {
                        item {
                            Text("STARRED", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 8.dp, vertical = 6.dp))
                        }
                        items(starredChannels, key = { "star_${it.id}" }) { ch ->
                            DrawerChannelRow(
                                ch = ch,
                                state = state,
                                isSelected = ch.id == state.activeChannelId,
                                isStarredSection = true,
                                onClick = {
                                    vm.selectChannel(ch.id)
                                    scope.launch { drawerState.close() }
                                },
                            )
                        }
                    }

                    // Channels
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("CHANNELS", style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
                            IconButton(onClick = { showNewChannel = true }, modifier = Modifier.size(28.dp)) {
                                Icon(Icons.Default.Add, contentDescription = "New Channel", modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                    items(state.channels.filter { !it.isDM }, key = { it.id }) { ch ->
                        DrawerChannelRow(
                            ch = ch,
                            state = state,
                            isSelected = ch.id == state.activeChannelId,
                            isStarredSection = false,
                            onClick = {
                                vm.selectChannel(ch.id)
                                scope.launch { drawerState.close() }
                            },
                        )
                    }

                    // Direct Messages with + Group DM button
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("DIRECT MESSAGES", style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
                            IconButton(
                                onClick = {
                                    showGroupDmPicker = true
                                    scope.launch { drawerState.close() }
                                },
                                modifier = Modifier.size(28.dp),
                            ) {
                                Icon(Icons.Default.Add, contentDescription = "New Group DM", modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                    val dms = state.channels.filter { it.isDM }
                    items(dms, key = { it.id }) { ch ->
                        DrawerChannelRow(
                            ch = ch,
                            state = state,
                            isSelected = ch.id == state.activeChannelId,
                            isStarredSection = false,
                            onClick = {
                                vm.selectChannel(ch.id)
                                scope.launch { drawerState.close() }
                            },
                        )
                    }

                    val agents = state.actors.filter { it.isAgent && !it.isRevoked }
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("AI AGENTS", style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
                            IconButton(
                                onClick = {
                                    showCreateAgent = true
                                    scope.launch { drawerState.close() }
                                },
                                modifier = Modifier.size(28.dp),
                            ) {
                                Icon(Icons.Default.Add, contentDescription = "Create Agent", modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                    items(agents, key = { it.id }) { ag ->
                        val isPaused = state.agentState.isAgentPaused(ag.id)
                        val isWorking = state.agentState.isAgentWorking(ag.id)
                        NavigationDrawerItem(
                            label = {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                ) {
                                    Text(
                                        ag.displayName,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f, fill = false),
                                    )
                                    if (isPaused) AgentPausedBadge()
                                    else if (isWorking) AgentWorkingBadge()
                                }
                            },
                            selected = false,
                            icon = {
                                PresenceAvatar(ag, ag.displayName, isOnline = isWorking, size = 24.dp, showPresenceDot = false)
                            },
                            badge = {
                                IconButton(
                                    onClick = {
                                        vm.inspectAgent(ag)
                                        scope.launch { drawerState.close() }
                                    },
                                    modifier = Modifier.size(26.dp),
                                ) {
                                    Icon(
                                        Icons.Default.Tune,
                                        contentDescription = "Inspect ${ag.displayName}",
                                        modifier = Modifier.size(16.dp),
                                    )
                                }
                            },
                            onClick = {
                                vm.openDm(ag)
                                scope.launch { drawerState.close() }
                            },
                        )
                    }

                    val humans = state.actors.filter { !it.isAgent && !it.isRevoked }
                    if (humans.isNotEmpty()) {
                        item { Text("PEOPLE", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(8.dp)) }
                        items(humans, key = { it.id }) { person ->
                            NavigationDrawerItem(
                                label = {
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                        Text(person.displayName, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                                        if (!person.statusEmoji.isNullOrBlank()) {
                                            Text(person.statusEmoji!!, fontSize = 13.sp)
                                        }
                                    }
                                },
                                selected = false,
                                icon = {
                                    PresenceAvatar(person, person.displayName, person.id in state.onlineActorIds, size = 24.dp)
                                },
                                onClick = {
                                    vm.openDm(person)
                                    scope.launch { drawerState.close() }
                                },
                            )
                        }
                    }
                }
            }
        },
    ) {
        Scaffold(
            topBar = {
                val ch = state.activeChannel
                val isStarred = ch != null && ch.id in state.starredChannelIds
                val notifLevel = state.activeChannelNotifLevel
                var notifMenuExpanded by remember { mutableStateOf(false) }

                TopAppBar(
                    navigationIcon = {
                        IconButton(onClick = { scope.launch { drawerState.open() } }) {
                            Icon(Icons.Default.Menu, contentDescription = "Channels")
                        }
                    },
                    title = {
                        Column {
                            Text(
                                if (ch == null) "Awen" else if (ch.isDM) ch.name else "#${ch.name}",
                                fontWeight = FontWeight.Bold,
                                fontSize = 16.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (!ch?.topic.isNullOrBlank()) {
                                Text(
                                    ch!!.topic,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    },
                    actions = {
                        if (ch != null) {
                            IconButton(onClick = { vm.toggleStarChannel(ch.id) }) {
                                Icon(
                                    if (isStarred) Icons.Default.Star else Icons.Default.StarBorder,
                                    contentDescription = if (isStarred) "Unstar channel" else "Star channel",
                                    tint = if (isStarred) Color(0xFFF59E0B) else MaterialTheme.colorScheme.onSurface,
                                )
                            }
                            Box {
                                IconButton(onClick = { notifMenuExpanded = true }) {
                                    val icon = when (notifLevel) {
                                        "muted" -> Icons.Default.NotificationsOff
                                        "mentions" -> Icons.Default.NotificationsActive
                                        else -> Icons.Default.Notifications
                                    }
                                    Icon(
                                        icon,
                                        contentDescription = "Notification level",
                                        tint = if (notifLevel == "muted") MaterialTheme.colorScheme.onSurface.copy(alpha = 0.45f) else MaterialTheme.colorScheme.onSurface,
                                    )
                                }
                                DropdownMenu(expanded = notifMenuExpanded, onDismissRequest = { notifMenuExpanded = false }) {
                                    listOf("all" to "All messages", "mentions" to "Mentions only", "muted" to "Muted").forEach { (lvl, label) ->
                                        DropdownMenuItem(
                                            text = { Text(label) },
                                            trailingIcon = if (notifLevel == lvl) {
                                                { Icon(Icons.Default.Check, contentDescription = null, tint = AwenAccent, modifier = Modifier.size(16.dp)) }
                                            } else null,
                                            onClick = {
                                                notifMenuExpanded = false
                                                vm.setChannelNotificationLevel(ch.id, lvl)
                                            },
                                        )
                                    }
                                }
                            }
                            IconButton(
                                onClick = {
                                    vm.loadChannelDetails(ch.id)
                                    showChannelDetails = true
                                },
                            ) {
                                Icon(Icons.Default.Info, contentDescription = "Channel details")
                            }
                        }
                        IconButton(onClick = { showSearch = true }) {
                            Icon(Icons.Default.Search, contentDescription = "Search")
                        }
                        if (ch != null) {
                            IconButton(onClick = {
                                vm.startOrJoinJam()
                                showJamSheet = true
                            }) {
                                val live = state.activeJamByChannel[state.activeChannelId] != null
                                Icon(
                                    Icons.Default.GraphicEq,
                                    contentDescription = "Sync",
                                    tint = if (live) AwenGreen else MaterialTheme.colorScheme.onSurface,
                                )
                            }
                        }
                    },
                )
            },
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                // Live Sync banner
                val liveJam = state.activeChannelId?.let { state.activeJamByChannel[it] }
                if (liveJam != null && state.joinedJam == null) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(AwenGreen.copy(alpha = 0.14f))
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text("${liveJam.title} is live", color = AwenGreen, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                        FilledTonalButton(onClick = {
                            vm.startOrJoinJam()
                            showJamSheet = true
                        }) { Text("Join Sync") }
                    }
                }

                // Triggered reminder toast banners
                state.triggeredReminders.forEach { rem ->
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(AwenAccent.copy(alpha = 0.18f))
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(Icons.Default.Alarm, contentDescription = null, tint = AwenAccent, modifier = Modifier.size(18.dp))
                        Text("Reminder: ${rem.text}", style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                        IconButton(onClick = { vm.dismissTriggeredReminder(rem.id) }, modifier = Modifier.size(24.dp)) {
                            Icon(Icons.Default.Close, contentDescription = "Dismiss reminder", modifier = Modifier.size(16.dp))
                        }
                    }
                }

                // Status / error banner
                val bannerText = state.error ?: state.statusMessage
                val isError = state.error != null
                if (!bannerText.isNullOrBlank()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(if (isError) MaterialTheme.colorScheme.error.copy(alpha = 0.16f) else AwenBgSurface)
                            .padding(horizontal = 14.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            bannerText,
                            style = MaterialTheme.typography.bodySmall,
                            color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
                            modifier = Modifier.weight(1f),
                        )
                        IconButton(
                            onClick = { if (isError) vm.clearError() else vm.clearStatusMessage() },
                            modifier = Modifier.size(22.dp),
                        ) {
                            Icon(Icons.Default.Close, contentDescription = "Dismiss", modifier = Modifier.size(14.dp))
                        }
                    }
                }

                // Timeline
                LazyColumn(
                    state = listState,
                    modifier = Modifier.weight(1f).fillMaxWidth().padding(horizontal = 10.dp),
                    // Bottom-anchor like Slack/Discord: a short channel sits just above the composer.
                    verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.Bottom),
                    contentPadding = PaddingValues(vertical = 10.dp),
                ) {
                    if (state.hasMoreMessages) {
                        item(key = "load_older") {
                            Box(modifier = Modifier.fillMaxWidth().padding(bottom = 4.dp), contentAlignment = Alignment.Center) {
                                OutlinedButton(
                                    enabled = !state.isLoadingOlderMessages,
                                    onClick = { vm.loadOlderMessages() },
                                ) {
                                    if (state.isLoadingOlderMessages) {
                                        CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                                        Spacer(Modifier.width(8.dp))
                                        Text("Loading older…")
                                    } else {
                                        Icon(Icons.Default.ExpandLess, contentDescription = null, modifier = Modifier.size(16.dp))
                                        Spacer(Modifier.width(4.dp))
                                        Text("Load older messages")
                                    }
                                }
                            }
                        }
                    }

                    val pinnedIds = state.activeChannelPinnedIds
                    items(state.activeMessages, key = { it.id }) { msg ->
                        val author = state.actorsById[msg.authorId]
                        MessageCard(
                            msg = msg,
                            author = author,
                            isOnline = msg.authorId in state.onlineActorIds,
                            isHighlighted = state.highlightedMessageId == msg.id,
                            isPinned = msg.id in pinnedIds,
                            isBookmarked = msg.id in state.bookmarkedMessageIds,
                            reactions = state.reactionsByMessage[msg.id].orEmpty(),
                            actorsById = state.actorsById,
                            onOpenThread = {
                                threadRoot = msg
                                threadChannelId = msg.channelId
                                threadChannelName = state.activeChannel?.name ?: "channel"
                            },
                            onOpenActions = { actionTargetMessage = msg },
                            onToggleReaction = { emoji -> vm.toggleReaction(msg.id, emoji) },
                            onImageClick = { att -> vm.openLightbox(att) },
                            onDismissUnfurls = { vm.dismissUnfurls(msg.id) },
                            onInspectAgent = { ag -> vm.inspectAgent(ag) },
                        )
                    }

                    // Pending agent drafts
                    items(state.activeChannelDrafts, key = { "draft_${it.id}" }) { draft ->
                        AgentDraftCard(
                            draft = draft,
                            agent = state.actorsById[draft.agentActorId],
                            canResolve = state.canResolveDrafts,
                            showThreadLink = true,
                            onInspectAgent = { ag -> vm.inspectAgent(ag) },
                            onOpenThread = { rootId ->
                                state.activeMessages.firstOrNull { it.id == rootId }?.let { root ->
                                    threadRoot = root
                                    threadChannelId = root.channelId
                                    threadChannelName = state.activeChannel?.name ?: "channel"
                                }
                            },
                            onSendDraft = { editedBody -> vm.sendDraft(draft.id, draft.channelId, editedBody) },
                            onDiscardDraft = { vm.discardDraft(draft.id, draft.channelId) },
                            onStaleDraft = { notice ->
                                vm.removeStaleDraft(draft.channelId, draft.id)
                                vm.showStatusNotice(notice)
                            },
                        )
                    }

                    // Pending proactive suggestions
                    items(state.activeChannelSuggestions, key = { "sug_${it.id}" }) { sug ->
                        AgentSuggestionCard(
                            suggestion = sug,
                            agent = state.actorsById[sug.agentActorId],
                            canResolve = state.canResolveDrafts,
                            showThreadLink = true,
                            onInspectAgent = { ag -> vm.inspectAgent(ag) },
                            onOpenThread = { rootId ->
                                state.activeMessages.firstOrNull { it.id == rootId }?.let { root ->
                                    threadRoot = root
                                    threadChannelId = root.channelId
                                    threadChannelName = state.activeChannel?.name ?: "channel"
                                }
                            },
                            onAcceptSuggestion = { vm.acceptSuggestion(sug) },
                            onDismissSuggestion = { vm.dismissSuggestion(sug) },
                            onStaleSuggestion = { notice ->
                                vm.removeStaleSuggestion(sug.channelId, sug.id)
                                vm.showStatusNotice(notice)
                            },
                        )
                    }

                    // Recently accepted suggestion progress notices
                    items(state.activeChannelAcceptedSuggestions, key = { "acc_${it.suggestionId}" }) { notice ->
                        AcceptedSuggestionNoticeRow(
                            notice = notice,
                            agent = state.actorsById[notice.agentActorId],
                        )
                    }
                }

                // Live Agent Status & Typing Indicator
                ChannelActivityStatusBar(
                    typingActorIds = state.activeChannelTypingActorIds,
                    agentStatuses = state.activeChannelAgentStatuses,
                    actorsById = state.actorsById,
                    typingLabelOverrides = state.activeChannelTypingLabels,
                )

                // @Mention Autocomplete Bar (shows agents with their role summary)
                val mentionMatch = remember(state.composerDraft) {
                    extractTrailingMentionQuery(state.composerDraft)
                }
                val mentionCandidates = remember(mentionMatch, state.actors, state.agentState.profilesById, state.me?.id) {
                    if (mentionMatch == null) emptyList()
                    else filterMentionCandidates(
                        actors = state.actors,
                        query = mentionMatch.query,
                        profilesById = state.agentState.profilesById,
                        excludeActorId = state.me?.id,
                    )
                }
                if (mentionMatch != null && mentionCandidates.isNotEmpty()) {
                    MentionAutocompleteBar(
                        candidates = mentionCandidates,
                        profilesById = state.agentState.profilesById,
                        onlineActorIds = state.onlineActorIds,
                        pausedAgentIds = state.agentState.pausedAgentIds,
                        onSelect = { actor ->
                            vm.setComposerDraft(applyMentionCompletion(state.composerDraft, mentionMatch, actor.handle))
                        },
                    )
                }

                // Composer with Schedule Send + Slash Commands
                var scheduleMenuExpanded by remember { mutableStateOf(false) }
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    OutlinedTextField(
                        value = state.composerDraft,
                        onValueChange = vm::setComposerDraft,
                        placeholder = { Text("Message ${state.activeChannel?.name ?: ""} (/status /dnd /remind /dm)") },
                        modifier = Modifier.weight(1f),
                        maxLines = 4,
                    )
                    Box {
                        IconButton(
                            enabled = state.composerDraft.isNotBlank() && state.activeChannel != null,
                            onClick = { scheduleMenuExpanded = true },
                        ) {
                            Icon(Icons.Default.Schedule, contentDescription = "Schedule message")
                        }
                        DropdownMenu(expanded = scheduleMenuExpanded, onDismissRequest = { scheduleMenuExpanded = false }) {
                            val nowSec = System.currentTimeMillis() / 1000L
                            DropdownMenuItem(
                                text = { Text("Send in 30 minutes") },
                                onClick = {
                                    scheduleMenuExpanded = false
                                    val cid = state.activeChannelId ?: return@DropdownMenuItem
                                    val body = state.composerDraft.trim()
                                    vm.setComposerDraft("")
                                    vm.scheduleMessage(cid, body, nowSec + 30L * 60L)
                                },
                            )
                            DropdownMenuItem(
                                text = { Text("Send in 1 hour") },
                                onClick = {
                                    scheduleMenuExpanded = false
                                    val cid = state.activeChannelId ?: return@DropdownMenuItem
                                    val body = state.composerDraft.trim()
                                    vm.setComposerDraft("")
                                    vm.scheduleMessage(cid, body, nowSec + 60L * 60L)
                                },
                            )
                            DropdownMenuItem(
                                text = { Text("Tomorrow at 9:00 AM") },
                                onClick = {
                                    scheduleMenuExpanded = false
                                    val cid = state.activeChannelId ?: return@DropdownMenuItem
                                    val body = state.composerDraft.trim()
                                    vm.setComposerDraft("")
                                    vm.scheduleMessage(cid, body, tomorrowNineAmUnixSeconds())
                                },
                            )
                        }
                    }
                    FilledIconButton(
                        onClick = {
                            val text = state.composerDraft
                            vm.setComposerDraft("")
                            vm.sendMessage(text)
                        },
                        enabled = state.composerDraft.isNotBlank() && state.activeChannel != null,
                    ) {
                        Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                    }
                }
            }
        }
    }

    // Message Actions Sheet
    actionTargetMessage?.let { msg ->
        val chId = msg.channelId
        MessageActionsSheet(
            message = msg,
            isMine = msg.authorId == state.me?.id,
            isPinned = msg.id in state.activeChannelPinnedIds,
            isBookmarked = msg.id in state.bookmarkedMessageIds,
            onDismiss = { actionTargetMessage = null },
            onReact = { emoji -> vm.toggleReaction(msg.id, emoji) },
            onReplyInThread = {
                threadRoot = msg
                threadChannelId = chId
                threadChannelName = state.activeChannel?.name ?: "channel"
            },
            onQuoteReply = { vm.quoteReply(msg) },
            onTogglePin = { vm.togglePinMessage(chId, msg.id) },
            onToggleBookmark = { vm.toggleBookmark(msg.id) },
            onForward = { vm.openForwardDialog(msg) },
            onEdit = { editingMessage = msg },
            onDelete = { vm.deleteMessage(msg.id) },
        )
    }

    // Edit Message Dialog
    editingMessage?.let { msg ->
        EditMessageDialog(
            message = msg,
            onDismiss = { editingMessage = null },
            onSave = { newBody ->
                vm.editMessage(msg.id, newBody)
                editingMessage = null
            },
        )
    }

    // Forward Message Dialog
    state.forwardingMessage?.let { msg ->
        ForwardMessageDialog(
            message = msg,
            channels = state.channels,
            onDismiss = { vm.openForwardDialog(null) },
            onForward = { targetChannelId, note -> vm.forwardMessage(msg, targetChannelId, note) },
        )
    }

    // Image Lightbox Dialog
    state.lightboxAttachment?.let { att ->
        ImageLightboxDialog(
            attachment = att,
            onDismiss = { vm.openLightbox(null) },
        )
    }

    // Channel Details Sheet
    if (showChannelDetails && state.activeChannel != null) {
        val ch = state.activeChannel!!
        ChannelDetailsSheet(
            channel = ch,
            state = state,
            onDismiss = { showChannelDetails = false },
            onJumpToMessage = { cid, seq, msgId -> vm.jumpToMessage(cid, seq, msgId) },
            onUnpin = { msgId -> vm.togglePinMessage(ch.id, msgId) },
            onAddMember = { actorId -> vm.addChannelMember(ch.id, actorId) },
            onRemoveMember = { actorId -> vm.removeChannelMember(ch.id, actorId) },
            onImageClick = { att -> vm.openLightbox(att) },
            onInspectAgent = { ag -> vm.inspectAgent(ag) },
        )
    }

    // Threads Sheet
    if (showThreadsSheet) {
        ThreadsSheet(
            threads = state.threads,
            actorsById = state.actorsById,
            onDismiss = { showThreadsSheet = false },
            onSelectThread = { summary ->
                vm.jumpToMessage(summary.channelId, summary.root.seq, summary.root.id)
                threadRoot = summary.root
                threadChannelId = summary.channelId
                threadChannelName = summary.channelName
            },
        )
    }

    // Activity Sheet
    if (showActivitySheet) {
        ActivitySheet(
            items = state.activityItems,
            actorsById = state.actorsById,
            onDismiss = { showActivitySheet = false },
            onJumpToMessage = { cid, seq, msgId -> vm.jumpToMessage(cid, seq, msgId) },
        )
    }

    // Later / Bookmarks Sheet
    if (showLaterSheet) {
        LaterSheet(
            bookmarks = state.bookmarks,
            actorsById = state.actorsById,
            onDismiss = { showLaterSheet = false },
            onJumpToMessage = { cid, seq, msgId -> vm.jumpToMessage(cid, seq, msgId) },
            onRemoveBookmark = { msgId -> vm.toggleBookmark(msgId) },
        )
    }

    // Reminders & Scheduled Sheet
    if (showRemindersSheet) {
        RemindersAndScheduledSheet(
            reminders = state.reminders,
            scheduledMessages = state.scheduledMessages,
            channels = state.channels,
            activeChannelId = state.activeChannelId,
            onDismiss = { showRemindersSheet = false },
            onCreateReminder = { cid, text, remindAt -> vm.createReminder(cid, text, remindAt) },
            onDeleteReminder = { remId -> vm.deleteReminder(remId) },
            onCancelScheduled = { schedId -> vm.cancelScheduledMessage(schedId) },
        )
    }

    // Group DM Picker Dialog
    if (showGroupDmPicker) {
        GroupDmPickerDialog(
            actors = state.actors,
            myActorId = state.me?.id,
            onlineActorIds = state.onlineActorIds,
            onDismiss = { showGroupDmPicker = false },
            onCreateDm = { ids ->
                vm.openGroupDm(ids)
                showGroupDmPicker = false
            },
        )
    }

    // Status & DND Dialog
    if (showStatusDialog) {
        StatusAndDndDialog(
            me = state.me,
            dndUntil = state.dndUntil,
            onDismiss = { showStatusDialog = false },
            onSaveStatus = { text, emoji -> vm.updateStatus(text, emoji) },
            onClearStatus = { vm.updateStatus("", "") },
            onSetDnd = { minutes -> vm.setDnd(minutes) },
        )
    }

    // Search Dialog
    if (showSearch) {
        SearchDialog(
            onSearch = { query -> vm.search(query) },
            onDismiss = { showSearch = false },
            onJumpToHit = { hit -> vm.jumpToMessage(hit.channelId, hit.seq, hit.id) },
        )
    }

    // New Channel Dialog
    if (showNewChannel) {
        var name by remember { mutableStateOf("") }
        var topic by remember { mutableStateOf("") }
        var isPrivate by remember { mutableStateOf(false) }
        AlertDialog(
            onDismissRequest = { showNewChannel = false },
            title = { Text("New Channel") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(value = name, onValueChange = { name = it }, label = { Text("Name") }, singleLine = true)
                    OutlinedTextField(value = topic, onValueChange = { topic = it }, label = { Text("Topic") }, singleLine = true)
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(checked = isPrivate, onCheckedChange = { isPrivate = it })
                        Text("Private channel")
                    }
                }
            },
            confirmButton = {
                Button(
                    enabled = name.isNotBlank(),
                    onClick = {
                        vm.createChannel(name.trim(), isPrivate, topic.trim())
                        showNewChannel = false
                    },
                ) { Text("Create") }
            },
            dismissButton = { TextButton(onClick = { showNewChannel = false }) { Text("Cancel") } },
        )
    }

    // Thread Sheet
    threadRoot?.let { root ->
        val cid = threadChannelId ?: root.channelId
        val liveRoot = state.messagesByChannel[cid]?.firstOrNull { it.id == root.id } ?: root
        ThreadSheet(
            root = liveRoot,
            channelName = threadChannelName.ifBlank { state.activeChannel?.name ?: "channel" },
            actors = state.actors,
            actorsById = state.actorsById,
            onlineActorIds = state.onlineActorIds,
            agentState = state.agentState,
            threadTypingLabels = state.threadTypingLabels(root.id),
            myActorId = state.me?.id,
            canResolveDrafts = state.canResolveDrafts,
            onTyping = { vm.notifyThreadTyping(cid, root.id) },
            onLoadReplies = { vm.listReplies(root.id, channelId = cid) },
            onSendReply = { body, broadcast, internal ->
                vm.sendReply(
                    root.id,
                    body,
                    alsoSendToChannel = if (internal) false else broadcast,
                    internal = internal,
                    channelId = cid,
                )
            },
            onSendDraft = { draftId, chId, editedBody -> vm.sendDraft(draftId, chId, editedBody) },
            onDiscardDraft = { draftId, chId -> vm.discardDraft(draftId, chId) },
            onStaleDraft = { chId, draftId, notice ->
                vm.removeStaleDraft(chId, draftId)
                vm.showStatusNotice(notice)
            },
            onAcceptSuggestion = { sug -> vm.acceptSuggestion(sug) },
            onDismissSuggestion = { sug -> vm.dismissSuggestion(sug) },
            onStaleSuggestion = { chId, sugId, notice ->
                vm.removeStaleSuggestion(chId, sugId)
                vm.showStatusNotice(notice)
            },
            onInspectAgent = { ag -> vm.inspectAgent(ag) },
            onDismiss = { threadRoot = null },
        )
    }

    // Agent Profile Sheet
    state.inspectedAgent?.let { ag ->
        AgentProfileSheet(
            agent = ag,
            state = state,
            onDismiss = { vm.inspectAgent(null) },
            onMessageAgent = { target -> vm.openDm(target) },
            onLoadProfile = { id -> vm.loadAgentProfile(id) },
            onTogglePause = { id, paused -> vm.setAgentPaused(id, paused) },
            onOpenSettings = { target -> settingsTargetAgent = target },
            onRevoke = { id -> vm.revokeAgent(id) },
        )
    }

    // Agent Settings Sheet (Owner / Admin)
    settingsTargetAgent?.let { ag ->
        AgentSettingsSheet(
            agent = ag,
            state = state,
            onDismiss = { settingsTargetAgent = null },
            onLoadProfile = { id -> vm.loadAgentProfile(id) },
            onSaveProfile = { id, patch -> vm.updateAgentProfile(id, patch) },
            onTogglePause = { id, paused -> vm.setAgentPaused(id, paused) },
            onRevoke = { id -> vm.revokeAgent(id) },
            onLoadAutonomy = { id -> vm.listAgentAutonomy(id) },
            onSetChannelAutonomy = { id, cid, level -> vm.setAgentChannelAutonomy(id, cid, level) },
            onLoadAutomations = { id -> vm.listAutomations(id) },
            onCreateAutomation = { req -> vm.createAutomation(req) },
            onUpdateAutomation = { id, patch -> vm.updateAutomation(id, patch) },
            onDeleteAutomation = { id -> vm.deleteAutomation(id) },
            onRunAutomationNow = { id -> vm.runAutomationNow(id) },
        )
    }

    // Create Agent Dialog
    if (showCreateAgent) {
        CreateAgentDialog(
            channels = state.channels,
            onDismiss = { showCreateAgent = false },
            onCreateAgent = { req, channelIds -> vm.createAgent(req, channelIds) },
        )
    }

    // Jam Dialog (Audio, Video & Screen Share)
    if (showJamSheet && state.joinedJam != null) {
        JamDialog(
            jam = state.joinedJam!!,
            transcripts = state.jamTranscripts,
            actorsById = state.actorsById,
            onLeave = {
                vm.leaveJam()
                showJamSheet = false
            },
            onEnd = {
                vm.endJam()
                showJamSheet = false
            },
            onDismiss = { showJamSheet = false },
        )
    }
}

@Composable
private fun DrawerChannelRow(
    ch: Channel,
    state: AwenUiState,
    isSelected: Boolean,
    isStarredSection: Boolean,
    onClick: () -> Unit,
) {
    val unread = state.unreadByChannel[ch.id] ?: 0
    val notifLevel = state.notifPrefsByChannel[ch.id] ?: "all"
    val dmPeer = remember(ch, state.actors, state.me) { resolveDmPeer(ch, state.actors, state.me) }

    NavigationDrawerItem(
        label = {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    ch.name,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    color = if (notifLevel == "muted") MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f) else Color.Unspecified,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (!dmPeer?.statusEmoji.isNullOrBlank()) {
                    Text(dmPeer!!.statusEmoji!!, fontSize = 13.sp)
                }
                if (notifLevel == "muted") {
                    Icon(
                        Icons.Default.NotificationsOff,
                        contentDescription = "Muted",
                        modifier = Modifier.size(13.dp),
                        tint = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.45f),
                    )
                } else if (notifLevel == "mentions") {
                    Icon(
                        Icons.Default.NotificationsActive,
                        contentDescription = "Mentions only",
                        modifier = Modifier.size(13.dp),
                        tint = AwenAccent,
                    )
                }
            }
        },
        selected = isSelected,
        icon = {
            when {
                isStarredSection -> Icon(Icons.Default.Star, contentDescription = null, tint = Color(0xFFF59E0B), modifier = Modifier.size(18.dp))
                dmPeer != null -> PresenceAvatar(dmPeer, ch.name, dmPeer.id in state.onlineActorIds, size = 24.dp)
                ch.kind == "group_dm" -> Icon(Icons.Default.Group, contentDescription = null)
                ch.isDM -> Icon(Icons.Default.ChatBubbleOutline, contentDescription = null)
                ch.isPrivate -> Icon(Icons.Default.Lock, contentDescription = null)
                else -> Icon(Icons.Default.Tag, contentDescription = null)
            }
        },
        badge = if (unread > 0) {
            { Badge { Text("$unread") } }
        } else null,
        onClick = onClick,
    )
}
