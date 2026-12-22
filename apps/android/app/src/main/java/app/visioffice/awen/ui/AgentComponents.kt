package app.visioffice.awen.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.visioffice.awen.data.*
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenAgentCyan
import app.visioffice.awen.ui.theme.AwenBgSurface
import app.visioffice.awen.ui.theme.AwenGreen
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

val AwenAmber = Color(0xFFF59E0B)
val AwenPurple = Color(0xFFA855F7)

// MARK: - Badges & Attribution

@Composable
fun AgentAIBadge(modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .background(AwenAgentCyan.copy(alpha = 0.18f), CircleShape)
            .padding(horizontal = 6.dp, vertical = 1.5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Icon(
            Icons.Default.SmartToy,
            contentDescription = null,
            tint = AwenAgentCyan,
            modifier = Modifier.size(10.dp),
        )
        Text(
            text = "AI",
            fontSize = 9.sp,
            fontWeight = FontWeight.Bold,
            color = AwenAgentCyan,
        )
    }
}

@Composable
fun AgentPausedBadge(modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .background(AwenAmber.copy(alpha = 0.18f), CircleShape)
            .padding(horizontal = 6.dp, vertical = 1.5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Icon(
            Icons.Default.PauseCircle,
            contentDescription = null,
            tint = AwenAmber,
            modifier = Modifier.size(10.dp),
        )
        Text(
            text = "Paused",
            fontSize = 9.sp,
            fontWeight = FontWeight.SemiBold,
            color = AwenAmber,
        )
    }
}

@Composable
fun AgentWorkingBadge(modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .background(AwenGreen.copy(alpha = 0.18f), CircleShape)
            .padding(horizontal = 6.dp, vertical = 1.5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Text(
            text = "Working",
            fontSize = 9.sp,
            fontWeight = FontWeight.SemiBold,
            color = AwenGreen,
        )
    }
}

@Composable
fun AgentListeningBadge(modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .background(AwenAgentCyan.copy(alpha = 0.16f), CircleShape)
            .padding(horizontal = 6.dp, vertical = 1.5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Icon(
            Icons.Default.Hearing,
            contentDescription = null,
            tint = AwenAgentCyan,
            modifier = Modifier.size(10.dp),
        )
        Text(
            text = "listening",
            fontSize = 9.sp,
            fontWeight = FontWeight.SemiBold,
            color = AwenAgentCyan,
        )
    }
}

@Composable
fun ProactiveMessageBadge(modifier: Modifier = Modifier) {
    Text(
        text = "unprompted",
        fontSize = 9.sp,
        fontWeight = FontWeight.Medium,
        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.65f),
        modifier = modifier
            .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.12f), CircleShape)
            .padding(horizontal = 6.dp, vertical = 1.dp),
    )
}

@Composable
fun MessageApprovalAttribution(
    approval: MessageApproval,
    actorsById: Map<String, Actor>,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier,
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Icon(
            Icons.Default.Verified,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
            modifier = Modifier.size(12.dp),
        )
        Text(
            text = formatApprovalAttribution(approval, actorsById),
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
            fontStyle = FontStyle.Italic,
        )
    }
}

// MARK: - Typing & Live Agent Status Bar

