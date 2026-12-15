package main

import "core:sync"
import "core:thread"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// App identifiers for single-instance locking, URL scheme, and OS credential store.
APP_ID          :: "app.visioffice.awen"
URL_SCHEME      :: "awen"
CRED_SERVICE    :: "app.visioffice.awen"
CRED_ACCOUNT    :: "device_token"
CRED_SERVER_KEY :: "server_url"

// Default logical window dimensions (HiDPI scaled automatically by Dagda v0.18).
DEFAULT_WIN_W :: f32(1280)
DEFAULT_WIN_H :: f32(820)
SIDEBAR_W     :: f32(252)
RIGHT_PANEL_W :: f32(336)
HEADER_H      :: f32(54)
COMPOSER_H    :: f32(76)
TRAY_ICON_SZ  :: 24

// Fixed capacities for Dagda's borrowed App slices (host-thread refreshed in build_canvas).
MAX_SIDEBAR_CHANNELS :: 64
MAX_VISIBLE_MSGS     :: 48
MAX_RIGHT_ITEMS      :: 40
MAX_ELEMENTS         :: 480
MAX_GRAPHICS         :: 160
MAX_LABEL_STYLES     :: 320
MAX_BUTTON_STYLES    :: 180
MAX_SELECTABLE       :: 64
MAX_WRAP             :: 64
MAX_TEXT_LINKS       :: 256
MAX_STYLED_TEXTS     :: 64
MAX_SPANS_PER_MSG    :: 8
MAX_POPOVER_ITEMS    :: 8
MAX_PALETTE_ROWS     :: 64
MAX_MSG_BODY_BUF     :: 2048

// Stable Object_Id allocations (never derived from transient loop indexes).
ID_BG_MAIN           :: dagda.Object_Id(1)
ID_BG_SIDEBAR        :: dagda.Object_Id(2)
ID_BG_HEADER         :: dagda.Object_Id(3)
ID_BG_COMPOSER       :: dagda.Object_Id(4)
ID_BG_RIGHT          :: dagda.Object_Id(5)
ID_BG_SIGNIN_CARD    :: dagda.Object_Id(6)
ID_DIVIDER_LEFT      :: dagda.Object_Id(7)
ID_DIVIDER_RIGHT     :: dagda.Object_Id(8)
ID_DIVIDER_HEADER    :: dagda.Object_Id(9)
ID_DIVIDER_COMPOSER  :: dagda.Object_Id(10)

// Sign-in form IDs.
ID_SIGNIN_TITLE      :: dagda.Object_Id(20)
ID_SIGNIN_SUBTITLE   :: dagda.Object_Id(21)
ID_SIGNIN_SERVER_LBL :: dagda.Object_Id(22)
ID_SIGNIN_SERVER_FLD :: dagda.Object_Id(23)
ID_SIGNIN_TOKEN_LBL  :: dagda.Object_Id(24)
ID_SIGNIN_TOKEN_FLD  :: dagda.Object_Id(25)
ID_SIGNIN_REVEAL_BTN :: dagda.Object_Id(26)
ID_SIGNIN_SSO_BTN    :: dagda.Object_Id(27)
ID_SIGNIN_CONNECT    :: dagda.Object_Id(28)
ID_SIGNIN_STATUS     :: dagda.Object_Id(29)

// Workspace chrome & header IDs.
ID_WS_TITLE          :: dagda.Object_Id(40)
ID_WS_STATUS         :: dagda.Object_Id(41)
ID_WS_SWITCH_BTN     :: dagda.Object_Id(42)
ID_NAV_THREADS       :: dagda.Object_Id(43)
ID_NAV_ACTIVITY      :: dagda.Object_Id(44)
ID_NAV_LATER         :: dagda.Object_Id(45)
ID_SECTION_STARRED   :: dagda.Object_Id(46)
ID_SECTION_CHANNELS  :: dagda.Object_Id(47)
ID_SECTION_DMS       :: dagda.Object_Id(48)
ID_ME_PILL_BG        :: dagda.Object_Id(49)
ID_ME_DOT            :: dagda.Object_Id(50)
ID_ME_NAME           :: dagda.Object_Id(51)
ID_ME_STATUS         :: dagda.Object_Id(52)

