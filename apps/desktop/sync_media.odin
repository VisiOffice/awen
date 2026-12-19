package main

// #37 Native In-App LiveKit Audio/Video Syncs (Media Engine)
//
// Owns the optional dynamically-loaded LiveKit native C-ABI bridge
// (`libawen_livekit.so` / `libawen_livekit.dylib` / `awen_livekit.dll`),
// SDL3 microphone capture + speaker playback streams, optional SDL3 camera
// capture, and the thread-safe active Sync participant & video frame state.
//
// Binary footprint guarantee:
//   - Core `awen-desktop` has zero link-time dependency on WebRTC/LiveKit.
//   - Pass `-define:AWEN_LIVEKIT=false` to strip the dynlib loader entirely.
//   - If `libawen_livekit` is not present alongside the executable, joining a
//     Sync still opens the full in-app Sync panel (live `jam.transcript` feed,
//     manual transcript notes, participant presence) and offers a 1-click
//     "Open in Browser" escape hatch for WebRTC media.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

AWEN_LIVEKIT_ENABLED :: #config(AWEN_LIVEKIT, true)

MAX_SYNC_PARTICIPANTS :: 16
SYNC_AUDIO_RATE       :: 48_000
SYNC_AUDIO_CHANNELS   :: 1
SYNC_AUDIO_CHUNK      :: 960 // 20 ms at 48 kHz mono

Sync_Conn_State :: enum {
	Idle,
	Connecting,
	Connected,
	Reconnecting,
	Browser_Fallback,
	Error,
}

Sync_Participant :: struct {
	identity_buf: [96]u8,
	identity_len: int,
	name_buf:     [96]u8,
	name_len:     int,
	is_local:     bool,
	is_speaking:  bool,
	mic_on:       bool,
	cam_on:       bool,
	screen_on:    bool,
}

// Mirrors packages/livekit-native/include/awen_livekit.h
Awen_Lk_Event_Kind :: enum c.int {
	Connected           = 1,
	Reconnecting        = 2,
	Disconnected        = 3,
	Participant_Joined  = 4,
	Participant_Left    = 5,
	Speaking_Changed    = 6,
	Track_State_Changed = 7,
	Error               = 8,
}

Awen_Lk_Event :: struct {
	kind:     Awen_Lk_Event_Kind,
	identity: cstring,
	name:     cstring,
	detail:   cstring,
	flag_a:   bool, // mic_on / is_speaking
	flag_b:   bool, // cam_on
	flag_c:   bool, // screen_on
}

Awen_Lk_Event_Fn :: #type proc "c" (userdata: rawptr, ev: ^Awen_Lk_Event)

Awen_Lk_Procs :: struct {
	lib:                 dynlib.Library,
	loaded:              bool,
	probed:              bool,
	version:             proc "c" () -> cstring,
	connect:             proc "c" (url: cstring, token: cstring, on_event: Awen_Lk_Event_Fn, userdata: rawptr) -> rawptr,
	disconnect:          proc "c" (session: rawptr),
	set_mic_enabled:     proc "c" (session: rawptr, enabled: bool) -> bool,
	push_mic_pcm:        proc "c" (session: rawptr, samples: [^]i16, sample_rate: u32, channels: u32, frames: u32) -> bool,
	set_camera_enabled:  proc "c" (session: rawptr, enabled: bool) -> bool,
	push_video_rgba:     proc "c" (session: rawptr, rgba: [^]u8, width: u32, height: u32) -> bool,
	set_screen_enabled:  proc "c" (session: rawptr, enabled: bool) -> bool,
	push_screen_rgba:    proc "c" (session: rawptr, rgba: [^]u8, width: u32, height: u32) -> bool,
	poll_audio_pcm:      proc "c" (session: rawptr, out_samples: [^]i16, max_frames: u32) -> u32,
	copy_video_frame:    proc "c" (session: rawptr, identity: cstring, is_screen: bool, out_rgba: [^]u8, max_bytes: u32, out_w: ^u32, out_h: ^u32) -> bool,
}

