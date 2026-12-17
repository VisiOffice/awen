package app.visioffice.awen.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.visioffice.awen.data.*
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenAgentCyan
import app.visioffice.awen.ui.theme.AwenBgSurface
import app.visioffice.awen.ui.theme.AwenGreen
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import java.util.TimeZone

// MARK: - Agent Profile Sheet

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun AgentProfileSheet(
    agent: Actor,
    state: AwenUiState,
    onDismiss: () -> Unit,
    onMessageAgent: (Actor) -> Unit,
    onLoadProfile: suspend (String) -> Result<AgentProfile>,
    onTogglePause: suspend (actorId: String, paused: Boolean) -> Result<AgentProfile>,
    onOpenSettings: (Actor) -> Unit,
    onRevoke: suspend (String) -> Result<Unit>,
) {
    val scope = rememberCoroutineScope()
    val latestActor = state.actorsById[agent.id] ?: agent
    val profile = state.agentState.profilesById[agent.id]
    val isPaused = state.agentState.isAgentPaused(agent.id)
    val isWorking = state.agentState.isAgentWorking(agent.id)
    val clientName = state.agentState.clientNameFor(agent.id)
    val canManage = state.canManageAgent(latestActor)
    val owner = latestActor.ownerActorId?.let { state.actorsById[it] }

    var isLoading by remember(agent.id) { mutableStateOf(profile == null) }
    var loadError by remember(agent.id) { mutableStateOf<String?>(null) }
    var busyPause by remember(agent.id) { mutableStateOf(false) }
    var showRevokeConfirm by remember(agent.id) { mutableStateOf(false) }
    var busyRevoke by remember(agent.id) { mutableStateOf(false) }

    LaunchedEffect(agent.id) {
        isLoading = true
        loadError = null
        onLoadProfile(agent.id).onFailure { err ->
            loadError = err.message ?: "Failed to load agent profile"
        }
        isLoading = false
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = 620.dp)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            // Header
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                PresenceAvatar(
                    actor = latestActor,
                    fallbackLabel = latestActor.displayName,
                    isOnline = latestActor.id in state.onlineActorIds,
                    size = 48.dp,
                    showPresenceDot = false,
                )
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = latestActor.displayName,
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        AgentAIBadge()
                        if (isPaused) AgentPausedBadge()
                        else if (isWorking) AgentWorkingBadge()
                    }
                    Text(
                        text = "@${latestActor.handle}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                    )
                }
            }

            if (latestActor.isRevoked) {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = MaterialTheme.colorScheme.error.copy(alpha = 0.14f),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        "This agent has been revoked and can no longer act.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.padding(10.dp),
                    )
                }
            } else if (isPaused) {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = AwenAmber.copy(alpha = 0.14f),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        "Paused — won't reply, set live status, or run automations until resumed.",
                        style = MaterialTheme.typography.bodySmall,
                        color = AwenAmber,
                        modifier = Modifier.padding(10.dp),
                    )
                }
            }

            loadError?.let { err ->
                Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            }

            if (!latestActor.isRevoked) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilledTonalButton(
                        onClick = {
                            onDismiss()
                            onMessageAgent(latestActor)
                        },
                        modifier = Modifier.weight(1f),
                    ) {
                        Icon(Icons.Default.ChatBubbleOutline, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Message")
                    }
                    if (canManage) {
                        Button(
                            onClick = {
                                onDismiss()
                                onOpenSettings(latestActor)
                            },
                            modifier = Modifier.weight(1f),
                        ) {
                            Icon(Icons.Default.Tune, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Settings")
                        }
                    }
                }
            }

            // Configuration details
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = AwenBgSurface,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("CONFIGURATION", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f))
                    ProfileInfoRow(
                        label = "Owner",
                        value = owner?.let { "${it.displayName} (@${it.handle})" } ?: (latestActor.ownerActorId ?: "—"),
                    )
                    ProfileInfoRow(
                        label = "State",
                        value = when {
                            latestActor.isRevoked -> "Revoked"
                            isPaused -> "Paused"
                            isWorking -> "Working"
                            else -> "Active"
                        },
                        valueColor = when {
                            latestActor.isRevoked -> MaterialTheme.colorScheme.error
                            isPaused -> AwenAmber
                            isWorking -> AwenGreen
                            else -> MaterialTheme.colorScheme.onSurface.copy(alpha = 0.8f)
                        },
                    )
                    ProfileInfoRow(
                        label = "Autonomy",
                        value = if (isLoading && profile == null) "Loading…" else AgentAutonomy.displayName(profile?.autonomy),
                    )
                    ProfileInfoRow(
                        label = "Send Mode",
                        value = if (isLoading && profile == null) "Loading…" else AgentSendMode.displayName(profile?.sendMode),
                    )
                    ProfileInfoRow(
                        label = "Runtime",
                        value = if (isLoading && profile == null) "Loading…" else AgentRuntime.displayName(profile?.runtime, clientName),
                    )
                    ProfileInfoRow(
                        label = "Model",
                        value = if (isLoading && profile == null) "Loading…" else (profile?.normalizedModel ?: "Workspace default"),
                    )
                    ProfileInfoRow(
                        label = "Daily Turn Budget",
                        value = if (isLoading && profile == null) "Loading…" else profile?.dailyTurnBudget?.let { "$it turns / day" } ?: "Unlimited",
                    )
                }
            }

            // Instructions
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = AwenBgSurface,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("INSTRUCTIONS", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f))
                    val instr = profile?.instructions?.trim().orEmpty()
                    Text(
                        text = when {
                            isLoading && profile == null -> "Loading instructions…"
                            instr.isNotEmpty() -> instr
                            else -> "No instructions configured yet."
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = if (instr.isNotEmpty()) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                    )
                }
            }

            // Allowed tools summary
            val effectiveTools = profile?.effectiveAllowedTools ?: AgentDefaults.DEFAULT_ALLOWED_TOOLS
            val toolsSummary = when {
                profile == null || profile.isUsingDefaultAllowedTools -> "Safe default set"
                effectiveTools.isEmpty() -> "All tools denied"
                else -> "Custom (${effectiveTools.size})"
            }
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = AwenBgSurface,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            "ALLOWED TOOLS",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                            modifier = Modifier.weight(1f),
                        )
                        Text(
                            toolsSummary,
                            style = MaterialTheme.typography.labelSmall,
                            color = AwenAgentCyan,
                        )
                    }
                    if (effectiveTools.isEmpty()) {
                        Text("No tools enabled.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f))
                    } else {
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            effectiveTools.forEach { tid ->
                                val label = AgentDefaults.TOOL_OPTIONS.firstOrNull { it.id == tid }?.label ?: tid
                                Surface(
                                    shape = RoundedCornerShape(6.dp),
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f),
                                ) {
                                    Text(
                                        label,
                                        style = MaterialTheme.typography.labelSmall,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Owner/Admin quick pause & revoke controls
            if (canManage) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    OutlinedButton(
                        enabled = !busyPause && !busyRevoke,
                        onClick = {
                            if (busyPause || busyRevoke) return@OutlinedButton
                            busyPause = true
                            loadError = null
                            scope.launch {
                                try {
                                    onTogglePause(latestActor.id, !isPaused).onFailure { err ->
                                        loadError = err.message ?: "Failed to update pause state"
                                    }
                                } finally {
                                    busyPause = false
                                }
                            }
                        },
                        modifier = Modifier.weight(1f),
                    ) {
                        Icon(
                            if (isPaused) Icons.Default.PlayArrow else Icons.Default.Pause,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(if (isPaused) "Resume" else "Pause")
                    }
                    OutlinedButton(
                        enabled = !busyPause && !busyRevoke,
                        onClick = {
                            if (busyPause || busyRevoke) return@OutlinedButton
                            showRevokeConfirm = true
                        },
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        modifier = Modifier.weight(1f),
                    ) {
                        Icon(Icons.Default.Block, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("Revoke")
                    }
                }
            }
        }
    }

    if (showRevokeConfirm) {
        AlertDialog(
            onDismissRequest = { if (!busyRevoke) showRevokeConfirm = false },
            title = { Text("Revoke @${latestActor.handle}?") },
            text = {
                Text("This permanently revokes the agent's token and stops it from posting, replying, or running automations.")
            },
            confirmButton = {
                Button(
                    enabled = !busyRevoke,
                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                    onClick = {
                        if (busyRevoke) return@Button
                        busyRevoke = true
                        scope.launch {
                            try {
                                onRevoke(latestActor.id)
                                    .onSuccess {
                                        showRevokeConfirm = false
                                        onDismiss()
                                    }
                                    .onFailure { err ->
                                        loadError = err.message ?: "Revoke failed"
                                        showRevokeConfirm = false
                                    }
                            } finally {
                                busyRevoke = false
                            }
                        }
                    },
                ) { Text("Revoke") }
            },
            dismissButton = {
                TextButton(enabled = !busyRevoke, onClick = { if (!busyRevoke) showRevokeConfirm = false }) { Text("Cancel") }
            },
        )
    }
}

@Composable
private fun ProfileInfoRow(
    label: String,
    value: String,
    valueColor: Color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.85f),
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
            maxLines = 1,
        )
        Text(
            text = value,
            style = MaterialTheme.typography.bodySmall,
            fontWeight = FontWeight.Medium,
            color = valueColor,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.End,
            modifier = Modifier
                .weight(1f, fill = false)
                .padding(start = 12.dp),
        )
    }
}

