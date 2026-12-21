package main

// Preferences Modal (Slack-style Ctrl+, / Cmd+, overlay)
//
// Dedicated module owning:
//   - All Preferences Object_Ids in reserved range 4_200 .. 4_499 (ID_PREFS_*)
//   - Persisted user preferences (~/.config/awen/preferences.json / ~/Library/Application Support/Awen/preferences.json)
//   - Local timezone 12h / 24h timestamp formatting
//   - Compact message density layout & height helpers
//   - 5-tab Slack-inspired 700x520 Preferences modal UI and click handling

import "core:c/libc"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

import "awen:protocol"

when ODIN_OS == .Darwin {
	foreign import prefs_posix_libc "system:System"
} else when ODIN_OS != .Windows {
	foreign import prefs_posix_libc "system:c"
}

when ODIN_OS != .Windows {
	@(default_calling_convention = "c")
	foreign prefs_posix_libc {
		localtime_r :: proc(timer: ^libc.time_t, result: ^libc.tm) -> ^libc.tm ---
	}
}

// ============================================================================
// Reserved Object_Id Allocations: 4_200 .. 4_499
// ============================================================================

// Triggers outside the modal (4_200 .. 4_209)
ID_PREFS_MENU_ITEM        :: dagda.Object_Id(4_200)
ID_PREFS_WS_POP_ITEM      :: dagda.Object_Id(4_201)
ID_PREFS_STATUS_BTN       :: dagda.Object_Id(4_202)
ID_PREFS_ME_GEAR_BTN      :: dagda.Object_Id(4_203)
ID_PREFS_ME_GEAR_ICON     :: dagda.Object_Id(4_204)

// Modal backdrop & chrome (4_210 .. 4_239)
ID_PREFS_SCRIM            :: dagda.Object_Id(4_210)
ID_PREFS_SCRIM_TOP        :: dagda.Object_Id(4_211)
ID_PREFS_SCRIM_BOTTOM     :: dagda.Object_Id(4_212)
ID_PREFS_SCRIM_LEFT       :: dagda.Object_Id(4_213)
ID_PREFS_SCRIM_RIGHT      :: dagda.Object_Id(4_214)
ID_PREFS_CARD             :: dagda.Object_Id(4_215)
ID_PREFS_TITLE            :: dagda.Object_Id(4_216)
ID_PREFS_SHORTCUT_HINT    :: dagda.Object_Id(4_217)
ID_PREFS_CLOSE            :: dagda.Object_Id(4_218)
ID_PREFS_HDR_DIV          :: dagda.Object_Id(4_219)
ID_PREFS_RAIL_DIV         :: dagda.Object_Id(4_220)

// Left category rail tabs (4_240 .. 4_249)
ID_PREFS_TAB_APPEARANCE   :: dagda.Object_Id(4_240)
ID_PREFS_TAB_MESSAGES     :: dagda.Object_Id(4_241)
ID_PREFS_TAB_NOTIFS       :: dagda.Object_Id(4_242)
ID_PREFS_TAB_READ         :: dagda.Object_Id(4_243)
ID_PREFS_TAB_ADVANCED     :: dagda.Object_Id(4_244)

// Tab 1: Appearance (4_250 .. 4_299)
ID_PREFS_APP_THEME_HDR    :: dagda.Object_Id(4_250)
ID_PREFS_THEME_SYSTEM     :: dagda.Object_Id(4_251)
ID_PREFS_THEME_DARK       :: dagda.Object_Id(4_252)
ID_PREFS_THEME_LIGHT      :: dagda.Object_Id(4_253)
ID_PREFS_APP_DENSITY_HDR  :: dagda.Object_Id(4_254)
ID_PREFS_DENSITY_CLEAN    :: dagda.Object_Id(4_255)
ID_PREFS_DENSITY_COMPACT  :: dagda.Object_Id(4_256)
ID_PREFS_APP_PREV_CARD    :: dagda.Object_Id(4_257)
ID_PREFS_APP_PREV_HDR     :: dagda.Object_Id(4_258)
ID_PREFS_APP_PREV_AV1     :: dagda.Object_Id(4_259)
ID_PREFS_APP_PREV_AV1_TXT :: dagda.Object_Id(4_260)
ID_PREFS_APP_PREV_L1A     :: dagda.Object_Id(4_261)
ID_PREFS_APP_PREV_L1B     :: dagda.Object_Id(4_262)
ID_PREFS_APP_PREV_L1C     :: dagda.Object_Id(4_263)
ID_PREFS_APP_PREV_AV2     :: dagda.Object_Id(4_264)
ID_PREFS_APP_PREV_AV2_TXT :: dagda.Object_Id(4_265)
ID_PREFS_APP_PREV_L2A     :: dagda.Object_Id(4_266)
ID_PREFS_APP_PREV_L2B     :: dagda.Object_Id(4_267)
ID_PREFS_APP_PREV_L2C     :: dagda.Object_Id(4_268)
ID_PREFS_APP_PREV_L3A     :: dagda.Object_Id(4_269)
ID_PREFS_APP_PREV_L3B     :: dagda.Object_Id(4_270)
ID_PREFS_APP_PREV_L3C     :: dagda.Object_Id(4_271)
ID_PREFS_APP_CHROME_HDR   :: dagda.Object_Id(4_272)
ID_PREFS_FMT_ROW_BG       :: dagda.Object_Id(4_273)
ID_PREFS_FMT_ROW_LBL      :: dagda.Object_Id(4_274)
ID_PREFS_FMT_TOGGLE       :: dagda.Object_Id(4_275)
ID_PREFS_MENU_ROW_BG      :: dagda.Object_Id(4_276)
ID_PREFS_MENU_ROW_LBL     :: dagda.Object_Id(4_277)
ID_PREFS_MENU_TOGGLE      :: dagda.Object_Id(4_278)

// Tab 2: Messages & Media (4_300 .. 4_349)
ID_PREFS_MSG_NAME_HDR     :: dagda.Object_Id(4_300)
ID_PREFS_NAME_DISPLAY     :: dagda.Object_Id(4_301)
ID_PREFS_NAME_HANDLE      :: dagda.Object_Id(4_302)
ID_PREFS_MSG_TIME_HDR     :: dagda.Object_Id(4_303)
ID_PREFS_TIME_12H         :: dagda.Object_Id(4_304)
ID_PREFS_TIME_24H         :: dagda.Object_Id(4_305)
ID_PREFS_MSG_PREV_CARD    :: dagda.Object_Id(4_306)
ID_PREFS_MSG_PREV_HDR     :: dagda.Object_Id(4_307)
ID_PREFS_MSG_PREV_AV      :: dagda.Object_Id(4_308)
ID_PREFS_MSG_PREV_AV_TXT  :: dagda.Object_Id(4_309)
ID_PREFS_MSG_PREV_AUTH    :: dagda.Object_Id(4_310)
ID_PREFS_MSG_PREV_TIME    :: dagda.Object_Id(4_311)
ID_PREFS_MSG_PREV_BODY    :: dagda.Object_Id(4_312)
ID_PREFS_MSG_MEDIA_HDR    :: dagda.Object_Id(4_313)
ID_PREFS_IMG_ROW_BG       :: dagda.Object_Id(4_314)
ID_PREFS_IMG_ROW_LBL      :: dagda.Object_Id(4_315)
ID_PREFS_IMG_TOGGLE       :: dagda.Object_Id(4_316)
ID_PREFS_UNFURL_ROW_BG    :: dagda.Object_Id(4_317)
ID_PREFS_UNFURL_ROW_LBL   :: dagda.Object_Id(4_318)
ID_PREFS_UNFURL_TOGGLE    :: dagda.Object_Id(4_319)
ID_PREFS_ENTER_ROW_BG     :: dagda.Object_Id(4_320)
ID_PREFS_ENTER_ROW_LBL    :: dagda.Object_Id(4_321)
ID_PREFS_ENTER_TOGGLE     :: dagda.Object_Id(4_322)

// Tab 3: Notifications (4_350 .. 4_379 and 4_440 .. 4_499)
ID_PREFS_NOTIF_HDR             :: dagda.Object_Id(4_350)
ID_PREFS_MUTE_ROW_BG           :: dagda.Object_Id(4_351)
ID_PREFS_MUTE_ROW_LBL          :: dagda.Object_Id(4_352)
ID_PREFS_MUTE_ROW_SUB          :: dagda.Object_Id(4_353)
ID_PREFS_MUTE_TOGGLE           :: dagda.Object_Id(4_354)
ID_PREFS_FLASH_ROW_BG          :: dagda.Object_Id(4_355)
ID_PREFS_FLASH_ROW_LBL         :: dagda.Object_Id(4_356)
ID_PREFS_FLASH_ROW_SUB         :: dagda.Object_Id(4_357)
ID_PREFS_FLASH_TOGGLE          :: dagda.Object_Id(4_358)
ID_PREFS_DND_HDR               :: dagda.Object_Id(4_359)
ID_PREFS_DND_CARD              :: dagda.Object_Id(4_360)
ID_PREFS_DND_DESC              :: dagda.Object_Id(4_361)
ID_PREFS_OPEN_STATUS_BTN       :: dagda.Object_Id(4_362)
// #45 Notifications Preferences v2 (4_363 .. 4_379)
ID_PREFS_NOTIF_SUB_GENERAL     :: dagda.Object_Id(4_363)
ID_PREFS_NOTIF_SUB_SCHEDULE    :: dagda.Object_Id(4_364)
ID_PREFS_NOTIF_RULE_ALL        :: dagda.Object_Id(4_365)
ID_PREFS_NOTIF_RULE_MENTIONS   :: dagda.Object_Id(4_366)
ID_PREFS_NOTIF_RULE_NOTHING    :: dagda.Object_Id(4_367)
ID_PREFS_NOTIF_THREAD_BG       :: dagda.Object_Id(4_368)
ID_PREFS_NOTIF_THREAD_LBL      :: dagda.Object_Id(4_369)
ID_PREFS_NOTIF_THREAD_TOGGLE   :: dagda.Object_Id(4_370)
ID_PREFS_NOTIF_JAM_BG          :: dagda.Object_Id(4_371)
ID_PREFS_NOTIF_JAM_LBL         :: dagda.Object_Id(4_372)
ID_PREFS_NOTIF_JAM_TOGGLE      :: dagda.Object_Id(4_373)
ID_PREFS_NOTIF_KW_HDR          :: dagda.Object_Id(4_374)
ID_PREFS_NOTIF_KEYWORDS_FLD    :: dagda.Object_Id(4_375)
ID_PREFS_NOTIF_KW_HINT         :: dagda.Object_Id(4_376)
ID_PREFS_NOTIF_DELIV_HDR       :: dagda.Object_Id(4_377)
ID_PREFS_NOTIF_PREV_BG         :: dagda.Object_Id(4_378)
ID_PREFS_NOTIF_PREV_LBL        :: dagda.Object_Id(4_379)

// Tab 4: Mark as Read (4_380 .. 4_419)
ID_PREFS_READ_HDR         :: dagda.Object_Id(4_380)
ID_PREFS_READ_IMMEDIATE   :: dagda.Object_Id(4_381)
ID_PREFS_READ_MANUAL      :: dagda.Object_Id(4_382)
ID_PREFS_SHORTCUTS_HDR    :: dagda.Object_Id(4_383)
ID_PREFS_SHORTCUTS_CARD   :: dagda.Object_Id(4_384)
ID_PREFS_SC_KEY_BASE      :: dagda.Object_Id(4_385) // 4_385..4_388
ID_PREFS_SC_KEY_TXT_BASE  :: dagda.Object_Id(4_390) // 4_390..4_393
ID_PREFS_SC_DESC_BASE     :: dagda.Object_Id(4_395) // 4_395..4_398

// Tab 5: Advanced (4_420 .. 4_449)
ID_PREFS_ADV_TRAY_HDR     :: dagda.Object_Id(4_420)
ID_PREFS_TRAY_ROW_BG      :: dagda.Object_Id(4_421)
ID_PREFS_TRAY_ROW_LBL     :: dagda.Object_Id(4_422)
ID_PREFS_TRAY_ROW_SUB     :: dagda.Object_Id(4_423)
ID_PREFS_TRAY_TOGGLE      :: dagda.Object_Id(4_424)
ID_PREFS_ADV_INFO_HDR     :: dagda.Object_Id(4_425)
ID_PREFS_INFO_CARD        :: dagda.Object_Id(4_426)
ID_PREFS_INFO_SRV_LBL     :: dagda.Object_Id(4_427)
ID_PREFS_INFO_SRV_VAL     :: dagda.Object_Id(4_428)
ID_PREFS_INFO_CFG_LBL     :: dagda.Object_Id(4_429)
ID_PREFS_INFO_CFG_VAL     :: dagda.Object_Id(4_430)
ID_PREFS_ADV_ACT_HDR      :: dagda.Object_Id(4_431)
ID_PREFS_RESET_BTN        :: dagda.Object_Id(4_432)
ID_PREFS_SIGNOUT_BTN      :: dagda.Object_Id(4_433)