Sync_Session_State :: struct {
	mu:                 sync.Mutex,
	active:             bool,
	conn_state:         Sync_Conn_State,
	native_available:   bool,

	jam_id_buf:         [96]u8,
	jam_id_len:         int,
	channel_id_buf:     [96]u8,
	channel_id_len:     int,
	channel_name_buf:   [96]u8,
	channel_name_len:   int,
	title_buf:          [128]u8,
	title_len:          int,
	livekit_url_buf:    [256]u8,
	livekit_url_len:    int,
	livekit_token_buf:  [2048]u8,
	livekit_token_len:  int,
	browser_url_buf:    [384]u8,
	browser_url_len:    int,
	error_buf:          [192]u8,
	error_len:          int,
	started_by_buf:     [96]u8,
	started_by_len:     int,
	joined_at_ms:       i64,

	mic_on:             bool,
	cam_on:             bool,
	screen_on:          bool,

	participants:       [MAX_SYNC_PARTICIPANTS]Sync_Participant,
	participant_count:  int,

	// Manual transcript note composer state inside the Sync right panel.
	note_buf:           [512]u8,
	note_text:          string,
	transcript_scroll:  int,

	// Live video / screen-share frame buffer (RGBA32, rendered into Dagda image table when active).
	video_rgba:         []u8,
	video_w:            int,
	video_h:            int,
	video_seq:          u64,
	video_img_id:       u64,
	video_owner_buf:    [96]u8,
	video_owner_len:    int,
	video_is_screen:    bool,

	// Native LiveKit handle + SDL3 media pump thread.
	lk:                 Awen_Lk_Procs,
	lk_session:         rawptr,
	pump_thread:        ^thread.Thread,
	pump_stop:          bool,
	owner_app:          ^Desktop_App,
}

@(private = "file")
sync_copy_buf :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return n
}

sync_str :: proc(buf: []u8, n: int) -> string {
	clamped := clamp(n, 0, len(buf))
	return string(buf[:clamped])
}

sync_participant_identity :: proc(p: ^Sync_Participant) -> string {
	return sync_str(p.identity_buf[:], p.identity_len)
}

sync_participant_name :: proc(p: ^Sync_Participant) -> string {
	if p.name_len > 0 {
		return sync_str(p.name_buf[:], p.name_len)
	}
	return sync_participant_identity(p)
}

sync_media_init :: proc(app: ^Desktop_App) {
	s := &app.sync_session
	s.owner_app = app
	s.note_text = string(s.note_buf[:0])
}

sync_media_destroy :: proc(app: ^Desktop_App) {
	sync_media_leave(app)
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	if len(s.video_rgba) > 0 {
		delete(s.video_rgba)
		s.video_rgba = nil
	}
	if s.lk.loaded && s.lk.lib != nil {
		_ = dynlib.unload_library(s.lk.lib)
		s.lk = {}
	}
	sync.mutex_unlock(&s.mu)
}

@(private = "file")
sync_livekit_lib_filename :: proc() -> string {
	when ODIN_OS == .Darwin {
		return "libawen_livekit.dylib"
	} else when ODIN_OS == .Windows {
		return "awen_livekit.dll"
	} else {
		return "libawen_livekit.so"
	}
}