// MARK: - Create Agent Dialog (with one-time token display)

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun CreateAgentDialog(
    channels: List<Channel>,
    onDismiss: () -> Unit,
    onCreateAgent: suspend (AgentCreateRequest, List<String>) -> Result<AgentCreationOutcome>,
) {
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    val selectableChannels = remember(channels) { channels.filter { !it.isDM } }

    var handle by remember { mutableStateOf("") }
    var displayName by remember { mutableStateOf("") }
    var instructions by remember { mutableStateOf("") }
    var autonomy by remember { mutableStateOf(AgentAutonomy.ON_REQUEST.wireValue) }
    var sendMode by remember { mutableStateOf(AgentSendMode.DRAFT.wireValue) }
    var runtime by remember { mutableStateOf(AgentRuntime.HOSTED.wireValue) }
    var selectedChannelIds by remember {
        mutableStateOf(
            selectableChannels.firstOrNull { it.name == "general" }?.id?.let { setOf(it) } ?: emptySet(),
        )
    }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var outcome by remember { mutableStateOf<AgentCreationOutcome?>(null) }
    var copiedToken by remember { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = { if (!busy && outcome == null) onDismiss() },
        title = {
            Text(if (outcome == null) "Create AI Agent" else "Agent Created")
        },
        text = {
            val created = outcome
            if (created != null) {
                Column(
                    modifier = Modifier.verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Text(
                        "${created.response.actor.displayName} (@${created.response.actor.handle}) is ready.",
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.SemiBold,
                    )
                    if (created.addedChannelNames.isNotEmpty()) {
                        Text(
                            "Joined: ${created.addedChannelNames.joinToString(", ")}",
                            style = MaterialTheme.typography.bodySmall,
                            color = AwenGreen,
                        )
                    }
                    created.channelWarnings.forEach { warn ->
                        Text(
                            "Warning: $warn",
                            style = MaterialTheme.typography.bodySmall,
                            color = AwenAmber,
                        )
                    }
                    Surface(
                        shape = RoundedCornerShape(8.dp),
                        color = AwenAmber.copy(alpha = 0.12f),
                        border = BorderStroke(1.dp, AwenAmber.copy(alpha = 0.4f)),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Column(modifier = Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                "One-time bearer token (save now — won't be shown again):",
                                style = MaterialTheme.typography.labelSmall,
                                color = AwenAmber,
                                fontWeight = FontWeight.SemiBold,
                            )
                            Text(
                                text = created.response.token,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 11.sp,
                            )
                            OutlinedButton(
                                onClick = {
                                    clipboard.setText(AnnotatedString(created.response.token))
                                    copiedToken = true
                                },
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                            ) {
                                Icon(
                                    if (copiedToken) Icons.Default.Check else Icons.Default.ContentCopy,
                                    contentDescription = null,
                                    modifier = Modifier.size(14.dp),
                                )
                                Spacer(Modifier.width(6.dp))
                                Text(if (copiedToken) "Copied" else "Copy token", fontSize = 12.sp)
                            }
                        }
                    }
                }
            } else {
                Column(
                    modifier = Modifier
                        .heightIn(max = 460.dp)
                        .verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    error?.let { err ->
                        Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    }
                    OutlinedTextField(
                        value = handle,
                        onValueChange = { handle = it.lowercase().replace(" ", "-") },
                        label = { Text("Handle (e.g. scout)") },
                        prefix = { Text("@") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = displayName,
                        onValueChange = { displayName = it },
                        label = { Text("Display name") },
                        placeholder = { Text("Scout") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = instructions,
                        onValueChange = { instructions = it },
                        label = { Text("Role & instructions") },
                        placeholder = { Text("Summarize discussions and answer team questions…") },
                        minLines = 2,
                        maxLines = 5,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    Text("Autonomy", style = MaterialTheme.typography.labelMedium)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        AgentAutonomy.entries.forEach { opt ->
                            FilterChip(
                                selected = autonomy == opt.wireValue,
                                onClick = { autonomy = opt.wireValue },
                                label = { Text(opt.displayName, fontSize = 12.sp) },
                            )
                        }
                    }

                    Text("Send Mode", style = MaterialTheme.typography.labelMedium)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        AgentSendMode.entries.forEach { opt ->
                            FilterChip(
                                selected = sendMode == opt.wireValue,
                                onClick = { sendMode = opt.wireValue },
                                label = { Text(opt.displayName, fontSize = 12.sp) },
                            )
                        }
                    }

                    Text("Runtime", style = MaterialTheme.typography.labelMedium)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        AgentRuntime.entries.forEach { opt ->
                            FilterChip(
                                selected = runtime == opt.wireValue,
                                onClick = { runtime = opt.wireValue },
                                label = { Text(opt.displayName, fontSize = 12.sp) },
                            )
                        }
                    }

                    if (selectableChannels.isNotEmpty()) {
                        Text("Channels to join", style = MaterialTheme.typography.labelMedium)
                        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            selectableChannels.forEach { ch ->
                                val checked = ch.id in selectedChannelIds
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(6.dp))
                                        .clickable {
                                            selectedChannelIds = if (checked) selectedChannelIds - ch.id else selectedChannelIds + ch.id
                                        }
                                        .padding(vertical = 2.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Checkbox(
                                        checked = checked,
                                        onCheckedChange = { isChecked ->
                                            selectedChannelIds = if (isChecked) selectedChannelIds + ch.id else selectedChannelIds - ch.id
                                        },
                                    )
                                    Text("#${ch.name}", style = MaterialTheme.typography.bodySmall)
                                }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            if (outcome != null) {
                Button(onClick = onDismiss) { Text("Done") }
            } else {
                Button(
                    enabled = !busy && handle.trim().isNotEmpty(),
                    onClick = {
                        if (busy) return@Button
                        val cleanHandle = handle.trim()
                        if (cleanHandle.isEmpty()) return@Button
                        busy = true
                        error = null
                        scope.launch {
                            try {
                                val req = AgentCreateRequest(
                                    handle = cleanHandle,
                                    displayName = displayName.trim().ifEmpty { cleanHandle },
                                    instructions = instructions.trim(),
                                    autonomy = autonomy,
                                    sendMode = sendMode,
                                    runtime = runtime,
                                )
                                onCreateAgent(req, selectedChannelIds.toList())
                                    .onSuccess { outcome = it }
                                    .onFailure { err -> error = err.message ?: "Failed to create agent" }
                            } finally {
                                busy = false
                            }
                        }
                    },
                ) {
                    if (busy) {
                        CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                    } else {
                        Text("Create")
                    }
                }
            }
        },
        dismissButton = {
            if (outcome == null) {
                TextButton(enabled = !busy, onClick = { if (!busy) onDismiss() }) { Text("Cancel") }
            }
        },
    )
}

// MARK: - Agent Settings Sheet (Owner / Admin: Profile, Per-Channel Autonomy, Automations)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun AgentSettingsSheet(
    agent: Actor,
    state: AwenUiState,
    onDismiss: () -> Unit,
    onLoadProfile: suspend (String) -> Result<AgentProfile>,
    onSaveProfile: suspend (actorId: String, patch: AgentProfilePatch) -> Result<AgentProfile>,
    onTogglePause: suspend (actorId: String, paused: Boolean) -> Result<AgentProfile>,
    onRevoke: suspend (String) -> Result<Unit>,
    onLoadAutonomy: suspend (String) -> Result<AgentAutonomyListResponse>,
    onSetChannelAutonomy: suspend (actorId: String, channelId: String, autonomy: String?) -> Result<ChannelAutonomyResponse>,
    onLoadAutomations: suspend (String) -> Result<List<AgentAutomation>>,
    onCreateAutomation: suspend (AgentAutomationCreate) -> Result<AgentAutomation>,
    onUpdateAutomation: suspend (String, AgentAutomationPatch) -> Result<AgentAutomation>,
    onDeleteAutomation: suspend (String) -> Result<Unit>,
    onRunAutomationNow: suspend (String) -> Result<AutomationRunResponse>,
) {
    val scope = rememberCoroutineScope()
    val latestActor = state.actorsById[agent.id] ?: agent
    val existingProfile = state.agentState.profilesById[agent.id]
    val isPaused = state.agentState.isAgentPaused(agent.id)
    val nonDmChannels = remember(state.channels) { state.channels.filter { !it.isDM } }

    var tab by remember(agent.id) { mutableIntStateOf(0) }
    var bannerError by remember(agent.id) { mutableStateOf<String?>(null) }
    var bannerNotice by remember(agent.id) { mutableStateOf<String?>(null) }

    // Profile form state
    var initializedProfile by remember(agent.id) { mutableStateOf(false) }
    var loadingProfile by remember(agent.id) { mutableStateOf(existingProfile == null) }
    var profileLoadError by remember(agent.id) { mutableStateOf<String?>(null) }
    var profileDirty by remember(agent.id) { mutableStateOf(false) }
    var instructions by remember(agent.id) { mutableStateOf(existingProfile?.instructions.orEmpty()) }
    var model by remember(agent.id) { mutableStateOf(existingProfile?.normalizedModel.orEmpty()) }
    var autonomy by remember(agent.id) { mutableStateOf(existingProfile?.autonomy ?: AgentAutonomy.ON_REQUEST.wireValue) }
    var sendMode by remember(agent.id) { mutableStateOf(existingProfile?.sendMode ?: AgentSendMode.DRAFT.wireValue) }
    var runtime by remember(agent.id) { mutableStateOf(existingProfile?.runtime ?: AgentRuntime.HOSTED.wireValue) }
    var dailyBudgetText by remember(agent.id) { mutableStateOf(existingProfile?.dailyTurnBudget?.toString().orEmpty()) }
    var selectedTools by remember(agent.id) {
        mutableStateOf((existingProfile?.effectiveAllowedTools ?: AgentDefaults.DEFAULT_ALLOWED_TOOLS).toSet())
    }
    var savingProfile by remember(agent.id) { mutableStateOf(false) }
    var showRevokeConfirm by remember(agent.id) { mutableStateOf(false) }

    // Per-channel autonomy state
    var channelOverrides by remember(agent.id) { mutableStateOf<Map<String, String>>(emptyMap()) }
    var loadingAutonomy by remember(agent.id) { mutableStateOf(false) }
    var busyChannelIds by remember(agent.id) { mutableStateOf<Set<String>>(emptySet()) }

    // Automations state
    var automations by remember(agent.id) { mutableStateOf<List<AgentAutomation>>(emptyList()) }
    var loadingAutomations by remember(agent.id) { mutableStateOf(false) }
    var editingAutomation by remember(agent.id) { mutableStateOf<AgentAutomation?>(null) }
    var showAutomationForm by remember(agent.id) { mutableStateOf(false) }
    var busyAutomationIds by remember(agent.id) { mutableStateOf<Set<String>>(emptySet()) }

    val profileLoaded = existingProfile != null || initializedProfile

    suspend fun fetchProfile() {
        loadingProfile = true
        profileLoadError = null
        try {
            onLoadProfile(agent.id)
                .onSuccess { p ->
                    profileLoadError = null
                    if (!profileDirty) {
                        instructions = p.instructions
                        model = p.normalizedModel.orEmpty()
                        autonomy = p.autonomy
                        sendMode = p.sendMode
                        runtime = p.runtime
                        dailyBudgetText = p.dailyTurnBudget?.toString().orEmpty()
                        selectedTools = p.effectiveAllowedTools.toSet()
                    }
                    initializedProfile = true
                }
                .onFailure { err ->
                    val msg = err.message ?: "Failed to load agent profile"
                    profileLoadError = msg
                    bannerError = msg
                }
        } finally {
            loadingProfile = false
        }
    }

    LaunchedEffect(agent.id) {
        loadingAutonomy = true
        loadingAutomations = true
        coroutineScope {
            launch { fetchProfile() }
            launch {
                try {
                    onLoadAutonomy(agent.id)
                        .onSuccess { res ->
                            channelOverrides = res.overrides.associate { it.channelId to it.autonomy }
                        }
                        .onFailure { err ->
                            bannerError = err.message ?: "Failed to load channel autonomy"
                        }
                } finally {
                    loadingAutonomy = false
                }
            }
            launch {
                try {
                    onLoadAutomations(agent.id)
                        .onSuccess { list ->
                            automations = list
                        }
                        .onFailure { err ->
                            bannerError = err.message ?: "Failed to load automations"
                        }
                } finally {
                    loadingAutomations = false
                }
            }
        }
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 420.dp, max = 640.dp)
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    "${latestActor.displayName} Settings",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (isPaused) AgentPausedBadge()
            }
            Spacer(Modifier.height(8.dp))

            bannerError?.let { err ->
                Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(bottom = 6.dp))
            }
            bannerNotice?.let { note ->
                Text(note, style = MaterialTheme.typography.bodySmall, color = AwenGreen, modifier = Modifier.padding(bottom = 6.dp))
            }

            TabRow(selectedTabIndex = tab) {
                Tab(selected = tab == 0, onClick = { tab = 0 }, text = { Text("Profile") })
                Tab(selected = tab == 1, onClick = { tab = 1 }, text = { Text("Channels") })
                Tab(selected = tab == 2, onClick = { tab = 2 }, text = { Text("Automations (${automations.size})") })
            }
            Spacer(Modifier.height(10.dp))

            when (tab) {
                0 -> {
                    if (loadingProfile && !profileLoaded) {
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth()
                                .padding(24.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            CircularProgressIndicator()
                        }
                    } else if (profileLoadError != null && !profileLoaded) {
                        Column(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth()
                                .padding(24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text(
                                profileLoadError ?: "Failed to load agent profile",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.error,
                            )
                            OutlinedButton(
                                enabled = !loadingProfile,
                                onClick = {
                                    if (loadingProfile) return@OutlinedButton
                                    bannerError = null
                                    scope.launch { fetchProfile() }
                                },
                            ) {
                                Text("Retry")
                            }
                        }
                    } else {
                        Column(
                            modifier = Modifier
                                .weight(1f)
                                .verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            if (profileLoadError != null) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Text(
                                        "Couldn't refresh latest settings. Retry before saving.",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.error,
                                        modifier = Modifier.weight(1f),
                                    )
                                    OutlinedButton(
                                        enabled = !loadingProfile,
                                        onClick = {
                                            if (loadingProfile) return@OutlinedButton
                                            bannerError = null
                                            scope.launch { fetchProfile() }
                                        },
                                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                                    ) {
                                        Text("Retry", fontSize = 11.sp)
                                    }
                                }
                            }
                            OutlinedTextField(
                                value = instructions,
                                onValueChange = {
                                    instructions = it
                                    profileDirty = true
                                },
                                label = { Text("Role & instructions") },
                                minLines = 3,
                                maxLines = 8,
                                modifier = Modifier.fillMaxWidth(),
                            )

                            OutlinedTextField(
                                value = model,
                                onValueChange = {
                                    model = it
                                    profileDirty = true
                                },
                                label = { Text("Model (blank = workspace default)") },
                                placeholder = { Text("anthropic/claude-opus-5-5") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                AssistChip(
                                    onClick = {
                                        model = ""
                                        profileDirty = true
                                    },
                                    label = { Text("Workspace default", fontSize = 11.sp) },
                                )
                                AgentDefaults.MODEL_SUGGESTIONS.forEach { m ->
                                    AssistChip(
                                        onClick = {
                                            model = m
                                            profileDirty = true
                                        },
                                        label = { Text(m.substringAfter("/"), fontSize = 11.sp) },
                                    )
                                }
                            }

                            Text("Default Autonomy", style = MaterialTheme.typography.labelMedium)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                AgentAutonomy.entries.forEach { opt ->
                                    FilterChip(
                                        selected = autonomy == opt.wireValue,
                                        onClick = {
                                            autonomy = opt.wireValue
                                            profileDirty = true
                                        },
                                        label = { Text(opt.displayName, fontSize = 12.sp) },
                                    )
                                }
                            }

                            Text("Send Mode", style = MaterialTheme.typography.labelMedium)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                AgentSendMode.entries.forEach { opt ->
                                    FilterChip(
                                        selected = sendMode == opt.wireValue,
                                        onClick = {
                                            sendMode = opt.wireValue
                                            profileDirty = true
                                        },
                                        label = { Text(opt.displayName, fontSize = 12.sp) },
                                    )
                                }
                            }

                            Text("Runtime", style = MaterialTheme.typography.labelMedium)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                AgentRuntime.entries.forEach { opt ->
                                    FilterChip(
                                        selected = runtime == opt.wireValue,
                                        onClick = {
                                            runtime = opt.wireValue
                                            profileDirty = true
                                        },
                                        label = { Text(opt.displayName, fontSize = 12.sp) },
                                    )
                                }
                            }

                            OutlinedTextField(
                                value = dailyBudgetText,
                                onValueChange = { v ->
                                    dailyBudgetText = v.filter { it.isDigit() }
                                    profileDirty = true
                                },
                                label = { Text("Daily turn budget (blank = unlimited)") },
                                singleLine = true,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                                modifier = Modifier.fillMaxWidth(),
                            )

                            // Allowed Tools
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text("Allowed Tools", style = MaterialTheme.typography.labelMedium, modifier = Modifier.weight(1f))
                                TextButton(
                                    onClick = {
                                        selectedTools = AgentDefaults.DEFAULT_ALLOWED_TOOLS.toSet()
                                        profileDirty = true
                                    },
                                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp),
                                ) {
                                    Text("Reset safe defaults", fontSize = 11.sp)
                                }
                            }
                            Surface(
                                shape = RoundedCornerShape(10.dp),
                                color = AwenBgSurface,
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Column(modifier = Modifier.padding(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    AgentDefaults.TOOL_OPTIONS.forEach { opt ->
                                        val checked = opt.id in selectedTools
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clip(RoundedCornerShape(6.dp))
                                                .clickable {
                                                    selectedTools = if (checked) selectedTools - opt.id else selectedTools + opt.id
                                                    profileDirty = true
                                                }
                                                .padding(vertical = 4.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Checkbox(
                                                checked = checked,
                                                onCheckedChange = { isChecked ->
                                                    selectedTools = if (isChecked) selectedTools + opt.id else selectedTools - opt.id
                                                    profileDirty = true
                                                },
                                            )
                                            Column(modifier = Modifier.weight(1f)) {
                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                                ) {
                                                    Text(opt.label, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
                                                    if (!opt.defaultSafe) {
                                                        Text(
                                                            "opt-in",
                                                            fontSize = 9.sp,
                                                            color = AwenAmber,
                                                            modifier = Modifier
                                                                .background(AwenAmber.copy(alpha = 0.16f), RoundedCornerShape(4.dp))
                                                                .padding(horizontal = 4.dp, vertical = 1.dp),
                                                        )
                                                    }
                                                }
                                                Text(
                                                    opt.description,
                                                    style = MaterialTheme.typography.labelSmall,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                                )
                                            }
                                        }
                                    }
                                }
                            }

                            // Save button
                            Button(
                                enabled = !savingProfile && profileLoaded && profileLoadError == null,
                                modifier = Modifier.fillMaxWidth(),
                                onClick = {
                                    if (savingProfile || !profileLoaded || profileLoadError != null) return@Button
                                    val trimmedBudget = dailyBudgetText.trim()
                                    val budgetField: PatchField<Int> = if (trimmedBudget.isEmpty()) {
                                        PatchField.Clear
                                    } else {
                                        val budgetInt = trimmedBudget.toIntOrNull()
                                        if (budgetInt == null || budgetInt < 0) {
                                            bannerError = "Daily turn budget must be a valid non-negative number or left blank for unlimited."
                                            bannerNotice = null
                                            return@Button
                                        }
                                        PatchField.Set(budgetInt)
                                    }
                                    savingProfile = true
                                    bannerError = null
                                    bannerNotice = null
                                    scope.launch {
                                        try {
                                            val cleanModel = model.trim()
                                            val toolsField = if (AgentDefaults.isUsingDefaultAllowedTools(selectedTools)) {
                                                PatchField.Clear
                                            } else {
                                                PatchField.Set(selectedTools.toList().sorted())
                                            }
                                            val patch = AgentProfilePatch(
                                                instructions = instructions,
                                                model = if (cleanModel.isEmpty()) PatchField.Clear else PatchField.Set(cleanModel),
                                                autonomy = autonomy,
                                                sendMode = sendMode,
                                                runtime = runtime,
                                                dailyTurnBudget = budgetField,
                                                allowedTools = toolsField,
                                            )
                                            onSaveProfile(latestActor.id, patch)
                                                .onSuccess {
                                                    profileDirty = false
                                                    bannerNotice = "Saved profile settings."
                                                }
                                                .onFailure { err -> bannerError = err.message ?: "Save failed" }
                                        } finally {
                                            savingProfile = false
                                        }
                                    }
                                },
                            ) {
                                if (savingProfile) {
                                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                                } else {
                                    Text("Save Changes")
                                }
                            }

                            HorizontalDivider(modifier = Modifier.padding(vertical = 4.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                                OutlinedButton(
                                    enabled = !savingProfile,
                                    onClick = {
                                        if (savingProfile) return@OutlinedButton
                                        savingProfile = true
                                        bannerError = null
                                        bannerNotice = null
                                        val nextPaused = !isPaused
                                        scope.launch {
                                            try {
                                                onTogglePause(latestActor.id, nextPaused)
                                                    .onSuccess { bannerNotice = if (nextPaused) "Agent paused." else "Agent resumed." }
                                                    .onFailure { err -> bannerError = err.message ?: "Action failed" }
                                            } finally {
                                                savingProfile = false
                                            }
                                        }
                                    },
                                    modifier = Modifier.weight(1f),
                                ) {
                                    Icon(
                                        if (isPaused) Icons.Default.PlayArrow else Icons.Default.Pause,
                                        contentDescription = null,
                                        modifier = Modifier.size(16.dp),
                                    )
                                    Spacer(Modifier.width(4.dp))
                                    Text(if (isPaused) "Resume Agent" else "Pause Agent")
                                }
                                OutlinedButton(
                                    enabled = !savingProfile,
                                    colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.error),
                                    onClick = {
                                        if (savingProfile) return@OutlinedButton
                                        showRevokeConfirm = true
                                    },
                                    modifier = Modifier.weight(1f),
                                ) {
                                    Icon(Icons.Default.Block, contentDescription = null, modifier = Modifier.size(16.dp))
                                    Spacer(Modifier.width(4.dp))
                                    Text("Revoke Agent")
                                }
                            }
                        }
                    }
                }
                1 -> {
                    // Per-channel autonomy overrides
                    if (loadingAutonomy) {
                        Box(modifier = Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator()
                        }
                    } else if (nonDmChannels.isEmpty()) {
                        Text(
                            "No workspace channels available.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                        )
                    } else {
                        LazyColumn(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            item {
                                Text(
                                    "Override this agent's default autonomy (${AgentAutonomy.displayName(existingProfile?.autonomy ?: autonomy)}) per channel.",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f),
                                )
                            }
                            items(nonDmChannels, key = { it.id }) { ch ->
                                val overrideVal = channelOverrides[ch.id]
                                val isBusy = ch.id in busyChannelIds
                                Surface(
                                    shape = RoundedCornerShape(10.dp),
                                    color = AwenBgSurface,
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Column(modifier = Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                        Row(verticalAlignment = Alignment.CenterVertically) {
                                            Text("#${ch.name}", fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                                            if (isBusy) {
                                                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                                            }
                                        }
                                        FlowRow(
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                            verticalArrangement = Arrangement.spacedBy(4.dp),
                                        ) {
                                            FilterChip(
                                                selected = overrideVal == null,
                                                enabled = !isBusy,
                                                onClick = {
                                                    if (ch.id in busyChannelIds) return@FilterChip
                                                    busyChannelIds = busyChannelIds + ch.id
                                                    bannerError = null
                                                    scope.launch {
                                                        try {
                                                            onSetChannelAutonomy(latestActor.id, ch.id, null)
                                                                .onSuccess { channelOverrides = channelOverrides - ch.id }
                                                                .onFailure { err -> bannerError = err.message ?: "Failed to update channel autonomy" }
                                                        } finally {
                                                            busyChannelIds = busyChannelIds - ch.id
                                                        }
                                                    }
                                                },
                                                label = { Text("Default", fontSize = 11.sp) },
                                            )
                                            AgentAutonomy.entries.forEach { opt ->
                                                FilterChip(
                                                    selected = overrideVal == opt.wireValue,
                                                    enabled = !isBusy,
                                                    onClick = {
                                                        if (ch.id in busyChannelIds) return@FilterChip
                                                        busyChannelIds = busyChannelIds + ch.id
                                                        bannerError = null
                                                        scope.launch {
                                                            try {
                                                                onSetChannelAutonomy(latestActor.id, ch.id, opt.wireValue)
                                                                    .onSuccess { res ->
                                                                        val ov = res.override
                                                                        channelOverrides = if (ov != null) {
                                                                            channelOverrides + (ch.id to ov)
                                                                        } else {
                                                                            channelOverrides - ch.id
                                                                        }
                                                                    }
                                                                    .onFailure { err -> bannerError = err.message ?: "Failed to update channel autonomy" }
                                                            } finally {
                                                                busyChannelIds = busyChannelIds - ch.id
                                                            }
                                                        }
                                                    },
                                                    label = { Text(opt.displayName, fontSize = 11.sp) },
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                else -> {
                    // Automations tab
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.End,
                        ) {
                            FilledTonalButton(
                                onClick = {
                                    editingAutomation = null
                                    showAutomationForm = true
                                },
                            ) {
                                Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(16.dp))
                                Spacer(Modifier.width(4.dp))
                                Text("New Automation")
                            }
                        }

                        if (loadingAutomations) {
                            Box(modifier = Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                                CircularProgressIndicator()
                            }
                        } else if (automations.isEmpty()) {
                            Box(modifier = Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                                Text(
                                    "No scheduled automations yet.",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                                )
                            }
                        } else {
                            val channelsById = remember(state.channels) { state.channels.associateBy { it.id } }
                            LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                items(automations, key = { it.id }) { auto ->
                                    val chName = channelsById[auto.channelId]?.name ?: auto.channelId
                                    val isBusy = auto.id in busyAutomationIds
                                    Surface(
                                        shape = RoundedCornerShape(10.dp),
                                        color = AwenBgSurface,
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Column(
                                            modifier = Modifier.padding(10.dp),
                                            verticalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Row(verticalAlignment = Alignment.CenterVertically) {
                                                Column(modifier = Modifier.weight(1f)) {
                                                    Text(
                                                        "${auto.schedule} · ${auto.timezone}",
                                                        fontFamily = FontFamily.Monospace,
                                                        fontSize = 12.sp,
                                                        fontWeight = FontWeight.SemiBold,
                                                        color = AwenAgentCyan,
                                                    )
                                                    Text(
                                                        "#$chName",
                                                        style = MaterialTheme.typography.labelSmall,
                                                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
                                                    )
                                                }
                                                Switch(
                                                    checked = auto.enabled,
                                                    enabled = !isBusy,
                                                    onCheckedChange = { nextEnabled ->
                                                        if (auto.id in busyAutomationIds) return@Switch
                                                        busyAutomationIds = busyAutomationIds + auto.id
                                                        bannerError = null
                                                        scope.launch {
                                                            try {
                                                                onUpdateAutomation(auto.id, AgentAutomationPatch(enabled = nextEnabled))
                                                                    .onSuccess { updated ->
                                                                        automations = automations.map { if (it.id == updated.id) updated else it }
                                                                    }
                                                                    .onFailure { err -> bannerError = err.message ?: "Failed to update automation" }
                                                            } finally {
                                                                busyAutomationIds = busyAutomationIds - auto.id
                                                            }
                                                        }
                                                    },
                                                )
                                            }
                                            Text(auto.prompt, style = MaterialTheme.typography.bodySmall)
                                            if (auto.nextRunAt > 0L) {
                                                Text(
                                                    "Next run: ${formatShortTime(auto.nextRunAt)}",
                                                    style = MaterialTheme.typography.labelSmall,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                                                )
                                            }
                                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                                OutlinedButton(
                                                    enabled = !isBusy && !isPaused,
                                                    onClick = {
                                                        if (auto.id in busyAutomationIds || isPaused) return@OutlinedButton
                                                        busyAutomationIds = busyAutomationIds + auto.id
                                                        bannerError = null
                                                        bannerNotice = null
                                                        scope.launch {
                                                            try {
                                                                onRunAutomationNow(auto.id)
                                                                    .onSuccess { res ->
                                                                        automations = automations.map { if (it.id == res.automation.id) res.automation else it }
                                                                        bannerNotice = "Automation triggered."
                                                                    }
                                                                    .onFailure { err -> bannerError = err.message ?: "Failed to trigger automation" }
                                                            } finally {
                                                                busyAutomationIds = busyAutomationIds - auto.id
                                                            }
                                                        }
                                                    },
                                                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                                                ) {
                                                    Icon(Icons.Default.PlayArrow, contentDescription = null, modifier = Modifier.size(14.dp))
                                                    Spacer(Modifier.width(3.dp))
                                                    Text("Run now", fontSize = 11.sp)
                                                }
                                                OutlinedButton(
                                                    enabled = !isBusy,
                                                    onClick = {
                                                        if (auto.id in busyAutomationIds) return@OutlinedButton
                                                        editingAutomation = auto
                                                        showAutomationForm = true
                                                    },
                                                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                                                ) {
                                                    Text("Edit", fontSize = 11.sp)
                                                }
                                                TextButton(
                                                    enabled = !isBusy,
                                                    onClick = {
                                                        if (auto.id in busyAutomationIds) return@TextButton
                                                        busyAutomationIds = busyAutomationIds + auto.id
                                                        bannerError = null
                                                        scope.launch {
                                                            try {
                                                                onDeleteAutomation(auto.id)
                                                                    .onSuccess { automations = automations.filterNot { it.id == auto.id } }
                                                                    .onFailure { err -> bannerError = err.message ?: "Failed to delete automation" }
                                                            } finally {
                                                                busyAutomationIds = busyAutomationIds - auto.id
                                                            }
                                                        }
                                                    },
                                                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 4.dp),
                                                ) {
                                                    Text("Delete", fontSize = 11.sp, color = MaterialTheme.colorScheme.error)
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
    }

    if (showAutomationForm) {
        AutomationEditorDialog(
            agentActorId = latestActor.id,
            existing = editingAutomation,
            channels = nonDmChannels,
            onDismiss = { showAutomationForm = false },
            onSave = { schedule, timezone, channelId, prompt, enabled ->
                val cur = editingAutomation
                val result = if (cur == null) {
                    onCreateAutomation(
                        AgentAutomationCreate(
                            agentActorId = latestActor.id,
                            schedule = schedule,
                            timezone = timezone,
                            channelId = channelId,
                            prompt = prompt,
                            enabled = enabled,
                        ),
                    ).onSuccess { created -> automations = automations + created }
                } else {
                    onUpdateAutomation(
                        cur.id,
                        AgentAutomationPatch(
                            schedule = schedule,
                            timezone = timezone,
                            channelId = channelId,
                            prompt = prompt,
                            enabled = enabled,
                        ),
                    ).onSuccess { updated -> automations = automations.map { if (it.id == updated.id) updated else it } }
                }
                result.map { }
            },
        )
    }

    if (showRevokeConfirm) {
        AlertDialog(
            onDismissRequest = { if (!savingProfile) showRevokeConfirm = false },
            title = { Text("Revoke @${latestActor.handle}?") },
            text = {
                Text("This permanently revokes the agent's token and stops it from posting, replying, or running automations.")
            },
            confirmButton = {
                Button(
                    enabled = !savingProfile,
                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                    onClick = {
                        if (savingProfile) return@Button
                        savingProfile = true
                        scope.launch {
                            try {
                                onRevoke(latestActor.id)
                                    .onSuccess {
                                        showRevokeConfirm = false
                                        onDismiss()
                                    }
                                    .onFailure { err ->
                                        bannerError = err.message ?: "Revoke failed"
                                        showRevokeConfirm = false
                                    }
                            } finally {
                                savingProfile = false
                            }
                        }
                    },
                ) { Text("Revoke") }
            },
            dismissButton = {
                TextButton(enabled = !savingProfile, onClick = { if (!savingProfile) showRevokeConfirm = false }) { Text("Cancel") }
            },
        )
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun AutomationEditorDialog(
    agentActorId: String,
    existing: AgentAutomation?,
    channels: List<Channel>,
    onDismiss: () -> Unit,
    onSave: suspend (schedule: String, timezone: String, channelId: String, prompt: String, enabled: Boolean) -> Result<Unit>,
) {
    val scope = rememberCoroutineScope()
    var schedule by remember(existing?.id) { mutableStateOf(existing?.schedule ?: "0 9 * * 1-5") }
    var timezone by remember(existing?.id) { mutableStateOf(existing?.timezone ?: TimeZone.getDefault().id.ifBlank { "UTC" }) }
    var channelId by remember(existing?.id) {
        mutableStateOf(existing?.channelId ?: channels.firstOrNull()?.id.orEmpty())
    }
    var prompt by remember(existing?.id) { mutableStateOf(existing?.prompt.orEmpty()) }
    var enabled by remember(existing?.id) { mutableStateOf(existing?.enabled ?: true) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text(if (existing == null) "New Automation" else "Edit Automation") },
        text = {
            Column(
                modifier = Modifier
                    .heightIn(max = 440.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                error?.let { err ->
                    Text(err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
                OutlinedTextField(
                    value = schedule,
                    onValueChange = { schedule = it },
                    label = { Text("Cron schedule") },
                    placeholder = { Text("0 9 * * 1-5") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    AgentDefaults.CRON_PRESETS.forEach { preset ->
                        AssistChip(
                            onClick = { schedule = preset.schedule },
                            label = { Text(preset.label, fontSize = 11.sp) },
                        )
                    }
                }
                OutlinedTextField(
                    value = timezone,
                    onValueChange = { timezone = it },
                    label = { Text("Timezone (IANA or UTC)") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Text("Target channel", style = MaterialTheme.typography.labelMedium)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    channels.forEach { ch ->
                        FilterChip(
                            selected = channelId == ch.id,
                            onClick = { channelId = ch.id },
                            label = { Text("#${ch.name}", fontSize = 11.sp) },
                        )
                    }
                }
                OutlinedTextField(
                    value = prompt,
                    onValueChange = { prompt = it },
                    label = { Text("Prompt") },
                    placeholder = { Text("Summarize yesterday's updates…") },
                    minLines = 2,
                    maxLines = 5,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.clickable { enabled = !enabled },
                ) {
                    Checkbox(checked = enabled, onCheckedChange = { enabled = it })
                    Text("Enabled", style = MaterialTheme.typography.bodySmall)
                }
            }
        },
        confirmButton = {
            Button(
                enabled = !busy && schedule.isNotBlank() && channelId.isNotBlank() && prompt.isNotBlank(),
                onClick = {
                    if (busy) return@Button
                    busy = true
                    error = null
                    scope.launch {
                        try {
                            onSave(schedule.trim(), timezone.trim().ifBlank { "UTC" }, channelId, prompt.trim(), enabled)
                                .onSuccess { onDismiss() }
                                .onFailure { err -> error = err.message ?: "Save failed" }
                        } finally {
                            busy = false
                        }
                    }
                },
            ) {
                if (busy) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                } else {
                    Text("Save")
                }
            }
        },
        dismissButton = {
            TextButton(enabled = !busy, onClick = { if (!busy) onDismiss() }) { Text("Cancel") }
        },
    )
}
