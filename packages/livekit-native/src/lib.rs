//! Optional dynamically-loaded LiveKit WebRTC C-ABI bridge for Awen Desktop (#37).
//!
//! Keeps `awen-desktop` tiny and zero-WebRTC at link time: the desktop app loads
//! `libawen_livekit.so` / `libawen_livekit.dylib` / `awen_livekit.dll` at runtime
//! via `core:dynlib` only when joining a Live Sync.

use std::collections::{HashMap, VecDeque};
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::StreamExt;
use livekit::options::TrackPublishOptions;
use livekit::prelude::*;
use livekit::webrtc::audio_frame::AudioFrame;
use livekit::webrtc::audio_source::native::NativeAudioSource;
use livekit::webrtc::audio_stream::native::NativeAudioStream;
use livekit::webrtc::prelude::{AudioSourceOptions, RtcAudioSource, RtcVideoSource};
use livekit::webrtc::video_frame::{I420Buffer, VideoBuffer, VideoFrame, VideoRotation};
use livekit::webrtc::video_source::native::NativeVideoSource;
use livekit::webrtc::video_source::VideoResolution;
use livekit::webrtc::video_stream::native::NativeVideoStream;

const VERSION_CSTR: &[u8] = b"awen-livekit-0.1.0\0";
const AUDIO_SAMPLE_RATE: u32 = 48_000;
const AUDIO_CHANNELS: u32 = 1;
const MAX_AUDIO_RING_SAMPLES: usize = AUDIO_SAMPLE_RATE as usize * 2; // 2s safety cap

#[repr(C)]
pub struct AwenLkEvent {
    pub kind: i32,
    pub identity: *const c_char,
    pub name: *const c_char,
    pub detail: *const c_char,
    pub flag_a: bool,
    pub flag_b: bool,
    pub flag_c: bool,
}

pub type AwenLkEventFn = extern "C" fn(userdata: *mut c_void, ev: *const AwenLkEvent);

const EV_CONNECTED: i32 = 1;
const EV_RECONNECTING: i32 = 2;
const EV_DISCONNECTED: i32 = 3;
const EV_PARTICIPANT_JOINED: i32 = 4;
const EV_PARTICIPANT_LEFT: i32 = 5;
const EV_SPEAKING_CHANGED: i32 = 6;
const EV_TRACK_STATE_CHANGED: i32 = 7;
const EV_ERROR: i32 = 8;

struct CallbackSink {
    func: Option<AwenLkEventFn>,
    userdata: usize, // stored as usize to be Send + Sync
}

impl CallbackSink {
    fn emit(&self, kind: i32, identity: &str, name: &str, detail: &str, a: bool, b: bool, c: bool) {
        let Some(f) = self.func else { return };
        let c_id = CString::new(identity).unwrap_or_default();
        let c_name = CString::new(name).unwrap_or_default();
        let c_det = CString::new(detail).unwrap_or_default();
        let ev = AwenLkEvent {
            kind,
            identity: c_id.as_ptr(),
            name: c_name.as_ptr(),
            detail: c_det.as_ptr(),
            flag_a: a,
            flag_b: b,
            flag_c: c,
        };
        f(self.userdata as *mut c_void, &ev);
    }
}

struct VideoSlot {
    width: u32,
    height: u32,
    rgba: Vec<u8>,
}

enum ControlMsg {
    SetMic(bool),
    SetCam(bool),
    SetScreen(bool),
    Disconnect,
}

struct SessionShared {
    cb: CallbackSink,
    mic_enabled: AtomicBool,
    cam_enabled: AtomicBool,
    screen_enabled: AtomicBool,
    audio_out_ring: Mutex<VecDeque<i16>>,
    video_frames: Mutex<HashMap<(String, bool), VideoSlot>>,
    mic_source: Mutex<Option<NativeAudioSource>>,
    cam_source: Mutex<Option<NativeVideoSource>>,
    screen_source: Mutex<Option<NativeVideoSource>>,
}

pub struct AwenLkSession {
    rt: tokio::runtime::Runtime,
    shared: Arc<SessionShared>,
    ctrl_tx: tokio::sync::mpsc::UnboundedSender<ControlMsg>,
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
}