sync_media_probe_native_lib :: proc(s: ^Sync_Session_State) -> bool {
	when !AWEN_LIVEKIT_ENABLED {
		s.lk.probed = true
		s.native_available = false
		return false
	} else {
		if s.lk.probed {
			return s.lk.loaded
		}
		s.lk.probed = true

		lib_name := sync_livekit_lib_filename()
		candidates: [5]string
		cand_n := 0

		if env_path, ok := os.lookup_env("AWEN_LIVEKIT_LIB", context.temp_allocator); ok && env_path != "" {
			candidates[cand_n] = env_path
			cand_n += 1
		}
		if len(os.args) > 0 && os.args[0] != "" {
			exe_dir := filepath.dir(os.args[0])
			if p, err := filepath.join({exe_dir, lib_name}, context.temp_allocator); err == nil && p != "" {
				candidates[cand_n] = p
				cand_n += 1
			}
		}
		if p, err := filepath.join({"build", lib_name}, context.temp_allocator); err == nil {
			candidates[cand_n] = p
			cand_n += 1
		}
		if p, err := filepath.join({"packages", "livekit-native", "target", "release", lib_name}, context.temp_allocator); err == nil {
			candidates[cand_n] = p
			cand_n += 1
		}
		candidates[cand_n] = lib_name
		cand_n += 1

		lib: dynlib.Library
		found_lib := false
		for i in 0 ..< cand_n {
			if l, ok := dynlib.load_library(candidates[i]); ok {
				lib = l
				found_lib = true
				break
			}
		}
		if !found_lib {
			s.native_available = false
			return false
		}

		resolve :: proc(lib: dynlib.Library, name: string, $T: typeid) -> (T, bool) {
			ptr, ok := dynlib.symbol_address(lib, name)
			if !ok || ptr == nil {
				return nil, false
			}
			return cast(T)ptr, true
		}

		ok1, ok2, ok3, ok4, ok5: bool
		s.lk.connect, ok1 = resolve(lib, "awen_lk_connect", type_of(s.lk.connect))
		s.lk.disconnect, ok2 = resolve(lib, "awen_lk_disconnect", type_of(s.lk.disconnect))
		s.lk.set_mic_enabled, ok3 = resolve(lib, "awen_lk_set_mic_enabled", type_of(s.lk.set_mic_enabled))
		s.lk.push_mic_pcm, ok4 = resolve(lib, "awen_lk_push_mic_pcm", type_of(s.lk.push_mic_pcm))
		s.lk.poll_audio_pcm, ok5 = resolve(lib, "awen_lk_poll_audio_pcm", type_of(s.lk.poll_audio_pcm))
		if !(ok1 && ok2 && ok3 && ok4 && ok5) {
			_ = dynlib.unload_library(lib)
			s.native_available = false
			return false
		}

		s.lk.version, _ = resolve(lib, "awen_lk_version", type_of(s.lk.version))
		s.lk.set_camera_enabled, _ = resolve(lib, "awen_lk_set_camera_enabled", type_of(s.lk.set_camera_enabled))
		s.lk.push_video_rgba, _ = resolve(lib, "awen_lk_push_video_rgba", type_of(s.lk.push_video_rgba))
		s.lk.set_screen_enabled, _ = resolve(lib, "awen_lk_set_screen_enabled", type_of(s.lk.set_screen_enabled))
		s.lk.push_screen_rgba, _ = resolve(lib, "awen_lk_push_screen_rgba", type_of(s.lk.push_screen_rgba))
		s.lk.copy_video_frame, _ = resolve(lib, "awen_lk_copy_video_frame", type_of(s.lk.copy_video_frame))

		s.lk.lib = lib
		s.lk.loaded = true
		s.native_available = true
		return true
	}
}

@(private = "file")
sync_upsert_participant_locked :: proc(
	s: ^Sync_Session_State,
	identity: string,
	name: string,
	is_local: bool,
) -> ^Sync_Participant {
	if identity == "" {
		return nil
	}
	for i in 0 ..< s.participant_count {
		p := &s.participants[i]
		if sync_participant_identity(p) == identity {
			if name != "" {
				p.name_len = sync_copy_buf(p.name_buf[:], name)
			}
			if is_local {
				p.is_local = true
			}
			return p
		}
	}
	if s.participant_count >= MAX_SYNC_PARTICIPANTS {
		return nil
	}
	p := &s.participants[s.participant_count]
	p^ = {}
	p.identity_len = sync_copy_buf(p.identity_buf[:], identity)
	p.name_len = sync_copy_buf(p.name_buf[:], name if name != "" else identity)
	p.is_local = is_local
	s.participant_count += 1
	return p
}