// #45 Notifications Preferences v2 continued (4_440 .. 4_499)
ID_PREFS_NOTIF_PREV_TOGGLE     :: dagda.Object_Id(4_440)
ID_PREFS_NOTIF_SOUND_BG        :: dagda.Object_Id(4_441)
ID_PREFS_NOTIF_SOUND_LBL       :: dagda.Object_Id(4_442)
ID_PREFS_NOTIF_SOUND_TOGGLE    :: dagda.Object_Id(4_443)
ID_PREFS_NOTIF_TEST_BTN        :: dagda.Object_Id(4_444)
ID_PREFS_NOTIF_SCHED_HDR       :: dagda.Object_Id(4_445)
ID_PREFS_NOTIF_SCHED_BG        :: dagda.Object_Id(4_446)
ID_PREFS_NOTIF_SCHED_LBL       :: dagda.Object_Id(4_447)
ID_PREFS_NOTIF_SCHED_TOGGLE    :: dagda.Object_Id(4_448)
ID_PREFS_NOTIF_SCHED_CARD      :: dagda.Object_Id(4_449)
ID_PREFS_NOTIF_SCHED_HINT      :: dagda.Object_Id(4_450)
ID_PREFS_NOTIF_SCHED_DAYS_LBL  :: dagda.Object_Id(4_451)
ID_PREFS_NOTIF_SCHED_EVERYDAY  :: dagda.Object_Id(4_452)
ID_PREFS_NOTIF_SCHED_WEEKDAYS  :: dagda.Object_Id(4_453)
ID_PREFS_NOTIF_SCHED_HOURS_LBL :: dagda.Object_Id(4_454)
ID_PREFS_NOTIF_SCHED_START_DEC :: dagda.Object_Id(4_455)
ID_PREFS_NOTIF_SCHED_START_VAL :: dagda.Object_Id(4_456)
ID_PREFS_NOTIF_SCHED_START_INC :: dagda.Object_Id(4_457)
ID_PREFS_NOTIF_SCHED_TO_LBL    :: dagda.Object_Id(4_458)
ID_PREFS_NOTIF_SCHED_END_DEC   :: dagda.Object_Id(4_459)
ID_PREFS_NOTIF_SCHED_END_VAL   :: dagda.Object_Id(4_460)
ID_PREFS_NOTIF_SCHED_END_INC   :: dagda.Object_Id(4_461)
ID_PREFS_NOTIF_EX_HDR          :: dagda.Object_Id(4_462)
ID_PREFS_NOTIF_EX_RESET_ALL    :: dagda.Object_Id(4_463)
ID_PREFS_NOTIF_EX_EMPTY_CARD   :: dagda.Object_Id(4_464)
ID_PREFS_NOTIF_EX_EMPTY_LBL    :: dagda.Object_Id(4_465)
ID_PREFS_NOTIF_EX_MORE_LBL     :: dagda.Object_Id(4_466)
ID_PREFS_NOTIF_EX_BG_BASE      :: dagda.Object_Id(4_470) // 4_470..4_475 (6 rows)
ID_PREFS_NOTIF_EX_LBL_BASE     :: dagda.Object_Id(4_478) // 4_478..4_483 (6 rows)
ID_PREFS_NOTIF_EX_RESET_BASE   :: dagda.Object_Id(4_486) // 4_486..4_491 (6 rows)

MAX_PREFS_NOTIF_EX_ROWS :: 6

// ============================================================================
// Data Types & Defaults
// ============================================================================

Prefs_Tab :: enum {
	Appearance,
	Messages,
	Notifications,
	Mark_As_Read,
	Advanced,
}

Prefs_Theme_Mode :: enum {
	System,
	Dark,
	Light,
}

Prefs_Density :: enum {
	Clean,
	Compact,
}

Prefs_Name_Display :: enum {
	Display_Name,
	Handle,
}

Prefs_Time_Format :: enum {
	Hour_12,
	Hour_24,
}

Prefs_Read_Behavior :: enum {
	Immediate,
	Manual_Esc,
}

// #45 Notifications Preferences v2
Prefs_Notif_Rule :: enum {
	All,
	Mentions_And_DMs,
	Nothing,
}

Prefs_Notif_Schedule_Days :: enum {
	Every_Day,
	Weekdays,
}

Prefs_Notif_Subtab :: enum {
	General,
	Schedule,
}

Local_Clock :: struct {
	unix_ts: i64,
	wday:    int, // 0=Sun, 1=Mon..5=Fri, 6=Sat
	hour:    int, // 0..23
	minute:  int, // 0..59
}

Channel_Notif_Exception :: struct {
	channel_id:   string,
	channel_name: string,
	channel_kind: string,
	level:        string,
}

Preferences :: struct {
	theme_mode:               Prefs_Theme_Mode,
	density:                  Prefs_Density,
	show_fmt_toolbar:         bool,
	show_menu_bar:            bool,
	name_display:             Prefs_Name_Display,
	time_format:              Prefs_Time_Format,
	show_image_previews:      bool,
	show_link_previews:       bool,
	enter_sends_message:      bool,
	mute_all_notifs:          bool,
	flash_on_mention:         bool,
	// #45 Notifications Preferences v2
	notif_default_rule:       Prefs_Notif_Rule,
	notif_thread_replies:     bool,
	notif_new_jams:           bool,
	notif_keywords:           string,
	notif_include_preview:    bool,
	notif_mute_sounds:        bool,
	notif_schedule_enabled:   bool,
	notif_schedule_days:      Prefs_Notif_Schedule_Days,
	notif_schedule_start_min: int, // minutes since midnight (0..1410, 30-min steps)
	notif_schedule_end_min:   int, // minutes since midnight (0..1410, 30-min steps)
	read_behavior:            Prefs_Read_Behavior,
	close_to_tray:            bool,
}

User_Preferences :: Preferences

Prefs_State :: struct {
	initialized:             bool,
	open:                    bool,
	tab:                     Prefs_Tab,
	notif_subtab:            Prefs_Notif_Subtab,
	data:                    Preferences,
	persist_disabled:        bool,
	path_override:           string,

	// Stable backing buffer for editable comma-separated notification keywords.
	keywords_buf:            [256]u8,

	// Per-frame formatted string buffers for Preferences modal & mention handles.
	server_info_buf:         [192]u8,
	config_path_buf:         [256]u8,
	prev_t1_buf:             [24]u8,
	prev_t2_buf:             [24]u8,
	prev_t3_buf:             [24]u8,
	prev_msg_auth_buf:       [64]u8,
	prev_msg_time_buf:       [24]u8,
	prev_msg_body_buf:       [128]u8,
	mention_handle_bufs:     [64][64]u8,
	mention_handle_n:        int,

	// #45 Notifications Preferences v2 buffers & test notification tracking.
	notif_sub_sched_buf:     [40]u8,
	sched_start_buf:         [16]u8,
	sched_end_buf:           [16]u8,
	notif_ex_count:          int,
	notif_ex_ch_ids:         [MAX_PREFS_NOTIF_EX_ROWS][96]u8,
	notif_ex_ch_lens:        [MAX_PREFS_NOTIF_EX_ROWS]int,
	notif_ex_lbl_bufs:       [MAX_PREFS_NOTIF_EX_ROWS][128]u8,
	notif_ex_more_buf:       [48]u8,
	test_notif_seq:          u64,
	last_test_notif_buf:     [160]u8,
	last_test_notif_len:     int,
}

default_preferences :: proc() -> Preferences {
	return {
		theme_mode               = .System,
		density                  = .Clean,
		show_fmt_toolbar         = true,
		show_menu_bar            = ODIN_OS == .Darwin,
		name_display             = .Display_Name,
		time_format              = .Hour_12,
		show_image_previews      = true,
		show_link_previews       = true,
		enter_sends_message      = true,
		mute_all_notifs          = false,
		flash_on_mention         = true,
		notif_default_rule       = .All,
		notif_thread_replies     = true,
		notif_new_jams           = true,
		notif_keywords           = "",
		notif_include_preview    = true,
		notif_mute_sounds        = false,
		notif_schedule_enabled   = false,
		notif_schedule_days      = .Every_Day,
		notif_schedule_start_min = 8 * 60,  // 8:00 AM / 08:00
		notif_schedule_end_min   = 18 * 60, // 6:00 PM / 18:00
		read_behavior            = .Immediate,
		close_to_tray            = true,
	}
}

init_preferences :: proc(app: ^Desktop_App) {
	app.prefs.data = default_preferences()
	app.prefs.initialized = true
	app.prefs.open = false
	app.prefs.tab = .Appearance
	app.prefs.notif_subtab = .General
	app.prefs.notif_ex_count = 0
	when ODIN_TEST {
		app.prefs.persist_disabled = true
	}
}

// Safe getters that return sensible defaults even on zero-initialized Desktop_App in tests.
prefs_density :: proc(app: ^Desktop_App) -> Prefs_Density {
	return app.prefs.data.density
}

prefs_name_display :: proc(app: ^Desktop_App) -> Prefs_Name_Display {
	return app.prefs.data.name_display
}

prefs_time_format :: proc(app: ^Desktop_App) -> Prefs_Time_Format {
	return app.prefs.data.time_format
}

prefs_read_behavior :: proc(app: ^Desktop_App) -> Prefs_Read_Behavior {
	return app.prefs.data.read_behavior
}

prefs_mark_read_immediately :: proc(app: ^Desktop_App) -> bool {
	return app.prefs.data.read_behavior == .Immediate
}

prefs_show_fmt_toolbar :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.show_fmt_toolbar
}

prefs_show_image_previews :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.show_image_previews
}

prefs_show_link_previews :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.show_link_previews
}

prefs_enter_sends :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.enter_sends_message
}

prefs_flash_on_mention :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.flash_on_mention
}

prefs_notif_default_rule :: proc(app: ^Desktop_App) -> Prefs_Notif_Rule {
	if !app.prefs.initialized {
		return default_preferences().notif_default_rule
	}
	return app.prefs.data.notif_default_rule
}

prefs_notif_thread_replies :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.notif_thread_replies
}

prefs_notif_new_jams :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.notif_new_jams
}

prefs_notif_include_preview :: proc(app: ^Desktop_App) -> bool {
	return !app.prefs.initialized || app.prefs.data.notif_include_preview
}

prefs_notif_mute_sounds :: proc(app: ^Desktop_App) -> bool {
	return app.prefs.initialized && app.prefs.data.notif_mute_sounds
}

prefs_notif_keywords :: proc(app: ^Desktop_App) -> string {
	if !app.prefs.initialized {
		return ""
	}
	return app.prefs.data.notif_keywords
}

prefs_set_keywords :: proc(app: ^Desktop_App, raw: string) {
	n := min(len(raw), len(app.prefs.keywords_buf))
	if n > 0 {
		copy(app.prefs.keywords_buf[:n], raw[:n])
	}
	app.prefs.data.notif_keywords = string(app.prefs.keywords_buf[:n])
	app.prefs.initialized = true
}

// Formats an actor's name according to the user's Display names vs @handles preference.
format_actor_label_for_prefs :: proc(
	mode: Prefs_Name_Display,
	display_name, handle: string,
	allocator := context.temp_allocator,
) -> string {
	if mode == .Handle {
		if handle != "" {
			return fmt.aprintf("@%s", handle, allocator = allocator)
		}
		return display_name
	}
	if display_name != "" {
		return display_name
	}
	return handle
}

// ============================================================================
// Local Timezone 12h / 24h Formatting
// ============================================================================

// Pure formatter for a (hour, minute) pair into 12-hour ("6:21 AM") or 24-hour ("06:21").
format_clock_hm :: proc(buf: []u8, hour, minute: int, time_fmt: Prefs_Time_Format) -> string {
	h := ((hour % 24) + 24) % 24
	m := clamp(minute, 0, 59)
	if time_fmt == .Hour_24 {
		return fmt.bprintf(buf, "%02d:%02d", h, m)
	}
	ampm := "PM" if h >= 12 else "AM"
	h12 := h % 12
	if h12 == 0 {
		h12 = 12
	}
	return fmt.bprintf(buf, "%d:%02d %s", h12, m, ampm)
}

// Pure formatter for (hour, minute, second) into 12-hour ("2:54:31 PM") or 24-hour ("14:54:31").
format_clock_hms :: proc(buf: []u8, hour, minute, second: int, time_fmt: Prefs_Time_Format) -> string {
	h := ((hour % 24) + 24) % 24
	m := clamp(minute, 0, 59)
	s := clamp(second, 0, 59)
	if time_fmt == .Hour_24 {
		return fmt.bprintf(buf, "%02d:%02d:%02d", h, m, s)
	}
	ampm := "PM" if h >= 12 else "AM"
	h12 := h % 12
	if h12 == 0 {
		h12 = 12
	}
	return fmt.bprintf(buf, "%d:%02d:%02d %s", h12, m, s, ampm)
}

// Converts Unix seconds to local calendar components using POSIX localtime_r on Unix/macOS.
// month is 1..12, day is 1..31, wday is 0=Sun..6=Sat.
local_calendar_from_unix :: proc(ts: i64) -> (year, month, day, wday, hour, minute, second: int, ok: bool) {
	if ts <= 0 {
		return 0, 0, 0, 0, 0, 0, 0, false
	}
	when ODIN_OS != .Windows {
		tt := libc.time_t(ts)
		tm_out: libc.tm
		if localtime_r(&tt, &tm_out) != nil {
			return int(tm_out.tm_year) + 1900,
				int(tm_out.tm_mon) + 1,
				int(tm_out.tm_mday),
				int(tm_out.tm_wday),
				int(tm_out.tm_hour),
				int(tm_out.tm_min),
				int(tm_out.tm_sec),
				true
		}
	} else {
		tt := libc.time_t(ts)
		if tm_ptr := libc.localtime(&tt); tm_ptr != nil {
			return int(tm_ptr.tm_year) + 1900,
				int(tm_ptr.tm_mon) + 1,
				int(tm_ptr.tm_mday),
				int(tm_ptr.tm_wday),
				int(tm_ptr.tm_hour),
				int(tm_ptr.tm_min),
				int(tm_ptr.tm_sec),
				true
		}
	}
	t_utc := time.unix(ts, 0)
	y, mon, d := time.date(t_utc)
	h, m, s := time.clock_from_time(t_utc)
	wd := int(time.weekday(t_utc))
	return y, int(mon), d, wd, h, m, s, true
}

// Converts Unix seconds to local (wday, hour, minute) using POSIX localtime_r on Unix/macOS.
// wday follows POSIX tm_wday: 0=Sun, 1=Mon, ..., 5=Fri, 6=Sat.
local_wday_hm_from_unix :: proc(ts: i64) -> (wday, hour, minute: int, ok: bool) {
	_, _, _, wd, h, m, _, valid := local_calendar_from_unix(ts)
	return wd, h, m, valid
}

current_local_clock :: proc(ts: i64 = 0) -> Local_Clock {
	now_ts := ts if ts > 0 else protocol.now_unix()
	wday, h, m, _ := local_wday_hm_from_unix(now_ts)
	return {unix_ts = now_ts, wday = wday, hour = h, minute = m}
}

// Converts Unix seconds to local (hour, minute) using POSIX localtime_r on Unix/macOS.
local_hm_from_unix :: proc(ts: i64) -> (hour, minute: int, ok: bool) {
	_, h, m, valid := local_wday_hm_from_unix(ts)
	return h, m, valid
}

// ============================================================================
// #45 Notifications Preferences v2: Keywords, Schedule, Exceptions & Decision Engine
// ============================================================================