fn rgba_to_i420(rgba: &[u8], w: u32, h: u32) -> I420Buffer {
    let mut buf = I420Buffer::new(w, h);
    let (sy, su, sv) = buf.strides();
    let (y_plane, u_plane, v_plane) = buf.data_mut();
    let uw = (w as usize + 1) / 2;
    for y in 0..(h as usize) {
        for x in 0..(w as usize) {
            let idx = (y * w as usize + x) * 4;
            let r = rgba[idx] as i32;
            let g = rgba[idx + 1] as i32;
            let b = rgba[idx + 2] as i32;
            let yv = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16).clamp(0, 255) as u8;
            y_plane[y * sy as usize + x] = yv;
            if (y & 1) == 0 && (x & 1) == 0 {
                let u = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128).clamp(0, 255) as u8;
                let v = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128).clamp(0, 255) as u8;
                let ux = x / 2;
                let uy = y / 2;
                if ux < uw {
                    u_plane[uy * su as usize + ux] = u;
                    v_plane[uy * sv as usize + ux] = v;
                }
            }
        }
    }
    buf
}

fn i420_to_rgba(i420: &I420Buffer) -> (u32, u32, Vec<u8>) {
    let w = i420.width();
    let h = i420.height();
    let (sy, su, sv) = i420.strides();
    let (y_plane, u_plane, v_plane) = i420.data();
    let mut out = vec![255u8; (w as usize) * (h as usize) * 4];
    for y in 0..(h as usize) {
        for x in 0..(w as usize) {
            let yv = y_plane[y * sy as usize + x] as i32 - 16;
            let uv_x = x / 2;
            let uv_y = y / 2;
            let u = u_plane[uv_y * su as usize + uv_x] as i32 - 128;
            let v = v_plane[uv_y * sv as usize + uv_x] as i32 - 128;
            let c = 298 * yv;
            let r = ((c + 409 * v + 128) >> 8).clamp(0, 255) as u8;
            let g = ((c - 100 * u - 208 * v + 128) >> 8).clamp(0, 255) as u8;
            let b = ((c + 516 * u + 128) >> 8).clamp(0, 255) as u8;
            let idx = (y * w as usize + x) * 4;
            out[idx] = r;
            out[idx + 1] = g;
            out[idx + 2] = b;
            out[idx + 3] = 255;
        }
    }
    (w, h, out)
}

fn participant_flags(p: &RemoteParticipant) -> (bool, bool, bool) {
    let mut mic = false;
    let mut cam = false;
    let mut screen = false;
    for (_, pub_t) in p.track_publications() {
        if pub_t.is_muted() {
            continue;
        }
        match pub_t.source() {
            TrackSource::Microphone => mic = true,
            TrackSource::Camera => cam = true,
            TrackSource::Screenshare => screen = true,
            _ => {}
        }
    }
    (mic, cam, screen)
}