ID_CH_TITLE          :: dagda.Object_Id(60)
ID_CH_TOPIC          :: dagda.Object_Id(61)
ID_BTN_STAR          :: dagda.Object_Id(62)
ID_BTN_PINS          :: dagda.Object_Id(63)
ID_BTN_SEARCH        :: dagda.Object_Id(64)
ID_BTN_SWITCHER      :: dagda.Object_Id(65)
ID_BTN_JAM           :: dagda.Object_Id(66)
ID_BTN_LOAD_OLDER    :: dagda.Object_Id(67)
ID_BTN_NEW_MSGS      :: dagda.Object_Id(68)
ID_EMPTY_STATE       :: dagda.Object_Id(69)
ID_TOAST_BAR         :: dagda.Object_Id(70)
ID_TOAST_LABEL       :: dagda.Object_Id(71)

// Composer & right-panel controls.
ID_COMPOSER_FIELD    :: dagda.Object_Id(80)
ID_COMPOSER_SEND     :: dagda.Object_Id(81)
ID_COMPOSER_HINT     :: dagda.Object_Id(82)
ID_RIGHT_TITLE       :: dagda.Object_Id(83)
ID_RIGHT_CLOSE       :: dagda.Object_Id(84)
ID_SEARCH_FIELD      :: dagda.Object_Id(85)
ID_SEARCH_GO         :: dagda.Object_Id(86)
ID_THREAD_FIELD      :: dagda.Object_Id(87)
ID_THREAD_SEND       :: dagda.Object_Id(88)
ID_THREAD_BROADCAST  :: dagda.Object_Id(89)
ID_SCROLL_TIMELINE   :: dagda.Object_Id(90)

// Menu & tray command IDs.
ID_MENU_SWITCHER     :: dagda.Object_Id(100)
ID_MENU_SEARCH       :: dagda.Object_Id(101)
ID_MENU_THREADS      :: dagda.Object_Id(102)
ID_MENU_ACTIVITY     :: dagda.Object_Id(103)
ID_MENU_LATER        :: dagda.Object_Id(104)
ID_MENU_TOGGLE_SIDE  :: dagda.Object_Id(105)
ID_MENU_MUTE         :: dagda.Object_Id(106)
ID_MENU_SIGNOUT      :: dagda.Object_Id(107)
ID_MENU_SHORTCUTS    :: dagda.Object_Id(108)
ID_MENU_OPEN         :: dagda.Object_Id(109)
ID_MENU_QUIT         :: dagda.Object_Id(110)

// Autocomplete popover IDs.
ID_AUTOCOMPLETE_POP  :: dagda.Object_Id(150)
ID_POPOVER_ITEM_BASE :: dagda.Object_Id(160) // 160..167

// Dynamic item ID ranges (stable hash-based or slot-addressed).
ID_SIDEBAR_CH_BASE   :: dagda.Object_Id(1_000)      // + slot idx mapped via sidebar_ch_ids
ID_SIDEBAR_DOT_BASE  :: dagda.Object_Id(1_200)
ID_RIGHT_ITEM_BASE   :: dagda.Object_Id(2_000)
ID_RIGHT_SUB_BASE    :: dagda.Object_Id(2_200)
ID_INLINE_LINK_BASE  :: dagda.Object_Id(5_000)      // 5000..5255 clickable links/mentions/channels
ID_MSG_ACTION_BASE   :: dagda.Object_Id(10_000)     // per visible msg actions: reply/pin/save/react
ID_MSG_CARD_BASE     :: dagda.Object_Id(20_000)     // message card bg/header/meta/body elements
ID_MSG_ROW_BASE      :: dagda.Object_Id(1_000_000)  // stable virtual-list row IDs (hash of msg.id)