@(private = "file")
ascii_lower_byte :: proc(b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file")
is_keyword_word_char :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

// Pure case-insensitive, word-boundary-aware CSV keyword matcher (zero allocations).
message_matches_keywords :: proc(body, keywords_csv: string) -> bool {
	if len(body) == 0 || len(keywords_csv) == 0 {
		return false
	}
	p := 0
	for p <= len(keywords_csv) {
		comma := strings.index_byte(keywords_csv[p:], ',')
		tok := keywords_csv[p:] if comma < 0 else keywords_csv[p:p + comma]
		kw := strings.trim_space(tok)
		if len(kw) > 0 && len(kw) <= len(body) {
			need_left := is_keyword_word_char(kw[0])
			need_right := is_keyword_word_char(kw[len(kw) - 1])
			limit := len(body) - len(kw)
			for i := 0; i <= limit; i += 1 {
				matched := true
				for j := 0; j < len(kw); j += 1 {
					if ascii_lower_byte(body[i + j]) != ascii_lower_byte(kw[j]) {
						matched = false
						break
					}
				}
				if !matched {
					continue
				}
				left_ok := !need_left || i == 0 || !is_keyword_word_char(body[i - 1])
				right_ok := !need_right || (i + len(kw)) >= len(body) || !is_keyword_word_char(body[i + len(kw)])
				if left_ok && right_ok {
					return true
				}
			}
		}
		if comma < 0 {
			break
		}
		p += comma + 1
	}
	return false
}

// Pure schedule check using local weekday (0=Sun, 1=Mon..5=Fri, 6=Sat) and local HH:MM.
// Handles both daytime windows (e.g. 08:00..18:00) and overnight wraparound (e.g. 22:00..06:00).
is_within_notification_schedule :: proc(p: User_Preferences, local_wday, local_hour, local_min: int) -> bool {
	if !p.notif_schedule_enabled {
		return true
	}
	if p.notif_schedule_days == .Weekdays {
		if local_wday < 1 || local_wday > 5 {
			return false
		}
	}
	now_min := clamp(local_hour, 0, 23) * 60 + clamp(local_min, 0, 59)
	start := clamp(p.notif_schedule_start_min, 0, 1439)
	end := clamp(p.notif_schedule_end_min, 0, 1439)
	if start == end {
		return true
	}
	if start < end {
		return now_min >= start && now_min < end
	}
	// Overnight wraparound window (e.g. 22:00 .. 06:00)
	return now_min >= start || now_min < end
}

default_channel_notif_level :: proc(rule: Prefs_Notif_Rule) -> string {
	switch rule {
	case .All:              return "all"
	case .Mentions_And_DMs: return "mentions"
	case .Nothing:          return "muted"
	}
	return "mentions"
}

// The level that applies to a channel: its own setting, or the default rule
// when it has none.
effective_channel_notif_level :: proc(app: ^Desktop_App, raw: string) -> string {
	switch raw {
	case "all", "mentions", "muted":
		return raw
	}
	return default_channel_notif_level(prefs_notif_default_rule(app))
}

is_channel_notif_exception :: proc(level: string, rule: Prefs_Notif_Rule) -> bool {
	if level == "" {
		return false
	}
	return level != default_channel_notif_level(rule)
}

channel_notif_level_short_label :: proc(level: string) -> string {
	switch level {
	case "all":      return "All messages"
	case "mentions": return "Mentions only"
	case "muted":    return "Muted"
	}
	return level
}

// Collects all channels that currently have a non-default override in notif_level_by_channel.
collect_channel_notif_exceptions :: proc(
	app: ^Desktop_App,
	allocator := context.temp_allocator,
) -> []Channel_Notif_Exception {
	rule := prefs_notif_default_rule(app)
	out := make([dynamic]Channel_Notif_Exception, 0, 8, allocator)
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	for ch in app.client_state.channels {
		lvl, has := app.client_state.notif_level_by_channel[ch.id]
		if !has || !is_channel_notif_exception(lvl, rule) {
			continue
		}
		append(&out, Channel_Notif_Exception{
			channel_id   = strings.clone(ch.id, allocator),
			channel_name = strings.clone(ch.name, allocator),
			channel_kind = strings.clone(ch.kind, allocator),
			level        = strings.clone(lvl, allocator),
		})
	}
	return out[:]
}

// Resets a single overridden channel back to the server level matching the user's default rule.
reset_channel_notif_exception :: proc(app: ^Desktop_App, channel_id: string) -> bool {
	if channel_id == "" {
		return false
	}
	def_lvl := default_channel_notif_level(prefs_notif_default_rule(app))
	changed := false
	sync.mutex_lock(&app.client_state.mu)
	if cur, has := app.client_state.notif_level_by_channel[channel_id]; has && cur != def_lvl {
		app.client_state.notif_level_by_channel[channel_id] = def_lvl
		changed = true
	}
	sync.mutex_unlock(&app.client_state.mu)
	if !changed {
		return false
	}
	enqueue_job(app, {kind = .Set_Notif_Level, str1 = channel_id, str2 = def_lvl})
	return true
}

// Resets all overridden channels back to default and returns how many were reset.
reset_all_channel_notif_exceptions :: proc(app: ^Desktop_App) -> int {
	exs := collect_channel_notif_exceptions(app, context.temp_allocator)
	count := 0
	for ex in exs {
		if reset_channel_notif_exception(app, ex.channel_id) {
			count += 1
		}
	}
	if count > 0 {
		set_status_banner(app, "Reset %d channel notification %s", count, "override" if count == 1 else "overrides")
	}
	return count
}

// Master desktop notification decision engine.
// Enforces global mute, DND, quiet hours schedule, channel overrides, default rule,
// thread replies toggle, new Syncs toggle, CSV keywords, preview privacy, and flash attention.
should_notify_desktop :: proc(
	app: ^Desktop_App,
	ch_id: string,
	is_dm: bool,
	is_mention: bool,
	is_thread_reply: bool,
	is_jam: bool,
	msg_body: string,
	channel_override: string,
	now_local: Local_Clock,
	author_name := "",
	channel_name := "",
	is_reminder := false,
	allocator := context.temp_allocator,
) -> (
	notify: bool,
	attention: bool,
	preview_text: string,
) {
	p := app.prefs.data if app.prefs.initialized else default_preferences()

	// 1. Global mute always suppresses everything.
	if app.muted_global || p.mute_all_notifs {
		return false, false, ""
	}

	// 2. Reminders bypass DND / quiet hours / channel mute.
	if is_reminder {
		prev := msg_body if p.notif_include_preview else "You have a reminder"
		return true, prefs_flash_on_mention(app), strings.clone(prev, allocator)
	}

	// Snapshot DND and channel name (if not passed) under lock.
	dnd_until: i64 = 0
	ch_lbl := channel_name
	sync.mutex_lock(&app.client_state.mu)
	dnd_until = app.client_state.dnd_until
	if app.client_state.me.dnd_until > dnd_until {
		dnd_until = app.client_state.me.dnd_until
	}
	if ch_lbl == "" && ch_id != "" {
		for ch in app.client_state.channels {
			if ch.id == ch_id {
				ch_lbl = strings.clone(ch.name, allocator)
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	// 3. Do Not Disturb suppresses notifications while active.
	if dnd_until > 0 && dnd_until > now_local.unix_ts {
		return false, false, ""
	}

	// 4. Notification schedule (quiet hours) suppresses outside working window.
	if !is_within_notification_schedule(p, now_local.wday, now_local.hour, now_local.minute) {
		return false, false, ""
	}

	// 5. Per-channel override: "muted" always silences the channel.
	ov := strings.to_lower(strings.trim_space(channel_override), context.temp_allocator)
	if ov == "muted" {
		return false, false, ""
	}

	// 6. Rule matching (Syncs, Thread replies, Channel override, Default rule, Keywords).
	kw_match := !is_jam && message_matches_keywords(msg_body, p.notif_keywords)
	effective_mention := is_mention || kw_match
	triggered := false

	if is_jam {
		if p.notif_new_jams {
			if ov == "all" || (ov == "" && p.notif_default_rule != .Nothing) {
				triggered = true
			}
		}
	} else {
		if effective_mention || is_dm {
			// Mentions, keyword matches, and DMs trigger under All or Mentions_And_DMs (or explicit channel override).
			if ov == "all" || ov == "mentions" {
				triggered = true
			} else if ov == "" && p.notif_default_rule != .Nothing {
				triggered = true
			}
		}
		if !triggered && is_thread_reply && p.notif_thread_replies {
			if ov != "" || p.notif_default_rule != .Nothing {
				triggered = true
			}
		}
		if !triggered {
			if ov == "all" {
				triggered = true
			} else if ov == "" && p.notif_default_rule == .All {
				triggered = true
			}
		}
	}

	if !triggered {
		return false, false, ""
	}

	// 7. Message preview privacy redaction.
	if p.notif_include_preview {
		if is_jam && msg_body == "" {
			preview_text = strings.clone("Started a new Sync", allocator)
		} else {
			preview_text = strings.clone(msg_body, allocator)
		}
	} else {
		if is_jam {
			if ch_lbl != "" {
				preview_text = fmt.aprintf("New Sync started in #%s", ch_lbl, allocator = allocator)
			} else {
				preview_text = strings.clone("New Sync started", allocator)
			}
		} else if is_dm {
			if author_name != "" {
				preview_text = fmt.aprintf("New direct message from %s", author_name, allocator = allocator)
			} else {
				preview_text = strings.clone("New direct message", allocator)
			}
		} else if is_thread_reply {
			if author_name != "" && ch_lbl != "" {
				preview_text = fmt.aprintf("New thread reply from %s in #%s", author_name, ch_lbl, allocator = allocator)
			} else if author_name != "" {
				preview_text = fmt.aprintf("New thread reply from %s", author_name, allocator = allocator)
			} else {
				preview_text = strings.clone("New thread reply", allocator)
			}
		} else {
			if author_name != "" && ch_lbl != "" {
				preview_text = fmt.aprintf("New message from %s in #%s", author_name, ch_lbl, allocator = allocator)
			} else if author_name != "" {
				preview_text = fmt.aprintf("New message from %s", author_name, allocator = allocator)
			} else {
				preview_text = strings.clone("New message", allocator)
			}
		}
	}

	return true, prefs_flash_on_mention(app), preview_text
}

// Immediately posts a test desktop notification honoring the preview privacy toggle.
send_test_notification :: proc(app: ^Desktop_App) -> (title, body: string) {
	title = "Awen"
	if prefs_notif_include_preview(app) {
		body = "Alice in #general: Test notification — your Awen alerts are working!"
	} else {
		body = "New message from Alice in #general"
	}
	app.prefs.test_notif_seq += 1
	n := min(len(body), len(app.prefs.last_test_notif_buf))
	copy(app.prefs.last_test_notif_buf[:n], body[:n])
	app.prefs.last_test_notif_len = n
	nid := fmt.tprintf("awen-test-%d", app.prefs.test_notif_seq)
	_ = sdlhost.post_notification({
		id    = nid,
		title = title,
		body  = body,
	})
	if prefs_flash_on_mention(app) {
		_ = sdlhost.request_attention(.Briefly)
	}
	set_status_banner(app, "Test notification sent")
	return title, body
}

handle_preferences_text_before_commit :: proc(
	app: ^Desktop_App,
	prop: sdlhost.Text_Edit_Proposal,
) -> (
	dec: sdlhost.Text_Edit_Decision,
	handled: bool,
) {
	if prop.field_id == ID_PREFS_NOTIF_KEYWORDS_FLD && prop.source == .Return {
		prefs_set_keywords(app, prop.current_text)
		_ = save_preferences_to_disk(app)
		return {kind = .Refuse}, true
	}
	return {}, false
}

handle_preferences_text_commit :: proc(app: ^Desktop_App, id: dagda.Object_Id, new_text: string) -> bool {
	if id == ID_PREFS_NOTIF_KEYWORDS_FLD {
		prefs_set_keywords(app, new_text)
		_ = save_preferences_to_disk(app)
		return true
	}
	return false
}

// Formats a Unix timestamp in local timezone honoring 12-hour vs 24-hour preference.
format_unix_local_time :: proc(buf: []u8, ts: i64, time_fmt: Prefs_Time_Format) -> string {
	h, m, ok := local_hm_from_unix(ts)
	if !ok {
		return ""
	}
	return format_clock_hm(buf, h, m, time_fmt)
}

// Formats a Slack-style detailed timestamp tooltip in local timezone with seconds:
// "Today at 2:54:31 PM", "Yesterday at 2:54:31 PM", "Dec 14 at 2:54:31 PM", or "Dec 14, 2025 at 2:54:31 PM".
format_unix_local_detailed_time :: proc(buf: []u8, ts, now_ts: i64, time_fmt: Prefs_Time_Format) -> string {
	y, mon, d, _, h, m, s, ok := local_calendar_from_unix(ts)
	if !ok {
		return ""
	}
	ny, nmon, nd, _, _, _, _, now_ok := local_calendar_from_unix(now_ts if now_ts > 0 else protocol.now_unix())
	yy, ymon, yd, _, _, _, _, yest_ok := local_calendar_from_unix((now_ts if now_ts > 0 else protocol.now_unix()) - 86400)

	hms_buf: [16]u8
	hms := format_clock_hms(hms_buf[:], h, m, s, time_fmt)
	if now_ok && y == ny && mon == nmon && d == nd {
		return fmt.bprintf(buf, "Today at %s", hms)
	}
	if yest_ok && y == yy && mon == ymon && d == yd {
		return fmt.bprintf(buf, "Yesterday at %s", hms)
	}
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	m_str := MONTHS[mon - 1] if (mon >= 1 && mon <= 12) else ""
	if now_ok && y == ny {
		return fmt.bprintf(buf, "%s %d at %s", m_str, d, hms)
	}
	return fmt.bprintf(buf, "%s %d, %d at %s", m_str, d, y, hms)
}

// ============================================================================
// Compact Message Density Helpers (shared by vlist_measure_row & build_canvas)
// ============================================================================

COMPACT_TIME_COL_12H :: f32(58)
COMPACT_TIME_COL_24H :: f32(40)

compact_time_col_width :: proc(time_fmt: Prefs_Time_Format) -> f32 {
	return COMPACT_TIME_COL_24H if time_fmt == .Hour_24 else COMPACT_TIME_COL_12H
}

compact_row_geometry :: proc(
	author: string,
	row_w: f32,
	time_fmt: Prefs_Time_Format,
	is_own: bool,
) -> (
	time_w: f32,
	author_x: f32,
	author_w: f32,
	body_x: f32,
	body_w: f32,
) {
	_ = is_own
	time_w = compact_time_col_width(time_fmt)
	author_x = 20 + time_w + 8
	// Hover Pill floats on hover, so Compact rows use full width with a clean 24pt right margin.
	right_pad: f32 = 24
	max_author_w := clamp(math.floor((row_w - author_x - right_pad) * 0.28), 48, 148)
	raw_aw := math.ceil(sdlhost.measure_text(author, 13).width * 1.10) + 6
	author_w = clamp(raw_aw, 36, max_author_w)
	body_x = author_x + author_w + 8
	body_w = max(row_w - body_x - right_pad, 120)
	return
}

// Expands @handle mentions to @Display Name when Display_Name mode is active,
// so wrapped height measurement matches the rendered rich text accurately.
@(private = "file")
expand_mentions_for_measure :: proc(app: ^Desktop_App, text: string, allocator := context.temp_allocator) -> string {
	if prefs_name_display(app) != .Display_Name || strings.index_byte(text, '@') < 0 {
		return text
	}
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	if len(app.client_state.actors) == 0 {
		return text
	}
	b := strings.builder_make(0, len(text) + 32, allocator)
	m := len(text)
	p := 0
	for p < m {
		if text[p] == '@' && (p == 0 || text[p - 1] == ' ' || text[p - 1] == '\n' || text[p - 1] == '(') {
			j := p + 1
			for j < m && is_ident_char(text[j]) {
				j += 1
			}
			for j > p + 1 && (text[j - 1] == '.' || text[j - 1] == '-') {
				j -= 1
			}
			if j > p + 1 {
				hdl := text[p + 1:j]
				disp := ""
				for a in app.client_state.actors {
					if strings.equal_fold(a.handle, hdl) && a.display_name != "" {
						disp = a.display_name
						break
					}
				}
				if disp != "" {
					strings.write_byte(&b, '@')
					strings.write_string(&b, disp)
					p = j
					continue
				}
			}
		}
		strings.write_byte(&b, text[p])
		p += 1
	}
	return strings.to_string(b)
}

// Measures single-line / wrapped message body height at 13pt for Compact density mode.
measure_compact_body_height :: proc(app: ^Desktop_App, raw: string, body_w: f32) -> f32 {
	cap_len := max(len(raw) * 2 + 64, 128)
	buf := make([]u8, cap_len, context.temp_allocator)
	parsed := parse_block_markdown(raw, {}, buf, nil, record_spans = false)
	plain := expand_mentions_for_measure(app, parsed.text, context.temp_allocator)
	hard_lines := count_display_lines(plain)
	// Account for bold/mention/code runs wrapping slightly earlier than regular weight.
	eff_w := max(body_w * 0.93, 80)

	m, ok := sdlhost.measure_text_metrics(plain, 13, max_width = eff_w)
	if !ok {
		chars_per_line := max(int(eff_w / 7.4), 12)
		est_lines := 0
		p := 0
		for p <= len(plain) {
			nl := strings.index_byte(plain[p:], '\n')
			seg := plain[p:] if nl < 0 else plain[p:p + nl]
			est_lines += max((len(seg) + chars_per_line - 1) / chars_per_line, 1)
			if nl < 0 { break }
			p += nl + 1
		}
		est_lines = max(est_lines, hard_lines, 1)
		return f32(est_lines) * 20.5 + 2
	}

	vis_lines := max(m.line_count, hard_lines, 1)
	vis_h := max(math.ceil(m.size.height) + 6, f32(vis_lines) * 20.5 + 3)
	if parsed.has_code_block {
		if mc, ok_c := sdlhost.measure_text_metrics(plain, 12, max_width = eff_w, font_family = "monospace"); ok_c {
			c_lines := max(mc.line_count, hard_lines, 1)
			vis_h = max(vis_h, max(math.ceil(mc.size.height) + 8, f32(c_lines) * 20.5 + 4))
		}
	}
	return vis_h
}

// ============================================================================
// Persistence (preferences.json)
// ============================================================================

@(private = "file")
Preferences_Disk_File :: struct {
	version:                  int    `json:"version"`,
	theme_mode:               string `json:"theme_mode"`,
	density:                  string `json:"density"`,
	show_fmt_toolbar:         bool   `json:"show_fmt_toolbar"`,
	show_menu_bar:            bool   `json:"show_menu_bar"`,
	name_display:             string `json:"name_display"`,
	time_format:              string `json:"time_format"`,
	show_image_previews:      bool   `json:"show_image_previews"`,
	show_link_previews:       bool   `json:"show_link_previews"`,
	enter_sends_message:      bool   `json:"enter_sends_message"`,
	mute_all_notifs:          bool   `json:"mute_all_notifs"`,
	flash_on_mention:         bool   `json:"flash_on_mention"`,
	// #45 Notifications Preferences v2
	notif_default_rule:       string `json:"notif_default_rule"`,
	notif_thread_replies:     bool   `json:"notif_thread_replies"`,
	notif_new_jams:           bool   `json:"notif_new_jams"`,
	notif_keywords:           string `json:"notif_keywords"`,
	notif_include_preview:    bool   `json:"notif_include_preview"`,
	notif_mute_sounds:        bool   `json:"notif_mute_sounds"`,
	notif_schedule_enabled:   bool   `json:"notif_schedule_enabled"`,
	notif_schedule_days:      string `json:"notif_schedule_days"`,
	notif_schedule_start_min: int    `json:"notif_schedule_start_min"`,
	notif_schedule_end_min:   int    `json:"notif_schedule_end_min"`,
	read_behavior:            string `json:"read_behavior"`,
	close_to_tray:            bool   `json:"close_to_tray"`,
}

default_preferences_file_path :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Darwin {
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, "Library", "Application Support", "Awen", "preferences.json"}, allocator)
			return p
		}
	} else when ODIN_OS == .Windows {
		if appdata, ok := os.lookup_env("APPDATA", context.temp_allocator); ok && appdata != "" {
			p, _ := filepath.join({appdata, "Awen", "preferences.json"}, allocator)
			return p
		}
	} else {
		if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && xdg != "" {
			p, _ := filepath.join({xdg, "awen", "preferences.json"}, allocator)
			return p
		}
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, ".config", "awen", "preferences.json"}, allocator)
			return p
		}
	}
	return ""
}

