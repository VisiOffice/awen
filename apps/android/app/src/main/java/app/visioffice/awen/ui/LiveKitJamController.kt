package app.visioffice.awen.ui

import android.content.Context
import io.livekit.android.LiveKit
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.room.Room
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

data class JamAudioState(
    val connecting: Boolean = false,
    val connected: Boolean = false,
    val micEnabled: Boolean = false,
    val participants: List<String> = emptyList(),
    val error: String? = null,
)

class LiveKitJamController(
    private val appContext: Context,
    private val scope: CoroutineScope,
) {
    private val _audio = MutableStateFlow(JamAudioState())
    val audio: StateFlow<JamAudioState> = _audio.asStateFlow()

    private var room: Room? = null
    private var eventJob: Job? = null

    fun connect(url: String, token: String, enableMic: Boolean) {
        disconnect()
        _audio.value = JamAudioState(connecting = true)
        val lkRoom = LiveKit.create(appContext)
        room = lkRoom

        eventJob = scope.launch {
            lkRoom.events.collect { event ->
                when (event) {
                    is RoomEvent.ParticipantConnected,
                    is RoomEvent.ParticipantDisconnected,
                    is RoomEvent.Connected -> refreshParticipants(lkRoom)
                    is RoomEvent.Disconnected -> {
                        _audio.update { it.copy(connected = false, connecting = false, micEnabled = false, participants = emptyList()) }
                    }
                    else -> Unit
                }
            }
        }

        scope.launch {
            runCatching {
                lkRoom.connect(url, token)
                if (enableMic) {
                    lkRoom.localParticipant.setMicrophoneEnabled(true)
                }
                _audio.update { it.copy(connecting = false, connected = true, micEnabled = enableMic, error = null) }
                refreshParticipants(lkRoom)
            }.onFailure { err ->
                _audio.update { it.copy(connecting = false, connected = false, error = err.message ?: "LiveKit connect failed") }
            }
        }
    }

    fun toggleMicrophone() {
        val lkRoom = room ?: return
        if (!_audio.value.connected) return
        val next = !_audio.value.micEnabled
        scope.launch {
            runCatching {
                lkRoom.localParticipant.setMicrophoneEnabled(next)
                _audio.update { it.copy(micEnabled = next, error = null) }
            }.onFailure { err ->
                _audio.update { it.copy(error = err.message) }
            }
        }
    }

    fun disconnect() {
        eventJob?.cancel()
        eventJob = null
        room?.disconnect()
        room?.release()
        room = null
        _audio.value = JamAudioState()
    }

    private fun refreshParticipants(lkRoom: Room) {
        val names = mutableListOf<String>()
        val local = lkRoom.localParticipant.name?.takeIf { it.isNotBlank() } ?: "You"
        names.add("$local (You)")
        lkRoom.remoteParticipants.values.forEach { p ->
            names.add(p.name?.takeIf { it.isNotBlank() } ?: p.identity?.value ?: "Participant")
        }
        _audio.update { it.copy(participants = names) }
    }
}