async fn run_room_loop(
    url: String,
    token: String,
    shared: Arc<SessionShared>,
    mut ctrl_rx: tokio::sync::mpsc::UnboundedReceiver<ControlMsg>,
) {
    let (room, mut events) = match Room::connect(&url, &token, RoomOptions::default()).await {
        Ok(pair) => pair,
        Err(err) => {
            shared.cb.emit(EV_ERROR, "", "", &err.to_string(), false, false, false);
            return;
        }
    };

    shared.cb.emit(EV_CONNECTED, "", "", "", false, false, false);

    // Emit already-present remote participants immediately.
    for (_, p) in room.remote_participants() {
        let (mic, cam, scr) = participant_flags(&p);
        shared.cb.emit(
            EV_PARTICIPANT_JOINED,
            p.identity().as_str(),
            p.name().as_str(),
            "",
            mic,
            cam,
            scr,
        );
    }

    let mut mic_pub: Option<LocalTrackPublication> = None;
    let mut cam_pub: Option<LocalTrackPublication> = None;
    let mut scr_pub: Option<LocalTrackPublication> = None;

    // Publish local microphone immediately if enabled at join time.
    if shared.mic_enabled.load(Ordering::Relaxed) {
        let src = NativeAudioSource::new(AudioSourceOptions::default(), AUDIO_SAMPLE_RATE, AUDIO_CHANNELS, 100);
        let track = LocalAudioTrack::create_audio_track("mic", RtcAudioSource::Native(src.clone()));
        let mut opts = TrackPublishOptions::default();
        opts.source = TrackSource::Microphone;
        if let Ok(p) = room.local_participant().publish_track(LocalTrack::Audio(track), opts).await {
            *shared.mic_source.lock().unwrap() = Some(src);
            mic_pub = Some(p);
        }
    }

    loop {
        tokio::select! {
            Some(cmd) = ctrl_rx.recv() => {
                match cmd {
                    ControlMsg::Disconnect => {
                        let _ = room.close().await;
                        break;
                    }
                    ControlMsg::SetMic(on) => {
                        if on && mic_pub.is_none() {
                            let src = NativeAudioSource::new(AudioSourceOptions::default(), AUDIO_SAMPLE_RATE, AUDIO_CHANNELS, 100);
                            let track = LocalAudioTrack::create_audio_track("mic", RtcAudioSource::Native(src.clone()));
                            let mut opts = TrackPublishOptions::default();
                            opts.source = TrackSource::Microphone;
                            if let Ok(p) = room.local_participant().publish_track(LocalTrack::Audio(track), opts).await {
                                *shared.mic_source.lock().unwrap() = Some(src);
                                mic_pub = Some(p);
                            }
                        } else if let Some(ref p) = mic_pub {
                            if on { p.unmute(); } else { p.mute(); }
                        }
                    }
                    ControlMsg::SetCam(on) => {
                        if on && cam_pub.is_none() {
                            let src = NativeVideoSource::new(VideoResolution { width: 640, height: 360 }, false);
                            let track = LocalVideoTrack::create_video_track("camera", RtcVideoSource::Native(src.clone()));
                            let mut opts = TrackPublishOptions::default();
                            opts.source = TrackSource::Camera;
                            if let Ok(p) = room.local_participant().publish_track(LocalTrack::Video(track), opts).await {
                                *shared.cam_source.lock().unwrap() = Some(src);
                                cam_pub = Some(p);
                            }
                        } else if !on {
                            if let Some(p) = cam_pub.take() {
                                let _ = room.local_participant().unpublish_track(&p.sid()).await;
                            }
                            *shared.cam_source.lock().unwrap() = None;
                        }
                    }
                    ControlMsg::SetScreen(on) => {
                        if on && scr_pub.is_none() {
                            let src = NativeVideoSource::new(VideoResolution { width: 1280, height: 720 }, true);
                            let track = LocalVideoTrack::create_video_track("screen", RtcVideoSource::Native(src.clone()));
                            let mut opts = TrackPublishOptions::default();
                            opts.source = TrackSource::Screenshare;
                            if let Ok(p) = room.local_participant().publish_track(LocalTrack::Video(track), opts).await {
                                *shared.screen_source.lock().unwrap() = Some(src);
                                scr_pub = Some(p);
                            }
                        } else if !on {
                            if let Some(p) = scr_pub.take() {
                                let _ = room.local_participant().unpublish_track(&p.sid()).await;
                            }
                            *shared.screen_source.lock().unwrap() = None;
                        }
                    }
                }
            }
            ev_opt = events.recv() => {
                let Some(ev) = ev_opt else { break; };
                match ev {
                    RoomEvent::ParticipantConnected(p) => {
                        let (mic, cam, scr) = participant_flags(&p);
                        shared.cb.emit(EV_PARTICIPANT_JOINED, p.identity().as_str(), p.name().as_str(), "", mic, cam, scr);
                    }
                    RoomEvent::ParticipantDisconnected(p) => {
                        shared.cb.emit(EV_PARTICIPANT_LEFT, p.identity().as_str(), p.name().as_str(), "", false, false, false);
                    }
                    RoomEvent::ActiveSpeakersChanged { speakers } => {
                        let active_ids: Vec<String> = speakers.iter().map(|p| p.identity().to_string()).collect();
                        let local_id = room.local_participant().identity().to_string();
                        shared.cb.emit(EV_SPEAKING_CHANGED, &local_id, "", "", active_ids.contains(&local_id), false, false);
                        for (_, p) in room.remote_participants() {
                            let pid = p.identity().to_string();
                            shared.cb.emit(EV_SPEAKING_CHANGED, &pid, p.name().as_str(), "", active_ids.contains(&pid), false, false);
                        }
                    }
                    RoomEvent::TrackSubscribed { track, publication, participant } => {
                        let (mic, cam, scr) = participant_flags(&participant);
                        shared.cb.emit(EV_TRACK_STATE_CHANGED, participant.identity().as_str(), participant.name().as_str(), "", mic, cam, scr);
                        match track {
                            RemoteTrack::Audio(audio_track) => {
                                let mut stream = NativeAudioStream::new(audio_track.rtc_track(), AUDIO_SAMPLE_RATE as i32, AUDIO_CHANNELS as i32);
                                let sh = shared.clone();
                                tokio::spawn(async move {
                                    while let Some(frame) = stream.next().await {
                                        let mut ring = sh.audio_out_ring.lock().unwrap();
                                        for &sample in frame.data.as_ref() {
                                            if ring.len() >= MAX_AUDIO_RING_SAMPLES {
                                                ring.pop_front();
                                            }
                                            ring.push_back(sample);
                                        }
                                    }
                                });
                            }
                            RemoteTrack::Video(video_track) => {
                                let mut stream = NativeVideoStream::new(video_track.rtc_track());
                                let sh = shared.clone();
                                let id_str = participant.identity().to_string();
                                let is_scr = publication.source() == TrackSource::Screenshare;
                                tokio::spawn(async move {
                                    while let Some(frame) = stream.next().await {
                                        let i420 = frame.buffer.to_i420();
                                        let (w, h, rgba) = i420_to_rgba(&i420);
                                        let mut map = sh.video_frames.lock().unwrap();
                                        map.insert((id_str.clone(), is_scr), VideoSlot { width: w, height: h, rgba });
                                    }
                                });
                            }
                        }
                    }
                    RoomEvent::TrackUnsubscribed { participant, .. }
                    | RoomEvent::TrackMuted { participant: Participant::Remote(participant), .. }
                    | RoomEvent::TrackUnmuted { participant: Participant::Remote(participant), .. } => {
                        let (mic, cam, scr) = participant_flags(&participant);
                        shared.cb.emit(EV_TRACK_STATE_CHANGED, participant.identity().as_str(), participant.name().as_str(), "", mic, cam, scr);
                    }
                    RoomEvent::Reconnecting => {
                        shared.cb.emit(EV_RECONNECTING, "", "", "", false, false, false);
                    }
                    RoomEvent::Reconnected => {
                        shared.cb.emit(EV_CONNECTED, "", "", "", false, false, false);
                    }
                    RoomEvent::Disconnected { reason } => {
                        shared.cb.emit(EV_DISCONNECTED, "", "", &format!("{reason:?}"), false, false, false);
                        break;
                    }
                    _ => {}
                }
            }
        }
    }
}