@Composable
fun ChannelActivityStatusBar(
    typingActorIds: Collection<String>,
    agentStatuses: List<AgentStatus>,
    actorsById: Map<String, Actor>,
    modifier: Modifier = Modifier,
    typingLabelOverrides: Map<String, String> = emptyMap(),
) {
    val typingLine = remember(typingActorIds, actorsById, typingLabelOverrides) {
        formatTypingLine(typingActorIds, actorsById, typingLabelOverrides)
    }
    if (typingLine.isEmpty() && agentStatuses.isEmpty()) return

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 14.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        agentStatuses.forEach { st ->
            val name = actorsById[st.actorId]?.displayName ?: st.actorId
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(11.dp),
                    strokeWidth = 1.6.dp,
                    color = AwenAgentCyan,
                )
                Text(
                    text = formatAgentStatusLine(st, name),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.72f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (typingLine.isNotEmpty()) {
            Text(
                text = typingLine,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
                fontStyle = FontStyle.Italic,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

// MARK: - Agent Draft Card

@Composable
fun AgentDraftCard(
    draft: AgentDraft,
    agent: Actor?,
    canResolve: Boolean,
    showThreadLink: Boolean = false,
    onInspectAgent: ((Actor) -> Unit)? = null,
    onOpenThread: ((String) -> Unit)? = null,
    onSendDraft: suspend (editedBody: String?) -> Result<DraftSendResponse>,
    onDiscardDraft: suspend () -> Result<Unit>,
    onStaleDraft: (notice: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    var isEditing by remember(draft.id) { mutableStateOf(false) }
    var editedBody by remember(draft.id, draft.body) { mutableStateOf(draft.body) }
    var busyAction by remember(draft.id) { mutableStateOf<String?>(null) }
    var actionError by remember(draft.id) { mutableStateOf<String?>(null) }
    var nowUnix by remember(draft.id) { mutableLongStateOf(System.currentTimeMillis() / 1000L) }
    val displayName = agent?.displayName ?: draft.agentActorId

    val sendingTimedOut = draft.isSendingTimedOut(nowUnix)

    LaunchedEffect(draft.state) {
        if (!draft.isPending) {
            isEditing = false
        }
        while (draft.isSending) {
            nowUnix = System.currentTimeMillis() / 1000L
            delay(5_000L)
        }
    }

    fun handleDraftError(err: Throwable) {
        if (err is AwenApiException) {
            val lower = err.message.orEmpty().lowercase()
            if (err.status == 409 || err.status == 404) {
                onStaleDraft("That draft was already handled.")
                return
            }
            if (err.status == 403) {
                actionError = if ("no longer a member" in lower) {
                    "This agent is no longer a member of this channel."
                } else {
                    "You don't have permission to resolve this draft."
                }
                return
            }
        }
        actionError = err.message ?: "Action failed"
    }

    val borderColor = when {
        draft.isFailed -> MaterialTheme.colorScheme.error.copy(alpha = 0.6f)
        draft.isSending -> if (sendingTimedOut) AwenAmber.copy(alpha = 0.65f) else AwenAccent.copy(alpha = 0.55f)
        else -> AwenAmber.copy(alpha = 0.42f)
    }
    val surfaceColor = when {
        draft.isFailed -> MaterialTheme.colorScheme.error.copy(alpha = 0.08f)
        draft.isSending -> AwenAccent.copy(alpha = 0.08f)
        else -> AwenAmber.copy(alpha = 0.08f)
    }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(12.dp),
        color = surfaceColor,
        border = BorderStroke(1.dp, borderColor),
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Box(
                    modifier = Modifier.clickable(enabled = agent != null && onInspectAgent != null) {
                        if (agent != null) onInspectAgent?.invoke(agent)
                    },
                ) {
                    PresenceAvatar(
                        actor = agent,
                        fallbackLabel = displayName,
                        isOnline = false,
                        size = 32.dp,
                        showPresenceDot = false,
                    )
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = displayName,
                            fontWeight = FontWeight.Bold,
                            fontSize = 14.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .weight(1f, fill = false)
                                .clickable(enabled = agent != null && onInspectAgent != null) {
                                    if (agent != null) onInspectAgent?.invoke(agent)
                                },
                        )
                        AgentAIBadge()
                        if (draft.internal) {
                            Text(
                                text = "Internal note",
                                fontSize = 9.sp,
                                fontWeight = FontWeight.Bold,
                                color = AwenAmber,
                                modifier = Modifier
                                    .background(AwenAmber.copy(alpha = 0.24f), CircleShape)
                                    .padding(horizontal = 6.dp, vertical = 1.5.dp),
                            )
                        }
                        when {
                            draft.isSending -> {
                                Row(
                                    modifier = Modifier
                                        .background(AwenAccent.copy(alpha = 0.18f), CircleShape)
                                        .padding(horizontal = 6.dp, vertical = 1.5.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(9.dp),
                                        strokeWidth = 1.5.dp,
                                        color = AwenAccent,
                                    )
                                    Text(
                                        text = "Sending…",
                                        fontSize = 9.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = AwenAccent,
                                    )
                                }
                            }
                            draft.isFailed -> {
                                Text(
                                    text = "Failed",
                                    fontSize = 9.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = MaterialTheme.colorScheme.error,
                                    modifier = Modifier
                                        .background(MaterialTheme.colorScheme.error.copy(alpha = 0.16f), CircleShape)
                                        .padding(horizontal = 6.dp, vertical = 1.5.dp),
                                )
                            }
                            else -> {
                                Text(
                                    text = "Draft",
                                    fontSize = 9.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = AwenAmber,
                                    modifier = Modifier
                                        .background(AwenAmber.copy(alpha = 0.18f), CircleShape)
                                        .padding(horizontal = 6.dp, vertical = 1.5.dp),
                                )
                            }
                        }
                        if (draft.createdAt > 0L) {
                            Text(
                                text = formatShortTime(draft.createdAt),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f),
                            )
                        }
                    }
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            text = when {
                                draft.isSending -> "Waiting for delivery confirmation"
                                draft.isFailed -> "Delivery failed"
                                else -> "Pending approval"
                            },
                            style = MaterialTheme.typography.labelSmall,
                            color = if (draft.isFailed) {
                                MaterialTheme.colorScheme.error
                            } else {
                                MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f)
                            },
                        )
                        val rootId = draft.normalizedThreadRootId
                        if (showThreadLink && rootId != null && onOpenThread != null) {
                            Row(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(4.dp))
                                    .clickable { onOpenThread(rootId) }
                                    .padding(horizontal = 4.dp, vertical = 1.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(3.dp),
                            ) {
                                Icon(
                                    Icons.Default.Forum,
                                    contentDescription = null,
                                    modifier = Modifier.size(11.dp),
                                    tint = AwenAccent,
                                )
                                Text(
                                    text = "In thread",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = AwenAccent,
                                    fontWeight = FontWeight.Medium,
                                )
                            }
                        }
                    }
                }
            }

            actionError?.let { err ->
                Text(
                    text = err,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }

            if (draft.isSending && sendingTimedOut) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(AwenAmber.copy(alpha = 0.14f), RoundedCornerShape(8.dp))
                        .padding(horizontal = 8.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(
                        Icons.Default.Warning,
                        contentDescription = null,
                        tint = AwenAmber,
                        modifier = Modifier.size(14.dp),
                    )
                    Text(
                        text = "Still waiting for delivery confirmation — do not retry blindly.",
                        style = MaterialTheme.typography.bodySmall,
                        color = AwenAmber,
                    )
                }
            }

            if (draft.isFailed) {
                Text(
                    text = draft.deliveryError?.takeIf { it.isNotBlank() } ?: "External delivery failed.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(MaterialTheme.colorScheme.error.copy(alpha = 0.12f), RoundedCornerShape(8.dp))
                        .padding(horizontal = 8.dp, vertical = 6.dp),
                )
            }

            if (draft.isPending && isEditing) {
                OutlinedTextField(
                    value = editedBody,
                    onValueChange = { editedBody = it },
                    label = { Text("Edit draft") },
                    modifier = Modifier.fillMaxWidth(),
                    minLines = 2,
                    maxLines = 8,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        enabled = busyAction == null && editedBody.isNotBlank(),
                        onClick = {
                            if (busyAction != null) return@Button
                            val trimmed = editedBody.trim()
                            if (trimmed.isEmpty()) return@Button
                            busyAction = "send"
                            actionError = null
                            scope.launch {
                                try {
                                    val overrideBody = if (trimmed == draft.body) null else trimmed
                                    onSendDraft(overrideBody)
                                        .onSuccess { isEditing = false }
                                        .onFailure { handleDraftError(it) }
                                } finally {
                                    busyAction = null
                                }
                            }
                        },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        if (busyAction == "send") {
                            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = Color.White)
                        } else {
                            Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Save & Send", fontSize = 12.sp)
                        }
                    }
                    OutlinedButton(
                        enabled = busyAction == null,
                        onClick = {
                            if (busyAction != null) return@OutlinedButton
                            isEditing = false
                            editedBody = draft.body
                            actionError = null
                        },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        Text("Cancel", fontSize = 12.sp)
                    }
                }
            } else {
                Text(
                    text = draft.body,
                    style = MaterialTheme.typography.bodyMedium,
                )
                if (canResolve && draft.isSending) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            enabled = false,
                            onClick = {},
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                        ) {
                            CircularProgressIndicator(modifier = Modifier.size(13.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(6.dp))
                            Text("Sending…", fontSize = 12.sp)
                        }
                        OutlinedButton(
                            enabled = false,
                            onClick = {},
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                        ) {
                            Icon(Icons.Default.Edit, contentDescription = null, modifier = Modifier.size(14.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Edit", fontSize = 12.sp)
                        }
                    }
                } else if (canResolve && draft.isFailed) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        TextButton(
                            enabled = busyAction == null,
                            onClick = {
                                if (busyAction != null) return@TextButton
                                busyAction = "discard"
                                actionError = null
                                scope.launch {
                                    try {
                                        onDiscardDraft().onFailure { handleDraftError(it) }
                                    } finally {
                                        busyAction = null
                                    }
                                }
                            },
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                        ) {
                            if (busyAction == "discard") {
                                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                            } else {
                                Text("Dismiss", fontSize = 12.sp, color = MaterialTheme.colorScheme.error)
                            }
                        }
                    }
                } else if (canResolve && draft.isPending) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            enabled = busyAction == null,
                            onClick = {
                                if (busyAction != null) return@Button
                                busyAction = "send"
                                actionError = null
                                scope.launch {
                                    try {
                                        onSendDraft(null).onFailure { handleDraftError(it) }
                                    } finally {
                                        busyAction = null
                                    }
                                }
                            },
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                        ) {
                            if (busyAction == "send") {
                                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = Color.White)
                            } else {
                                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = null, modifier = Modifier.size(14.dp))
                                Spacer(Modifier.width(4.dp))
                                Text("Send", fontSize = 12.sp)
                            }
                        }
                        OutlinedButton(
                            enabled = busyAction == null,
                            onClick = {
                                if (busyAction != null) return@OutlinedButton
                                editedBody = draft.body
                                isEditing = true
                                actionError = null
                            },
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                        ) {
                            Icon(Icons.Default.Edit, contentDescription = null, modifier = Modifier.size(14.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Edit", fontSize = 12.sp)
                        }
                        TextButton(
                            enabled = busyAction == null,
                            onClick = {
                                if (busyAction != null) return@TextButton
                                busyAction = "discard"
                                actionError = null
                                scope.launch {
                                    try {
                                        onDiscardDraft().onFailure { handleDraftError(it) }
                                    } finally {
                                        busyAction = null
                                    }
                                }
                            },
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                        ) {
                            if (busyAction == "discard") {
                                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                            } else {
                                Text("Discard", fontSize = 12.sp, color = MaterialTheme.colorScheme.error)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Agent Suggestion Card

@Composable
fun AgentSuggestionCard(
    suggestion: AgentSuggestion,
    agent: Actor?,
    canResolve: Boolean,
    showThreadLink: Boolean = false,
    onInspectAgent: ((Actor) -> Unit)? = null,
    onOpenThread: ((String) -> Unit)? = null,
    onAcceptSuggestion: suspend () -> Result<SuggestionAcceptResponse>,
    onDismissSuggestion: suspend () -> Result<Unit>,
    onStaleSuggestion: (notice: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    var busyAction by remember(suggestion.id) { mutableStateOf<String?>(null) }
    var actionError by remember(suggestion.id) { mutableStateOf<String?>(null) }
    val displayName = agent?.displayName ?: suggestion.agentActorId

    fun handleSuggestionError(err: Throwable) {
        if (err is AwenApiException) {
            val lower = err.message.orEmpty().lowercase()
            when (err.status) {
                409 -> {
                    when {
                        "expired" in lower -> {
                            onStaleSuggestion("That suggestion has expired.")
                            return
                        }
                        "already resolved" in lower -> {
                            onStaleSuggestion("That suggestion was already handled.")
                            return
                        }
                        "paused" in lower -> {
                            actionError = "This agent is paused. Resume it before running this suggestion."
                            return
                        }
                    }
                }
                403 -> {
                    actionError = if ("no longer a member" in lower) {
                        "This agent is no longer a member of this channel."
                    } else {
                        "You don't have permission to resolve this suggestion."
                    }
                    return
                }
                404 -> {
                    onStaleSuggestion("That suggestion is no longer available.")
                    return
                }
            }
        }
        actionError = err.message ?: "Action failed"
    }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(12.dp),
        color = AwenPurple.copy(alpha = 0.08f),
        border = BorderStroke(1.dp, AwenPurple.copy(alpha = 0.42f)),
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Box(
                    modifier = Modifier.clickable(enabled = agent != null && onInspectAgent != null) {
                        if (agent != null) onInspectAgent?.invoke(agent)
                    },
                ) {
                    PresenceAvatar(
                        actor = agent,
                        fallbackLabel = displayName,
                        isOnline = false,
                        size = 32.dp,
                        showPresenceDot = false,
                    )
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = displayName,
                            fontWeight = FontWeight.Bold,
                            fontSize = 14.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .weight(1f, fill = false)
                                .clickable(enabled = agent != null && onInspectAgent != null) {
                                    if (agent != null) onInspectAgent?.invoke(agent)
                                },
                        )
                        AgentAIBadge()
                        Row(
                            modifier = Modifier
                                .background(AwenPurple.copy(alpha = 0.2f), CircleShape)
                                .padding(horizontal = 6.dp, vertical = 1.5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(3.dp),
                        ) {
                            Icon(
                                Icons.Default.AutoAwesome,
                                contentDescription = null,
                                tint = AwenPurple,
                                modifier = Modifier.size(10.dp),
                            )
                            Text(
                                text = "Suggestion",
                                fontSize = 9.sp,
                                fontWeight = FontWeight.Bold,
                                color = AwenPurple,
                            )
                        }
                        if (suggestion.createdAt > 0L) {
                            Text(
                                text = formatShortTime(suggestion.createdAt),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.5f),
                            )
                        }
                    }

                    val rootId = suggestion.normalizedThreadRootId
                    if (showThreadLink && rootId != null && onOpenThread != null) {
                        Row(
                            modifier = Modifier
                                .clip(RoundedCornerShape(4.dp))
                                .clickable { onOpenThread(rootId) }
                                .padding(horizontal = 4.dp, vertical = 1.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(3.dp),
                        ) {
                            Icon(Icons.Default.Forum, contentDescription = null, modifier = Modifier.size(11.dp), tint = AwenAccent)
                            Text(
                                text = "In thread",
                                style = MaterialTheme.typography.labelSmall,
                                color = AwenAccent,
                                fontWeight = FontWeight.Medium,
                            )
                        }
                    }
                }
            }

            actionError?.let { err ->
                Text(
                    text = err,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }

            if (suggestion.summary.isNotBlank()) {
                Text(
                    text = suggestion.summary,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
            }

            if (suggestion.proposedAction.isNotBlank()) {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = AwenBgSurface,
                    border = BorderStroke(1.dp, MaterialTheme.colorScheme.onSurface.copy(alpha = 0.1f)),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(10.dp),
                        verticalArrangement = Arrangement.spacedBy(3.dp),
                    ) {
                        Text(
                            text = "PROPOSED ACTION",
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                        )
                        Text(
                            text = suggestion.proposedAction,
                            style = MaterialTheme.typography.bodySmall,
                        )
                    }
                }
            }

            if (canResolve) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        enabled = busyAction == null,
                        colors = ButtonDefaults.buttonColors(containerColor = AwenGreen, contentColor = Color.Black),
                        onClick = {
                            if (busyAction != null) return@Button
                            busyAction = "accept"
                            actionError = null
                            scope.launch {
                                try {
                                    onAcceptSuggestion().onFailure { handleSuggestionError(it) }
                                } finally {
                                    busyAction = null
                                }
                            }
                        },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        if (busyAction == "accept") {
                            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = Color.Black)
                        } else {
                            Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Do it", fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                        }
                    }
                    OutlinedButton(
                        enabled = busyAction == null,
                        onClick = {
                            if (busyAction != null) return@OutlinedButton
                            busyAction = "dismiss"
                            actionError = null
                            scope.launch {
                                try {
                                    onDismissSuggestion().onFailure { handleSuggestionError(it) }
                                } finally {
                                    busyAction = null
                                }
                            }
                        },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        if (busyAction == "dismiss") {
                            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                        } else {
                            Icon(Icons.Default.Close, contentDescription = null, modifier = Modifier.size(14.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("Not now", fontSize = 12.sp)
                        }
                    }
                }
            }
        }
    }
}