@(private = "file")
sync_remove_participant_locked :: proc(s: ^Sync_Session_State, identity: string) {
	if identity == "" {
		return
	}
	for i in 0 ..< s.participant_count {
		if sync_participant_identity(&s.participants[i]) == identity {
			for j := i; j + 1 < s.participant_count; j += 1 {
				s.participants[j] = s.participants[j + 1]
			}
			s.participant_count -= 1
			s.participants[s.participant_count] = {}
			return
		}
	}
}

// Callback invoked from the LiveKit native bridge thread whenever room/participant state changes.
awen_lk_on_event :: proc "c" (userdata: rawptr, ev: ^Awen_Lk_Event) {
	if userdata == nil || ev == nil {
		return
	}
	context = runtime.default_context()
	s := cast(^Sync_Session_State)userdata

	id_str := string(ev.identity) if ev.identity != nil else ""
	name_str := string(ev.name) if ev.name != nil else ""
	detail_str := string(ev.detail) if ev.detail != nil else ""

	sync.mutex_lock(&s.mu)
	switch ev.kind {
	case .Connected:
		s.conn_state = .Connected
		s.error_len = 0
	case .Reconnecting:
		s.conn_state = .Reconnecting
	case .Disconnected:
		if s.active {
			s.conn_state = .Error
			s.error_len = sync_copy_buf(s.error_buf[:], detail_str if detail_str != "" else "Disconnected from Sync")
		}
	case .Participant_Joined:
		if p := sync_upsert_participant_locked(s, id_str, name_str, false); p != nil {
			p.mic_on = ev.flag_a
			p.cam_on = ev.flag_b
			p.screen_on = ev.flag_c
		}
	case .Participant_Left:
		sync_remove_participant_locked(s, id_str)
	case .Speaking_Changed:
		for i in 0 ..< s.participant_count {
			if sync_participant_identity(&s.participants[i]) == id_str {
				s.participants[i].is_speaking = ev.flag_a
				break
			}
		}
	case .Track_State_Changed:
		if p := sync_upsert_participant_locked(s, id_str, name_str, false); p != nil {
			p.mic_on = ev.flag_a
			p.cam_on = ev.flag_b
			p.screen_on = ev.flag_c
		}
	case .Error:
		s.conn_state = .Error
		s.error_len = sync_copy_buf(s.error_buf[:], detail_str if detail_str != "" else "LiveKit media error")
	}
	sync.mutex_unlock(&s.mu)

	if s.owner_app != nil {
		_ = sdlhost.request_rebuild(s.owner_app.rebuild_handle)
	}
}

@(private = "file")
sync_is_headless_audio :: proc() -> bool {
	if drv, ok := os.lookup_env("SDL_AUDIODRIVER", context.temp_allocator); ok && drv == "dummy" {
		return true
	}
	if vdrv, ok := os.lookup_env("SDL_VIDEODRIVER", context.temp_allocator); ok && vdrv == "dummy" {
		return true
	}
	return false
}