resolve_preferences_path :: proc(app: ^Desktop_App, allocator := context.temp_allocator) -> string {
	if app.prefs.path_override != "" {
		return strings.clone(app.prefs.path_override, allocator)
	}
	if app.prefs.persist_disabled {
		return ""
	}
	return default_preferences_file_path(allocator)
}

@(private = "file")
prefs_to_disk :: proc(p: Preferences) -> Preferences_Disk_File {
	theme_s := "system"
	switch p.theme_mode {
	case .System: theme_s = "system"
	case .Dark:   theme_s = "dark"
	case .Light:  theme_s = "light"
	}
	dens_s := "compact" if p.density == .Compact else "clean"
	name_s := "handle" if p.name_display == .Handle else "display_name"
	time_s := "24h" if p.time_format == .Hour_24 else "12h"
	read_s := "manual_esc" if p.read_behavior == .Manual_Esc else "immediate"
	rule_s := "mentions_dms"
	switch p.notif_default_rule {
	case .All:              rule_s = "all"
	case .Mentions_And_DMs: rule_s = "mentions_dms"
	case .Nothing:          rule_s = "nothing"
	}
	days_s := "weekdays" if p.notif_schedule_days == .Weekdays else "every_day"
	return {
		version                  = 2,
		theme_mode               = theme_s,
		density                  = dens_s,
		show_fmt_toolbar         = p.show_fmt_toolbar,
		show_menu_bar            = p.show_menu_bar,
		name_display             = name_s,
		time_format              = time_s,
		show_image_previews      = p.show_image_previews,
		show_link_previews       = p.show_link_previews,
		enter_sends_message      = p.enter_sends_message,
		mute_all_notifs          = p.mute_all_notifs,
		flash_on_mention         = p.flash_on_mention,
		notif_default_rule       = rule_s,
		notif_thread_replies     = p.notif_thread_replies,
		notif_new_jams           = p.notif_new_jams,
		notif_keywords           = p.notif_keywords,
		notif_include_preview    = p.notif_include_preview,
		notif_mute_sounds        = p.notif_mute_sounds,
		notif_schedule_enabled   = p.notif_schedule_enabled,
		notif_schedule_days      = days_s,
		notif_schedule_start_min = clamp(p.notif_schedule_start_min, 0, 1439),
		notif_schedule_end_min   = clamp(p.notif_schedule_end_min, 0, 1439),
		read_behavior            = read_s,
		close_to_tray            = p.close_to_tray,
	}
}

@(private = "file")
prefs_from_disk :: proc(d: Preferences_Disk_File, keywords_buf: []u8) -> Preferences {
	p := default_preferences()
	switch strings.to_lower(strings.trim_space(d.theme_mode), context.temp_allocator) {
	case "dark":   p.theme_mode = .Dark
	case "light":  p.theme_mode = .Light
	case "system": p.theme_mode = .System
	}
	switch strings.to_lower(strings.trim_space(d.density), context.temp_allocator) {
	case "compact": p.density = .Compact
	case "clean":   p.density = .Clean
	}
	switch strings.to_lower(strings.trim_space(d.name_display), context.temp_allocator) {
	case "handle":       p.name_display = .Handle
	case "display_name": p.name_display = .Display_Name
	}
	switch strings.to_lower(strings.trim_space(d.time_format), context.temp_allocator) {
	case "24h": p.time_format = .Hour_24
	case "12h": p.time_format = .Hour_12
	}
	switch strings.to_lower(strings.trim_space(d.read_behavior), context.temp_allocator) {
	case "manual_esc": p.read_behavior = .Manual_Esc
	case "immediate":  p.read_behavior = .Immediate
	}
	switch strings.to_lower(strings.trim_space(d.notif_default_rule), context.temp_allocator) {
	case "all":          p.notif_default_rule = .All
	case "mentions_dms": p.notif_default_rule = .Mentions_And_DMs
	case "nothing":      p.notif_default_rule = .Nothing
	}
	switch strings.to_lower(strings.trim_space(d.notif_schedule_days), context.temp_allocator) {
	case "weekdays":  p.notif_schedule_days = .Weekdays
	case "every_day": p.notif_schedule_days = .Every_Day
	}
	p.show_fmt_toolbar = d.show_fmt_toolbar
	p.show_menu_bar = d.show_menu_bar
	p.show_image_previews = d.show_image_previews
	p.show_link_previews = d.show_link_previews
	p.enter_sends_message = d.enter_sends_message
	p.mute_all_notifs = d.mute_all_notifs
	p.flash_on_mention = d.flash_on_mention
	p.notif_thread_replies = d.notif_thread_replies
	p.notif_new_jams = d.notif_new_jams
	kw_n := min(len(d.notif_keywords), len(keywords_buf))
	if kw_n > 0 {
		copy(keywords_buf[:kw_n], d.notif_keywords[:kw_n])
	}
	p.notif_keywords = string(keywords_buf[:kw_n])
	p.notif_include_preview = d.notif_include_preview
	p.notif_mute_sounds = d.notif_mute_sounds
	p.notif_schedule_enabled = d.notif_schedule_enabled
	p.notif_schedule_start_min = clamp(d.notif_schedule_start_min, 0, 1439)
	p.notif_schedule_end_min = clamp(d.notif_schedule_end_min, 0, 1439)
	p.close_to_tray = d.close_to_tray
	return p
}

save_preferences_to_disk :: proc(app: ^Desktop_App) -> bool {
	path := resolve_preferences_path(app, context.temp_allocator)
	if path == "" {
		return false
	}
	dir := filepath.dir(path)
	if dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	doc := prefs_to_disk(app.prefs.data)
	payload, merr := json.marshal(doc, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return false
	}
	return os.write_entire_file(path, payload) == nil
}