#[no_mangle]
pub extern "C" fn awen_lk_version() -> *const c_char {
    VERSION_CSTR.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn awen_lk_connect(
    url: *const c_char,
    token: *const c_char,
    on_event: Option<AwenLkEventFn>,
    userdata: *mut c_void,
) -> *mut AwenLkSession {
    let url_s = cstr_to_string(url);
    let token_s = cstr_to_string(token);
    if url_s.is_empty() || token_s.is_empty() {
        return std::ptr::null_mut();
    }
    let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    else {
        return std::ptr::null_mut();
    };

    let shared = Arc::new(SessionShared {
        cb: CallbackSink { func: on_event, userdata: userdata as usize },
        mic_enabled: AtomicBool::new(true),
        cam_enabled: AtomicBool::new(false),
        screen_enabled: AtomicBool::new(false),
        audio_out_ring: Mutex::new(VecDeque::with_capacity(AUDIO_SAMPLE_RATE as usize / 5)),
        video_frames: Mutex::new(HashMap::new()),
        mic_source: Mutex::new(None),
        cam_source: Mutex::new(None),
        screen_source: Mutex::new(None),
    });
    let (ctrl_tx, ctrl_rx) = tokio::sync::mpsc::unbounded_channel();
    rt.spawn(run_room_loop(url_s, token_s, shared.clone(), ctrl_rx));

    Box::into_raw(Box::new(AwenLkSession { rt, shared, ctrl_tx }))
}

#[no_mangle]
pub extern "C" fn awen_lk_disconnect(session: *mut AwenLkSession) {
    if session.is_null() {
        return;
    }
    let sess = unsafe { Box::from_raw(session) };
    let _ = sess.ctrl_tx.send(ControlMsg::Disconnect);
    sess.rt.shutdown_timeout(std::time::Duration::from_secs(2));
}

#[no_mangle]
pub extern "C" fn awen_lk_set_mic_enabled(session: *mut AwenLkSession, enabled: bool) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    sess.shared.mic_enabled.store(enabled, Ordering::Relaxed);
    sess.ctrl_tx.send(ControlMsg::SetMic(enabled)).is_ok()
}