// Background media pump: shuttles 20 ms 48 kHz mono PCM frames between SDL3 audio devices
// and `libawen_livekit`, and optionally polls active camera / remote video frames.
@(private = "file")
sync_media_pump_proc :: proc(t: ^thread.Thread) {
	s := cast(^Sync_Session_State)t.data
	if s == nil {
		return
	}

	audio_ok := !sync_is_headless_audio() && sdl.InitSubSystem({.AUDIO})
	playback_stream: ^sdl.AudioStream
	capture_stream: ^sdl.AudioStream
	if audio_ok {
		spec := sdl.AudioSpec{
			format   = .S16,
			channels = SYNC_AUDIO_CHANNELS,
			freq     = SYNC_AUDIO_RATE,
		}
		playback_stream = sdl.OpenAudioDeviceStream(sdl.AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, nil, nil)
		if playback_stream != nil {
			_ = sdl.ResumeAudioStreamDevice(playback_stream)
		}
		capture_stream = sdl.OpenAudioDeviceStream(sdl.AUDIO_DEVICE_DEFAULT_RECORDING, &spec, nil, nil)
		if capture_stream != nil {
			_ = sdl.ResumeAudioStreamDevice(capture_stream)
		}
	}
	defer {
		if capture_stream != nil {
			sdl.DestroyAudioStream(capture_stream)
		}
		if playback_stream != nil {
			sdl.DestroyAudioStream(playback_stream)
		}
	}

	camera: ^sdl.Camera
	defer {
		if camera != nil {
			sdl.CloseCamera(camera)
		}
	}

	pcm_in: [SYNC_AUDIO_CHUNK * 2]i16
	pcm_out: [SYNC_AUDIO_CHUNK * 2]i16
	// Reusable 640x360 RGBA staging buffer (~920 KiB, allocated only while native Sync runs).
	VIDEO_MAX_BYTES :: 640 * 360 * 4
	vid_tmp := make([]u8, VIDEO_MAX_BYTES)
	defer delete(vid_tmp)

	tick := 0
	for {
		sync.mutex_lock(&s.mu)
		stop := s.pump_stop
		lk_sess := s.lk_session
		mic_on := s.mic_on
		cam_on := s.cam_on
		p_count := s.participant_count
		video_target_id: [96]u8
		video_target_len := 0
		video_target_screen := false
		for i in 0 ..< p_count {
			p := &s.participants[i]
			if p.screen_on {
				video_target_len = sync_copy_buf(video_target_id[:], sync_participant_identity(p))
				video_target_screen = true
				break
			}
			if p.cam_on && video_target_len == 0 {
				video_target_len = sync_copy_buf(video_target_id[:], sync_participant_identity(p))
				video_target_screen = false
			}
		}
		sync.mutex_unlock(&s.mu)

		if stop || lk_sess == nil {
			break
		}

		// 1. Capture microphone PCM -> LiveKit
		if capture_stream != nil {
			bytes_read := sdl.GetAudioStreamData(capture_stream, raw_data(pcm_in[:]), c.int(SYNC_AUDIO_CHUNK * size_of(i16)))
			if bytes_read > 0 && mic_on && s.lk.push_mic_pcm != nil {
				frames := u32(bytes_read) / u32(size_of(i16) * SYNC_AUDIO_CHANNELS)
				if frames > 0 {
					_ = s.lk.push_mic_pcm(lk_sess, raw_data(pcm_in[:]), SYNC_AUDIO_RATE, SYNC_AUDIO_CHANNELS, frames)
				}
			}
		}

		// 2. Poll mixed remote audio PCM -> SDL3 speakers
		if playback_stream != nil && s.lk.poll_audio_pcm != nil {
			got_frames := s.lk.poll_audio_pcm(lk_sess, raw_data(pcm_out[:]), SYNC_AUDIO_CHUNK)
			if got_frames > 0 {
				_ = sdl.PutAudioStreamData(playback_stream, raw_data(pcm_out[:]), c.int(got_frames * SYNC_AUDIO_CHANNELS * size_of(i16)))
			}
		}

		// 3. Optional local SDL3 camera capture (~15 fps, every 3rd 20ms tick)
		if cam_on && !sync_is_headless_audio() {
			if camera == nil {
				if sdl.InitSubSystem({.CAMERA}) {
					cam_count: c.int
					cams := sdl.GetCameras(&cam_count)
					if cams != nil && cam_count > 0 {
						spec := sdl.CameraSpec{format = .RGBA32, width = 640, height = 360, framerate_numerator = 15, framerate_denominator = 1}
						camera = sdl.OpenCamera(cams[0], &spec)
					}
					if cams != nil {
						sdl.free(cams)
					}
				}
			}
			if camera != nil && tick % 3 == 0 && s.lk.push_video_rgba != nil {
				ts_ns: sdl.Uint64
				surf := sdl.AcquireCameraFrame(camera, &ts_ns)
				if surf != nil {
					conv := sdl.ConvertSurface(surf, .RGBA32)
					sdl.ReleaseCameraFrame(camera, surf)
					if conv != nil {
						if conv.pixels != nil && conv.w > 0 && conv.h > 0 {
							_ = s.lk.push_video_rgba(lk_sess, cast([^]u8)conv.pixels, u32(conv.w), u32(conv.h))
						}
						sdl.DestroySurface(conv)
					}
				}
			}
		} else if camera != nil {
			sdl.CloseCamera(camera)
			camera = nil
		}

		// 4. Pull latest remote video/screen frame (~15 fps) for Sync stage preview
		if tick % 3 == 0 && video_target_len > 0 && s.lk.copy_video_frame != nil {
			id_cstr := strings.clone_to_cstring(string(video_target_id[:video_target_len]), context.temp_allocator)
			out_w, out_h: u32
			if s.lk.copy_video_frame(lk_sess, id_cstr, video_target_screen, raw_data(vid_tmp), u32(len(vid_tmp)), &out_w, &out_h) && out_w > 0 && out_h > 0 {
				need := int(out_w) * int(out_h) * 4
				if need <= len(vid_tmp) {
					sync.mutex_lock(&s.mu)
					if len(s.video_rgba) < need {
						if len(s.video_rgba) > 0 {
							delete(s.video_rgba)
						}
						s.video_rgba = make([]u8, need)
					}
					copy(s.video_rgba[:need], vid_tmp[:need])
					s.video_w = int(out_w)
					s.video_h = int(out_h)
					s.video_seq += 1
					s.video_owner_len = sync_copy_buf(s.video_owner_buf[:], string(video_target_id[:video_target_len]))
					s.video_is_screen = video_target_screen
					sync.mutex_unlock(&s.mu)
					if s.owner_app != nil {
		_ = sdlhost.request_rebuild(s.owner_app.rebuild_handle)
	}
				}
			}
			free_all(context.temp_allocator)
		}

		tick += 1
		time.sleep(15 * time.Millisecond)
	}
}

