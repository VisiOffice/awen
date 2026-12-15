import { useEffect, useRef, useState, type FormEvent } from "react";
import {
  ConnectionState,
  Room,
  RoomEvent,
  Track,
  type Participant,
  type RemoteTrack,
} from "livekit-client";
import { Mic, MicOff, PhoneOff, Radio, Send, Video, VideoOff, X } from "lucide-react";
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
}

export function JamPanel({ api, me, jamSession, transcripts, onLeave, onEnded }: JamPanelProps) {
  const roomRef = useRef<Room | null>(null);
  const audioSinkRef = useRef<HTMLDivElement | null>(null);
  const [connState, setConnState] = useState<string>("connecting");
  const [mediaError, setMediaError] = useState<string>("");
  const [micOn, setMicOn] = useState(false);
  const [camOn, setCamOn] = useState(false);
  const [participants, setParticipants] = useState<ParticipantView[]>([]);
  const [noteText, setNoteText] = useState("");
  const [sendingNote, setSendingNote] = useState(false);
  const startWallRef = useRef<number>(Date.now());

  useEffect(() => {
    const room = new Room({
      adaptiveStream: true,
      dynacast: true,
    });
    roomRef.current = room;

    const syncParticipants = () => {
      const list: ParticipantView[] = [];
      const lp = room.localParticipant;
      if (lp && lp.identity) {
        list.push({
          identity: lp.identity,
          name: lp.name || me.display_name,
          isLocal: true,
          isSpeaking: lp.isSpeaking,
        });
      }
      room.remoteParticipants.forEach((p: Participant) => {
        list.push({
          identity: p.identity,
          name: p.name || p.identity,
          isLocal: false,
          isSpeaking: p.isSpeaking,
        });
      });
      setParticipants(list);
    };

    room
      .on(RoomEvent.ConnectionStateChanged, (st: ConnectionState) => {
        setConnState(st);
        syncParticipants();
      })
      .on(RoomEvent.ParticipantConnected, syncParticipants)
      .on(RoomEvent.ParticipantDisconnected, syncParticipants)
      .on(RoomEvent.ActiveSpeakersChanged, syncParticipants)
      .on(RoomEvent.TrackSubscribed, (track: RemoteTrack) => {
        if (track.kind === Track.Kind.Audio && audioSinkRef.current) {
          const el = track.attach();
          audioSinkRef.current.appendChild(el);
        }
      })
      .on(RoomEvent.TrackUnsubscribed, (track: RemoteTrack) => {
        track.detach().forEach((el) => el.remove());
      });

    setConnState("connecting");
    setMediaError("");
    room
      .connect(jamSession.livekit_url, jamSession.token)
      .then(() => {
        setConnState("connected");
        syncParticipants();
      })
      .catch((err: unknown) => {
        setConnState("disconnected");
        setMediaError(err instanceof Error ? err.message : "Could not connect to LiveKit SFU");
      });

    return () => {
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
      setMicOn(next);
    } catch (err) {
      setMediaError(err instanceof Error ? err.message : "Microphone unavailable");
    }
  }

  // Slack-style Cmd/Ctrl + Shift + Space to toggle mic mute during an active Jam
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.code === "Space") {
        e.preventDefault();
        void toggleMic();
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
      setCamOn(next);
    } catch (err) {
      setMediaError(err instanceof Error ? err.message : "Camera unavailable");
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
            <div style={{ fontWeight: 700, fontSize: 14 }}>Jam · {jamSession.jam.title}</div>
            <div style={{ fontSize: 11, color: "var(--text-muted)" }}>
              LiveKit: {connState} · {participants.length} in room
            </div>
          </div>
        </div>
        <button type="button" className="icon-btn" onClick={onLeave} title="Leave Jam">
          <X size={16} />
        </button>
      </div>

      <div className="drawer-body">
        <div className="jam-stage">
          {mediaError && <div className="error-banner" style={{ marginBottom: 0 }}>{mediaError}</div>}

          <div className="participant-grid">
            {participants.length === 0 ? (
              <div style={{ fontSize: 12, color: "var(--text-muted)", gridColumn: "1 / -1" }}>
                Connecting to LiveKit room <code>{jamSession.jam.livekit_room}</code>...
              </div>
            ) : (
              participants.map((p) => (
                <div key={p.identity} className={`participant-tile ${p.isSpeaking ? "speaking" : ""}`}>
                  <div className="avatar lg">{p.name.slice(0, 1).toUpperCase()}</div>
                  <div style={{ fontWeight: 600, textAlign: "center" }}>
                    {p.name} {p.isLocal ? "(You)" : ""}
                  </div>
                </div>
              ))
            )}
          </div>

          <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 6 }}>
            <div style={{ display: "flex", gap: 6 }}>
              <button type="button" className={`btn btn-sm ${micOn ? "btn-green" : ""}`} onClick={() => void toggleMic()}>
                {micOn ? <Mic size={14} /> : <MicOff size={14} />}
                {micOn ? "Mic On" : "Mic Off"}
              </button>
              <button type="button" className={`btn btn-sm ${camOn ? "btn-green" : ""}`} onClick={() => void toggleCam()}>
                {camOn ? <Video size={14} /> : <VideoOff size={14} />}
                {camOn ? "Cam On" : "Cam Off"}
              </button>
            </div>
            <button type="button" className="btn btn-danger btn-sm" onClick={() => void handleEndJam()}>
              <PhoneOff size={13} /> End Jam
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
    </aside>
  );
}