@Composable
fun AcceptedSuggestionNoticeRow(
    notice: AcceptedSuggestionNotice,
    agent: Actor?,
    modifier: Modifier = Modifier,
) {
    val name = agent?.displayName ?: notice.agentActorId
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(10.dp),
        color = AwenGreen.copy(alpha = 0.08f),
        border = BorderStroke(1.dp, AwenGreen.copy(alpha = 0.3f)),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            CircularProgressIndicator(
                modifier = Modifier.size(13.dp),
                strokeWidth = 1.8.dp,
                color = AwenGreen,
            )
            Text(
                text = "$name is working on: ${notice.summary}",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.85f),
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

// MARK: - Mention Autocomplete Popup Bar

@Composable
fun MentionAutocompleteBar(
    candidates: List<Actor>,
    profilesById: Map<String, AgentProfile>,
    onlineActorIds: Set<String>,
    pausedAgentIds: Set<String>,
    onSelect: (Actor) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (candidates.isEmpty()) return

    Surface(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 10.dp, vertical = 2.dp),
        shape = RoundedCornerShape(10.dp),
        color = AwenBgSurface,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.onSurface.copy(alpha = 0.14f)),
        tonalElevation = 4.dp,
    ) {
        Column(
            modifier = Modifier
                .heightIn(max = 200.dp)
                .verticalScroll(rememberScrollState())
                .padding(vertical = 4.dp),
        ) {
            candidates.forEach { actor ->
                val roleLine = if (actor.isAgent) getAgentRoleSummary(profilesById[actor.id]) else ""
                val isPaused = actor.isAgent && (actor.id in pausedAgentIds || profilesById[actor.id]?.enabled == false)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { onSelect(actor) }
                        .padding(horizontal = 10.dp, vertical = 7.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    PresenceAvatar(
                        actor = actor,
                        fallbackLabel = actor.displayName,
                        isOnline = actor.id in onlineActorIds,
                        size = 26.dp,
                        showPresenceDot = !actor.isAgent,
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                        ) {
                            Text(
                                text = actor.displayName,
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            Text(
                                text = "@${actor.handle}",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.55f),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (actor.isAgent) {
                                AgentAIBadge()
                                if (isPaused) AgentPausedBadge()
                            }
                        }
                        if (roleLine.isNotEmpty()) {
                            Text(
                                text = roleLine,
                                style = MaterialTheme.typography.labelSmall,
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