// Starts or joins an in-app Sync session using the LiveKit credentials returned by
// POST /v1/channels/:id/jams. Automatically uses native WebRTC if `libawen_livekit`
// is installed, or enters Browser_Fallback mode (in-app panel + live transcripts +
// 1-click browser media launch).
sync_media_join :: proc(
	app: ^Desktop_App,
	jam_id: string,
	channel_id: string,
	channel_name: string,
	title: string,
	started_by: string,
	livekit_url: string,
	livekit_token: string,
	browser_url: string,
	local_identity: string,
	local_name: string,
) {
	// Cleanly leave any prior session first.
	sync_media_leave(app)

	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	s.active = true
	s.jam_id_len = sync_copy_buf(s.jam_id_buf[:], jam_id)
	s.channel_id_len = sync_copy_buf(s.channel_id_buf[:], channel_id)
	s.channel_name_len = sync_copy_buf(s.channel_name_buf[:], channel_name)
	s.title_len = sync_copy_buf(s.title_buf[:], title)
	s.started_by_len = sync_copy_buf(s.started_by_buf[:], started_by)
	s.livekit_url_len = sync_copy_buf(s.livekit_url_buf[:], livekit_url)
	s.livekit_token_len = sync_copy_buf(s.livekit_token_buf[:], livekit_token)
	s.browser_url_len = sync_copy_buf(s.browser_url_buf[:], browser_url)
	s.error_len = 0
	s.joined_at_ms = time.now()._nsec / 1_000_000
	s.mic_on = true
	s.cam_on = false
	s.screen_on = false
	s.participant_count = 0
	s.transcript_scroll = 0
	s.pump_stop = false
	s.video_w = 0
	s.video_h = 0

	if local_p := sync_upsert_participant_locked(s, local_identity if local_identity != "" else "local", local_name if local_name != "" else "You", true); local_p != nil {
		local_p.mic_on = true
	}

	has_native := sync_media_probe_native_lib(s)
	if has_native && livekit_url != "" && livekit_token != "" {
		s.conn_state = .Connecting
		c_url := strings.clone_to_cstring(livekit_url, context.temp_allocator)
		c_tok := strings.clone_to_cstring(livekit_token, context.temp_allocator)
		lk_sess := s.lk.connect(c_url, c_tok, awen_lk_on_event, s)
		if lk_sess != nil {
			s.lk_session = lk_sess
			_ = s.lk.set_mic_enabled(lk_sess, true)
			pt := thread.create(sync_media_pump_proc)
			if pt != nil {
				pt.init_context = context
				pt.data = s
				s.pump_thread = pt
				thread.start(pt)
			}
		} else {
			s.conn_state = .Error
			s.error_len = sync_copy_buf(s.error_buf[:], "Could not initialize native LiveKit session")
		}
	} else {
		s.conn_state = .Browser_Fallback
	}
	sync.mutex_unlock(&s.mu)
}

