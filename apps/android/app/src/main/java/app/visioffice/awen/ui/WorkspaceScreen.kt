package app.visioffice.awen.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import app.visioffice.awen.data.Message
import app.visioffice.awen.data.SearchHit
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenAgentCyan
import app.visioffice.awen.ui.theme.AwenGreen
import coil.compose.AsyncImage
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspaceScreen(vm: AwenViewModel, state: AwenUiState) {
    val drawerState = rememberDrawerState(DrawerValue.Closed)
    val scope = rememberCoroutineScope()
    var draft by remember { mutableStateOf("") }
    var showSearch by remember { mutableStateOf(false) }
    var showNewChannel by remember { mutableStateOf(false) }
    var threadRoot by remember { mutableStateOf<Message?>(null) }
    var showJamSheet by remember { mutableStateOf(false) }

    ModalNavigationDrawer(
        drawerState = drawerState,
        drawerContent = {
            ModalDrawerSheet(modifier = Modifier.width(300.dp)) {
                // Workspace Header & Switcher
                var wsExpanded by remember { mutableStateOf(false) }
                Box(modifier = Modifier.fillMaxWidth().padding(14.dp)) {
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

                HorizontalDivider()

                LazyColumn(modifier = Modifier.weight(1f).padding(horizontal = 8.dp)) {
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
                    items(state.channels.filter { !it.isDM }) { ch ->
                        val unread = state.unreadByChannel[ch.id] ?: 0
                        NavigationDrawerItem(
                            label = { Text(ch.name) },
                            selected = ch.id == state.activeChannelId,
                            icon = { Icon(if (ch.isPrivate) Icons.Default.Lock else Icons.Default.Tag, contentDescription = null) },
                            badge = if (unread > 0) {
                                { Badge { Text("$unread") } }
                            } else null,
                            onClick = {
                                vm.selectChannel(ch.id)
                                scope.launch { drawerState.close() }
                            },
                        )
                    }

                    val dms = state.channels.filter { it.isDM }
                    if (dms.isNotEmpty()) {
                        item {
                            Text("DIRECT MESSAGES", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(8.dp))
                        }
                        items(dms) { ch ->
                            val unread = state.unreadByChannel[ch.id] ?: 0
                            NavigationDrawerItem(
                                label = { Text(ch.name) },
                                selected = ch.id == state.activeChannelId,
                                icon = { Icon(Icons.Default.ChatBubbleOutline, contentDescription = null) },
                                badge = if (unread > 0) {
                                    { Badge { Text("$unread") } }
                                } else null,
                                onClick = {
                                    vm.selectChannel(ch.id)
                                    scope.launch { drawerState.close() }
                                },
                            )
                        }
                    }

                    val agents = state.actors.filter { it.isAgent && !it.isRevoked }
                    if (agents.isNotEmpty()) {
                        item { Text("AI AGENTS", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(8.dp)) }
                        items(agents) { ag ->
                            NavigationDrawerItem(
                                label = { Text("${ag.displayName} (@${ag.handle})") },
                                selected = false,
                                icon = { Icon(Icons.Default.SmartToy, contentDescription = null, tint = AwenAgentCyan) },
                                onClick = {
                                    vm.openDm(ag)
                                    scope.launch { drawerState.close() }
                                },
                            )
                        }
                    }

                    val humans = state.actors.filter { !it.isAgent && !it.isRevoked }
                    if (humans.isNotEmpty()) {
                        item { Text("PEOPLE", style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(8.dp)) }
                        items(humans) { person ->
                            NavigationDrawerItem(
                                label = { Text("${person.displayName} (@${person.handle})") },
                                selected = false,
                                icon = { Icon(Icons.Default.Person, contentDescription = null) },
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
                TopAppBar(
                    navigationIcon = {
                        IconButton(onClick = { scope.launch { drawerState.open() } }) {
                            Icon(Icons.Default.Menu, contentDescription = "Channels")
                        }
                    },
                    title = {
                        val ch = state.activeChannel
                        Column {
                            Text(
                                if (ch == null) "Awen" else if (ch.isDM) ch.name else "#${ch.name}",
                                fontWeight = FontWeight.Bold,
                                fontSize = 16.sp,
                            )
                            if (!ch?.topic.isNullOrBlank()) {
                                Text(
                                    ch!!.topic,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                    maxLines = 1,
                                )
                            }
                        }
                    },
                    actions = {
                        IconButton(onClick = { showSearch = true }) {
                            Icon(Icons.Default.Search, contentDescription = "Search")
                        }
                        if (state.activeChannel != null) {
                            IconButton(onClick = {
                                vm.startOrJoinJam()
                                showJamSheet = true
                            }) {
                                val live = state.activeJamByChannel[state.activeChannelId] != null
                                Icon(
                                    Icons.Default.GraphicEq,
                                    contentDescription = "Jam",
                                    tint = if (live) AwenGreen else MaterialTheme.colorScheme.onSurface,
                                )
                            }
                        }
                    },
                )
            },
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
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
                        }) { Text("Join Jam") }
                    }
                }

                LazyColumn(
                    modifier = Modifier.weight(1f).fillMaxWidth().padding(horizontal = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    contentPadding = PaddingValues(vertical = 10.dp),
                ) {
                    items(state.activeMessages, key = { it.id }) { msg ->
                        val author = state.actorsById[msg.authorId]
                        val rx = state.reactionsByMessage[msg.id].orEmpty()
                        val grouped = rx.groupBy { it.emoji }

                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .clickable { threadRoot = msg }
                                .padding(8.dp),
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(author?.displayName ?: msg.authorId, fontWeight = FontWeight.Bold, fontSize = 14.sp)
                                if (author?.isAgent == true) {
                                    Text(
                                        "AGENT",
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = AwenAgentCyan,
                                        modifier = Modifier
                                            .background(AwenAgentCyan.copy(alpha = 0.18f), CircleShape)
                                            .padding(horizontal = 6.dp, vertical = 1.dp),
                                    )
                                }
                            }
                            if (msg.body.isNotBlank()) {
                                Text(msg.body, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.padding(top = 2.dp))
                            }
                            msg.attachments.forEach { att ->
                                if (att.isImage && !att.downloadUrl.isNullOrBlank()) {
                                    AsyncImage(
                                        model = att.downloadUrl,
                                        contentDescription = att.filename,
                                        modifier = Modifier
                                            .padding(top = 6.dp)
                                            .fillMaxWidth()
                                            .heightIn(max = 220.dp)
                                            .clip(RoundedCornerShape(10.dp)),
                                    )
                                }
                            }
                            if (grouped.isNotEmpty() || msg.replyCount > 0) {
                                Row(
                                    modifier = Modifier.padding(top = 6.dp),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    grouped.forEach { (emoji, list) ->
                                        AssistChip(
                                            onClick = { vm.toggleReaction(msg.id, emoji) },
                                            label = { Text("$emoji ${list.size}") },
                                        )
                                    }
                                    if (msg.replyCount > 0) {
                                        AssistChip(
                                            onClick = { threadRoot = msg },
                                            label = { Text("${msg.replyCount} replies") },
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Composer
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = draft,
                        onValueChange = { draft = it },
                        placeholder = { Text("Message ${state.activeChannel?.name ?: ""} (/ commands)") },
                        modifier = Modifier.weight(1f),
                        maxLines = 4,
                    )
                    FilledIconButton(
                        onClick = {
                            val text = draft
                            draft = ""
                            vm.sendMessage(text)
                        },
                        enabled = draft.isNotBlank() && state.activeChannel != null,
                    ) {
                        Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                    }
                }
            }
        }
    }

    if (showSearch) {
        var q by remember { mutableStateOf("") }
        var hits by remember { mutableStateOf<List<SearchHit>>(emptyList()) }
        LaunchedEffect(q) {
            hits = if (q.isBlank()) emptyList() else vm.search(q.trim())
        }
        AlertDialog(
            onDismissRequest = { showSearch = false },
            title = { Text("Search Messages & Jam Transcripts") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(value = q, onValueChange = { q = it }, label = { Text("Query") }, singleLine = true)
                    LazyColumn(modifier = Modifier.heightIn(max = 260.dp)) {
                        items(hits) { h ->
                            Column(
                                modifier = Modifier.fillMaxWidth().clickable {
                                    vm.selectChannel(h.channelId)
                                    showSearch = false
                                }.padding(vertical = 6.dp),
                            ) {
                                Text(h.source, style = MaterialTheme.typography.labelSmall, color = AwenAccent)
                                Text(h.snippet, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showSearch = false }) { Text("Close") } },
        )
    }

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

    threadRoot?.let { root ->
        var replies by remember(root.id) { mutableStateOf<List<Message>>(emptyList()) }
        var replyDraft by remember(root.id) { mutableStateOf("") }
        LaunchedEffect(root.id) { replies = vm.listReplies(root.id) }
        AlertDialog(
            onDismissRequest = { threadRoot = null },
            title = { Text("Thread") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(root.body, fontWeight = FontWeight.SemiBold)
                    HorizontalDivider()
                    LazyColumn(modifier = Modifier.heightIn(max = 200.dp)) {
                        items(replies) { r ->
                            Text("${state.actorsById[r.authorId]?.displayName ?: r.authorId}: ${r.body}", style = MaterialTheme.typography.bodySmall)
                        }
                    }
                    OutlinedTextField(value = replyDraft, onValueChange = { replyDraft = it }, label = { Text("Reply") })
                }
            },
            confirmButton = {
                Button(
                    enabled = replyDraft.isNotBlank(),
                    onClick = {
                        val txt = replyDraft.trim()
                        replyDraft = ""
                        scope.launch {
                            vm.sendReply(root.id, txt)?.let { replies = replies + it }
                        }
                    },
                ) { Text("Reply") }
            },
            dismissButton = { TextButton(onClick = { threadRoot = null }) { Text("Close") } },
        )
    }

    if (showJamSheet && state.joinedJam != null) {
        val jam = state.joinedJam!!
        val context = LocalContext.current
        val jamAudio = remember(jam.jam.id) { LiveKitJamController(context.applicationContext, scope) }
        val audioState by jamAudio.audio.collectAsState()
        val micPermissionLauncher = rememberLauncherForActivityResult(
            ActivityResultContracts.RequestPermission(),
        ) { granted ->
            jamAudio.connect(jam.livekitUrl, jam.token, enableMic = granted)
        }

        LaunchedEffect(jam.jam.id) {
            val hasMic = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            if (hasMic) {
                jamAudio.connect(jam.livekitUrl, jam.token, enableMic = true)
            } else {
                micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
            }
        }
        DisposableEffect(jam.jam.id) {
            onDispose { jamAudio.disconnect() }
        }

        AlertDialog(
            onDismissRequest = {
                jamAudio.disconnect()
                showJamSheet = false
            },
            title = { Text(jam.jam.title) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        when {
                            audioState.connected -> "Connected · ${audioState.participants.size} in Jam"
                            audioState.connecting -> "Connecting to LiveKit..."
                            else -> "Audio disconnected"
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
                    audioState.error?.let { err ->
                        Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilledTonalButton(
                            enabled = audioState.connected,
                            onClick = { jamAudio.toggleMicrophone() },
                        ) {
                            Icon(
                                if (audioState.micEnabled) Icons.Default.Mic else Icons.Default.MicOff,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(if (audioState.micEnabled) "Mute" else "Unmute")
                        }
                    }
                    HorizontalDivider()
                    LazyColumn(modifier = Modifier.heightIn(max = 200.dp)) {
                        items(state.jamTranscripts) { tr ->
                            Text("${tr.speakerLabel}: ${tr.text}", style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            },
            confirmButton = {
                Button(onClick = {
                    jamAudio.disconnect()
                    vm.leaveJam()
                    showJamSheet = false
                }) { Text("Leave") }
            },
            dismissButton = {
                TextButton(onClick = {
                    jamAudio.disconnect()
                    vm.endJam()
                    showJamSheet = false
                }) { Text("End Jam", color = MaterialTheme.colorScheme.error) }
            },
        )
    }
}