Right_Panel_Mode :: enum {
	None,
	Thread,
	Pins,
	Threads,
	Activity,
	Later,
	Search,
}

Autocomplete_Kind :: enum {
	None,
	Slash,
	Mention,
	Channel,
}

Net_Job_Kind :: enum {
	None,
	Load_Saved_Creds,
	Connect_Token,
	Exchange_Native_Code,
	Switch_Workspace,
	Select_Channel,
	Load_Older,
	Send_Message,
	Load_Thread,
	Send_Thread_Reply,
	Toggle_Star,
	Pin_Message,
	Bookmark_Message,
	Toggle_Reaction,
	Run_Search,
	Load_Threads_List,
	Load_Activity_List,
	Load_Bookmarks_List,
	Update_Status,
	Set_DND,
	Set_Notif_Level,
	Open_DM_By_Handle,
	Start_Jam,
	Sign_Out,
}

Net_Job :: struct {
	kind:       Net_Job_Kind,
	str1:       string,
	str2:       string,
	str3:       string,
	flag:       bool,
	num:        i64,
}

Inline_Target_Kind :: enum {
	Url,
	Mention,
	Channel,
}

Inline_Link_Target :: struct {
	action_id: dagda.Object_Id,
	kind:      Inline_Target_Kind,
	value:     string,
}

// A single visible message row's UI backing strings (keeps borrowed slices valid across rebuild).
Msg_Row_Buf :: struct {
	msg_id:       string,
	channel_id:   string,
	author_buf:   [96]u8,
	meta_buf:     [64]u8,
	body_buf:     [MAX_MSG_BODY_BUF]u8,
	footer_buf:   [160]u8,
	spans:        [MAX_SPANS_PER_MSG]dagda.Text_Style_Span,
	span_count:   int,
	reply_btn_id: dagda.Object_Id,
	pin_btn_id:   dagda.Object_Id,
	save_btn_id:  dagda.Object_Id,
	react_btn_id: dagda.Object_Id,
}

// Snapshot of active channel messages taken on the host thread during build_canvas.
Timeline_Item :: struct {
	row_id:     dagda.Object_Id,
	msg:        protocol.Message,
	author:     string,
	online:     bool,
	is_pinned:  bool,
	is_saved:   bool,
	reactions:  string,
}

Awen_Theme :: struct {
	bg_main:         dagda.Color,
	bg_sidebar:      dagda.Color,
	bg_header:       dagda.Color,
	bg_surface:      dagda.Color,
	bg_card:         dagda.Color,
	bg_hover:        dagda.Color,
	bg_active:       dagda.Color,
	border:          dagda.Color,
	text_primary:    dagda.Color,
	text_secondary:  dagda.Color,
	text_muted:      dagda.Color,
	accent:          dagda.Color,
	accent_hover:    dagda.Color,
	accent_soft:     dagda.Color,
	online_green:    dagda.Color,
	amber_star:      dagda.Color,
	danger:          dagda.Color,
}

awen_dark_theme :: proc() -> Awen_Theme {
	return {
		bg_main        = {20, 23, 30, 255},
		bg_sidebar     = {15, 17, 23, 255},
		bg_header      = {22, 25, 33, 255},
		bg_surface     = {28, 32, 42, 255},
		bg_card        = {25, 29, 38, 255},
		bg_hover       = {36, 41, 54, 255},
		bg_active      = {48, 54, 82, 255},
		border         = {44, 49, 64, 255},
		text_primary   = {238, 242, 250, 255},
		text_secondary = {174, 184, 204, 255},
		text_muted     = {116, 127, 150, 255},
		accent         = {99, 102, 241, 255},
		accent_hover   = {120, 123, 252, 255},
		accent_soft    = {41, 45, 86, 255},
		online_green   = {34, 197, 94, 255},
		amber_star     = {245, 158, 11, 255},
		danger         = {239, 68, 68, 255},
	}
}