// Leaves the local LiveKit media session without ending the channel Sync for other members.
sync_media_leave :: proc(app: ^Desktop_App) {
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	s.pump_stop = true
	pt := s.pump_thread
	s.pump_thread = nil
	lk_sess := s.lk_session
	s.lk_session = nil
	s.active = false
	s.conn_state = .Idle
	s.mic_on = false
	s.cam_on = false
	s.screen_on = false
	s.participant_count = 0
	s.jam_id_len = 0
	s.channel_id_len = 0
	s.error_len = 0
	s.video_w = 0
	s.video_h = 0
	s.video_owner_len = 0
	sync.mutex_unlock(&s.mu)

	if pt != nil {
		thread.join(pt)
		thread.destroy(pt)
	}
	if lk_sess != nil && s.lk.loaded && s.lk.disconnect != nil {
		s.lk.disconnect(lk_sess)
	}
}

sync_media_toggle_mic :: proc(app: ^Desktop_App) -> bool {
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.active {
		return false
	}
	s.mic_on = !s.mic_on
	for i in 0 ..< s.participant_count {
		if s.participants[i].is_local {
			s.participants[i].mic_on = s.mic_on
			if !s.mic_on {
				s.participants[i].is_speaking = false
			}
			break
		}
	}
	if s.lk_session != nil && s.lk.set_mic_enabled != nil {
		_ = s.lk.set_mic_enabled(s.lk_session, s.mic_on)
	}
	return true
}

sync_media_toggle_camera :: proc(app: ^Desktop_App) -> bool {
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.active {
		return false
	}
	s.cam_on = !s.cam_on
	for i in 0 ..< s.participant_count {
		if s.participants[i].is_local {
			s.participants[i].cam_on = s.cam_on
			break
		}
	}
	if s.lk_session != nil && s.lk.set_camera_enabled != nil {
		_ = s.lk.set_camera_enabled(s.lk_session, s.cam_on)
	}
	return true
}

sync_media_toggle_screen :: proc(app: ^Desktop_App) -> bool {
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.active {
		return false
	}
	s.screen_on = !s.screen_on
	for i in 0 ..< s.participant_count {
		if s.participants[i].is_local {
			s.participants[i].screen_on = s.screen_on
			break
		}
	}
	if s.lk_session != nil && s.lk.set_screen_enabled != nil {
		_ = s.lk.set_screen_enabled(s.lk_session, s.screen_on)
	}
	return true
}
