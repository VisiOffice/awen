import { useEffect, useRef, useState, type FormEvent } from "react";
import {
  ConnectionState,
  Room,
  RoomEvent,
  Track,
  type Participant,
  type RemoteTrack,
} from "livekit-client";
import {
  Maximize2,
  Mic,
  MicOff,
  Minimize2,
  Monitor,
  MonitorOff,
  PhoneOff,
  Radio,
  Send,
  Video,
  VideoOff,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import type { Actor, JamJoinResponse, JamTranscript } from "../lib/types";

interface JamPanelProps {
  api: AwenApi;
  me: Actor;
  jamSession: JamJoinResponse;
  transcripts: JamTranscript[];
  onLeave: () => void;
  onEnded: () => void;
}

interface ParticipantView {
  identity: string;
  name: string;
  isLocal: boolean;
  isSpeaking: boolean;
  cameraTrack: Track | null;
  hasScreenShare: boolean;
}

interface ScreenShareView {
  key: string;
  participantIdentity: string;
  participantName: string;
  isLocal: boolean;
  track: Track;
}

interface VideoTrackViewProps {
  track: Track;
  isLocal?: boolean;
  className?: string;
}

function VideoTrackView({ track, isLocal = false, className }: VideoTrackViewProps) {
  const videoRef = useRef<HTMLVideoElement | null>(null);

  useEffect(() => {
    const el = videoRef.current;
    if (!el) return;
    track.attach(el);
    return () => {
      track.detach(el);
    };
  }, [track]);

  return (
    <video
      ref={videoRef}
      autoPlay
      playsInline
      muted={isLocal}
      className={className}
    />
  );
}

function getActiveVideoTrack(participant: Participant, source: Track.Source): Track | null {
  const pub = participant.getTrackPublication(source);
  if (!pub || pub.isMuted) return null;
  return pub.videoTrack ?? null;
}

export function JamPanel({ api, me, jamSession, transcripts, onLeave, onEnded }: JamPanelProps) {
  const roomRef = useRef<Room | null>(null);
  const audioSinkRef = useRef<HTMLDivElement | null>(null);
  const [connState, setConnState] = useState<string>("connecting");
  const [mediaError, setMediaError] = useState<string>("");
  const [micOn, setMicOn] = useState(false);
  const [camOn, setCamOn] = useState(false);
  const [screenOn, setScreenOn] = useState(false);
  const [participants, setParticipants] = useState<ParticipantView[]>([]);
  const [screenShares, setScreenShares] = useState<ScreenShareView[]>([]);
  const [selectedScreenKey, setSelectedScreenKey] = useState<string | null>(null);
  const [stageExpanded, setStageExpanded] = useState(false);
  const [noteText, setNoteText] = useState("");
  const [sendingNote, setSendingNote] = useState(false);
  const startWallRef = useRef<number>(Date.now());

  const activeScreen =
    screenShares.find((s) => s.key === selectedScreenKey) ?? screenShares[0] ?? null;

  useEffect(() => {
    const room = new Room({
      adaptiveStream: true,
      dynacast: true,
    });
    roomRef.current = room;

    const syncRoomState = () => {
      const list: ParticipantView[] = [];
      const screens: ScreenShareView[] = [];

      const pushParticipant = (p: Participant, isLocal: boolean) => {
        const displayName = isLocal ? p.name || me.display_name : p.name || p.identity;
        const cameraTrack = getActiveVideoTrack(p, Track.Source.Camera);
        const screenPub = p.getTrackPublication(Track.Source.ScreenShare);
        const screenTrack =
          screenPub && !screenPub.isMuted ? (screenPub.videoTrack ?? null) : null;

        list.push({
          identity: p.identity,
          name: displayName,
          isLocal,
          isSpeaking: p.isSpeaking,
          cameraTrack,
          hasScreenShare: screenTrack !== null,
        });

        if (screenTrack) {
          screens.push({
            key: `${p.identity}:${screenPub?.trackSid || "screen"}`,
            participantIdentity: p.identity,
            participantName: displayName,
            isLocal,
            track: screenTrack,
          });
        }
      };

      const lp = room.localParticipant;
      if (lp && lp.identity) {
        pushParticipant(lp, true);
        setMicOn(lp.isMicrophoneEnabled);
        setCamOn(lp.isCameraEnabled);
        setScreenOn(lp.isScreenShareEnabled);
      }
      room.remoteParticipants.forEach((p: Participant) => {
        pushParticipant(p, false);
      });

      setParticipants(list);
      setScreenShares(screens);
      if (screens.length === 0) {
        setStageExpanded(false);
      }
    };

    room
      .on(RoomEvent.ConnectionStateChanged, (st: ConnectionState) => {
        setConnState(st);
        syncRoomState();
      })
      .on(RoomEvent.ParticipantConnected, syncRoomState)
      .on(RoomEvent.ParticipantDisconnected, syncRoomState)
      .on(RoomEvent.ActiveSpeakersChanged, syncRoomState)
      .on(RoomEvent.TrackSubscribed, (track: RemoteTrack) => {
        if (track.kind === Track.Kind.Audio && audioSinkRef.current) {
          const el = track.attach();
          audioSinkRef.current.appendChild(el);
        }
        syncRoomState();
      })
      .on(RoomEvent.TrackUnsubscribed, (track: RemoteTrack) => {
        if (track.kind === Track.Kind.Audio) {
          track.detach().forEach((el) => el.remove());
        }
        syncRoomState();
      })
      .on(RoomEvent.TrackUnpublished, syncRoomState)
      .on(RoomEvent.LocalTrackPublished, syncRoomState)
      .on(RoomEvent.LocalTrackUnpublished, syncRoomState)
      .on(RoomEvent.TrackMuted, syncRoomState)
      .on(RoomEvent.TrackUnmuted, syncRoomState);

    setConnState("connecting");
    setMediaError("");
    setMicOn(false);
    setCamOn(false);
    setScreenOn(false);
    setScreenShares([]);
    setSelectedScreenKey(null);
    setStageExpanded(false);

    room
      .connect(jamSession.livekit_url, jamSession.token)
      .then(() => {
        setConnState("connected");
        syncRoomState();
      })
      .catch((err: unknown) => {
        setConnState("disconnected");
        setMediaError(err instanceof Error ? err.message : "Could not connect to LiveKit SFU");
      });

    return () => {
      if (audioSinkRef.current) {
        audioSinkRef.current.innerHTML = "";
      }
      void room.disconnect();
      roomRef.current = null;
    };
  }, [jamSession.livekit_url, jamSession.token, me.display_name]);

  async function toggleMic() {
    const room = roomRef.current;
    if (!room) return;
    setMediaError("");
    try {
      const next = !micOn;
      await room.localParticipant.setMicrophoneEnabled(next);
      setMicOn(room.localParticipant.isMicrophoneEnabled);
    } catch (err) {
      setMicOn(room.localParticipant.isMicrophoneEnabled);
      setMediaError(err instanceof Error ? err.message : "Microphone unavailable");
    }
  }

  // Slack-style Cmd/Ctrl + Shift + Space to toggle mic mute during an active Jam
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.code === "Space") {
        e.preventDefault();
        void toggleMic();
      } else if (e.key === "Escape" && stageExpanded) {
        e.preventDefault();
        setStageExpanded(false);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  });

  async function toggleCam() {
    const room = roomRef.current;
    if (!room) return;
    setMediaError("");
    try {
      const next = !camOn;
      await room.localParticipant.setCameraEnabled(next);
      setCamOn(room.localParticipant.isCameraEnabled);
    } catch (err) {
      setCamOn(room.localParticipant.isCameraEnabled);
      setMediaError(err instanceof Error ? err.message : "Camera unavailable");
    }
  }

  async function toggleScreenShare() {
    const room = roomRef.current;
    if (!room) return;
    setMediaError("");
    try {
      const next = !screenOn;
      await room.localParticipant.setScreenShareEnabled(next);
      setScreenOn(room.localParticipant.isScreenShareEnabled);
    } catch (err) {
      setScreenOn(room.localParticipant.isScreenShareEnabled);
      setMediaError(err instanceof Error ? err.message : "Screen sharing unavailable");
    }
  }

  async function handleEndJam() {
    try {
      await api.endJam(jamSession.jam.id);
    } finally {
      onEnded();
    }
  }

  async function submitTranscript(e: FormEvent) {
    e.preventDefault();
    const trimmed = noteText.trim();
    if (!trimmed || sendingNote) return;
    setSendingNote(true);
    try {
      const elapsed = Math.max(0, Date.now() - startWallRef.current);
      await api.postJamTranscript(jamSession.jam.id, {
        speaker_actor_id: me.id,
        speaker_label: me.display_name,
        text: trimmed,
        start_ms: elapsed,
        end_ms: elapsed + 2000,
        is_final: true,
      });
      setNoteText("");
    } finally {
      setSendingNote(false);
    }
  }

  return (
    <aside className="drawer">
      <div ref={audioSinkRef} style={{ display: "none" }} />
      <div className="drawer-header">
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Radio size={16} color="#22c55e" />
          <div>
            <div style={{ fontWeight: 700, fontSize: 14 }}>Sync · {jamSession.jam.title}</div>
            <div style={{ fontSize: 11, color: "var(--text-muted)" }}>
              LiveKit: {connState} · {participants.length} in room
            </div>
          </div>
        </div>
        <button type="button" className="icon-btn" onClick={onLeave} title="Leave Sync">
          <X size={16} />
        </button>
      </div>

      <div className="drawer-body">
        <div className="jam-stage">
          {mediaError && <div className="error-banner" style={{ marginBottom: 0 }}>{mediaError}</div>}

          {activeScreen && (
            <div className="jam-screen-stage">
              <div className="jam-screen-stage-header">
                <div className="jam-screen-stage-title">
                  <Monitor size={13} color="#22c55e" />
                  <span>
                    {activeScreen.isLocal
                      ? "You are sharing"
                      : `${activeScreen.participantName} is sharing`}
                  </span>
                </div>
                <div className="jam-screen-stage-actions">
                  {screenShares.length > 1 && (
                    <div className="jam-screen-tabs">
                      {screenShares.map((s) => (
                        <button
                          key={s.key}
                          type="button"
                          className={`jam-screen-tab ${s.key === activeScreen.key ? "active" : ""}`}
                          onClick={() => setSelectedScreenKey(s.key)}
                          title={`View ${s.participantName}'s screen`}
                        >
                          {s.isLocal ? "You" : s.participantName}
                        </button>
                      ))}
                    </div>
                  )}
                  <button
                    type="button"
                    className="icon-btn"
                    onClick={() => setStageExpanded(true)}
                    title="Expand screen share (Theater view)"
                    aria-label="Expand screen share"
                  >
                    <Maximize2 size={14} />
                  </button>
                </div>
              </div>
              <div className="jam-screen-stage-viewport">
                {stageExpanded ? (
                  <div className="jam-screen-stage-placeholder">
                    <span>Viewing in Theater mode</span>
                    <button
                      type="button"
                      className="btn btn-sm"
                      onClick={() => setStageExpanded(false)}
                    >
                      <Minimize2 size={13} /> Return here
                    </button>
                  </div>
                ) : (
                  <VideoTrackView
                    track={activeScreen.track}
                    isLocal={activeScreen.isLocal}
                    className="jam-video-el jam-screen-video"
                  />
                )}
              </div>
            </div>
          )}

          <div className="participant-grid">
            {participants.length === 0 ? (
              <div style={{ fontSize: 12, color: "var(--text-muted)", gridColumn: "1 / -1" }}>
                Connecting to LiveKit room <code>{jamSession.jam.livekit_room}</code>...
              </div>
            ) : (
              participants.map((p) =>
                p.cameraTrack ? (
                  <div
                    key={p.identity}
                    className={`participant-tile jam-video-tile ${p.isSpeaking ? "speaking" : ""}`}
                  >
                    <VideoTrackView
                      track={p.cameraTrack}
                      isLocal={p.isLocal}
                      className={`jam-video-el ${p.isLocal ? "mirror" : ""}`}
                    />
                    <div className="jam-video-overlay">
                      <span className="jam-video-name">
                        {p.name}
                        {p.isLocal ? " (You)" : ""}
                      </span>
                      {p.hasScreenShare && (
                        <span className="jam-video-badge" title="Sharing screen">
                          <Monitor size={11} />
                        </span>
                      )}
                    </div>
                  </div>
                ) : (
                  <div key={p.identity} className={`participant-tile ${p.isSpeaking ? "speaking" : ""}`}>
                    <div className="avatar lg">{p.name.slice(0, 1).toUpperCase()}</div>
                    <div style={{ fontWeight: 600, textAlign: "center" }}>
                      {p.name} {p.isLocal ? "(You)" : ""}
                    </div>
                  </div>
                ),
              )
            )}
          </div>

          <div className="jam-controls">
            <div className="jam-controls-media">
              <button type="button" className={`btn btn-sm ${micOn ? "btn-green" : ""}`} onClick={() => void toggleMic()}>
                {micOn ? <Mic size={14} /> : <MicOff size={14} />}
                {micOn ? "Mic On" : "Mic Off"}
              </button>
              <button type="button" className={`btn btn-sm ${camOn ? "btn-green" : ""}`} onClick={() => void toggleCam()}>
                {camOn ? <Video size={14} /> : <VideoOff size={14} />}
                {camOn ? "Cam On" : "Cam Off"}
              </button>
              <button
                type="button"
                className={`btn btn-sm ${screenOn ? "btn-green" : ""}`}
                onClick={() => void toggleScreenShare()}
                title={screenOn ? "Stop sharing screen" : "Share screen"}
              >
                {screenOn ? <MonitorOff size={14} /> : <Monitor size={14} />}
                {screenOn ? "Stop Share" : "Share"}
              </button>
            </div>
            <button type="button" className="btn btn-danger btn-sm" onClick={() => void handleEndJam()}>
              <PhoneOff size={13} /> End Sync
            </button>
          </div>
        </div>

        <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", marginTop: 4 }}>
          <span className="section-header" style={{ padding: 0 }}>
            Live AI Transcript ({transcripts.length})
          </span>
          <span className="badge badge-jam">Searchable by Agents</span>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 8, flex: 1 }}>
          {transcripts.length === 0 ? (
            <div style={{ fontSize: 12.5, color: "var(--text-muted)", lineHeight: 1.5 }}>
              Spoken transcript segments from LiveKit STT workers appear here in real time and are indexed into workspace search.
            </div>
          ) : (
            transcripts.map((tr) => (
              <div key={tr.id} className="transcript-item">
                <div className="transcript-head">
                  <strong style={{ color: "var(--text-primary)" }}>{tr.speaker_label}</strong>
                  <span>{Math.floor(tr.start_ms / 1000)}s</span>
                </div>
                <div>{tr.text}</div>
              </div>
            ))
          )}
        </div>
      </div>

      <form className="composer-wrap" style={{ padding: 12 }} onSubmit={submitTranscript}>
        <div className="composer-box">
          <input
            className="composer-input"
            placeholder="Inject live transcript line (dev / STT test)..."
            value={noteText}
            onChange={(e) => setNoteText(e.target.value)}
          />
          <button type="submit" className="btn btn-green btn-sm" disabled={sendingNote || !noteText.trim()}>
            <Send size={13} />
          </button>
        </div>
      </form>

      {stageExpanded && activeScreen && (
        <div
          className="jam-stage-fullscreen"
          role="dialog"
          aria-modal="true"
          aria-label="Expanded screen share"
          onClick={(e) => {
            if (e.target === e.currentTarget) setStageExpanded(false);
          }}
        >
          <div className="jam-stage-fullscreen-card">
            <div className="jam-stage-fullscreen-header">
              <div className="jam-stage-fullscreen-title">
                <Monitor size={16} color="#22c55e" />
                <span>
                  {activeScreen.isLocal
                    ? "Your screen"
                    : `${activeScreen.participantName}'s screen`}
                </span>
                <span className="jam-stage-fullscreen-sub">
                  · Sync: {jamSession.jam.title}
                </span>
              </div>
              <div className="jam-stage-fullscreen-actions">
                {screenShares.length > 1 &&
                  screenShares.map((s) => (
                    <button
                      key={s.key}
                      type="button"
                      className={`btn btn-sm ${s.key === activeScreen.key ? "btn-primary" : ""}`}
                      onClick={() => setSelectedScreenKey(s.key)}
                    >
                      {s.isLocal ? "You" : s.participantName}
                    </button>
                  ))}
                <button
                  type="button"
                  className="btn btn-sm"
                  onClick={() => setStageExpanded(false)}
                  title="Minimize theater view (Esc)"
                >
                  <Minimize2 size={14} /> Minimize
                </button>
              </div>
            </div>

            <div className="jam-stage-fullscreen-body">
              <VideoTrackView
                track={activeScreen.track}
                isLocal={activeScreen.isLocal}
                className="jam-video-el jam-screen-video"
              />
            </div>

            <div className="jam-stage-fullscreen-footer">
              <div className="jam-stage-fullscreen-strip">
                {participants.map((p) => (
                  <div
                    key={p.identity}
                    className={`jam-mini-participant ${p.isSpeaking ? "speaking" : ""}`}
                  >
                    <span className="jam-mini-dot" />
                    <span>
                      {p.name}
                      {p.isLocal ? " (You)" : ""}
                    </span>
                  </div>
                ))}
              </div>
              <div className="jam-controls-media">
                <button type="button" className={`btn btn-sm ${micOn ? "btn-green" : ""}`} onClick={() => void toggleMic()}>
                  {micOn ? <Mic size={14} /> : <MicOff size={14} />}
                  {micOn ? "Mic On" : "Mic Off"}
                </button>
                <button type="button" className={`btn btn-sm ${camOn ? "btn-green" : ""}`} onClick={() => void toggleCam()}>
                  {camOn ? <Video size={14} /> : <VideoOff size={14} />}
                  {camOn ? "Cam On" : "Cam Off"}
                </button>
                <button
                  type="button"
                  className={`btn btn-sm ${screenOn ? "btn-green" : ""}`}
                  onClick={() => void toggleScreenShare()}
                >
                  {screenOn ? <MonitorOff size={14} /> : <Monitor size={14} />}
                  {screenOn ? "Stop Share" : "Share"}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}
    </aside>
  );
}