awen_light_theme :: proc() -> Awen_Theme {
	return {
		bg_main        = {252, 253, 255, 255},
		bg_sidebar     = {243, 245, 249, 255},
		bg_header      = {249, 250, 253, 255},
		bg_surface     = {237, 240, 247, 255},
		bg_card        = {246, 248, 252, 255},
		bg_hover       = {229, 234, 245, 255},
		bg_active      = {224, 228, 255, 255},
		border         = {215, 221, 234, 255},
		text_primary   = {20, 24, 34, 255},
		text_secondary = {72, 82, 104, 255},
		text_muted     = {120, 131, 154, 255},
		accent         = {79, 70, 229, 255},
		accent_hover   = {67, 56, 202, 255},
		accent_soft    = {232, 234, 255, 255},
		online_green   = {22, 163, 74, 255},
		amber_star     = {217, 119, 6, 255},
		danger         = {220, 38, 38, 255},
	}
}

Desktop_App :: struct {
	// Shared client core (protected by client_state.mu).
	client_state:   client.Client_State,
	api:            client.API_Client,
	ws:             client.WS_Client,
	ws_started:     bool,

	// Worker thread synchronization.
	job_mu:         sync.Mutex,
	job_cond:       sync.Cond,
	jobs:           [dynamic]Net_Job,
	stop_worker:    bool,
	worker_thr:     ^thread.Thread,
	rebuild_handle: sdlhost.Rebuild_Handle,

	// Connection & sign-in state (written on worker under job_mu or host thread).
	signed_in:       bool,
	connecting:      bool,
	server_url:      string,
	server_buf:      [256]u8,
	token_input:     string,
	token_buf:       [256]u8,
	token_revealed:  bool,
	initial_ws_id:   string,
	status_banner:   string,
	status_buf:      [256]u8,
	close_to_tray:   bool,
	muted_global:    bool,
	sidebar_hidden:  bool,
	right_panel:     Right_Panel_Mode,
	thread_broadcast: bool,

	// Search & composer text storage (host-thread owned).
	composer_text:     string,
	composer_buf:      [2048]u8,
	composer_focused:  bool,
	composer_caret:    int,
	composer_dismiss:  int,
	thread_text:       string,
	thread_buf:        [1024]u8,
	search_text:       string,
	search_buf:        [256]u8,
	search_hits:       [dynamic]protocol.Search_Hit,
	search_mu:         sync.Mutex,

	// Host-thread snapshot of active timeline for O(1) virtual list lookup.
	timeline_items:    [dynamic]Timeline_Item,
	timeline_id_to_idx: map[dagda.Object_Id]int,
	last_notif_seq:    u64,
	last_badge_count:  int,
	unread_below:      int,
	last_msg_count:    int,
	last_timeline_w:   f32,

	// Sidebar channel lookup (slot index -> channel ID).
	sidebar_ch_ids:    [MAX_SIDEBAR_CHANNELS]string,
	sidebar_ch_labels: [MAX_SIDEBAR_CHANNELS][96]u8,
	sidebar_ch_count:  int,

	// Right-panel item lookup & string buffers.
	right_item_ch:     [MAX_RIGHT_ITEMS]string,
	right_item_msg:    [MAX_RIGHT_ITEMS]string,
	right_item_labels: [MAX_RIGHT_ITEMS][140]u8,
	right_item_subs:   [MAX_RIGHT_ITEMS][160]u8,
	right_item_count:  int,

	// Autocomplete popover state.
	ac_kind:           Autocomplete_Kind,
	ac_token_at:       int,
	ac_count:          int,
	ac_labels:         [MAX_POPOVER_ITEMS][96]u8,
	ac_inserts:        [MAX_POPOVER_ITEMS][96]u8,
	ac_content:        [MAX_POPOVER_ITEMS]dagda.Object_Id,

	// Inline link targets for the current frame.
	inline_targets:    [MAX_TEXT_LINKS]Inline_Link_Target,
	inline_target_n:   int,

	// Per-frame formatted string buffers.
	ws_title_buf:      [96]u8,
	ws_status_buf:     [64]u8,
	me_name_buf:       [96]u8,
	me_status_buf:     [128]u8,
	ch_title_buf:      [128]u8,
	ch_topic_buf:      [160]u8,
	nav_threads_buf:   [32]u8,
	nav_activity_buf:  [32]u8,
	nav_later_buf:     [32]u8,
	right_title_buf:   [96]u8,
	new_msgs_buf:      [48]u8,
	tray_tooltip_buf:  [128]u8,
	row_bufs:          [MAX_VISIBLE_MSGS]Msg_Row_Buf,

	// Theme & Dagda borrowed tables (kept at stable addresses for sdlhost.run).
	theme:             Awen_Theme,
	tokens:            controls.Tokens,
	palette:           dagda.Palette,
	elements:          [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:          [MAX_GRAPHICS]sdlhost.Graphic,
	label_styles:      [MAX_LABEL_STYLES]dagda.Label_Style_Entry,
	button_styles:     [MAX_BUTTON_STYLES]dagda.Button_Style_Entry,
	editable_targets:  [5]dagda.Object_Id,
	multiline_targets: [2]dagda.Object_Id,
	wrap_targets:      [MAX_WRAP]dagda.Object_Id,
	selectable_targets:[MAX_SELECTABLE]dagda.Object_Id,
	field_styles:      [5]dagda.Field_Style,
	masked_fields:     [1]dagda.Masked_Field,
	placeholders:      [5]sdlhost.Text_Placeholder,
	text_links:        [MAX_TEXT_LINKS]dagda.Text_Link,
	styled_texts:      [MAX_STYLED_TEXTS]dagda.Styled_Text_Entry,
	popovers:          [1]dagda.Popover,
	scroll_containers: [1]dagda.Scroll_Container,
	scroll_child_ids:  [MAX_VISIBLE_MSGS * 7]dagda.Object_Id,

	// Menus, keymap, command palette, tray, URL scheme.
	app_menu_items:    [4]sdlhost.Menu_Item,
	view_menu_items:   [5]sdlhost.Menu_Item,
	help_menu_items:   [1]sdlhost.Menu_Item,
	menus:             [3]sdlhost.Menu,
	menu_checks:       [2]dagda.Menu_Check,
	tray_items:        [4]sdlhost.Menu_Item,
	tray:              sdlhost.Tray_Config,
	tray_icon_rgba:    [TRAY_ICON_SZ * TRAY_ICON_SZ * 4]u8,
	tray_unread_rgba:  [TRAY_ICON_SZ * TRAY_ICON_SZ * 4]u8,
	url_schemes:       [1]string,
	actions:           [11]dagda.Named_Action,
	palette_info:      [11]sdlhost.Palette_Action_Info,
	palette_modes:     [3]sdlhost.Palette_Mode,
	palette_rows:      [MAX_PALETTE_ROWS]sdlhost.Palette_Row,
	palette_labels:    [MAX_PALETTE_ROWS][96]u8,
	palette_details:   [MAX_PALETTE_ROWS][64]u8,
	palette_args:      [MAX_PALETTE_ROWS][96]u8,
	action_controls:   [8]sdlhost.Action_Control,
}

stable_row_id_for_msg :: proc(msg_id: string) -> dagda.Object_Id {
	// FNV-1a 64-bit hash into a high non-colliding Object_Id space.
	h: u64 = 14695981039346656037
	for i := 0; i < len(msg_id); i += 1 {
		h ~= u64(msg_id[i])
		h *= 1099511628211
	}
	return ID_MSG_ROW_BASE + dagda.Object_Id(h & 0x0000_FFFF_FFFF_FFFF)
}
