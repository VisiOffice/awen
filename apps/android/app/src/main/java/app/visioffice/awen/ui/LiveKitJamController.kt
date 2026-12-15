package app.visioffice.awen.ui

import android.content.Context
import io.livekit.android.LiveKit
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.renderer.TextureViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.VideoTrack
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

data class JamVideoTile(
    val id: String,
    val label: String,
    val track: VideoTrack,
    val isLocal: Boolean,
    val isScreenShare: Boolean,
)

data class JamAudioState(
    val connecting: Boolean = false,
    val connected: Boolean = false,
    val micEnabled: Boolean = false,
    val cameraEnabled: Boolean = false,
    val participants: List<String> = emptyList(),
    val videoTiles: List<JamVideoTile> = emptyList(),
    val screenShareHint: String? = null,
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

    fun initVideoRenderer(renderer: TextureViewRenderer) {
        room?.initVideoRenderer(renderer)
    }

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
                    is RoomEvent.Connected,
                    is RoomEvent.TrackSubscribed,
                    is RoomEvent.TrackUnsubscribed,
                    is RoomEvent.TrackPublished,
                    is RoomEvent.TrackUnpublished,
                    is RoomEvent.TrackMuted,
                    is RoomEvent.TrackUnmuted -> refreshParticipantsAndVideo(lkRoom)
                    is RoomEvent.Disconnected -> {
                        _audio.update {
                            it.copy(
                                connected = false,
                                connecting = false,
                                micEnabled = false,
                                cameraEnabled = false,
                                participants = emptyList(),
                                videoTiles = emptyList(),
                            )
                        }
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
                _audio.update {
                    it.copy(
                        connecting = false,
                        connected = true,
                        micEnabled = enableMic,
                        cameraEnabled = false,
                        error = null,
                    )
                }
                refreshParticipantsAndVideo(lkRoom)
            }.onFailure { err ->
                _audio.update {
                    it.copy(
                        connecting = false,
                        connected = false,
                        error = err.message ?: "LiveKit connect failed",
                    )
                }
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

    fun toggleCamera(hasCameraPermission: Boolean = true) {
        val lkRoom = room ?: return
        if (!_audio.value.connected) return
        val next = !_audio.value.cameraEnabled
        if (next && !hasCameraPermission) {
            _audio.update { it.copy(error = "Camera permission is required to enable video.") }
            return
        }
        scope.launch {
            runCatching {
                lkRoom.localParticipant.setCameraEnabled(next)
                _audio.update { it.copy(cameraEnabled = next, error = null) }
                refreshParticipantsAndVideo(lkRoom)
            }.onFailure { err ->
                _audio.update { it.copy(error = err.message ?: "Unable to toggle camera") }
            }
        }
    }

    fun toggleScreenShareHint() {
        _audio.update { st ->
            val hint = if (st.screenShareHint == null) {
                "Screen broadcast on Android requires system MediaProjection capture permission. Incoming remote screen shares render automatically above."
            } else {
                null
            }
            st.copy(screenShareHint = hint)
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

    private fun refreshParticipantsAndVideo(lkRoom: Room) {
        val names = mutableListOf<String>()
        val tiles = mutableListOf<JamVideoTile>()

        val localParticipant = lkRoom.localParticipant
        val localName = localParticipant.name?.takeIf { it.isNotBlank() } ?: "You"
        val localId = localParticipant.identity?.value ?: "local"
        names.add("$localName (You)")

        // Remote screen shares first so presenter mode highlights shared screens immediately
        val remotes = lkRoom.remoteParticipants.values.toList()
        remotes.forEachIndexed { idx, p ->
            val pName = p.name?.takeIf { it.isNotBlank() } ?: p.identity?.value ?: "Participant"
            val pKey = p.identity?.value ?: "remote_$idx"
            names.add(pName)

            val screenPub = p.getTrackPublication(Track.Source.SCREEN_SHARE)
            val screenTrack = screenPub?.track as? VideoTrack
            if (screenTrack != null && !screenPub.muted) {
                tiles.add(
                    JamVideoTile(
                        id = "${pKey}_screen",
                        label = "$pName's screen",
                        track = screenTrack,
                        isLocal = false,
                        isScreenShare = true,
                    ),
                )
            }
        }

        // Local screen share (if active)
        val localScreenPub = localParticipant.getTrackPublication(Track.Source.SCREEN_SHARE)
        val localScreenTrack = localScreenPub?.track as? VideoTrack
        if (localScreenTrack != null && !localScreenPub.muted) {
            tiles.add(
                JamVideoTile(
                    id = "${localId}_screen",
                    label = "$localName's screen (You)",
                    track = localScreenTrack,
                    isLocal = true,
                    isScreenShare = true,
                ),
            )
        }

        // Remote cameras
        remotes.forEachIndexed { idx, p ->
            val pName = p.name?.takeIf { it.isNotBlank() } ?: p.identity?.value ?: "Participant"
            val pKey = p.identity?.value ?: "remote_$idx"
            val camPub = p.getTrackPublication(Track.Source.CAMERA)
            val camTrack = camPub?.track as? VideoTrack
            if (camTrack != null && !camPub.muted) {
                tiles.add(
                    JamVideoTile(
                        id = "${pKey}_camera",
                        label = pName,
                        track = camTrack,
                        isLocal = false,
                        isScreenShare = false,
                    ),
                )
            }
        }

        // Local camera
        val localCamPub = localParticipant.getTrackPublication(Track.Source.CAMERA)
        val localCamTrack = localCamPub?.track as? VideoTrack
        if (localCamTrack != null && !localCamPub.muted) {
            tiles.add(
                JamVideoTile(
                    id = "${localId}_camera",
                    label = "$localName (You)",
                    track = localCamTrack,
                    isLocal = true,
                    isScreenShare = false,
                ),
            )
        }

        _audio.update { st ->
            st.copy(
                participants = names,
                videoTiles = tiles,
                cameraEnabled = localCamTrack != null && !localCamPub.muted,
            )
        }
    }
}