#[no_mangle]
pub extern "C" fn awen_lk_push_mic_pcm(
    session: *mut AwenLkSession,
    samples: *const i16,
    sample_rate: u32,
    channels: u32,
    frames: u32,
) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    if samples.is_null() || frames == 0 || channels == 0 || sample_rate == 0 {
        return false;
    }
    if !sess.shared.mic_enabled.load(Ordering::Relaxed) {
        return true;
    }
    let src_opt = sess.shared.mic_source.lock().unwrap().clone();
    let Some(src) = src_opt else { return false };
    let total = (frames as usize) * (channels as usize);
    let data = unsafe { std::slice::from_raw_parts(samples, total) }.to_vec();
    sess.rt.spawn(async move {
        let frame = AudioFrame {
            data: data.into(),
            sample_rate,
            num_channels: channels,
            samples_per_channel: frames,
        };
        let _ = src.capture_frame(&frame).await;
    });
    true
}

#[no_mangle]
pub extern "C" fn awen_lk_set_camera_enabled(session: *mut AwenLkSession, enabled: bool) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    sess.shared.cam_enabled.store(enabled, Ordering::Relaxed);
    sess.ctrl_tx.send(ControlMsg::SetCam(enabled)).is_ok()
}

#[no_mangle]
pub extern "C" fn awen_lk_push_video_rgba(
    session: *mut AwenLkSession,
    rgba: *const u8,
    width: u32,
    height: u32,
) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    if rgba.is_null() || width == 0 || height == 0 {
        return false;
    }
    let src_opt = sess.shared.cam_source.lock().unwrap().clone();
    let Some(src) = src_opt else { return false };
    let slice = unsafe { std::slice::from_raw_parts(rgba, (width as usize) * (height as usize) * 4) };
    let i420 = rgba_to_i420(slice, width, height);
    src.capture_frame(&VideoFrame { rotation: VideoRotation::VideoRotation0, timestamp_us: 0, buffer: i420, frame_metadata: None });
    true
}

#[no_mangle]
pub extern "C" fn awen_lk_set_screen_enabled(session: *mut AwenLkSession, enabled: bool) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    sess.shared.screen_enabled.store(enabled, Ordering::Relaxed);
    sess.ctrl_tx.send(ControlMsg::SetScreen(enabled)).is_ok()
}

#[no_mangle]
pub extern "C" fn awen_lk_push_screen_rgba(
    session: *mut AwenLkSession,
    rgba: *const u8,
    width: u32,
    height: u32,
) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    if rgba.is_null() || width == 0 || height == 0 {
        return false;
    }
    let src_opt = sess.shared.screen_source.lock().unwrap().clone();
    let Some(src) = src_opt else { return false };
    let slice = unsafe { std::slice::from_raw_parts(rgba, (width as usize) * (height as usize) * 4) };
    let i420 = rgba_to_i420(slice, width, height);
    src.capture_frame(&VideoFrame { rotation: VideoRotation::VideoRotation0, timestamp_us: 0, buffer: i420, frame_metadata: None });
    true
}

#[no_mangle]
pub extern "C" fn awen_lk_poll_audio_pcm(
    session: *mut AwenLkSession,
    out_samples: *mut i16,
    max_frames: u32,
) -> u32 {
    let Some(sess) = (unsafe { session.as_ref() }) else { return 0 };
    if out_samples.is_null() || max_frames == 0 {
        return 0;
    }
    let mut ring = sess.shared.audio_out_ring.lock().unwrap();
    let avail = ring.len().min(max_frames as usize);
    if avail == 0 {
        return 0;
    }
    let out = unsafe { std::slice::from_raw_parts_mut(out_samples, avail) };
    for slot in out.iter_mut() {
        *slot = ring.pop_front().unwrap_or(0);
    }
    avail as u32
}

#[no_mangle]
pub extern "C" fn awen_lk_copy_video_frame(
    session: *mut AwenLkSession,
    identity: *const c_char,
    is_screen: bool,
    out_rgba: *mut u8,
    max_bytes: u32,
    out_w: *mut u32,
    out_h: *mut u32,
) -> bool {
    let Some(sess) = (unsafe { session.as_ref() }) else { return false };
    if out_rgba.is_null() || out_w.is_null() || out_h.is_null() {
        return false;
    }
    let id = cstr_to_string(identity);
    let map = sess.shared.video_frames.lock().unwrap();
    let Some(slot) = map.get(&(id, is_screen)) else { return false };
    if slot.rgba.len() > max_bytes as usize {
        return false;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(slot.rgba.as_ptr(), out_rgba, slot.rgba.len());
        *out_w = slot.width;
        *out_h = slot.height;
    }
    true
}