load_preferences_from_disk :: proc(app: ^Desktop_App) -> bool {
	if !app.prefs.initialized {
		init_preferences(app)
	}
	path := resolve_preferences_path(app, context.temp_allocator)
	if path == "" || !os.exists(path) {
		return false
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 {
		return false
	}
	// Seed defaults before unmarshal so partial/older JSON keeps defaults for missing keys.
	doc := prefs_to_disk(default_preferences())
	if uerr := json.unmarshal(data, &doc, allocator = context.temp_allocator); uerr != nil {
		return false
	}
	app.prefs.data = prefs_from_disk(doc, app.prefs.keywords_buf[:])
	return true
}

// Applies current Preferences values live to Desktop_App state (theme, menu bar, mute, tray).
apply_preferences_to_app :: proc(app: ^Desktop_App, skip_theme := false, skip_tray := false) {
	if !app.prefs.initialized {
		init_preferences(app)
	}
	p := app.prefs.data
	if !skip_theme {
		switch p.theme_mode {
		case .Dark:
			app.theme_forced = true
			apply_scheme(app, .Dark)
		case .Light:
			app.theme_forced = true
			apply_scheme(app, .Light)
		case .System:
			app.theme_forced = false
			ap := sdlhost.system_appearance()
			apply_scheme(app, ap.color_scheme == .Light ? .Light : .Dark)
		}
	}
	if !sdlhost.menu_bar_is_native() {
		app.menus_hidden = !p.show_menu_bar
	}
	app.muted_global = p.mute_all_notifs
	if !skip_tray {
		app.close_to_tray = p.close_to_tray
		app.tray.close_to_tray = app.close_to_tray
	}
}

// ============================================================================
// Modal State Controls & Mark Current Channel Read (Esc)
// ============================================================================

open_preferences_modal :: proc(app: ^Desktop_App, tab := Prefs_Tab.Appearance) {
	if !app.prefs.initialized {
		init_preferences(app)
	}
	// Keep live app toggles synced into preferences when opening.
	app.prefs.data.mute_all_notifs = app.muted_global
	app.prefs.data.close_to_tray = app.close_to_tray
	if !sdlhost.menu_bar_is_native() {
		app.prefs.data.show_menu_bar = !app.menus_hidden
	}
	app.prefs.open = true
	app.prefs.tab = tab
	// Dismiss any open popovers so modal sits cleanly on top.
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.ch_det.notif_menu_open = false
}

close_preferences_modal :: proc(app: ^Desktop_App) {
	app.prefs.open = false
}

toggle_preferences_modal :: proc(app: ^Desktop_App) {
	if app.prefs.open {
		close_preferences_modal(app)
	} else {
		open_preferences_modal(app, app.prefs.tab)
	}
}

reset_preferences_to_defaults :: proc(app: ^Desktop_App) {
	app.prefs.data = default_preferences()
	app.prefs.keywords_buf = {}
	app.prefs.data.notif_keywords = ""
	app.prefs.initialized = true
	apply_preferences_to_app(app)
	sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
	_ = save_preferences_to_disk(app)
	set_status_banner(app, "Preferences reset to defaults")
}

// Marks only the currently active channel as read (triggered by Esc when not editing/in modal).
mark_active_channel_read :: proc(app: ^Desktop_App) -> bool {
	if !app.signed_in {
		return false
	}
	cid := ""
	seq: i64 = 0
	had_unread := false

	sync.mutex_lock(&app.client_state.mu)
	active_id := app.client_state.active_channel_id
	if active_id != "" {
		cnt := app.client_state.unread_by_channel[active_id]
		has_div := active_id in app.client_state.channel_unread_divider_seq
		for &ch in app.client_state.channels {
			if ch.id == active_id {
				if cnt > 0 || ch.unread_count > 0 || has_div {
					had_unread = true
					seq = latest_seq_for_channel_locked(&app.client_state, ch)
				}
				ch.unread_count = 0
				break
			}
		}
		if had_unread {
			cid = strings.clone(active_id, context.temp_allocator)
			delete_key(&app.client_state.unread_by_channel, active_id)
			delete_key(&app.client_state.channel_unread_divider_seq, active_id)
			sync.atomic_add(&app.client_state.version, 1)
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if !had_unread || cid == "" {
		return false
	}
	app.unread_below = 0
	payload := fmt.tprintf("%s=%d", cid, seq)
	set_status_banner(app, "Marked channel read")
	enqueue_job(app, {kind = .Mark_All_Read, str1 = payload})
	return true
}

// Inserts a newline in the composer when "Enter sends message" is disabled.
insert_composer_newline :: proc(app: ^Desktop_App) -> bool {
	if !app.signed_in {
		return false
	}
	n := len(app.composer_text)
	lo := clamp(min(app.composer_anchor, app.composer_caret), 0, n)
	hi := clamp(max(app.composer_anchor, app.composer_caret), 0, n)
	next := strings.concatenate({app.composer_text[:lo], "\n", app.composer_text[hi:]}, context.temp_allocator)
	clen := min(len(next), len(app.composer_buf))
	copy(app.composer_buf[:clen], next[:clen])
	app.composer_text = string(app.composer_buf[:clen])
	pos := min(lo + 1, clen)
	app.composer_anchor = pos
	app.composer_caret = pos
	app.composer_dismiss = -1
	_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, pos, pos)
	return true
}

// Inserts a newline in the thread reply composer when "Enter sends message" is disabled.
insert_thread_newline :: proc(app: ^Desktop_App) -> bool {
	if !app.signed_in {
		return false
	}
	next := strings.concatenate({app.thread_text, "\n"}, context.temp_allocator)
	clen := min(len(next), len(app.thread_buf))
	copy(app.thread_buf[:clen], next[:clen])
	app.thread_text = string(app.thread_buf[:clen])
	_ = sdlhost.request_text_selection(ID_THREAD_FIELD, clen, clen)
	return true
}

// ============================================================================
// Click Handler (all ID_PREFS_* controls)
// ============================================================================

handle_preferences_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id < ID_PREFS_MENU_ITEM || id > dagda.Object_Id(4_499) {
		return false
	}

	switch id {
	// Triggers
	case ID_PREFS_MENU_ITEM, ID_PREFS_STATUS_BTN, ID_PREFS_ME_GEAR_BTN:
		open_preferences_modal(app, app.prefs.tab)
		return true

	// Backdrop & close
	case ID_PREFS_CLOSE, ID_PREFS_SCRIM_TOP, ID_PREFS_SCRIM_BOTTOM, ID_PREFS_SCRIM_LEFT, ID_PREFS_SCRIM_RIGHT:
		close_preferences_modal(app)
		return true

	// Category rail tabs
	case ID_PREFS_TAB_APPEARANCE:
		app.prefs.tab = .Appearance
		return true
	case ID_PREFS_TAB_MESSAGES:
		app.prefs.tab = .Messages
		return true
	case ID_PREFS_TAB_NOTIFS:
		app.prefs.tab = .Notifications
		return true
	case ID_PREFS_TAB_READ:
		app.prefs.tab = .Mark_As_Read
		return true
	case ID_PREFS_TAB_ADVANCED:
		app.prefs.tab = .Advanced
		return true

	// Tab 1: Appearance
	case ID_PREFS_THEME_SYSTEM:
		app.prefs.data.theme_mode = .System
		apply_preferences_to_app(app)
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_THEME_DARK:
		app.prefs.data.theme_mode = .Dark
		apply_preferences_to_app(app)
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_THEME_LIGHT:
		app.prefs.data.theme_mode = .Light
		apply_preferences_to_app(app)
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_DENSITY_CLEAN:
		if app.prefs.data.density != .Clean {
			app.prefs.data.density = .Clean
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_DENSITY_COMPACT:
		if app.prefs.data.density != .Compact {
			app.prefs.data.density = .Compact
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_FMT_TOGGLE:
		app.prefs.data.show_fmt_toolbar = !prefs_show_fmt_toolbar(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_MENU_TOGGLE:
		if !sdlhost.menu_bar_is_native() {
			app.prefs.data.show_menu_bar = !app.prefs.data.show_menu_bar
			app.menus_hidden = !app.prefs.data.show_menu_bar
			_ = save_preferences_to_disk(app)
		}
		return true

	// Tab 2: Messages & Media
	case ID_PREFS_NAME_DISPLAY:
		if app.prefs.data.name_display != .Display_Name {
			app.prefs.data.name_display = .Display_Name
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_NAME_HANDLE:
		if app.prefs.data.name_display != .Handle {
			app.prefs.data.name_display = .Handle
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_TIME_12H:
		if app.prefs.data.time_format != .Hour_12 {
			app.prefs.data.time_format = .Hour_12
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_TIME_24H:
		if app.prefs.data.time_format != .Hour_24 {
			app.prefs.data.time_format = .Hour_24
			sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
			_ = save_preferences_to_disk(app)
		}
		return true
	case ID_PREFS_IMG_TOGGLE:
		app.prefs.data.show_image_previews = !prefs_show_image_previews(app)
		app.prefs.initialized = true
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_UNFURL_TOGGLE:
		app.prefs.data.show_link_previews = !prefs_show_link_previews(app)
		app.prefs.initialized = true
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_ENTER_TOGGLE:
		app.prefs.data.enter_sends_message = !prefs_enter_sends(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true

	// Tab 3: Notifications (#45 Notifications Preferences v2)
	case ID_PREFS_NOTIF_SUB_GENERAL:
		app.prefs.notif_subtab = .General
		return true
	case ID_PREFS_NOTIF_SUB_SCHEDULE:
		app.prefs.notif_subtab = .Schedule
		return true
	case ID_PREFS_NOTIF_RULE_ALL:
		app.prefs.data.notif_default_rule = .All
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_RULE_MENTIONS:
		app.prefs.data.notif_default_rule = .Mentions_And_DMs
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_RULE_NOTHING:
		app.prefs.data.notif_default_rule = .Nothing
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_THREAD_TOGGLE:
		app.prefs.data.notif_thread_replies = !prefs_notif_thread_replies(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_JAM_TOGGLE:
		app.prefs.data.notif_new_jams = !prefs_notif_new_jams(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_PREV_TOGGLE:
		app.prefs.data.notif_include_preview = !prefs_notif_include_preview(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SOUND_TOGGLE:
		app.prefs.data.notif_mute_sounds = !prefs_notif_mute_sounds(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_TEST_BTN:
		_, _ = send_test_notification(app)
		return true
	case ID_PREFS_MUTE_TOGGLE:
		app.prefs.data.mute_all_notifs = !app.prefs.data.mute_all_notifs
		app.muted_global = app.prefs.data.mute_all_notifs
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_FLASH_TOGGLE:
		app.prefs.data.flash_on_mention = !prefs_flash_on_mention(app)
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_TOGGLE:
		app.prefs.data.notif_schedule_enabled = !app.prefs.data.notif_schedule_enabled
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_EVERYDAY:
		app.prefs.data.notif_schedule_days = .Every_Day
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_WEEKDAYS:
		app.prefs.data.notif_schedule_days = .Weekdays
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_START_DEC:
		app.prefs.data.notif_schedule_start_min = ((app.prefs.data.notif_schedule_start_min - 30) % 1440 + 1440) % 1440
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_START_INC:
		app.prefs.data.notif_schedule_start_min = (app.prefs.data.notif_schedule_start_min + 30) % 1440
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_END_DEC:
		app.prefs.data.notif_schedule_end_min = ((app.prefs.data.notif_schedule_end_min - 30) % 1440 + 1440) % 1440
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_SCHED_END_INC:
		app.prefs.data.notif_schedule_end_min = (app.prefs.data.notif_schedule_end_min + 30) % 1440
		app.prefs.initialized = true
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_NOTIF_EX_RESET_ALL:
		_ = reset_all_channel_notif_exceptions(app)
		return true
	case ID_PREFS_OPEN_STATUS_BTN:
		close_preferences_modal(app)
		open_status_panel(app)
		return true

	// Tab 4: Mark as Read
	case ID_PREFS_READ_IMMEDIATE:
		app.prefs.data.read_behavior = .Immediate
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_READ_MANUAL:
		app.prefs.data.read_behavior = .Manual_Esc
		_ = save_preferences_to_disk(app)
		return true

	// Tab 5: Advanced
	case ID_PREFS_TRAY_TOGGLE:
		app.prefs.data.close_to_tray = !app.prefs.data.close_to_tray
		app.close_to_tray = app.prefs.data.close_to_tray
		app.tray.close_to_tray = app.close_to_tray
		_ = save_preferences_to_disk(app)
		return true
	case ID_PREFS_RESET_BTN:
		reset_preferences_to_defaults(app)
		return true
	case ID_PREFS_SIGNOUT_BTN:
		close_preferences_modal(app)
		app.editing_msg_id = ""
		app.editing_channel_id = ""
		enqueue_job(app, {kind = .Sign_Out})
		return true
	}

	// #45 Per-channel exception single-row reset buttons (ID_PREFS_NOTIF_EX_RESET_BASE .. +MAX-1).
	if id >= ID_PREFS_NOTIF_EX_RESET_BASE && id < ID_PREFS_NOTIF_EX_RESET_BASE + dagda.Object_Id(MAX_PREFS_NOTIF_EX_ROWS) {
		idx := int(id - ID_PREFS_NOTIF_EX_RESET_BASE)
		if idx >= 0 && idx < app.prefs.notif_ex_count {
			cid := string(app.prefs.notif_ex_ch_ids[idx][:app.prefs.notif_ex_ch_lens[idx]])
			if reset_channel_notif_exception(app, cid) {
				set_status_banner(app, "Channel notification override reset")
			}
			return true
		}
	}

	return false
}

// ============================================================================
// Modal UI Rendering (700x520 centered Slack-style 2-column card)
// ============================================================================

@(private = "file")
prefs_seg_style :: proc(t: Awen_Theme, active: bool) -> dagda.Button_Style {
	if active {
		return {
			fill          = t.accent_soft,
			hover         = t.bg_active,
			border        = t.accent,
			text          = t.text_primary,
			corner_radius = 8,
			font_size     = 13,
			align         = .Center,
		}
	}
	return {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 8,
		font_size     = 13,
		align         = .Center,
	}
}

@(private = "file")
prefs_toggle_pill_style :: proc(t: Awen_Theme, on: bool, warn_when_on := false) -> dagda.Button_Style {
	if on {
		fill := t.danger if warn_when_on else t.accent
		hover := t.danger if warn_when_on else t.accent_hover
		return {
			fill          = fill,
			hover         = hover,
			border        = fill,
			text          = {255, 255, 255, 255},
			corner_radius = 13,
			font_size     = 11,
			align         = .Center,
		}
	}
	return {
		fill          = t.bg_card,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_muted,
		corner_radius = 13,
		font_size     = 11,
		align         = .Center,
	}
}

// Emits a single-line toggle setting row: background .Rectangle, left .Label,
// and strictly non-overlapping right-aligned ON/OFF .Button (never .Label over .Button).
@(private = "file")
emit_prefs_toggle_row :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	bg_id, lbl_id, btn_id: dagda.Object_Id,
	role_prefix, title: string,
	x, y, w: f32,
	on: bool,
	disabled := false,
	disabled_label := "Native",
	warn_when_on := false,
) -> f32 {
	t := app.theme
	row_h: f32 = 40
	btn_w: f32 = 58
	btn_h: f32 = 26
	btn_x := x + w - btn_w - 10
	lbl_w := max(btn_x - (x + 12) - 8, 120)

	add_rect(app, c, bg_id, fmt.tprintf("%s.bg", role_prefix), {x, y, w, row_h}, t.bg_surface, t.border_subtle, 1, 9)
	add_label(app, c, lbl_id, fmt.tprintf("%s.label", role_prefix), title, {x + 12, y + 9, lbl_w, 22}, {
		box = .None, color = disabled ? t.text_muted : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	btn_txt := disabled_label if disabled else ("ON" if on else "OFF")
	btn_style := prefs_toggle_pill_style(t, !disabled && on, warn_when_on = warn_when_on)
	if disabled {
		add_el(app, c, {info = {id = btn_id, role = fmt.tprintf("%s.toggle", role_prefix)}, kind = .Button, text = btn_txt, bounds = {btn_x, y + 7, btn_w, btn_h}, disabled = true})
		if c.bs_n < MAX_BUTTON_STYLES {
			app.button_styles[c.bs_n] = {id = btn_id, style = btn_style}
			c.bs_n += 1
		}
	} else {
		add_button(app, c, btn_id, fmt.tprintf("%s.toggle", role_prefix), btn_txt, {btn_x, y + 7, btn_w, btn_h}, btn_style)
	}
	return y + row_h + 8
}

// Emits a two-line toggle setting row (title + subtitle) with right-aligned ON/OFF .Button.
@(private = "file")
emit_prefs_toggle_row_sub :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	bg_id, lbl_id, sub_id, btn_id: dagda.Object_Id,
	role_prefix, title, subtitle: string,
	x, y, w: f32,
	on: bool,
	warn_when_on := false,
) -> f32 {
	t := app.theme
	row_h: f32 = 52
	btn_w: f32 = 58
	btn_h: f32 = 26
	btn_x := x + w - btn_w - 12
	lbl_w := max(btn_x - (x + 12) - 8, 120)

	add_rect(app, c, bg_id, fmt.tprintf("%s.bg", role_prefix), {x, y, w, row_h}, t.bg_surface, t.border_subtle, 1, 9)
	add_label(app, c, lbl_id, fmt.tprintf("%s.label", role_prefix), title, {x + 12, y + 7, lbl_w, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, sub_id, fmt.tprintf("%s.sub", role_prefix), subtitle, {x + 12, y + 27, lbl_w, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	btn_txt := "ON" if on else "OFF"
	add_button(app, c, btn_id, fmt.tprintf("%s.toggle", role_prefix), btn_txt, {btn_x, y + 13, btn_w, btn_h}, prefs_toggle_pill_style(t, on, warn_when_on = warn_when_on))
	return y + row_h + 10
}

build_preferences_modal :: proc(app: ^Desktop_App, c: ^Builder_Cursor, win: dagda.Size, top_y: f32) {
	if !app.prefs.open {
		return
	}
	if !app.prefs.initialized {
		init_preferences(app)
	}
	t := app.theme
	p := app.prefs.data

	avail_h := max(win.height - top_y, 320)
	modal_w := min(f32(700), max(win.width - 40, 560))
	modal_h := min(f32(520), max(avail_h - 32, 420))
	mx := math.floor((win.width - modal_w) / 2)
	my := math.floor(top_y + max((avail_h - modal_h) / 2, 16))

	// 1. Full-window translucent backdrop scrim (.Rectangle) + 4 non-overlapping
	//    click-to-dismiss .Button hit strips strictly outside the modal card.
	//    No .Label ever sits over any backdrop .Button, and clicks inside the card
	//    are cleanly blocked by ID_PREFS_CARD (.Rectangle) without closing the modal.
	scrim_col := dagda.Color{0, 0, 0, 145} if t.is_dark else dagda.Color{15, 23, 42, 92}
	add_rect(app, c, ID_PREFS_SCRIM, "prefs.scrim", {0, top_y, win.width, avail_h}, scrim_col)

	clear_btn := dagda.Button_Style{
		fill          = {0, 0, 0, 0},
		hover         = {0, 0, 0, 0},
		border        = {0, 0, 0, 0},
		text          = {0, 0, 0, 0},
		corner_radius = 0,
		font_size     = 1,
	}
	if my > top_y {
		add_button(app, c, ID_PREFS_SCRIM_TOP, "prefs.backdrop_top", "", {0, top_y, win.width, my - top_y}, clear_btn)
	}
	bot_y := my + modal_h
	if win.height > bot_y {
		add_button(app, c, ID_PREFS_SCRIM_BOTTOM, "prefs.backdrop_bottom", "", {0, bot_y, win.width, win.height - bot_y}, clear_btn)
	}
	if mx > 0 {
		add_button(app, c, ID_PREFS_SCRIM_LEFT, "prefs.backdrop_left", "", {0, my, mx, modal_h}, clear_btn)
	}
	right_x := mx + modal_w
	if win.width > right_x {
		add_button(app, c, ID_PREFS_SCRIM_RIGHT, "prefs.backdrop_right", "", {right_x, my, win.width - right_x, modal_h}, clear_btn)
	}

	// 2. Elevated centered modal card (700x520, corner_radius = 14, border + shadow).
	card_shadow := dagda.Shadow{
		offset = {0, 16},
		blur   = 36,
		spread = 0,
		color  = t.is_dark ? dagda.Color{0, 0, 0, 160} : dagda.Color{15, 23, 42, 46},
	}
	add_rect(app, c, ID_PREFS_CARD, "prefs.card", {mx, my, modal_w, modal_h}, t.bg_card, t.border, 1, 14, card_shadow)

	// 3. Header (54pt tall)
	hdr_h: f32 = 54
	add_label(app, c, ID_PREFS_TITLE, "prefs.title", "Preferences", {mx + 22, my + 12, 220, 30}, {
		box = .None, color = t.text_primary, font_size = 17, align = .Left, valign = .Middle, inset = 0,
	})
	kbd_hint := "⌘," when ODIN_OS == .Darwin else "Ctrl+,"
	add_label(app, c, ID_PREFS_SHORTCUT_HINT, "prefs.shortcut_hint", kbd_hint, {mx + modal_w - 116, my + 17, 62, 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Right, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_PREFS_CLOSE, "prefs.close", "×", {mx + modal_w - 44, my + 13, 28, 28}, {
		fill          = t.bg_card,
		hover         = t.bg_hover,
		border        = t.bg_card,
		text          = t.text_secondary,
		corner_radius = 7,
		font_size     = 17,
		align         = .Center,
	})
	add_rect(app, c, ID_PREFS_HDR_DIV, "prefs.header_div", {mx + 1, my + hdr_h - 1, modal_w - 2, 1}, t.border)

	// 4. Left Category Rail (176pt wide) + vertical divider
	rail_w: f32 = 176
	body_y := my + hdr_h
	body_h := modal_h - hdr_h
	add_rect(app, c, ID_PREFS_RAIL_DIV, "prefs.rail_div", {mx + rail_w, body_y, 1, body_h - 1}, t.border)

	Tab_Def :: struct {
		id:    dagda.Object_Id,
		role:  string,
		label: string,
		tab:   Prefs_Tab,
	}
	tabs := [5]Tab_Def{
		{ID_PREFS_TAB_APPEARANCE, "prefs.tab_appearance", "Appearance",       .Appearance},
		{ID_PREFS_TAB_MESSAGES,   "prefs.tab_messages",   "Messages & Media", .Messages},
		{ID_PREFS_TAB_NOTIFS,     "prefs.tab_notifs",     "Notifications",    .Notifications},
		{ID_PREFS_TAB_READ,       "prefs.tab_read",       "Mark as Read",     .Mark_As_Read},
		{ID_PREFS_TAB_ADVANCED,   "prefs.tab_advanced",   "Advanced",         .Advanced},
	}
	ty := body_y + 14
	for td in tabs {
		active := app.prefs.tab == td.tab
		add_button(app, c, td.id, td.role, td.label, {mx + 12, ty, rail_w - 24, 34}, {
			fill          = active ? t.accent_soft : t.bg_card,
			hover         = active ? t.accent_soft : t.bg_hover,
			border        = active ? t.accent : t.bg_card,
			text          = active ? t.text_primary : t.text_secondary,
			corner_radius = 8,
			font_size     = 13,
			align         = .Left,
			inset         = 12,
		})
		ty += 38
	}

	// 5. Right Content Pane
	cx := mx + rail_w + 24
	cw := modal_w - rail_w - 48
	cy := body_y + 18

	switch app.prefs.tab {
	case .Appearance:
		build_prefs_tab_appearance(app, c, cx, cy, cw, p)
	case .Messages:
		build_prefs_tab_messages(app, c, cx, cy, cw, p)
	case .Notifications:
		build_prefs_tab_notifications(app, c, cx, cy, cw, p)
	case .Mark_As_Read:
		build_prefs_tab_mark_as_read(app, c, cx, cy, cw, p)
	case .Advanced:
		build_prefs_tab_advanced(app, c, cx, cy, cw, p)
	}
}

@(private = "file")
build_prefs_tab_appearance :: proc(app: ^Desktop_App, c: ^Builder_Cursor, cx, start_y, cw: f32, p: Preferences) {
	t := app.theme
	cy := start_y

	// Color Mode: System | Dark | Light
	add_label(app, c, ID_PREFS_APP_THEME_HDR, "prefs.theme_hdr", "COLOR MODE", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	w3 := math.floor((cw - 16) / 3)
	w3_last := cw - w3 * 2 - 16
	add_button(app, c, ID_PREFS_THEME_SYSTEM, "prefs.theme_system", "System", {cx, cy, w3, 34}, prefs_seg_style(t, p.theme_mode == .System))
	add_button(app, c, ID_PREFS_THEME_DARK,   "prefs.theme_dark",   "Dark",   {cx + w3 + 8, cy, w3, 34}, prefs_seg_style(t, p.theme_mode == .Dark))
	add_button(app, c, ID_PREFS_THEME_LIGHT,  "prefs.theme_light",  "Light",  {cx + (w3 + 8) * 2, cy, w3_last, 34}, prefs_seg_style(t, p.theme_mode == .Light))
	cy += 48

	// Message Density: Clean | Compact
	add_label(app, c, ID_PREFS_APP_DENSITY_HDR, "prefs.density_hdr", "MESSAGE DENSITY", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	w2 := math.floor((cw - 10) / 2)
	w2_r := cw - w2 - 10
	add_button(app, c, ID_PREFS_DENSITY_CLEAN,   "prefs.density_clean",   "Clean (Avatars)", {cx, cy, w2, 34}, prefs_seg_style(t, p.density == .Clean))
	add_button(app, c, ID_PREFS_DENSITY_COMPACT, "prefs.density_compact", "Compact (Single-line)", {cx + w2 + 10, cy, w2_r, 34}, prefs_seg_style(t, p.density == .Compact))
	cy += 44

	// Live Mini Preview Card
	prev_h: f32 = 122
	add_rect(app, c, ID_PREFS_APP_PREV_CARD, "prefs.density_preview_card", {cx, cy, cw, prev_h}, t.bg_main, t.border, 1, 10)
	prev_hdr := "LIVE PREVIEW · COMPACT" if p.density == .Compact else "LIVE PREVIEW · CLEAN"
	add_label(app, c, ID_PREFS_APP_PREV_HDR, "prefs.density_preview_hdr", prev_hdr, {cx + 12, cy + 7, cw - 24, 16}, {
		box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
	})

	t1 := format_clock_hm(app.prefs.prev_t1_buf[:], 6, 21, p.time_format)
	t2 := format_clock_hm(app.prefs.prev_t2_buf[:], 6, 22, p.time_format)
	t3 := format_clock_hm(app.prefs.prev_t3_buf[:], 6, 23, p.time_format)
	a1 := "@robert" if p.name_display == .Handle else "Robert"
	a2 := "@maya" if p.name_display == .Handle else "Maya"
	a3 := "@alex" if p.name_display == .Handle else "Alex"

	if p.density == .Compact {
		tw := compact_time_col_width(p.time_format)
		ax := cx + 12 + tw + 8
		aw: f32 = 62
		bx := ax + aw + 6
		bw := max(cx + cw - 12 - bx, 120)
		py := cy + 30
		add_label(app, c, ID_PREFS_APP_PREV_L1A, "prefs.prev_c1_t", t1, {cx + 12, py, tw, 22}, {box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L1B, "prefs.prev_c1_a", a1, {ax, py, aw, 22}, {box = .None, color = t.accent_hover, font_size = 12, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L1C, "prefs.prev_c1_b", "Feeling great! Shipping v0.18 today.", {bx, py, bw, 22}, {box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
		py += 26
		add_label(app, c, ID_PREFS_APP_PREV_L2A, "prefs.prev_c2_t", t2, {cx + 12, py, tw, 22}, {box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L2B, "prefs.prev_c2_a", a2, {ax, py, aw, 22}, {box = .None, color = t.online_green, font_size = 12, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L2C, "prefs.prev_c2_b", "Looks super crisp in compact mode.", {bx, py, bw, 22}, {box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
		py += 26
		add_label(app, c, ID_PREFS_APP_PREV_L3A, "prefs.prev_c3_t", t3, {cx + 12, py, tw, 22}, {box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L3B, "prefs.prev_c3_a", a3, {ax, py, aw, 22}, {box = .None, color = t.amber_star, font_size = 12, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L3C, "prefs.prev_c3_b", "More conversation visible at a glance!", {bx, py, bw, 22}, {box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	} else {
		// Clean 2-message airy preview with circular avatars
		py := cy + 28
		a1_w := math.ceil(sdlhost.measure_text(a1, 13).width) + 10
		add_rect(app, c, ID_PREFS_APP_PREV_AV1, "prefs.prev_av1", {cx + 12, py + 4, 28, 28}, avatar_color_for_name("Robert"), radius = 14)
		add_label(app, c, ID_PREFS_APP_PREV_AV1_TXT, "prefs.prev_av1_t", "R", {cx + 12, py + 3, 28, 28}, {box = .None, color = {255, 255, 255, 255}, font_size = 12, align = .Center, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L1A, "prefs.prev_m1_a", a1, {cx + 48, py, a1_w, 18}, {box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L1B, "prefs.prev_m1_t", t1, {cx + 48 + a1_w + 4, py + 1, 84, 17}, {box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L1C, "prefs.prev_m1_b", "Feeling great! Shipping v0.18 today.", {cx + 48, py + 19, cw - 60, 18}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})

		py += 44
		a2_w := math.ceil(sdlhost.measure_text(a2, 13).width) + 10
		add_rect(app, c, ID_PREFS_APP_PREV_AV2, "prefs.prev_av2", {cx + 12, py + 4, 28, 28}, avatar_color_for_name("Maya"), radius = 14)
		add_label(app, c, ID_PREFS_APP_PREV_AV2_TXT, "prefs.prev_av2_t", "M", {cx + 12, py + 3, 28, 28}, {box = .None, color = {255, 255, 255, 255}, font_size = 12, align = .Center, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L2A, "prefs.prev_m2_a", a2, {cx + 48, py, a2_w, 18}, {box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L2B, "prefs.prev_m2_t", t2, {cx + 48 + a2_w + 4, py + 1, 84, 17}, {box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_PREFS_APP_PREV_L2C, "prefs.prev_m2_b", "Looks super crisp with airy avatars!", {cx + 48, py + 19, cw - 60, 18}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	}
	cy += prev_h + 16

	// Chrome Toggles
	add_label(app, c, ID_PREFS_APP_CHROME_HDR, "prefs.chrome_hdr", "CHROME", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	cy = emit_prefs_toggle_row(
		app, c,
		ID_PREFS_FMT_ROW_BG, ID_PREFS_FMT_ROW_LBL, ID_PREFS_FMT_TOGGLE,
		"prefs.fmt_toolbar", "Show composer formatting toolbar",
		cx, cy, cw, p.show_fmt_toolbar,
	)
	_ = emit_prefs_toggle_row(
		app, c,
		ID_PREFS_MENU_ROW_BG, ID_PREFS_MENU_ROW_LBL, ID_PREFS_MENU_TOGGLE,
		"prefs.menu_bar", "Show window menu bar",
		cx, cy, cw, p.show_menu_bar,
		disabled = sdlhost.menu_bar_is_native(),
		disabled_label = "macOS",
	)
}

@(private = "file")
build_prefs_tab_messages :: proc(app: ^Desktop_App, c: ^Builder_Cursor, cx, start_y, cw: f32, p: Preferences) {
	t := app.theme
	cy := start_y

	// Author & Mention Names
	add_label(app, c, ID_PREFS_MSG_NAME_HDR, "prefs.name_hdr", "AUTHOR & MENTION NAMES", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	w2 := math.floor((cw - 10) / 2)
	w2_r := cw - w2 - 10
	add_button(app, c, ID_PREFS_NAME_DISPLAY, "prefs.name_display", "Display names", {cx, cy, w2, 34}, prefs_seg_style(t, p.name_display == .Display_Name))
	add_button(app, c, ID_PREFS_NAME_HANDLE,  "prefs.name_handle",  "@handles",      {cx + w2 + 10, cy, w2_r, 34}, prefs_seg_style(t, p.name_display == .Handle))
	cy += 46

	// Time Format
	add_label(app, c, ID_PREFS_MSG_TIME_HDR, "prefs.time_hdr", "TIME FORMAT (LOCAL TIMEZONE)", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	add_button(app, c, ID_PREFS_TIME_12H, "prefs.time_12h", "12-hour (6:21 AM)", {cx, cy, w2, 34}, prefs_seg_style(t, p.time_format == .Hour_12))
	add_button(app, c, ID_PREFS_TIME_24H, "prefs.time_24h", "24-hour (06:21)",   {cx + w2 + 10, cy, w2_r, 34}, prefs_seg_style(t, p.time_format == .Hour_24))
	cy += 44

	// Live Mini Preview Card
	prev_h: f32 = 72
	add_rect(app, c, ID_PREFS_MSG_PREV_CARD, "prefs.msg_preview_card", {cx, cy, cw, prev_h}, t.bg_main, t.border, 1, 10)
	add_label(app, c, ID_PREFS_MSG_PREV_HDR, "prefs.msg_preview_hdr", "LIVE PREVIEW", {cx + 12, cy + 6, cw - 24, 15}, {
		box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
	})
	auth_txt := fmt.bprintf(app.prefs.prev_msg_auth_buf[:], "%s", "@robert" if p.name_display == .Handle else "Robert")
	time_txt := format_clock_hm(app.prefs.prev_msg_time_buf[:], 6, 21, p.time_format)
	body_txt := fmt.bprintf(
		app.prefs.prev_msg_body_buf[:],
		"Hey %s, ready to review the launch checklist?",
		"@maya" if p.name_display == .Handle else "@Maya Chen",
	)
	add_rect(app, c, ID_PREFS_MSG_PREV_AV, "prefs.msg_prev_av", {cx + 12, cy + 28, 30, 30}, avatar_color_for_name("Robert"), radius = 15)
	add_label(app, c, ID_PREFS_MSG_PREV_AV_TXT, "prefs.msg_prev_av_t", "R", {cx + 12, cy + 27, 30, 30}, {
		box = .None, color = {255, 255, 255, 255}, font_size = 12, align = .Center, valign = .Middle, inset = 0,
	})
	auth_w := math.ceil(sdlhost.measure_text(auth_txt, 13).width) + 12
	add_label(app, c, ID_PREFS_MSG_PREV_AUTH, "prefs.msg_prev_auth", auth_txt, {cx + 50, cy + 24, auth_w, 18}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_MSG_PREV_TIME, "prefs.msg_prev_time", time_txt, {cx + 50 + auth_w + 4, cy + 25, 90, 17}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_MSG_PREV_BODY, "prefs.msg_prev_body", body_txt, {cx + 50, cy + 43, cw - 62, 20}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	cy += prev_h + 14

	// Media & Sending toggles
	add_label(app, c, ID_PREFS_MSG_MEDIA_HDR, "prefs.media_hdr", "MEDIA & SENDING", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	cy = emit_prefs_toggle_row(
		app, c,
		ID_PREFS_IMG_ROW_BG, ID_PREFS_IMG_ROW_LBL, ID_PREFS_IMG_TOGGLE,
		"prefs.img_previews", "Show inline image previews",
		cx, cy, cw, p.show_image_previews,
	)
	cy = emit_prefs_toggle_row(
		app, c,
		ID_PREFS_UNFURL_ROW_BG, ID_PREFS_UNFURL_ROW_LBL, ID_PREFS_UNFURL_TOGGLE,
		"prefs.link_previews", "Show link previews (unfurls)",
		cx, cy, cw, p.show_link_previews,
	)
	send_lbl := "Enter sends message (Off: ⌘Enter sends)" when ODIN_OS == .Darwin else "Enter sends message (Off: Ctrl+Enter sends)"
	_ = emit_prefs_toggle_row(
		app, c,
		ID_PREFS_ENTER_ROW_BG, ID_PREFS_ENTER_ROW_LBL, ID_PREFS_ENTER_TOGGLE,
		"prefs.enter_sends", send_lbl,
		cx, cy, cw, p.enter_sends_message,
	)
}

// Emits a compact 34pt toggle row (for dense multi-control layouts like Notifications v2).
// Strictly non-overlapping: background .Rectangle, left .Label, right ON/OFF .Button.
@(private = "file")
emit_prefs_toggle_row_compact :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	bg_id, lbl_id, btn_id: dagda.Object_Id,
	role_prefix, title: string,
	x, y, w: f32,
	on: bool,
	row_h: f32 = 34,
	warn_when_on := false,
) -> f32 {
	t := app.theme
	btn_w: f32 = 52
	btn_h: f32 = 24
	btn_x := x + w - btn_w - 10
	lbl_w := max(btn_x - (x + 12) - 6, 80)
	btn_y := y + math.floor((row_h - btn_h) / 2)

	add_rect(app, c, bg_id, fmt.tprintf("%s.bg", role_prefix), {x, y, w, row_h}, t.bg_surface, t.border_subtle, 1, 8)
	add_label(app, c, lbl_id, fmt.tprintf("%s.label", role_prefix), title, {x + 12, y + 6, lbl_w, row_h - 12}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	btn_txt := "ON" if on else "OFF"
	add_button(app, c, btn_id, fmt.tprintf("%s.toggle", role_prefix), btn_txt, {btn_x, btn_y, btn_w, btn_h}, prefs_toggle_pill_style(t, on, warn_when_on = warn_when_on))
	return y + row_h + 6
}

@(private = "file")
prefs_stepper_btn_style :: proc(t: Awen_Theme) -> dagda.Button_Style {
	return {
		fill          = t.bg_card,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_primary,
		corner_radius = 6,
		font_size     = 14,
		align         = .Center,
	}
}

@(private = "file")
build_prefs_tab_notifications :: proc(app: ^Desktop_App, c: ^Builder_Cursor, cx, start_y, cw: f32, p: Preferences) {
	t := app.theme
	cy := start_y

	// Collect current per-channel exceptions once so both the sub-tab badge and list stay synced.
	exs := collect_channel_notif_exceptions(app, context.temp_allocator)
	app.prefs.notif_ex_count = 0

	// 2-pill sub-tab strip: General & Keywords | Schedule & Exceptions (N)
	sub_w := math.floor((cw - 8) / 2)
	sub_w_r := cw - sub_w - 8
	sched_tab_lbl := "Schedule & Exceptions"
	if len(exs) > 0 {
		sched_tab_lbl = fmt.bprintf(app.prefs.notif_sub_sched_buf[:], "Schedule & Exceptions (%d)", len(exs))
	}
	add_button(app, c, ID_PREFS_NOTIF_SUB_GENERAL,  "prefs.notif_sub_general",  "General & Keywords", {cx, cy, sub_w, 30}, prefs_seg_style(t, app.prefs.notif_subtab == .General))
	add_button(app, c, ID_PREFS_NOTIF_SUB_SCHEDULE, "prefs.notif_sub_schedule", sched_tab_lbl,        {cx + sub_w + 8, cy, sub_w_r, 30}, prefs_seg_style(t, app.prefs.notif_subtab == .Schedule))
	cy += 42

	if app.prefs.notif_subtab == .General {
		// 1. Default Notification Rule (3-way radio + Thread replies + New Syncs)
		add_label(app, c, ID_PREFS_NOTIF_HDR, "prefs.notif_hdr", "DEFAULT NOTIFICATION RULE", {cx, cy, cw, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += 20

		w3 := math.floor((cw - 16) / 3)
		w3_last := cw - w3 * 2 - 16
		add_button(app, c, ID_PREFS_NOTIF_RULE_ALL,      "prefs.notif_rule_all",      "All new messages", {cx, cy, w3, 32}, prefs_seg_style(t, p.notif_default_rule == .All))
		add_button(app, c, ID_PREFS_NOTIF_RULE_MENTIONS, "prefs.notif_rule_mentions", "Mentions & DMs",   {cx + w3 + 8, cy, w3, 32}, prefs_seg_style(t, p.notif_default_rule == .Mentions_And_DMs))
		add_button(app, c, ID_PREFS_NOTIF_RULE_NOTHING,  "prefs.notif_rule_nothing",  "Nothing",          {cx + (w3 + 8) * 2, cy, w3_last, 32}, prefs_seg_style(t, p.notif_default_rule == .Nothing))
		cy += 40

		cy = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_NOTIF_THREAD_BG, ID_PREFS_NOTIF_THREAD_LBL, ID_PREFS_NOTIF_THREAD_TOGGLE,
			"prefs.notif_threads", "Thread replies (threads you participate in)",
			cx, cy, cw, p.notif_thread_replies,
		)
		cy = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_NOTIF_JAM_BG, ID_PREFS_NOTIF_JAM_LBL, ID_PREFS_NOTIF_JAM_TOGGLE,
			"prefs.notif_jams", "New Syncs (when a Sync starts in a channel)",
			cx, cy, cw, p.notif_new_jams,
		)
		cy += 4

		// 2. Channel Keywords (CSV, case-insensitive)
		add_label(app, c, ID_PREFS_NOTIF_KW_HDR, "prefs.notif_kw_hdr", "CHANNEL KEYWORDS", {cx, cy, cw, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += 20
		add_el(app, c, {
			info   = {id = ID_PREFS_NOTIF_KEYWORDS_FLD, role = "prefs.notif_keywords_input"},
			kind   = .Label,
			text   = p.notif_keywords,
			bounds = {cx, cy, cw, 34},
		})
		cy += 37
		add_label(app, c, ID_PREFS_NOTIF_KW_HINT, "prefs.notif_kw_hint", "Comma-separated, case-insensitive — triggers alerts just like an @mention", {cx, cy, cw, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += 24

		// 3. Privacy, Sounds, Attention, Mute & Test Notification
		add_label(app, c, ID_PREFS_NOTIF_DELIV_HDR, "prefs.notif_deliv_hdr", "PRIVACY, SOUNDS & DELIVERY", {cx, cy, cw, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += 20

		cy = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_NOTIF_PREV_BG, ID_PREFS_NOTIF_PREV_LBL, ID_PREFS_NOTIF_PREV_TOGGLE,
			"prefs.notif_preview", "Include message preview in notifications",
			cx, cy, cw, p.notif_include_preview,
		)

		w2 := math.floor((cw - 8) / 2)
		w2_r := cw - w2 - 8
		_ = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_NOTIF_SOUND_BG, ID_PREFS_NOTIF_SOUND_LBL, ID_PREFS_NOTIF_SOUND_TOGGLE,
			"prefs.notif_sound", "Mute notification sounds",
			cx, cy, w2, p.notif_mute_sounds,
		)
		_ = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_FLASH_ROW_BG, ID_PREFS_FLASH_ROW_LBL, ID_PREFS_FLASH_TOGGLE,
			"prefs.flash_mention", "Flash / bounce on alerts",
			cx + w2 + 8, cy, w2_r, p.flash_on_mention,
		)
		cy += 42

		test_w: f32 = 192
		mute_w := cw - test_w - 8
		_ = emit_prefs_toggle_row_compact(
			app, c,
			ID_PREFS_MUTE_ROW_BG, ID_PREFS_MUTE_ROW_LBL, ID_PREFS_MUTE_TOGGLE,
			"prefs.mute_all", "Mute all desktop alerts",
			cx, cy, mute_w, p.mute_all_notifs, row_h = 36, warn_when_on = true,
		)
		add_button(app, c, ID_PREFS_NOTIF_TEST_BTN, "prefs.notif_test_btn", "Send Test Notification", {cx + mute_w + 8, cy, test_w, 36}, {
			fill          = t.accent_soft,
			hover         = t.bg_active,
			border        = t.accent,
			text          = t.text_primary,
			corner_radius = 8,
			font_size     = 13,
			align         = .Center,
		})
		return
	}

	// Sub-tab 2: Schedule & Channel Exceptions
	// 1. Notification Schedule (Quiet / Working Hours)
	add_label(app, c, ID_PREFS_NOTIF_SCHED_HDR, "prefs.notif_sched_hdr", "NOTIFICATION SCHEDULE (QUIET HOURS)", {cx, cy, cw, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 20

	cy = emit_prefs_toggle_row_compact(
		app, c,
		ID_PREFS_NOTIF_SCHED_BG, ID_PREFS_NOTIF_SCHED_LBL, ID_PREFS_NOTIF_SCHED_TOGGLE,
		"prefs.notif_sched", "Notification schedule (quiet hours)",
		cx, cy, cw, p.notif_schedule_enabled,
	)

	if p.notif_schedule_enabled {
		card_h: f32 = 82
		add_rect(app, c, ID_PREFS_NOTIF_SCHED_CARD, "prefs.notif_sched_card", {cx, cy, cw, card_h}, t.bg_surface, t.border_subtle, 1, 10)

		row1_y := cy + 10
		add_label(app, c, ID_PREFS_NOTIF_SCHED_DAYS_LBL, "prefs.notif_sched_days_lbl", "Days", {cx + 12, row1_y, 46, 26}, {
			box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		add_button(app, c, ID_PREFS_NOTIF_SCHED_EVERYDAY, "prefs.notif_sched_everyday", "Every day",          {cx + 62, row1_y, 104, 26}, prefs_seg_style(t, p.notif_schedule_days == .Every_Day))
		add_button(app, c, ID_PREFS_NOTIF_SCHED_WEEKDAYS, "prefs.notif_sched_weekdays", "Weekdays (Mon–Fri)", {cx + 174, row1_y, 156, 26}, prefs_seg_style(t, p.notif_schedule_days == .Weekdays))

		row2_y := cy + 45
		start_txt := format_clock_hm(app.prefs.sched_start_buf[:], p.notif_schedule_start_min / 60, p.notif_schedule_start_min % 60, p.time_format)
		end_txt := format_clock_hm(app.prefs.sched_end_buf[:], p.notif_schedule_end_min / 60, p.notif_schedule_end_min % 60, p.time_format)

		add_label(app, c, ID_PREFS_NOTIF_SCHED_HOURS_LBL, "prefs.notif_sched_hours_lbl", "Allow", {cx + 12, row2_y, 46, 26}, {
			box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		step_style := prefs_stepper_btn_style(t)
		add_button(app, c, ID_PREFS_NOTIF_SCHED_START_DEC, "prefs.notif_sched_start_dec", "−", {cx + 62, row2_y, 26, 26}, step_style)
		add_label(app, c, ID_PREFS_NOTIF_SCHED_START_VAL, "prefs.notif_sched_start_val", start_txt, {cx + 92, row2_y, 76, 26}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Center, valign = .Middle, inset = 0,
		})
		add_button(app, c, ID_PREFS_NOTIF_SCHED_START_INC, "prefs.notif_sched_start_inc", "+", {cx + 172, row2_y, 26, 26}, step_style)

		add_label(app, c, ID_PREFS_NOTIF_SCHED_TO_LBL, "prefs.notif_sched_to_lbl", "to", {cx + 202, row2_y, 24, 26}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Center, valign = .Middle, inset = 0,
		})

		add_button(app, c, ID_PREFS_NOTIF_SCHED_END_DEC, "prefs.notif_sched_end_dec", "−", {cx + 230, row2_y, 26, 26}, step_style)
		add_label(app, c, ID_PREFS_NOTIF_SCHED_END_VAL, "prefs.notif_sched_end_val", end_txt, {cx + 260, row2_y, 76, 26}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Center, valign = .Middle, inset = 0,
		})
		add_button(app, c, ID_PREFS_NOTIF_SCHED_END_INC, "prefs.notif_sched_end_inc", "+", {cx + 340, row2_y, 26, 26}, step_style)

		cy += card_h + 12
	} else {
		add_label(app, c, ID_PREFS_NOTIF_SCHED_HINT, "prefs.notif_sched_hint", "Notifications are delivered any time outside Do Not Disturb.", {cx + 2, cy, cw - 4, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += 26
	}

	// 2. Channel Exceptions List + Reset All
	reset_all_w: f32 = 84
	ex_hdr_w := cw - reset_all_w - 8 if len(exs) > 0 else cw
	add_label(app, c, ID_PREFS_NOTIF_EX_HDR, "prefs.notif_ex_hdr", "CHANNEL EXCEPTIONS", {cx, cy + 3, ex_hdr_w, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	if len(exs) > 0 {
		add_button(app, c, ID_PREFS_NOTIF_EX_RESET_ALL, "prefs.notif_ex_reset_all", "Reset All", {cx + cw - reset_all_w, cy, reset_all_w, 24}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.danger,
			corner_radius = 6,
			font_size     = 11,
			align         = .Center,
		})
	}
	cy += 28

	dnd_y := start_y + 368
	if len(exs) == 0 {
		add_rect(app, c, ID_PREFS_NOTIF_EX_EMPTY_CARD, "prefs.notif_ex_empty_card", {cx, cy, cw, 38}, t.bg_surface, t.border_subtle, 1, 8)
		add_label(app, c, ID_PREFS_NOTIF_EX_EMPTY_LBL, "prefs.notif_ex_empty_lbl", "No per-channel overrides set.", {cx + 12, cy + 9, cw - 24, 20}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
	} else {
		max_rows := 3 if p.notif_schedule_enabled else 5
		max_rows = min(max_rows, MAX_PREFS_NOTIF_EX_ROWS)
		shown := min(len(exs), max_rows)
		ry := cy
		for i := 0; i < shown; i += 1 {
			if ry + 32 > dnd_y - 20 {
				shown = i
				break
			}
			ex := exs[i]
			cid_n := min(len(ex.channel_id), len(app.prefs.notif_ex_ch_ids[i]))
			copy(app.prefs.notif_ex_ch_ids[i][:cid_n], ex.channel_id[:cid_n])
			app.prefs.notif_ex_ch_lens[i] = cid_n
			app.prefs.notif_ex_count = i + 1

			prefix := "" if (ex.channel_kind == "dm" || ex.channel_kind == "group_dm") else "#"
			row_lbl := fmt.bprintf(
				app.prefs.notif_ex_lbl_bufs[i][:],
				"%s%s · %s",
				prefix,
				truncate_preview(ex.channel_name, 34),
				channel_notif_level_short_label(ex.level),
			)
			add_rect(app, c, ID_PREFS_NOTIF_EX_BG_BASE + dagda.Object_Id(i), "prefs.notif_ex_row_bg", {cx, ry, cw, 32}, t.bg_surface, t.border_subtle, 1, 8)
			add_label(app, c, ID_PREFS_NOTIF_EX_LBL_BASE + dagda.Object_Id(i), "prefs.notif_ex_row_lbl", row_lbl, {cx + 12, ry + 5, cw - 54, 22}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			add_button(app, c, ID_PREFS_NOTIF_EX_RESET_BASE + dagda.Object_Id(i), "prefs.notif_ex_row_reset", "×", {cx + cw - 32, ry + 4, 24, 24}, {
				fill          = t.bg_card,
				hover         = t.bg_hover,
				border        = t.border,
				text          = t.text_secondary,
				corner_radius = 6,
				font_size     = 14,
				align         = .Center,
			})
			ry += 36
		}
		if len(exs) > shown {
			more_txt := fmt.bprintf(app.prefs.notif_ex_more_buf[:], "+ %d more channel overrides", len(exs) - shown)
			add_label(app, c, ID_PREFS_NOTIF_EX_MORE_LBL, "prefs.notif_ex_more", more_txt, {cx + 4, ry, cw - 8, 16}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}
	}

	// 3. Status & Do Not Disturb Quick Bar (anchored cleanly above modal bottom)
	dnd_btn_w: f32 = 174
	dnd_txt_w := cw - dnd_btn_w - 32
	add_rect(app, c, ID_PREFS_DND_CARD, "prefs.dnd_card", {cx, dnd_y, cw, 54}, t.bg_surface, t.border_subtle, 1, 10)
	add_label(app, c, ID_PREFS_DND_HDR, "prefs.dnd_hdr", "STATUS & DO NOT DISTURB", {cx + 12, dnd_y + 8, dnd_txt_w, 16}, {
		box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_DND_DESC, "prefs.dnd_desc", "Pause alerts for 30m, 1h, 2h, or until tomorrow.", {cx + 12, dnd_y + 26, dnd_txt_w, 18}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_PREFS_OPEN_STATUS_BTN, "prefs.open_status", "Status & DND…", {cx + cw - dnd_btn_w - 10, dnd_y + 11, dnd_btn_w, 32}, {
		fill          = t.accent_soft,
		hover         = t.bg_active,
		border        = t.accent,
		text          = t.text_primary,
		corner_radius = 8,
		font_size     = 13,
		align         = .Center,
	})
}

@(private = "file")
build_prefs_tab_mark_as_read :: proc(app: ^Desktop_App, c: ^Builder_Cursor, cx, start_y, cw: f32, p: Preferences) {
	t := app.theme
	cy := start_y

	add_label(app, c, ID_PREFS_READ_HDR, "prefs.read_hdr", "WHEN VIEWING A CHANNEL", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 24

	imm := p.read_behavior == .Immediate
	imm_lbl := "●  Mark read immediately — Clear unreads on channel open" if imm else "○  Mark read immediately — Clear unreads on channel open"
	man_lbl := "●  Leave unread until Esc — Keep unread until you press Esc" if !imm else "○  Leave unread until Esc — Keep unread until you press Esc"

	add_button(app, c, ID_PREFS_READ_IMMEDIATE, "prefs.read_immediate", imm_lbl, {cx, cy, cw, 44}, {
		fill          = imm ? t.accent_soft : t.bg_surface,
		hover         = imm ? t.bg_active : t.bg_hover,
		border        = imm ? t.accent : t.border,
		text          = imm ? t.text_primary : t.text_secondary,
		corner_radius = 9,
		font_size     = 13,
		align         = .Left,
		inset         = 14,
	})
	cy += 52

	add_button(app, c, ID_PREFS_READ_MANUAL, "prefs.read_manual", man_lbl, {cx, cy, cw, 44}, {
		fill          = !imm ? t.accent_soft : t.bg_surface,
		hover         = !imm ? t.bg_active : t.bg_hover,
		border        = !imm ? t.accent : t.border,
		text          = !imm ? t.text_primary : t.text_secondary,
		corner_radius = 9,
		font_size     = 13,
		align         = .Left,
		inset         = 14,
	})
	cy += 64

	// Shortcuts reference box
	add_label(app, c, ID_PREFS_SHORTCUTS_HDR, "prefs.shortcuts_hdr", "READ & NAVIGATION SHORTCUTS", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 24

	Shortcut_Row :: struct {
		key:  string,
		desc: string,
	}
	all_sc_key := "⌘/" when ODIN_OS == .Darwin else "Ctrl+/"
	rows := [4]Shortcut_Row{
		{"Esc",           "Mark current channel as read"},
		{"Shift+Esc",     "Mark all channels as read"},
		{"Alt+Shift+↑/↓", "Jump to previous / next unread channel"},
		{all_sc_key,      "Show all keyboard shortcuts"},
	}
	card_h := f32(len(rows)) * 38 + 20
	add_rect(app, c, ID_PREFS_SHORTCUTS_CARD, "prefs.shortcuts_card", {cx, cy, cw, card_h}, t.bg_surface, t.border, 1, 10)

	ry := cy + 12
	key_w: f32 = 122
	for sr, i in rows {
		add_rect(app, c, ID_PREFS_SC_KEY_BASE + dagda.Object_Id(i), "prefs.sc_key_bg", {cx + 14, ry + 3, key_w, 26}, t.bg_card, t.border, 1, 6)
		add_label(app, c, ID_PREFS_SC_KEY_TXT_BASE + dagda.Object_Id(i), "prefs.sc_key_txt", sr.key, {cx + 14, ry + 3, key_w, 26}, {
			box = .None, color = t.text_primary, font_size = 11, align = .Center, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_PREFS_SC_DESC_BASE + dagda.Object_Id(i), "prefs.sc_desc", sr.desc, {cx + 14 + key_w + 14, ry + 5, cw - key_w - 42, 22}, {
			box = .None, color = t.text_secondary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
		})
		ry += 38
	}
}

@(private = "file")
build_prefs_tab_advanced :: proc(app: ^Desktop_App, c: ^Builder_Cursor, cx, start_y, cw: f32, p: Preferences) {
	t := app.theme
	cy := start_y

	add_label(app, c, ID_PREFS_ADV_TRAY_HDR, "prefs.tray_hdr", "SYSTEM TRAY", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22
	cy = emit_prefs_toggle_row_sub(
		app, c,
		ID_PREFS_TRAY_ROW_BG, ID_PREFS_TRAY_ROW_LBL, ID_PREFS_TRAY_ROW_SUB, ID_PREFS_TRAY_TOGGLE,
		"prefs.close_tray", "Close window to system tray",
		"Keep Awen running quietly in the background when you close the window",
		cx, cy, cw, p.close_to_tray,
	)
	cy += 10

	// Server & Config Info Card
	add_label(app, c, ID_PREFS_ADV_INFO_HDR, "prefs.info_hdr", "CONNECTION & STORAGE", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22

	info_h: f32 = 104
	add_rect(app, c, ID_PREFS_INFO_CARD, "prefs.info_card", {cx, cy, cw, info_h}, t.bg_surface, t.border, 1, 10)
	srv_str := app.server_url if app.server_url != "" else "Not connected"
	srv_disp := fmt.bprintf(app.prefs.server_info_buf[:], "%s", truncate_preview(srv_str, 58))
	cfg_raw := default_preferences_file_path(context.temp_allocator)
	if app.prefs.path_override != "" {
		cfg_raw = app.prefs.path_override
	}
	if cfg_raw == "" {
		cfg_raw = "~/.config/awen/preferences.json"
	}
	cfg_disp := fmt.bprintf(app.prefs.config_path_buf[:], "%s", truncate_preview(cfg_raw, 58))

	add_label(app, c, ID_PREFS_INFO_SRV_LBL, "prefs.info_srv_lbl", "Connected server", {cx + 14, cy + 10, cw - 28, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_INFO_SRV_VAL, "prefs.info_srv_val", srv_disp, {cx + 14, cy + 27, cw - 28, 20}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_INFO_CFG_LBL, "prefs.info_cfg_lbl", "Preferences file", {cx + 14, cy + 54, cw - 28, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_PREFS_INFO_CFG_VAL, "prefs.info_cfg_val", cfg_disp, {cx + 14, cy + 71, cw - 28, 20}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	cy += info_h + 18

	// Reset & Sign Out buttons
	add_label(app, c, ID_PREFS_ADV_ACT_HDR, "prefs.adv_act_hdr", "ACCOUNT & RESET", {cx, cy, cw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22

	signout_w: f32 = 112
	reset_w := cw - signout_w - 10
	add_button(app, c, ID_PREFS_RESET_BTN, "prefs.reset", "Reset Preferences to Defaults", {cx, cy, reset_w, 38}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_primary,
		corner_radius = 8,
		font_size     = 13,
		align         = .Center,
	})
	add_button(app, c, ID_PREFS_SIGNOUT_BTN, "prefs.signout", "Sign Out", {cx + reset_w + 10, cy, signout_w, 38}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.danger,
		text          = t.danger,
		corner_radius = 8,
		font_size     = 13,
		align         = .Center,
	})
}
